import AppKit
import WebKit

/// Audio and video calls through Messenger's web app: there's no open implementation of Meta's
/// calling, so the hidden web view (WebSyncController) starts and answers calls, and the call
/// itself runs in the popup it opens, shown in a Hermes window (CallWindowController).
///
/// Outgoing: the web chat's call button is clicked; the page opens a blank popup and fills it in.
/// Incoming encrypted calls ring when the core receives a call notification. Messenger web
/// loads during the ring so Hermes can mirror the live dialog's answer and decline buttons.
final class CallManager: NSObject, WKUIDelegate, WKScriptMessageHandler {
    static let shared = CallManager()

    private var windows: [CallWindowController] = []
    /// The outgoing call's window, waiting for the page's popup.
    private var pendingWindow: CallWindowController?
    private var awaitingOutgoingPopup = false
    /// An incoming call was answered: its popup gets a new window until then.
    private var answeredUntil = Date.distantPast
    private var answeredName = ""
    private var incomingPanel: IncomingCallPanel?
    private var webCall: IncomingCall?
    private var webCallExpiry: Task<Void, Never>?
    private var pressingCallButton: String?
    private var answerExpiry: Task<Void, Never>?
    private var nativeRing: NativeRing?
    private var nativeExpiry: Task<Void, Never>?
    private var webWarmup: Task<Void, Never>?
    private var recentCallIDs: [String: Date] = [:]

    private var web: WebSyncController { .shared }

    /// A web-backed call is ringing, starting or under way.
    var isInCall: Bool {
        pendingWindow != nil || nativeRing != nil || blocksWebNavigation
    }

    /// Importers must leave the call's page alone through the button click and popup handoff.
    var blocksWebNavigation: Bool {
        awaitingOutgoingPopup || webCall != nil || pressingCallButton != nil
            || answeredUntil > Date() || windows.contains { $0.webView != nil }
    }

    /// Sets up the hidden web view's configuration (before its page loads).
    static func install(in config: WKWebViewConfiguration) {
        config.userContentController.addUserScript(WKUserScript(source: monitorScript, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true, in: .page))
        config.userContentController.add(shared, contentWorld: .page, name: "hermesCall")
        // Popups are only accepted when a call expects one (createWebViewWith).
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = []
    }

    // MARK: - Outgoing calls

    func startCall(threadID: String, video: Bool) {
        if let pendingWindow {
            pendingWindow.showWindow(nil)
            return
        }
        guard !blocksWebNavigation else {
            incomingPanel?.orderFrontRegardless()
            return
        }
        let name = ChatStore.shared.conversation(threadID)?.name ?? "Call"
        let window = CallWindowController(title: name)
        add(window)
        pendingWindow = window
        window.showWindow(nil)
        NSApp.activate()
        CoreBridge.shared.log("Calls: starting \(video ? "video" : "audio") call in \(threadID)")
        Task {
            do {
                guard let path = await ChatStore.shared.webPath(for: threadID) else { throw CallError.chatNotOnWeb }
                let web = web
                // The call's popup needs its chat to stay open in the page.
                let clicked = try await web.withExclusiveAccess(parks: false, prioritizing: true) {
                    guard self.pendingWindow === window else { return false }
                    guard await web.start(showWindow: false) else { throw CallError.notLoggedIn }
                    guard self.pendingWindow === window else { return false }
                    await web.navigate(toPath: path)
                    guard self.pendingWindow === window else { return false }
                    self.awaitingOutgoingPopup = true
                    return try await web.evaluate(Self.clickCallButtonScript(video: video), as: Bool.self)
                }
                guard pendingWindow === window else { return }
                guard clicked else { throw CallError.noCallButton }
                try await Task.sleep(for: .seconds(20))
                if pendingWindow === window { throw CallError.didNotStart }
            } catch {
                guard pendingWindow === window else { return }
                pendingWindow = nil
                awaitingOutgoingPopup = false
                CoreBridge.shared.log("Calls: couldn't start the call: \(error)")
                window.fail(error.localizedDescription)
                web.callStateChanged()
            }
        }
    }

    private func add(_ window: CallWindowController) {
        windows.append(window)
        window.onClose = { [weak self, weak window] in
            guard let self, let window else { return }
            self.windows.removeAll { $0 === window }
            if self.pendingWindow === window {
                self.pendingWindow = nil
                self.awaitingOutgoingPopup = false
            }
            self.web.callStateChanged()
        }
    }

    enum CallError: LocalizedError {
        case notLoggedIn, chatNotOnWeb, noCallButton, didNotStart

        var errorDescription: String? {
            switch self {
            case .notLoggedIn: "Messenger web isn't logged in."
            case .chatNotOnWeb: "This chat wasn't found on Messenger web yet."
            case .noCallButton: "Messenger web didn't offer a call in this chat."
            case .didNotStart: "The call didn't start."
            }
        }
    }

    /// Clicks the chat header's call button: found by its icon, or else by its place (voice,
    /// video, then chat info), since its label is in the account's language.
    private static func clickCallButtonScript(video: Bool) -> String {
        """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const icon = '\(video ? "M6.304 2h-.108" : "M4.776 1.111")';
        for (let i = 0; i < 30; i++) {
          const header = Array.from(document.querySelectorAll('[role="main"] [role="button"][aria-label]')).filter(el => {
            const r = el.getBoundingClientRect();
            return r.width > 0 && r.top >= 0 && r.top < 160 && el.querySelector('svg') && !el.closest('[role="log"], [role="article"]');
          });
          let button = header.find(el => (el.querySelector('svg path')?.getAttribute('d') || '').startsWith(icon));
          if (!button && header.length >= 3) button = header[header.length - 3 + \(video ? 1 : 0)];
          if (button) { button.click(); return JSON.stringify(true); }
          await sleep(500);
        }
        return JSON.stringify(false);
        """
    }

    // MARK: - Incoming calls

    private struct IncomingCall: Decodable {
        let id: String
        let text: String
        let image: String?
        let buttons: [IncomingCallPanel.Button]
    }

    private struct NativeRing {
        let event: IncomingCallEvent
        let names: [String]
        var isDismissed = false

        func matches(_ call: IncomingCall) -> Bool {
            names.contains { call.text.localizedStandardContains($0) }
        }
    }

    func handle(_ event: IncomingCallEvent) {
        let now = Date()
        recentCallIDs = recentCallIDs.filter { $0.value > now }
        if !event.isRinging {
            recentCallIDs[event.id] = now.addingTimeInterval(60)
            if nativeRing?.event.id == event.id { finishNativeRing() }
            return
        }

        let age = now.timeIntervalSince1970 - TimeInterval(event.timestamp) / 1000
        guard age >= -5, age < 30, recentCallIDs[event.id] == nil else { return }
        recentCallIDs[event.id] = now.addingTimeInterval(60)
        guard nativeRing == nil || nativeRing?.isDismissed == true,
              pendingWindow == nil, pressingCallButton == nil, answeredUntil <= now,
              !windows.contains(where: { $0.webView != nil }) else { return }
        let store = ChatStore.shared
        let conversation = store.conversation(event.threadID)
        guard conversation?.isMuted != true else { return }
        let caller = store.participant(event.callerID, in: event.threadID)
        let names = [caller?.name, caller?.realName, conversation?.name, conversation?.realName]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let ring = NativeRing(event: event, names: names)
        if let webCall, !ring.matches(webCall) { return }
        if nativeRing != nil { finishNativeRing() }
        nativeRing = ring
        let remaining = min(30, 30 - age)
        nativeExpiry = Task {
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            if nativeRing?.event.id == event.id { finishNativeRing() }
        }
        CoreBridge.shared.log("Calls: native incoming call signal")
        guard webCall == nil else { return }

        let name = caller?.name ?? conversation?.name ?? "Messenger"
        let detail = event.isVideo ? "Incoming video call" : "Incoming audio call"
        let buttons = [
            IncomingCallPanel.Button(index: 0, label: "Dismiss", tone: ""),
            IncomingCallPanel.Button(index: 1, label: "Open Messenger", tone: "open"),
        ]
        let panel = IncomingCallPanel(name: name, detail: detail, conversation: conversation,
                                      imageURL: caller?.avatarURL ?? conversation?.avatarURL, buttons: buttons) { [weak self] button in
            guard let self, self.nativeRing?.event.id == event.id else { return }
            self.nativeRing?.isDismissed = true
            self.closeIncomingPanel()
            self.webWarmup?.cancel()
            if button.index == 1 { NSWorkspace.shared.open(WebSyncController.messagesURL) }
        }
        incomingPanel = panel
        panel.present(ring: true)
        NSApp.requestUserAttention(.criticalRequest)
        guard !ring.names.isEmpty else { return }

        // A cold page may or may not receive the outstanding invite. Hold it only during
        // this ring and wait for Messenger's actual dialog before showing its controls.
        webWarmup = Task {
            do {
                try await web.withExclusiveAccess(parks: false, prioritizing: true) {
                    guard self.nativeRing?.event.id == event.id, self.nativeRing?.isDismissed == false else { return }
                    guard await web.start(showWindow: false) else { throw CallError.notLoggedIn }
                    try Task.checkCancellation()
                    guard self.nativeRing?.event.id == event.id, self.nativeRing?.isDismissed == false else { return }
                    let monitoring = try await web.evaluate(
                        "return JSON.stringify(window.__hermesCalls?.watchForNativeRing() ?? false);",
                        as: Bool.self, giveUpWhen: { self.nativeRing?.event.id != event.id }
                    )
                    guard monitoring else { return }
                    while self.webCall == nil { try await Task.sleep(for: .milliseconds(250)) }
                }
            } catch is CancellationError {
                return
            } catch {
                CoreBridge.shared.log("Calls: couldn't open Messenger web for the native ring: \(error.localizedDescription)")
            }
        }
    }

    private func closeIncomingPanel() {
        incomingPanel?.close()
        incomingPanel = nil
    }

    private func finishNativeRing() {
        nativeExpiry?.cancel()
        nativeExpiry = nil
        webWarmup?.cancel()
        webWarmup = nil
        nativeRing = nil
        webCall = nil
        webCallExpiry?.cancel()
        webCallExpiry = nil
        closeIncomingPanel()
        web.callStateChanged()
    }

    func webPageDidTerminate() {
        awaitingOutgoingPopup = false
        pressingCallButton = nil
        clearAnswerExpectation()
        if webCall != nil { finishNativeRing() } else { web.callStateChanged() }
    }

    func endSession() {
        pressingCallButton = nil
        clearAnswerExpectation()
        finishNativeRing()
        recentCallIDs.removeAll()
        pendingWindow = nil
        awaitingOutgoingPopup = false
        for window in windows { window.close() }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === web.webView, message.frameInfo.isMainFrame,
              let url = message.frameInfo.request.url, url.scheme == "https",
              url.host == "www.facebook.com" || url.host == "facebook.com",
              url.path == "/messages" || url.path.hasPrefix("/messages/"),
              let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "signal":
            let length = body["length"] as? Int ?? 0
            CoreBridge.shared.log("Calls: signaling frame, \(length) bytes")
        case "incoming":
            guard let data = try? JSONSerialization.data(withJSONObject: body),
                  let call = try? JSONDecoder().decode(IncomingCall.self, from: data),
                  UUID(uuidString: call.id) != nil, pendingWindow == nil, !blocksWebNavigation else { return }
            if body["nativeOnly"] as? Bool == true, nativeRing == nil { return }
            if let nativeRing {
                guard !nativeRing.isDismissed, nativeRing.matches(call),
                      call.buttons.contains(where: { $0.tone == "accept" }),
                      call.buttons.contains(where: { $0.tone == "decline" }) else { return }
            }
            webCall = call
            webCallExpiry = Task {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                if webCall?.id == call.id { finishNativeRing() }
            }
            CoreBridge.shared.log("Calls: Messenger web presented an incoming call dialog")
            showIncoming(call)
            web.callStateChanged()
        case "ended":
            guard let webCall, webCall.id == body["id"] as? String else { return }
            CoreBridge.shared.log("Calls: incoming call dialog gone")
            finishNativeRing()
        default:
            break
        }
    }

    private func showIncoming(_ call: IncomingCall) {
        let labels = Set(call.buttons.map(\.label))
        let lines = call.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !labels.contains($0) }
        // The caller's chat: the longest chat name in the dialog (1:1 chats first).
        let conversation = ChatStore.shared.conversations
            .filter { !$0.name.isEmpty && call.text.contains($0.name) }
            .max { ($0.isGroup ? 0 : 1, $0.name.count) < ($1.isGroup ? 0 : 1, $1.name.count) }
        let name = conversation?.name ?? lines.first ?? "Messenger"
        // Not the name again (also not a part of it, like the first name, or a line with it).
        let detail = lines.filter { !name.contains($0) && !$0.contains(name) }.joined(separator: " · ")
        closeIncomingPanel()
        let panel = IncomingCallPanel(name: name, detail: detail, conversation: conversation, imageURL: call.image,
                                      buttons: call.buttons) { [weak self] button in
            self?.press(button, on: call, caller: name)
        }
        incomingPanel = panel
        panel.present(ring: nativeRing != nil)
        if nativeRing == nil { NSApp.requestUserAttention(.criticalRequest) }
    }

    private func press(_ button: IncomingCallPanel.Button, on call: IncomingCall, caller: String) {
        guard webCall?.id == call.id else { return }
        pressingCallButton = call.id
        if button.tone == "accept" {
            answeredUntil = Date().addingTimeInterval(15)
            answeredName = caller
            answerExpiry = Task {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                clearAnswerExpectation()
                web.callStateChanged()
            }
        }
        finishNativeRing()
        let script = """
        return JSON.stringify(window.__hermesCalls?.press('\(call.id)', \(button.index)) ?? false);
        """
        Task {
            let deadline = Date().addingTimeInterval(4)
            let clicked = (try? await web.evaluate(script, as: Bool.self, giveUpWhen: { Date() >= deadline })) == true
            guard pressingCallButton == call.id else { return }
            pressingCallButton = nil
            if !clicked {
                clearAnswerExpectation()
                CoreBridge.shared.log("Calls: the call dialog's button is gone")
            }
            web.callStateChanged()
        }
    }

    private func clearAnswerExpectation() {
        answeredUntil = .distantPast
        answerExpiry?.cancel()
        answerExpiry = nil
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let window: CallWindowController
        if webView === web.webView, awaitingOutgoingPopup, let pendingWindow {
            window = pendingWindow
            self.pendingWindow = nil
            awaitingOutgoingPopup = false
        } else if webView === web.webView, answeredUntil > Date() {
            clearAnswerExpectation()
            window = CallWindowController(title: answeredName)
            add(window)
            window.showWindow(nil)
            NSApp.activate()
        } else {
            // Not a call (a link from a call page, or the hidden page on its own): the browser gets it.
            CoreBridge.shared.log("Calls: popup not expected: \(navigationAction.request.url?.absoluteString ?? "")")
            if let url = navigationAction.request.url, url.scheme?.hasPrefix("http") == true {
                NSWorkspace.shared.open(url)
            }
            return nil
        }
        CoreBridge.shared.log("Calls: call window opened")
        let callView = WKWebView(frame: .zero, configuration: configuration)
        callView.uiDelegate = self
        callView.customUserAgent = webView.customUserAgent
        window.attach(callView)
        return callView
    }

    /// The call page closed itself (the call ended).
    func webViewDidClose(_ webView: WKWebView) {
        windows.first { $0.webView === webView }?.close()
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let isCall = windows.contains { $0.webView === webView }
        let host = origin.host
        let isMeta = host == "facebook.com" || host.hasSuffix(".facebook.com") || host == "messenger.com" || host.hasSuffix(".messenger.com")
        decisionHandler(isCall && isMeta ? .grant : .deny)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        guard let window = windows.first(where: { $0.webView === webView })?.window else { return }
        let alert = NSAlert()
        alert.messageText = message
        await alert.beginSheetModal(for: window)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard let window = windows.first(where: { $0.webView === webView })?.window else { return false }
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    // MARK: - The page script

    /// Watches for Messenger's dialog after a signaling frame or a native incoming call.
    private static let monitorScript = """
    (() => {
      if (window.top !== window || window.opener || window.__hermesCalls) return;
      const post = msg => { try { window.webkit.messageHandlers.hermesCall.postMessage(msg); } catch (e) {} };
      const visible = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
      const label = el => (el.getAttribute('aria-label') || el.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 40);
      // Decline buttons are red and answer buttons green; the first colored element decides.
      const tone = el => {
        for (const node of [el, ...el.querySelectorAll('*')]) {
          const m = (getComputedStyle(node).backgroundColor.match(/[\\d.]+/g) || []).map(Number);
          if (m.length < 3 || (m.length > 3 && m[3] === 0)) continue;
          const [r, g, b] = m;
          if (r > g + 60 && r > b + 60) return 'decline';
          if (g > r + 40 && g > b) return 'accept';
        }
        return '';
      };
      const dialogs = () => Array.from(document.querySelectorAll('[role="dialog"], [role="alertdialog"]')).filter(visible);
      const buttonsIn = el => Array.from(el.querySelectorAll('[role="button"], button')).filter(b => visible(b) && label(b));

      let baseline = null, current = null, timer = null, deadline = 0, sawFrame = false;
      const scan = () => {
        const expired = Date.now() >= deadline;
        if (current) {
          if (!expired && current.dialog.isConnected && visible(current.dialog)) return;
          post({ kind: 'ended', id: current.id });
          current = null;
        }
        if (expired) { clearInterval(timer); timer = null; baseline = null; sawFrame = false; return; }
        for (const dialog of dialogs()) {
          if (baseline.has(dialog)) continue;
          const nodes = buttonsIn(dialog);
          if (nodes.length < 2) continue;
          const buttons = nodes.map((b, i) => ({ index: i, label: label(b), tone: tone(b) }));
          if (!buttons.some(b => b.tone === 'accept') || !buttons.some(b => b.tone === 'decline')) continue;
          const id = crypto.randomUUID();
          current = { id, dialog, nodes };
          const img = dialog.querySelector('img, image');
          post({ kind: 'incoming', id, nativeOnly: !sawFrame, text: dialog.innerText.slice(0, 400),
                 image: img ? (img.getAttribute('src') || img.getAttribute('xlink:href') || img.getAttribute('href')) : null,
                 buttons });
          return;
        }
      };
      const watch = fromFrame => {
        deadline = Math.max(deadline, Date.now() + (fromFrame ? 60000 : 30000));
        sawFrame ||= fromFrame;
        if (!timer) {
          baseline = new Set(fromFrame ? dialogs() : []);
          timer = setInterval(scan, 250);
        } else if (!fromFrame) {
          baseline.clear();
        }
        if (!fromFrame) scan();
        return true;
      };
      window.__hermesCalls = {
        watchForNativeRing: () => watch(false),
        press: (id, index) => {
          const button = current?.id === id && current.nodes[index];
          if (!button || !button.isConnected || !current.dialog.contains(button) || !visible(button)
              || button.disabled || button.getAttribute('aria-disabled') === 'true') return false;
          button.click();
          return true;
        }
      };

      const OrigWS = window.WebSocket;
      const HermesWS = function (url, protocols) {
        const ws = protocols === undefined ? new OrigWS(url) : new OrigWS(url, protocols);
        if (String(url).includes('/ws/rpsignaling')) {
          ws.addEventListener('message', e => {
            const d = e.data;
            const length = typeof d === 'string' ? new TextEncoder().encode(d).length : (d?.byteLength ?? d?.size ?? 0);
            if (length < 24) return;  // keepalives and acknowledgements
            post({ kind: 'signal', length });
            watch(true);
          });
        }
        return ws;
      };
      HermesWS.prototype = OrigWS.prototype;
      Object.assign(HermesWS, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 });
      window.WebSocket = HermesWS;
    })();
    """
}
