import AppKit
import WebKit

/// Runs Messenger's own web app (facebook.com/messages) in a web view that shares the app's
/// session. Its data store is persistent, so once you've restored encrypted chats there with your
/// PIN, the web app keeps them, and we can read the decrypted chats it displays.
final class WebSyncController: NSWindowController, WKNavigationDelegate, NSWindowDelegate {
    static let shared = WebSyncController()

    /// Created for a web operation, a restore window or a call. The persistent data store keeps
    /// the session and restored chats when the view is released.
    private(set) var liveWebView: WKWebView?

    /// Opt-in (`WebLoadOnDemand`): the background page is released when idle, and created again
    /// when something needs it. Incoming calls may not ring while it's released.
    static var loadsOnDemand: Bool { UserDefaults.standard.bool(forKey: "WebLoadOnDemand") }
    private var idleSince = Date()
    private var idleTimer: Timer?

    // Keep the existing background listener. Switching to a foreground restore or cache
    // view changes its rendering rules; switch back once that work finishes.
    /// Where the web view lives while its own window is closed. WebKit pauses lazy loading and
    /// animation frames for pages that aren't in a visible window, so it's kept (invisibly) in
    /// the main window instead of an offscreen one.
    private weak var invisibleHost: NSView?
    private var hasLoaded = false
    private var loadWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var pendingNavigation: WKNavigation?
    private var navigationTimeout: Task<Void, Never>?

    /// The active account's (Accounts), fixed so the restored web app state survives relaunches.
    private static let storeID = Accounts.webStoreID
    /// Messenger's "new message" page: the chat list, and no chat open (see `park`).
    static let idlePath = "/messages/new/"
    static let messagesURL = URL(string: "https://www.facebook.com\(idlePath)")!

    /// The page doesn't load Facebook's pictures and videos (profile pictures, link cards,
    /// stickers): the importers read their addresses, and download a link card's picture
    /// themselves. Encrypted messages' pictures are decrypted in the page, so they still show.
    /// Not in call windows (other paths).
    private static let mediaRules = #"""
    [{"trigger": {"url-filter": "^https?://[^/]*\\.fbcdn\\.net/", "resource-type": ["image", "media"],
                  "if-top-url": ["^https://www\\.facebook\\.com/messages"]},
      "action": {"type": "block"}}]
    """#

    /// The web app reads new messages in a chat that's on screen: they'd be read before they
    /// notify here. So the page is told it's hidden and unfocused (which isn't enough: it also
    /// keeps no chat open, see `park`). Not call popups (they have an opener and other paths).
    private static let neverReadScript = WKUserScript(source: """
    (() => {
        if (window.opener || !location.pathname.startsWith('/messages')) return;
        Object.defineProperty(Document.prototype, 'hidden', { configurable: true, get: () => true });
        Object.defineProperty(Document.prototype, 'visibilityState', { configurable: true, get: () => 'hidden' });
        Document.prototype.hasFocus = () => false;
    })();
    """, injectionTime: .atDocumentStart, forMainFrameOnly: true)

    /// Keep the automated view unfocused while letting WebKit report its real visibility,
    /// as it does in the manual restore window.
    private static let neverFocusScript = WKUserScript(source: """
    (() => {
        if (window.opener || !location.pathname.startsWith('/messages')) return;
        Document.prototype.hasFocus = () => false;
    })();
    """, injectionTime: .atDocumentStart, forMainFrameOnly: true)

    private enum PagePurpose {
        case background, restore, cache
    }

    private lazy var websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeID)
    private var pagePurpose: PagePurpose = .background
    private var cachePanel: WebCachePanel?
    private var visibleHistory: VisibleHistoryImporter?

    private func makeWebView(for purpose: PagePurpose) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = websiteDataStore
        if purpose == .restore { config.defaultWebpagePreferences.preferredContentMode = .desktop }
        if UserDefaults.standard.bool(forKey: "WebNetLog") {
            config.userContentController.addUserScript(WebDOMInspector.networkLogScript)
        }
        switch purpose {
        case .background: config.userContentController.addUserScript(Self.neverReadScript)
        case .cache: config.userContentController.addUserScript(Self.neverFocusScript)
        case .restore: break
        }
        CallManager.install(in: config)
        WebCapture.install(in: config)
        let view = InvisibleWhenTransparentWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: config)
        if purpose == .restore { view.allowsBackForwardNavigationGestures = true }
        view.isInspectable = WebCapture.isEnabled
        // Calls open in popups, shown in call windows.
        view.uiDelegate = CallManager.shared
        view.navigationDelegate = self
        CoreBridge.shared.log("WebSync: created the web view")
        return view
    }

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Messenger Web (encrypted chat restore)"
        window.isReleasedWhenClosed = false
        window.contentView = NSView()
        super.init(window: window)
        window.delegate = self
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.reloadBackgroundIfTooBig() } }
        }
        if Self.loadsOnDemand {
            idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseIfIdle() }
            }
        }
    }

    /// On demand: the background page goes once nothing has used it for 30 seconds.
    private func releaseIfIdle() {
        guard Self.loadsOnDemand, liveWebView != nil, pagePurpose == .background, !restoreOwnsPage,
              pageRetainers == 0, !isBusy, busyWaiters.isEmpty, window?.isVisible != true,
              !CallManager.shared.isInCall, Date().timeIntervalSince(idleSince) >= 30 else { return }
        CoreBridge.shared.log("WebSync: released the idle page")
        suspendNow()
    }

    /// Releases the web content while keeping its persistent website data.
    private func suspendNow() {
        stopVisibleHistory()
        cachePanel?.orderOut(nil)
        sessionSetup?.cancel()
        sessionSetup = nil
        finishNavigation(loaded: false)
        cancelScripts()
        guard let page = liveWebView else { return }
        page.navigationDelegate = nil
        page.uiDelegate = nil
        page.stopLoading()
        page.removeFromSuperview()
        page.configuration.userContentController.removeAllScriptMessageHandlers(from: .page)
        page.configuration.userContentController.removeAllUserScripts()
        liveWebView = nil
        pagePurpose = .background
        isAwayForLiveResize = false
    }

    func releaseIfUnused() {
        guard liveWebView != nil, pagePurpose == .cache,
              pageRetainers == 0, !isBusy, busyWaiters.isEmpty,
              window?.isVisible != true, !CallManager.shared.isInCall else { return }
        suspendNow()
        restoreBackgroundListener()

    }

    /// Keeps the web view rendering inside a visible window without showing it.
    func embedInvisibly(in host: NSView) {
        invisibleHost = host
        // The page is created later, when something needs it (and then embedded here).
        guard let webView = liveWebView, !isAwayForLiveResize,
              pagePurpose == .background || (pagePurpose == .cache && cachePanel?.isVisible != true) else { return }
        webView.removeFromSuperview()
        webView.alphaValue = 0
        // A fixed desktop size keeps Messenger's full two-column layout regardless of the host.
        // Tall, so the (virtualized) chat list renders as many rows as possible at once.
        webView.frame = NSRect(x: 0, y: 0, width: 1200, height: 3000)
        webView.autoresizingMask = []
        host.addSubview(webView, positioned: .below, relativeTo: nil)
    }

    /// While the main window is being resized, the hidden web view leaves it: WebKit syncs every
    /// step of a window resize with the page's rendering process (Core Animation fences), which
    /// made resizing lag. It comes back when the resize ends.
    func leaveWindowForLiveResize() {
        guard window?.isVisible != true, let host = invisibleHost, let page = liveWebView, page.superview === host else { return }
        isAwayForLiveResize = true
        page.removeFromSuperview()
    }

    func returnAfterLiveResize() {
        guard isAwayForLiveResize else { return }
        isAwayForLiveResize = false
        if let host = invisibleHost, window?.isVisible != true {
            embedInvisibly(in: host)
        }
    }

    private var isAwayForLiveResize = false

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === cachePanel {
            WebHistoryImporter.shared.pauseCache()
            return
        }
        stopVisibleHistory()
        restoreRequest?.task.cancel()
        restoreRequest = nil
        restoreOwnsPage = false
        restoreWatchTimer?.invalidate()
        restoreWatchTimer = nil
        Task {
            guard window?.isVisible != true else { return }
            if !isBusy { advanceQueue() }
            WebHistoryImporter.shared.resumeAfterRestore()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var restoreRequest: (id: UUID, task: Task<Void, Never>)?
    private var restoreOwnsPage = false
    var restoreIsRequested: Bool { restoreRequest != nil || restoreOwnsPage }
    var allowsRestoreHistoryRecovery: Bool {
        restoreOwnsPage && pagePurpose == .restore && pendingNavigation == nil
            && window?.isVisible == true && window?.isMiniaturized != true && !CallManager.shared.isInCall
    }

    /// Shows feedback immediately, then loads the actual restore page as a visible document.
    func showRestore(preferredThreadID: String? = nil) {
        // The existing web call dialog must stay on its current page.
        guard !CallManager.shared.isInCall, !CallManager.shared.blocksWebNavigation else { return }
        if window?.isVisible == true {
            showWindow(nil)
            return
        }
        let started = ContinuousClock.now
        setRestoreStatus("Opening Messenger…", spinning: true)
        window?.center()
        showWindow(nil)
        NSApp.activate()
        let id = UUID()
        cachePanel?.orderOut(nil)
        restoreRequest = (id, Task {
            defer { if restoreRequest?.id == id { restoreRequest = nil } }
            var target = Self.messagesURL
            let store = ChatStore.shared
            if let thread = preferredThreadID.flatMap({ store.conversation($0) }),
               thread.isEncrypted, !thread.isGroup, !thread.isRequest,
               let path = await ChatStore.shared.webPath(for: thread.id),
               path.hasPrefix("/messages/e2ee/t/"),
               let url = URL(string: path, relativeTo: Self.messagesURL)?.absoluteURL {
                target = url
            }
            do {
                try await withExclusiveAccess(parks: false, prioritizing: true, restoreURL: target) {
                    CoreBridge.shared.log("WebSync: visible restore navigation finished in \(started.duration(to: .now))")
                    if let page = liveWebView {
                        Task { [weak self, weak page] in
                            guard let self, let page else { return }
                            await WebChatImporter.shared.refreshVisibleRestoreSidebar(self) {
                                guard self.liveWebView === page, self.pagePurpose == .restore, self.restoreOwnsPage,
                                      self.window?.isVisible == true, let url = page.url, url.scheme == "https",
                                      url.host == "www.facebook.com" || url.host == "facebook.com" else { return false }
                                return url.path == "/messages" || url.path.hasPrefix("/messages/")
                            }
                        }
                    }
                    if target != Self.messagesURL, let page = liveWebView, page.url?.path == target.path {
                        let deadline = ContinuousClock.now + .seconds(10)
                        let ready = (try? await evaluate(Self.restoreContentReadyScript, as: Bool.self, giveUpWhen: {
                            self.restoreRequest?.id != id || ContinuousClock.now >= deadline
                        })) == true
                        guard self.restoreRequest?.id == id, page === liveWebView, window?.isVisible == true else { return }
                        if !ready, page.url?.path == target.path {
                            CoreBridge.shared.log("WebSync: visible restore chat stayed blank; trying the inbox")
                            try await loadAndWait(Self.messagesURL)
                            return
                        } else if ready {
                            CoreBridge.shared.log("WebSync: visible Messenger chat ready in \(started.duration(to: .now))")
                        }
                    }
                    // The inbox is a fallback when a saved encrypted route was unavailable or stalled.
                    if target == Self.messagesURL || liveWebView?.url?.path != target.path {
                        _ = try? await evaluate(Self.openFirstChatScript, as: Bool.self,
                                                giveUpWhen: { self.restoreRequest?.id != id })
                    }
                }
            } catch {
                guard restoreRequest?.id == id, window?.isVisible == true, !Task.isCancelled else { return }
                liveWebView?.removeFromSuperview()
                setRestoreStatus("Messenger couldn’t load. Close this window and try again.", spinning: false)
                CoreBridge.shared.log("WebSync: restore navigation failed after \(started.duration(to: .now))")
            }
        })
        WebHistoryImporter.shared.yieldToRestore()
    }

    private static let restoreContentReadyScript = """
    const initialPath = location.pathname;
    const visible = el => el.getClientRects().length > 0;
    for (let i = 0; i < 24; i++) {
      if (location.pathname !== initialPath) return JSON.stringify(true);
      const chat = document.querySelectorAll('[role="main"] [data-message-id], [role="main"] [role="log"] [role="row"]');
      const unlock = document.querySelectorAll('[role="dialog"] input, input[type="password"], input[autocomplete="one-time-code"]');
      if (Array.from(chat).some(visible) || Array.from(unlock).some(visible)) return JSON.stringify(true);
      await new Promise(resolve => setTimeout(resolve, 350));
    }
    return JSON.stringify(false);
    """

    private func setRestoreStatus(_ text: String, spinning: Bool) {
        stopVisibleHistory()
        guard let content = window?.contentView else { return }
        content.subviews.forEach { $0.removeFromSuperview() }
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        if spinning {
            let progress = NSProgressIndicator()
            progress.style = .spinning
            progress.startAnimation(nil)
            stack.insertArrangedSubview(progress, at: 0)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
    }

    private func attachRestorePage(_ webView: WKWebView) {
        guard let content = window?.contentView, let accountID = ChatStore.shared.account?.id else { return }
        stopVisibleHistory()
        content.subviews.forEach { $0.removeFromSuperview() }
        let label = NSTextField(labelWithString: "Scroll back to save older messages to Hermes.")
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let importer = VisibleHistoryImporter(web: self, page: webView, accountID: accountID) { [weak label] text in
            label?.stringValue = text
            label?.toolTip = text
        }
        let button = NSButton(title: "Import Visible Messages", target: importer, action: #selector(VisibleHistoryImporter.importNow(_:)))
        let safari = NSButton(title: "Open in Safari", target: self, action: #selector(openRestoreInSafari(_:)))
        let safariImport = NSButton(title: "Import from Safari", target: importer, action: #selector(VisibleHistoryImporter.importFromSafari(_:)))
        let bar = NSStackView()
        bar.alignment = .centerY
        bar.distribution = .gravityAreas
        bar.setViews([label], in: .leading)
        bar.setViews([safari, safariImport, button], in: .trailing)
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        bar.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(webView)
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: content.topAnchor),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        visibleHistory = importer
        importer.start()
        watchForFinishedRestore()
    }

    @objc private func openRestoreInSafari(_ sender: Any?) {
        guard pagePurpose == .restore, window?.isVisible == true,
              let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return }
        var destination = Self.messagesURL
        if let current = liveWebView?.url, current.scheme == "https",
           current.host == "www.facebook.com" || current.host == "facebook.com",
           current.path == "/messages" || current.path.hasPrefix("/messages/"),
           let url = URL(string: current.path, relativeTo: Self.messagesURL)?.absoluteURL {
            // Only pass the Messenger path to Safari. Safari supplies its own session.
            destination = url
        }
        Task {
            do {
                _ = try await NSWorkspace.shared.open([destination], withApplicationAt: safari, configuration: .init())
            } catch {
                guard let window, window.isVisible else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t open Messenger in Safari."
                _ = await alert.beginSheetModal(for: window)
            }
        }
    }

    private func stopVisibleHistory() {
        visibleHistory?.stop()
        visibleHistory = nil
    }

    private func attachCachePage(_ webView: WKWebView) {
        if cachePanel == nil {
            let panel = WebCachePanel(
                contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                styleMask: [.titled, .closable, .nonactivatingPanel],
                backing: .buffered, defer: true
            )
            panel.title = "Caching Encrypted Chats"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.contentView = NSView()
            panel.delegate = self
            panel.center()
            cachePanel = panel
        }
        guard let cachePanel, let content = cachePanel.contentView else { return }
        if webView.superview !== content {
            webView.removeFromSuperview()
            webView.alphaValue = 1
            webView.frame = content.bounds
            webView.autoresizingMask = [.width, .height]
            content.addSubview(webView)
        }
        if !cachePanel.isVisible { cachePanel.orderFront(nil) }
    }

    /// Copies the core's session cookies into the web view and loads Messenger on first use.
    private func start(purpose: PagePurpose, restoreURL: URL?) async -> Bool {
        guard !DemoMode.isOn else { return false }
        let session = self.session
        if liveWebView != nil, pagePurpose != purpose { suspendNow() }
        if sessionSetup == nil {
            sessionSetup = Task { await setUpSession(for: purpose) }
        }
        let didSetUp = await sessionSetup?.value == true
        guard !Task.isCancelled else { return false }
        guard didSetUp, session == self.session, let page = liveWebView else {
            if session == self.session { suspendNow() }
            return false
        }
        switch purpose {
        case .restore:
            guard restoreOwnsPage, window?.isVisible == true else { return false }
            attachRestorePage(page)
        case .cache:
            attachCachePage(page)
        case .background:
            break
        }
        if !hasLoaded, pendingNavigation == nil { beginNavigation(to: restoreURL ?? Self.messagesURL, in: page) }
        return await waitForNavigation() && session == self.session
    }

    /// The first start's setup (later ones wait for the same one); false if not logged in.
    private var sessionSetup: Task<Bool, Never>?
    private var mediaRuleList: WKContentRuleList?

    private func setUpSession(for purpose: PagePurpose) async -> Bool {
        guard let cookies = try? await CoreBridge.shared.call("session.cookies", as: [String: String].self),
              let userID = cookies["c_user"], !Task.isCancelled else { return false }
        await resetDataIfNeeded()
        guard !Task.isCancelled else { return false }
        let webView = makeWebView(for: purpose)
        pagePurpose = purpose
        liveWebView = webView
        // Match the installed Safari version. Chrome's user agent breaks the PIN flow.
        webView.customUserAgent = LoginWindowController.safariUserAgent
        if purpose == .background {
            if let host = invisibleHost { embedInvisibly(in: host) }
            do {
                if mediaRuleList == nil {
                    mediaRuleList = try await WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: "MessagesPageMedia", encodedContentRuleList: Self.mediaRules
                    )
                }
                if let mediaRuleList { webView.configuration.userContentController.add(mediaRuleList) }
            } catch {
                CoreBridge.shared.log("WebSync: the media rules didn't compile: \(error)")
            }
        }
        guard !Task.isCancelled else { return false }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        // What's stored belongs to the account that used the web app last: another account's
        // session and restored chats must not show up in this one.
        let storedCookies = await store.allCookies()
        var existing = storedCookies.filter { $0.path == "/" && ($0.domain == ".facebook.com" || $0.domain == "facebook.com") }
        if storedCookies.contains(where: { $0.name == "c_user" && $0.value != userID }) {
            CoreBridge.shared.log("WebSync: the web app had another account's data; deleting it")
            await deleteData()
            existing = []
        }
        for (name, value) in cookies {
            guard !Task.isCancelled else { return false }
            if existing.contains(where: { $0.name == name && $0.value == value && ($0.expiresDate ?? .distantFuture) > Date() }) {
                continue
            }
            let properties: [HTTPCookiePropertyKey: Any] = [
                .domain: ".facebook.com", .path: "/", .name: name, .value: value,
                .secure: "TRUE", .expires: Date().addingTimeInterval(365 * 24 * 3600),
            ]
            if let cookie = HTTPCookie(properties: properties) {
                await store.setCookie(cookie)
            }
        }
        return !Task.isCancelled
    }

    /// The account is gone (logged out, or its session expired): the page is closed, so nothing
    /// reads it any more. `deletingData`: also forget its session and restored chats (logging out).
    func endSession(deletingData: Bool) async {
        close()
        // Work for the account (an import reading the page) may never finish now that the page
        // is gone: it no longer holds the page, and work waiting for it is cancelled.
        session += 1
        pageRetainers = 0
        needsBackgroundListener = false
        isBusy = false
        foregroundCacheActive = false
        let waiting = busyWaiters
        busyWaiters = []
        waiting.forEach { $0.continuation.resume(throwing: CancellationError()) }
        CallManager.shared.endSession()
        suspendNow()
        if deletingData {
            await deleteData()
        }
    }

    private func deleteData() async {
        await websiteDataStore.removeData(
            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast
        )
    }

    /// Clicks the first encrypted chat in the web app's chat list (or the first chat if none).
    private static let openFirstChatScript = """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const listLinks = selector => Array.from(document.querySelectorAll(selector)).filter(a => !a.closest('[role="main"]'));
    for (let i = 0; i < 20; i++) {
      const link = listLinks('a[href^="/messages/e2ee/t/"]')[0] || listLinks('a[href^="/messages/t/"]')[0];
      if (link) { link.click(); return JSON.stringify(true); }
      await sleep(500);
    }
    return JSON.stringify(false);
    """

    // MARK: - Closing when the restore is done

    private var restoreWatchTimer: Timer?

    /// Called when the PIN was entered and its prompt went away.
    var onRestoreFinished: (() -> Void)?

    /// Whether a chat is open (in the main window or its own; set by the chat views): work done
    /// for a chat being opened is dropped once it's no longer shown.
    var isChatShown: ((_ threadID: String) -> Bool)?

    /// Detects completion of the PIN flow. The visible page stays available for scrolling.
    private func watchForFinishedRestore() {
        guard restoreWatchTimer == nil else { return }
        var sawPrompt = false
        var goneCount = 0
        var isChecking = false
        restoreWatchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !isChecking else { return }
                isChecking = true
                Task {
                    defer { isChecking = false }
                    guard let page = self.liveWebView, self.pagePurpose == .restore, self.window?.isVisible == true,
                          let showing = try? await self.evaluate(Self.pinPromptScript, as: Bool.self),
                          page === self.liveWebView, self.pagePurpose == .restore, self.window?.isVisible == true else { return }
                    if showing {
                        if !sawPrompt { CoreBridge.shared.log("WebSync: PIN prompt shown") }
                        sawPrompt = true
                        goneCount = 0
                    } else if sawPrompt {
                        goneCount += 1
                        // Twice in a row, so a re-render between steps doesn't count.
                        if goneCount >= 2 {
                            CoreBridge.shared.log("WebSync: PIN prompt gone, visible history available")
                            self.restoreWatchTimer?.invalidate()
                            self.restoreWatchTimer = nil
                            self.visibleHistory?.restored()
                            self.onRestoreFinished?()
                        }
                    }
                }
            }
        }
    }

    /// True while the page shows the PIN flow: a code/password field, or a dialog about the PIN.
    /// Creating a PIN takes several steps, some without a field (an explanation, confirming,
    /// "done"); the window must stay open through all of them.
    private static let pinPromptScript = """
    const visible = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
    const fields = document.querySelectorAll('[role="dialog"] input, input[type="password"], input[autocomplete="one-time-code"], input[inputmode="numeric"]');
    const field = Array.from(fields).some(el => visible(el) && (el.closest('[role="dialog"]') || el.type === 'password' || el.inputMode === 'numeric' || el.autocomplete === 'one-time-code'));
    // "PIN" in every language the web app uses ("PIN-kód", "code PIN", …).
    const dialog = Array.from(document.querySelectorAll('[role="dialog"]')).some(el => visible(el) && /\\bPIN\\b/.test(el.innerText));
    return JSON.stringify(field || dialog);
    """

    // MARK: - Exclusive use

    private var isBusy = false
    private var foregroundCacheActive = false
    private var pageRetainers = 0
    private var busyWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    /// Counts the sessions ended (endSession): work from an earlier one no longer holds the page.
    private var session = 0

    /// Reuse the loaded page between imports without holding exclusive access while saving.
    /// The last import releases it as soon as the queue drains or pauses.
    func withRetainedPage(_ work: () async -> Void) async {
        let session = self.session
        pageRetainers += 1
        defer {
            if session == self.session {
                pageRetainers -= 1
                releaseIfUnused()
            }
        }
        await work()
    }

    /// Runs `body` while no other importer is driving the page (they navigate it). Throws if
    /// the session ends while waiting. Afterwards, if no other work waits, the page closes the
    /// chat it opened (`park`), unless `parks` is false (a call's popup needs its chat).
    func withExclusiveAccess<T>(parks: Bool = true, prioritizing: Bool = false, restoreURL: URL? = nil,
                                foregroundCache: Bool = false, shouldStart: () -> Bool = { true },
                                _ body: () async throws -> T) async throws -> T {
        let session = self.session
        if isBusy || restoreOwnsPage || CallManager.shared.blocksWebNavigation {
            if prioritizing, !foregroundCache, foregroundCacheActive, !Task.isCancelled {
                WebHistoryImporter.shared.yieldToRestore()
            }
            let id = UUID()
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let waiter = (id, continuation)
                    if prioritizing { busyWaiters.insert(waiter, at: 0) } else { busyWaiters.append(waiter) }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, let index = self.busyWaiters.firstIndex(where: { $0.id == id }) else { return }
                    self.busyWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
        guard session == self.session else { throw CancellationError() }
        isBusy = true
        foregroundCacheActive = foregroundCache
        defer {
            idleSince = Date()
            if session == self.session {
                foregroundCacheActive = false
                advanceQueue()
            }
        }
        let result: Result<T, Error>
        do {
            try Task.checkCancellation()
            guard shouldStart() else { throw CancellationError() }
            if (foregroundCache || restoreURL != nil), CallManager.shared.isInCall {
                throw CoreBridge.CoreError(message: "Finish the Messenger call before restoring or caching chats.")
            }
            if restoreURL != nil {
                guard window?.isVisible == true else { throw CancellationError() }
                restoreOwnsPage = true
            }
            let purpose: PagePurpose = restoreURL != nil ? .restore : (foregroundCache ? .cache : .background)
            let started = await start(purpose: purpose, restoreURL: restoreURL)
            try Task.checkCancellation()
            guard started else { throw CoreBridge.CoreError(message: "Messenger web couldn't be loaded") }
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        if session == self.session {
            if foregroundCache, pagePurpose == .cache, case .failure = result, !CallManager.shared.isInCall {
                // Swift cancellation releases the lease, but JavaScript in the page can still be scrolling.
                suspendNow()
                needsBackgroundListener = true
            } else if parks, !foregroundCache, busyWaiters.isEmpty, !CallManager.shared.isInCall,
                      !CallManager.shared.blocksWebNavigation {
                await park()
            }
        }
        return try result.get()
    }

    private var needsBackgroundListener = false

    private func restoreBackgroundListener() {
        guard !Self.loadsOnDemand, !restoreOwnsPage, !isBusy, !CallManager.shared.isInCall,
              liveWebView == nil, ChatStore.shared.account != nil else { return }
        let session = self.session
        Task {
            guard self.session == session, !self.restoreOwnsPage, !self.isBusy,
                  self.liveWebView == nil, ChatStore.shared.account != nil else { return }
            _ = try? await self.withExclusiveAccess(parks: false) { true }
        }
    }

    /// A call took or released the page: queued work can go on once it's released.
    func callStateChanged() {
        if !isBusy { advanceQueue() }
    }

    private func advanceQueue() {
        if !restoreOwnsPage, !CallManager.shared.isInCall,
           pagePurpose == .restore || (pagePurpose == .cache && cachePanel?.isVisible != true) {
            suspendNow()
            needsBackgroundListener = true
        }
        if !restoreOwnsPage, !CallManager.shared.blocksWebNavigation, !busyWaiters.isEmpty {
            isBusy = true
            busyWaiters.removeFirst().continuation.resume()
        } else {
            isBusy = false
            releaseIfUnused()
            if needsBackgroundListener {
                needsBackgroundListener = false
                restoreBackgroundListener()
            }
        }
    }

    /// The web app reads new messages in the chat it has open (telling it that it's hidden
    /// doesn't stop it), so they'd be read before they notify here. Between importers' work,
    /// it shows the "new message" page instead: no chat open. Not while the user is entering
    /// the PIN in its window.
    private func park() async {
        guard window?.isVisible != true, let path = liveWebView?.url?.path,
              path.hasPrefix("/messages/"), !path.hasPrefix(Self.idlePath) else { return }
        try? await navigate(toPath: Self.idlePath)
    }

    /// Opens a path in the web app: client-side if a link to it is on the page, otherwise by loading it.
    /// `fresh`: if the page is already there, it's loaded again (a chat scrolled through by an
    /// earlier reader can stop loading older messages).
    func navigate(toPath path: String, fresh: Bool = false) async throws {
        guard let webView = liveWebView, !CallManager.shared.blocksWebNavigation else { throw CancellationError() }
        if path.contains("/requests/t/") {
            try await openRequest(path, fresh: fresh)
            return
        }
        let trimmed = { (p: String) in p.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        if let current = webView.url?.path, trimmed(current) == trimmed(path) {
            guard fresh else { return }
            try await loadAndWait(URL(string: "https://www.facebook.com\(path)")!)
            return
        }
        let script = """
        const link = document.querySelector('a[href="\(path)"]');
        if (link) { link.click(); return JSON.stringify(true); }
        return JSON.stringify(false);
        """
        if (try? await evaluate(script, as: Bool.self)) == true {
            return
        }
        guard liveWebView === webView else { throw CancellationError() }
        try await loadAndWait(URL(string: "https://www.facebook.com\(path)")!)
    }

    /// Messenger web opens a message request only from its Requests list: the request's own
    /// address redirects to another chat until the list has loaded it. The request is under
    /// one of the list's tabs (You May Know, Spam: the last ones, tried first).
    private func openRequest(_ path: String, fresh: Bool) async throws {
        if fresh || liveWebView?.url == nil {
            try await loadAndWait(URL(string: "https://www.facebook.com/messages/requests/")!)
        }
        let script = """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const find = () => document.querySelector('a[href="\(path)"]');
        if (!location.pathname.startsWith('/messages/requests')) {
          history.pushState({}, '', '/messages/requests/');
          dispatchEvent(new PopStateEvent('popstate'));
        }
        const tabs = () => Array.from(document.querySelectorAll('[role="tab"]'));
        for (let i = 0; i < 30 && !tabs().length; i++) await sleep(500);
        // Right after the page loads, a tab's list can take a while to fill.
        let link = null;
        for (let i = 0; i < 10 && !(link = find()); i++) await sleep(500);
        const count = tabs().length;
        for (let t = count - 1; t >= 0 && !link; t--) {
          const tab = tabs()[t];
          if (!tab) continue;
          tab.click();
          for (let i = 0; i < 24 && !(link = find()); i++) await sleep(500);
        }
        if (!link) return JSON.stringify(false);
        link.click();
        for (let i = 0; i < 20 && location.pathname !== '\(path)'; i++) await sleep(500);
        return JSON.stringify(true);
        """
        if (try? await evaluate(script, as: Bool.self)) != true {
            CoreBridge.shared.log("WebSync: \(path) isn't on Messenger web's Requests list")
        }
    }

    /// Bump to wipe the web view's stored data once (e.g. after changing how it identifies itself).
    private static let dataVersion = 2

    private func resetDataIfNeeded() async {
        let defaults = UserDefaults.standard
        let key = Accounts.defaultsKey("WebDataVersion")
        guard defaults.integer(forKey: key) < Self.dataVersion else { return }
        await deleteData()
        defaults.set(Self.dataVersion, forKey: key)
    }

    func load(_ url: URL) {
        if let page = liveWebView { beginNavigation(to: url, in: page) }
    }

    private func loadAndWait(_ url: URL) async throws {
        guard let page = liveWebView else { throw CancellationError() }
        beginNavigation(to: url, in: page)
        guard await waitForNavigation() else { throw CoreBridge.CoreError(message: "Messenger web navigation failed") }
    }

    private func beginNavigation(to url: URL, in page: WKWebView) {
        finishNavigation(loaded: false)
        guard let navigation = page.load(URLRequest(url: url)) else { return }
        pendingNavigation = navigation
        navigationTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard let self, self.pendingNavigation === navigation else { return }
            self.finishNavigation(loaded: false)
            self.liveWebView?.stopLoading()
        }
    }

    private func waitForNavigation() async -> Bool {
        guard pendingNavigation != nil else { return hasLoaded }
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { loadWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.loadWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
        }
    }

    private func finishNavigation(loaded: Bool) {
        navigationTimeout?.cancel()
        navigationTimeout = nil
        pendingNavigation = nil
        hasLoaded = loaded
        let waiters = loadWaiters.values
        loadWaiters.removeAll()
        waiters.forEach { $0.resume(returning: loaded) }
    }

    func reloadPage() async {
        guard !CallManager.shared.blocksWebNavigation else { return }
        try? await loadAndWait(Self.messagesURL)
    }

    /// A replaced page can leave a WebKit script unanswered. Complete the caller on timeout,
    /// cancellation or page teardown, and ignore late replies.
    private var scripts: [UUID: CheckedContinuation<Any, Error>] = [:]

    func runJavaScript(_ script: String, in world: WKContentWorld? = nil, giveUpWhen giveUp: (() -> Bool)? = nil) async throws -> Any {
        guard let webView = liveWebView else { throw CancellationError() }
        let id = UUID()
        let timeout = Task { [weak self] in
            do {
                if let giveUp {
                    repeat { try await Task.sleep(for: .seconds(1)) } while !giveUp()
                } else {
                    try await Task.sleep(for: .seconds(90))
                }
            } catch { return }
            self?.scripts.removeValue(forKey: id)?.resume(throwing: CoreBridge.CoreError(message: "Messenger web stopped answering"))
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                scripts[id] = continuation
                webView.callAsyncJavaScript(script, in: nil, in: world ?? .page, completionHandler: { [weak self] result in
                    self?.scripts.removeValue(forKey: id)?.resume(with: result)
                })
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.scripts.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    private func cancelScripts() {
        let waiters = scripts.values
        scripts.removeAll()
        waiters.forEach { $0.resume(throwing: CancellationError()) }
    }

    /// Runs JavaScript that returns a JSON string and decodes it.
    func evaluate<T: Decodable>(_ script: String, as type: T.Type, giveUpWhen: (() -> Bool)? = nil) async throws -> T {
        let result = try await runJavaScript(script, giveUpWhen: giveUpWhen)
        guard let json = result as? String else { throw CoreBridge.CoreError(message: "Script returned no JSON") }
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// WebKit's web content process showing the page, if WebKit says which.
    private var pageProcess: pid_t? {
        guard let page = liveWebView, page.responds(to: NSSelectorFromString("_webProcessIdentifier")),
              let pid = page.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 else { return nil }
        return pid
    }

    /// The memory used by the page's process.
    // Retain the upstream periodic memory cap for the always-on call listener.
    private var memoryTimer: Timer?
    private var lastMemoryReload = Date.distantPast

    private func reloadBackgroundIfTooBig() async {
        guard pagePurpose == .background, liveWebView != nil, hasLoaded, !isBusy,
              !restoreOwnsPage, !CallManager.shared.isInCall,
              Date().timeIntervalSince(lastMemoryReload) > 6 * 3600,
              let footprint = pageFootprint, footprint > (1 << 30) else { return }
        lastMemoryReload = Date()
        suspendNow()
        restoreBackgroundListener()
    }

    private var pageFootprint: UInt64? {
        guard let pid = pageProcess else { return nil }
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === liveWebView else { return }
        if let pendingNavigation, navigation === pendingNavigation { finishNavigation(loaded: true) }
        WebDOMInspector.pageDidLoad(self)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        guard webView === liveWebView, let pendingNavigation, navigation === pendingNavigation else { return }
        finishNavigation(loaded: false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === liveWebView else { return }
        CallManager.shared.webPageDidTerminate()
        finishNavigation(loaded: false)
        cancelScripts()
        if pagePurpose == .background || window?.isVisible == true || cachePanel?.isVisible == true {
            beginNavigation(to: Self.messagesURL, in: webView)
        }
    }
}

/// The cache page stays visible to WebKit without taking the keyboard from Hermes.
private final class WebCachePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// While embedded invisibly, the web view must not swallow clicks meant for the chat pane.
private final class InvisibleWhenTransparentWebView: WKWebView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue == 0 ? nil : super.hitTest(point)
    }

    // While invisible, the page focusing its own fields mustn't take the keyboard (⌘V would
    // paste into the hidden page instead of the message field).
    override var acceptsFirstResponder: Bool {
        alphaValue == 0 ? false : super.acceptsFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        alphaValue == 0 ? false : super.becomeFirstResponder()
    }

    // While invisible behind the chat it still receives drags dropped there; hand them to the
    // chat (its superview), so files can be dropped anywhere on the chat.
    private var dropTarget: NSView? { alphaValue == 0 ? superview : nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget?.draggingEntered(sender) ?? super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget?.draggingUpdated(sender) ?? super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let dropTarget { dropTarget.draggingExited(sender) } else { super.draggingExited(sender) }
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget?.prepareForDragOperation(sender) ?? super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget?.performDragOperation(sender) ?? super.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let dropTarget { dropTarget.concludeDragOperation(sender) } else { super.concludeDragOperation(sender) }
    }
}
