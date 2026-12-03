import AppKit
import WebKit

/// Runs Messenger's own web app (facebook.com/messages) in a web view that shares the app's
/// session. Its data store is persistent, so once you've restored encrypted chats there with your
/// PIN, the web app keeps them, and we can read the decrypted chats it displays.
final class WebSyncController: NSWindowController, WKNavigationDelegate, NSWindowDelegate {
    static let shared = WebSyncController()

    private(set) var webView: WKWebView?
    /// Until native incoming call signaling is available, leave the existing listener on by default.
    static var loadsOnDemand: Bool { UserDefaults.standard.bool(forKey: "WebLoadOnDemand") }
    private var activeStarts = 0
    private var idleSince = Date()
    private var isEndingSession = false
    /// Where the web view lives while its own window is closed. WebKit pauses lazy loading and
    /// animation frames for pages that aren't in a visible window, so it's kept (invisibly) in
    /// the main window instead of an offscreen one.
    private weak var invisibleHost: NSView?
    private var hasLoaded = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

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

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeID)
        if UserDefaults.standard.bool(forKey: "WebNetLog") {
            config.userContentController.addUserScript(WebDOMInspector.networkLogScript)
        }
        config.userContentController.addUserScript(Self.neverReadScript)
        CallManager.install(in: config)
        WebCapture.install(in: config)
        let page = InvisibleWhenTransparentWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 800), configuration: config)
        page.isInspectable = WebCapture.isEnabled
        // Calls open in popups, shown in call windows.
        page.uiDelegate = CallManager.shared
        page.navigationDelegate = self
        return page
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
        if Self.loadsOnDemand {
            idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseIfIdle() }
            }
        }
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.reloadIfTooBig() }
            }
        }
    }

    /// Keeps the web view rendering inside a visible window without showing it.
    func embedInvisibly(in host: NSView) {
        invisibleHost = host
        guard window?.isVisible != true, !isAwayForLiveResize, let webView else { return }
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
        guard window?.isVisible != true, let host = invisibleHost, let webView, webView.superview === host else { return }
        isAwayForLiveResize = true
        webView.removeFromSuperview()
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
        restoreWatchTimer?.invalidate()
        restoreWatchTimer = nil
        if let host = invisibleHost {
            embedInvisibly(in: host)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Copies the core's session cookies into the web view and loads Messenger. Returns false
    /// (without loading anything) when the app isn't logged in.
    @discardableResult
    func start(showWindow: Bool) async -> Bool {
        guard !DemoMode.isOn, !isEndingSession else { return false }
        activeStarts += 1
        defer {
            activeStarts -= 1
            idleSince = Date()
        }
        let session = self.session
        if webView == nil {
            webView = makeWebView()
            if let host = invisibleHost { embedInvisibly(in: host) }
        }
        guard let webView else { return false }
        if sessionSetup == nil {
            sessionSetup = Task { await setUpSession(webView, session: session) }
        }
        let ready = await sessionSetup?.value == true
        guard session == self.session, self.webView === webView else { return false }
        guard ready else {
            sessionSetup = nil
            return false
        }
        if !hasLoaded {
            if !webView.isLoading { webView.load(URLRequest(url: Self.messagesURL)) }
            await withCheckedContinuation { loadWaiters.append($0) }
        }
        guard session == self.session, self.webView === webView, hasLoaded else { return false }
        if showWindow, let contentView = window?.contentView {
            webView.removeFromSuperview()
            webView.alphaValue = 1
            webView.frame = contentView.bounds
            webView.autoresizingMask = [.width, .height]
            contentView.addSubview(webView)
            self.showWindow(nil)
            window?.center()
            NSApp.activate()
            watchForFinishedRestore()
            // Opening an encrypted chat is what brings up the restore (PIN) prompt.
            if (try? await evaluate(Self.openFirstChatScript, as: Bool.self)) != true {
                CoreBridge.shared.log("WebSync: no chat to open for the restore")
            }
        }
        return true
    }

    /// The first start's setup (later ones wait for the same one); false if not logged in.
    private var sessionSetup: Task<Bool, Never>?

    private func setUpSession(_ webView: WKWebView, session: Int) async -> Bool {
        func current() -> Bool { session == self.session && self.webView === webView && !Task.isCancelled }
        guard current() else { return false }
        // Identify as what this really is (Safari's engine). Pretending to be Chrome makes
        // Messenger serve Chrome-only code, which breaks the encrypted chat restore.
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        await resetDataIfNeeded()
        guard current() else { return false }
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        do {
            if let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "MessagesPageMedia", encodedContentRuleList: Self.mediaRules
            ) {
                guard current() else { return false }
                controller.add(rules)
            }
        } catch {
            CoreBridge.shared.log("WebSync: the media rules didn't compile: \(error)")
        }
        guard let cookies = try? await CoreBridge.shared.call("session.cookies", as: [String: String].self),
              let userID = cookies["c_user"], current() else { return false }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        // What's stored belongs to the account that used the web app last: another account's
        // session and restored chats must not show up in this one.
        let previous = await store.allCookies().first(where: { $0.name == "c_user" })?.value
        guard current() else { return false }
        if let previous, previous != userID {
            CoreBridge.shared.log("WebSync: the web app had another account's data; deleting it")
            await deleteData()
        }
        for (name, value) in cookies {
            guard current() else { return false }
            let properties: [HTTPCookiePropertyKey: Any] = [
                .domain: ".facebook.com", .path: "/", .name: name, .value: value,
                .secure: "TRUE", .expires: Date().addingTimeInterval(365 * 24 * 3600),
            ]
            if let cookie = HTTPCookie(properties: properties) {
                await store.setCookie(cookie)
            }
        }
        guard current() else { return false }
        hasLoaded = false
        webView.load(URLRequest(url: Self.messagesURL))
        return true
    }

    /// The account is gone (logged out, or its session expired): the page is closed, so nothing
    /// reads it any more. `deletingData`: also forget its session and restored chats (logging out).
    func endSession(deletingData: Bool) async {
        guard !isEndingSession else { return }
        isEndingSession = true
        defer { isEndingSession = false }
        close()
        let setup = sessionSetup
        setup?.cancel()
        sessionSetup = nil
        // Work for the account (an import reading the page) may never finish now that the page
        // is gone: it no longer holds the page, and work waiting for it is cancelled.
        session += 1
        isBusy = false
        let waiting = busyWaiters
        busyWaiters = []
        waiting.forEach { $0.resume(throwing: CancellationError()) }
        releasePage()
        // Let any in-flight cookie write finish before deleting the account store.
        _ = await setup?.value
        if deletingData {
            await deleteData()
        }
    }

    private func deleteData() async {
        await WKWebsiteDataStore(forIdentifier: Self.storeID).removeData(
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

    /// Called when the PIN was entered and its prompt went away (before the window closes).
    var onRestoreFinished: (() -> Void)?

    /// Whether a chat is open (in the main window or its own; set by the chat views): work done
    /// for a chat being opened is dropped once it's no longer shown.
    var isChatShown: ((_ threadID: String) -> Bool)?

    /// Closes the window once the PIN prompt has been shown and then went away (restore finished).
    /// If the prompt never shows (already restored), the window stays until the user closes it.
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
                    guard let showing = try? await self.evaluate(Self.pinPromptScript, as: Bool.self) else { return }
                    if showing {
                        if !sawPrompt { CoreBridge.shared.log("WebSync: PIN prompt shown") }
                        sawPrompt = true
                        goneCount = 0
                    } else if sawPrompt {
                        goneCount += 1
                        // Twice in a row, so a re-render between steps doesn't count.
                        if goneCount >= 2 {
                            CoreBridge.shared.log("WebSync: PIN prompt gone, closing restore window")
                            self.onRestoreFinished?()
                            self.close()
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
    private var busyWaiters: [CheckedContinuation<Void, Error>] = []
    /// Counts the sessions ended (endSession): work from an earlier one no longer holds the page.
    private var session = 0

    /// Runs `body` while no other importer is driving the page (they navigate it). Throws if
    /// the session ends while waiting. Afterwards, if no other work waits, the page closes the
    /// chat it opened (`park`), unless `parks` is false (a call's popup needs its chat).
    func withExclusiveAccess<T>(parks: Bool = true, _ body: () async throws -> T) async throws -> T {
        let session = self.session
        if isBusy {
            try await withCheckedThrowingContinuation { busyWaiters.append($0) }
        }
        guard session == self.session else { throw CancellationError() }
        isBusy = true
        defer {
            if session == self.session {
                idleSince = Date()
                if busyWaiters.isEmpty {
                    isBusy = false
                } else {
                    busyWaiters.removeFirst().resume()
                }
            }
        }
        try Task.checkCancellation()
        guard webView != nil else { throw CancellationError() }
        let result: Result<T, Error>
        do {
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        if parks, session == self.session, busyWaiters.isEmpty {
            await park()
        }
        return try result.get()
    }

    /// The web app reads new messages in the chat it has open (telling it that it's hidden
    /// doesn't stop it), so they'd be read before they notify here. Between importers' work,
    /// it shows the "new message" page instead: no chat open. Not while the user is entering
    /// the PIN in its window.
    private func park() async {
        guard window?.isVisible != true, let path = webView?.url?.path,
              path.hasPrefix("/messages/"), !path.hasPrefix(Self.idlePath) else { return }
        await navigate(toPath: Self.idlePath)
        CoreBridge.shared.log("WebSync: parked at \(webView?.url?.path ?? "nil")")
    }

    /// Opens a path in the web app: client-side if a link to it is on the page, otherwise by loading it.
    /// `fresh`: if the page is already there, it's loaded again (a chat scrolled through by an
    /// earlier reader can stop loading older messages).
    func navigate(toPath path: String, fresh: Bool = false) async {
        guard let webView else { return }
        if path.contains("/requests/t/") {
            await openRequest(path, fresh: fresh)
            return
        }
        let trimmed = { (p: String) in p.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        if let current = webView.url?.path, trimmed(current) == trimmed(path) {
            guard fresh else { return }
            hasLoaded = false
            webView.load(URLRequest(url: URL(string: "https://www.facebook.com\(path)")!))
            await withCheckedContinuation { loadWaiters.append($0) }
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
        guard self.webView === webView else { return }
        hasLoaded = false
        webView.load(URLRequest(url: URL(string: "https://www.facebook.com\(path)")!))
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    /// Messenger web opens a message request only from its Requests list: the request's own
    /// address redirects to another chat until the list has loaded it. The request is under
    /// one of the list's tabs (You May Know, Spam: the last ones, tried first).
    private func openRequest(_ path: String, fresh: Bool) async {
        guard let webView else { return }
        if fresh || webView.url == nil {
            hasLoaded = false
            webView.load(URLRequest(url: URL(string: "https://www.facebook.com/messages/requests/")!))
            await withCheckedContinuation { loadWaiters.append($0) }
        }
        guard self.webView === webView else { return }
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
        webView?.load(URLRequest(url: url))
    }

    /// Runs JavaScript that returns a JSON string and decodes it.
    func evaluate<T: Decodable>(_ script: String, as type: T.Type) async throws -> T {
        guard let webView else { throw CancellationError() }
        let result = try await webView.callAsyncJavaScript(script, contentWorld: .page)
        guard self.webView === webView else { throw CancellationError() }
        guard let json = result as? String else { throw CoreBridge.CoreError(message: "Script returned no JSON") }
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// Like evaluate, but gives up (throws) once `giveUp` says so (checked every second). A
    /// script whose page was replaced while it ran never returns.
    func evaluate<T: Decodable>(_ script: String, as type: T.Type, giveUpWhen giveUp: @escaping () -> Bool) async throws -> T {
        let once = ResumeOnce<T>()
        return try await withCheckedThrowingContinuation { continuation in
            once.continuation = continuation
            Task {
                do { once.finish(.success(try await self.evaluate(script, as: type))) } catch { once.finish(.failure(error)) }
            }
            Task {
                while once.continuation != nil {
                    try? await Task.sleep(for: .seconds(1))
                    if once.continuation != nil, giveUp() {
                        once.finish(.failure(CoreBridge.CoreError(message: "Messenger web stopped answering")))
                    }
                }
            }
        }
    }

    /// Loads Messenger again (after a script got stuck), waiting until it's loaded.
    func reloadPage() async {
        guard let webView else { return }
        hasLoaded = false
        webView.load(URLRequest(url: Self.messagesURL))
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    // MARK: - Memory

    private var idleTimer: Timer?

    private func releaseIfIdle() {
        guard Self.loadsOnDemand, webView != nil, activeStarts == 0, !isBusy,
              busyWaiters.isEmpty, window?.isVisible != true, !CallManager.shared.isInCall,
              Date().timeIntervalSince(idleSince) >= 30 else { return }
        releasePage()
    }

    private func releasePage() {
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView?.configuration.userContentController.removeAllScriptMessageHandlers(from: .page)
        webView = nil
        sessionSetup = nil
        isRestartingProcess = false
        finishLoading(success: false)
    }

    private func finishLoading(success: Bool) {
        hasLoaded = success
        let waiters = loadWaiters
        loadWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Messenger's web app keeps growing while it stays open: after three days, its page used
    /// 1.5 GB (and a little CPU all the time), from about 750 MB when fresh. Past this, it's
    /// loaded again in a new process once nothing uses it (loading it again in the same process
    /// freed almost nothing: 1159 → 1067 MB).
    private static let reloadFootprint: UInt64 = 1 << 30
    /// A fresh page starts at about 750 MB; one that's soon big again isn't loaded again before this.
    private static let reloadInterval: TimeInterval = 6 * 3600
    private var memoryTimer: Timer?
    private var lastMemoryReload = Date.distantPast
    /// Set while the page's process is ended on purpose (`restartPage`).
    private var isRestartingProcess = false

    private func reloadIfTooBig() async {
        guard !Self.loadsOnDemand, sessionSetup != nil, hasLoaded, !isBusy, window?.isVisible != true, !CallManager.shared.isInCall,
              Date().timeIntervalSince(lastMemoryReload) > Self.reloadInterval,
              webView?.url?.host == "www.facebook.com",
              let footprint = pageFootprint, footprint > Self.reloadFootprint else { return }
        CoreBridge.shared.log("WebSync: the page uses \(footprint >> 20) MB, loading it again in a new process")
        lastMemoryReload = Date()
        try? await withExclusiveAccess(parks: false) {
            await restartPage()
        }
        if let footprint = pageFootprint {
            CoreBridge.shared.log("WebSync: loaded again, the page uses \(footprint >> 20) MB")
        }
    }

    /// Ends the page's process and waits until Messenger has loaded in a new one
    /// (`webViewWebContentProcessDidTerminate` loads it). Loads it again in the same process
    /// if the process can't be ended.
    private func restartPage() async {
        guard let pid = pageProcess else {
            await reloadPage()
            return
        }
        hasLoaded = false
        isRestartingProcess = true
        guard kill(pid, SIGKILL) == 0 else {
            CoreBridge.shared.log("WebSync: couldn't end the page's process (errno \(errno))")
            isRestartingProcess = false
            await reloadPage()
            return
        }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    /// WebKit's web content process showing the page, if WebKit says which.
    private var pageProcess: pid_t? {
        guard let webView, webView.responds(to: NSSelectorFromString("_webProcessIdentifier")),
              let pid = webView.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 else { return nil }
        return pid
    }

    /// The memory used by the page's process.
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
        guard self.webView === webView else { return }
        if !hasLoaded { finishLoading(success: true) }
        WebDOMInspector.pageDidLoad(self)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, error: error)
    }

    private func navigationFailed(_ webView: WKWebView, error: Error) {
        guard self.webView === webView, (error as NSError).code != NSURLErrorCancelled else { return }
        finishLoading(success: false)
    }

    /// The page's process ended (`restartPage`, or it crashed or was killed for memory):
    /// Messenger is loaded again in a new one, unless the session has ended.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        let expected = isRestartingProcess
        isRestartingProcess = false
        guard sessionSetup != nil else { return }
        if !expected {
            CoreBridge.shared.log("WebSync: the page's process ended; loading it again")
        }
        hasLoaded = false
        webView.load(URLRequest(url: Self.messagesURL))
    }
}

/// A continuation resumed by whichever finishes first (evaluate(_:as:giveUpWhen:)).
private final class ResumeOnce<T> {
    var continuation: CheckedContinuation<T, Error>?

    func finish(_ result: Result<T, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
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
