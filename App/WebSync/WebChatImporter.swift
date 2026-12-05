import Foundation

/// Reads the encrypted chats from Messenger's web chat list (names, avatars, relative times, and
/// snippets once restored with your PIN) and merges them into the core's chat list. Encrypted
/// chats aren't in the regular sync, so this is how they get their place in the sidebar.
final class WebChatImporter {
    static let shared = WebChatImporter()

    private var timer: Timer?

    struct Row: Codable, Equatable, Sendable {
        let webID: String
        let name: String
        let snippet: String
        let age: String
        let avatarURL: String
        var userID: String?
    }

    nonisolated private struct ImportResult: Decodable, Sendable {
        let imported: Int
        let unresolved: [String]
    }

    /// Writes each sidebar snapshot as soon as it arrives. Repeated rows are sent only when
    /// their visible fields improve, while the final import still resolves unmatched people.
    private actor ProgressSaver {
        private var savedRows: [String: Row] = [:]

        func save(_ rows: [Row]) async throws {
            let changed = rows.filter { savedRows[$0.webID] != $0 }
            guard !changed.isEmpty else { return }
            struct Params: Encodable { let rows: [Row] }
            _ = try await CoreBridge.shared.call("web.importThreads", Params(rows: changed), as: ImportResult.self)
            for row in changed { savedRows[row.webID] = row }
        }
    }

    /// Imports now and then every 10 minutes: the chats the web app shows at first. Scrolling
    /// to the bottom of the chat list reads more (`loadMore`), as on the web.
    func start() {
        guard !WebSyncController.loadsOnDemand else { return }
        Task { await runOnce() }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = Task { await self?.runOnce() }
            }
        }
    }

    /// No more imports (the account logged out). One still reading the page may never finish
    /// (the page is closed), so it doesn't block the next account's.
    func stop() {
        timer?.invalidate()
        timer = nil
        currentRun?.task.cancel()
        currentRun = nil
        stage = nil
        notifyActivity()
        listedChats = 0
        reachedEnd = false
        pendingLoadMore = false
    }

    /// The import running now, if any.
    private var currentRun: (id: UUID, goal: Goal, task: Task<Bool, Never>)?

    // MARK: - Activity

    /// Where the running import is (nil: none running).
    private enum Stage {
        /// A chat's history (or theme) is being read from the page.
        case waitingForPage
        /// Scrolling through the list; how many encrypted chats it found so far.
        case reading(found: Int)
        /// Opening chats whose person couldn't be matched, to read who it is.
        case matching(done: Int, total: Int)
        case saving

        var text: String {
            switch self {
            case .waitingForPage: return "Waiting for Messenger web…"
            case .reading(0): return "Waiting for the chat list to appear…"
            case .reading(let found): return "Reading the chat list: \(found) chats so far"
            case .matching(let done, let total): return "Finding out who's in new chats: \(done) of \(total)"
            case .saving: return "Saving the chat list…"
            }
        }

        var progress: Double? {
            if case .matching(let done, let total) = self, total > 0 { return Double(done) / Double(total) }
            return nil
        }
    }

    private struct Record {
        let started: Date
        let ended: Date
        let failed: Bool
        let summary: String
    }

    private var stage: Stage?
    private var started = Date()
    /// The imports finished since launch, the latest first.
    private var log: [Record] = []

    /// Whether the chat list is being read now (other readers of the page wait for it).
    var isReading: Bool { stage != nil }
    /// Whether the web list's next page is being read (the sidebar shows a spinner for it).
    /// Changes post WebHistoryImporter.activityDidChange.
    var isLoadingMoreChats: Bool { stage != nil && isLoadingMore }

    private static let activityName = "Chat List"

    /// The running import and the finished ones, for the Activity window.
    var activityItems: [WebHistoryImporter.ActivityItem] {
        var items: [WebHistoryImporter.ActivityItem] = []
        if let stage {
            items.append(.init(threadID: nil, section: .now, kind: .running, title: isLoadingMore ? "More chats" : "Encrypted chats",
                               status: stage.text, progress: stage.progress, date: started, duration: nil,
                               name: Self.activityName))
        }
        for record in log {
            items.append(.init(threadID: nil, section: .done, kind: record.failed ? .failed : .done, title: "Encrypted chats",
                               status: record.summary, progress: nil, date: record.ended,
                               duration: record.ended.timeIntervalSince(record.started), name: Self.activityName))
        }
        return items
    }

    private func setStage(_ stage: Stage?) {
        self.stage = stage
        notifyActivity()
    }

    private func notifyActivity() {
        NotificationCenter.default.post(name: WebHistoryImporter.activityDidChange, object: self)
    }

    private func finish(_ summary: String, failed: Bool = false) {
        guard stage != nil else { return }
        log.insert(Record(started: started, ended: Date(), failed: failed, summary: summary), at: 0)
        log = Array(log.prefix(20))
        setStage(nil)
    }

    // MARK: - Import

    /// Posted when `listedChats` changes.
    static let listedChatsDidChange = Notification.Name("WebChatImporterListedChatsDidChange")
    private static let listedChatsKey = Accounts.defaultsKey("WebListedChats")

    /// How many chats (of any kind) Messenger has loaded in the sidebar. Advanced as pages
    /// arrive and kept across launches so an initial viewport doesn't reset older-list progress.
    private(set) var listedChats = UserDefaults.standard.integer(forKey: WebChatImporter.listedChatsKey) {
        didSet {
            guard listedChats != oldValue else { return }
            UserDefaults.standard.set(listedChats, forKey: Self.listedChatsKey)
            NotificationCenter.default.post(name: Self.listedChatsDidChange, object: self)
        }
    }
    /// The last read for more found nothing new: the web list has no more.
    private(set) var reachedEnd = false
    /// Whether the running read is for more chats.
    private var isLoadingMore = false

    /// What the collect script returns.
    private struct ListResult: Decodable {
        /// The encrypted chats' rows.
        let rows: [Row]
        /// How many chats of any kind the list showed.
        let total: Int
        let reachedEnd: Bool
        let scrollExtent: Int?
        let scrollSteps: Int?
    }

    private struct ListProgress: Decodable {
        let rows: [Row]
        let total: Int
        let reachedEnd: Bool
    }

    private static let progressScript = """
    const list = window.__mmChatList || {};
    return JSON.stringify({rows: list.rows || [], total: list.total || list.found || 0, reachedEnd: list.reachedEnd === true});
    """

    private enum Goal: Equatable {
        case recent
        case through(Int)
        case all

        var target: Int {
            switch self {
            case .recent: 0
            case .through(let count): count
            case .all: -1
            }
        }
    }

    /// Number of additional chats to reveal after the user reaches the end of the sidebar.
    private static let sidebarPageSize = 20

    /// Imports the chats the web list shows at first, or waits for the import already running
    /// (e.g. the restore window closed during one; what follows needs the list).
    func runOnce() async {
        _ = await run(.recent)
    }

    /// Refresh the current sidebar from an already-open Restore window without navigating it.
    func refreshVisibleRestoreSidebar(_ web: WebSyncController, whileOpen: @escaping () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(8)
        guard whileOpen(), let list = try? await web.evaluate(Self.collectScript(target: Goal.recent.target),
                                                               as: ListResult.self,
                                                               giveUpWhen: { !whileOpen() || ContinuousClock.now >= deadline }),
              whileOpen(), !list.rows.isEmpty else { return }
        struct Params: Encodable { let rows: [Row] }
        _ = try? await CoreBridge.shared.call("web.importThreads", Params(rows: list.rows), as: ImportResult.self)
    }

    /// Scans the visible Messenger sidebar from top to bottom to find encrypted 1:1 chats.
    /// A partial scan still saves the chats it can match, but returns false.
    func discoverAll() async -> Bool {
        await run(.all)
    }

    /// Scan the dedicated Safari cache window's own sidebar, without creating a Hermes WebView.
    func discoverAll(in tab: SafariJavaScript.CacheTab, path: String, accountID: String) async throws -> Bool {
        let saver = ProgressSaver()
        let progressPoll = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled,
                      let json = try? await tab.collect(path: path, accountID: accountID,
                                                        script: Self.progressScript, timeout: 8),
                      let progress = try? JSONDecoder().decode(ListProgress.self, from: Data(json.utf8)) else { continue }
                if progress.total > 0 { listedChats = max(listedChats, progress.total) }
                try? await saver.save(progress.rows)
            }
        }
        let json: String
        do {
            json = try await tab.collect(path: path, accountID: accountID,
                                         script: Self.collectScript(target: Goal.all.target, pinnedToRoute: true), timeout: 95)
            progressPoll.cancel()
            await progressPoll.value
        } catch {
            progressPoll.cancel()
            await progressPoll.value
            throw error
        }
        let list = try JSONDecoder().decode(ListResult.self, from: Data(json.utf8))
        try Task.checkCancellation()
        guard ChatStore.shared.account?.id == accountID else { throw CancellationError() }
        if list.total > 0 {
            listedChats = max(listedChats, list.total)
        }
        try await saver.save(list.rows)
        struct Params: Encodable { let rows: [Row] }
        let imported = try await CoreBridge.shared.call("web.importThreads", Params(rows: list.rows), as: ImportResult.self)
        CoreBridge.shared.log("WebChatImporter: Safari sidebar showed \(list.total) chats and resolved \(imported.imported) encrypted chats")
        return list.reachedEnd && imported.unresolved.isEmpty
    }

    /// The chat list was scrolled to its bottom: reads the web list's next page.
    func loadMore() {
        // Not again right away (e.g. when the web app can't be started).
        guard !reachedEnd, ChatStore.shared.account != nil else { return }
        if currentRun != nil {
            // A scroll can reach the end while the initial list read is still finishing. Keep one
            // request so the next page starts as soon as that read releases the WebView.
            pendingLoadMore = true
            return
        }
        guard Date().timeIntervalSince(lastLoadMore) > 3 else { return }
        lastLoadMore = Date()
        let goal: Goal = listedChats > 0 ? .through(listedChats + Self.sidebarPageSize) : .recent
        Task { _ = await run(goal) }
    }
    private var lastLoadMore = Date.distantPast
    private var pendingLoadMore = false

    private func run(_ goal: Goal) async -> Bool {
        guard let account = ChatStore.shared.account?.id else { return false }
        while let active = currentRun {
            let result = await active.task.value
            if currentRun?.id == active.id { currentRun = nil }
            if goal != .all || active.goal == .all { return result && !Task.isCancelled }
        }
        guard !Task.isCancelled, ChatStore.shared.account?.id == account else { return false }
        let id = UUID()
        let task = Task { () -> Bool in
            guard !Task.isCancelled, currentRun?.id == id else { return false }
            let web = WebSyncController.shared
            CoreBridge.shared.log("WebChatImporter: starting\(goal == .all ? " full sidebar scan" : "")")
            started = Date()
            isLoadingMore = goal != .recent
            setStage(.waitingForPage)
            do {
                return try await web.withExclusiveAccess(parks: goal != .all, foregroundCache: goal == .all) {
                    try await importList(web, for: account, runID: id, goal: goal)
                }
            } catch {
                if currentRun?.id == id {
                    if goal == .all { CoreBridge.shared.log("WebChatImporter: full sidebar scan incomplete: \(error.localizedDescription)") }
                    finish(error.localizedDescription, failed: true)
                }
                return false
            }
        }
        currentRun = (id, goal, task)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if currentRun?.id == id { currentRun = nil }
        while pendingLoadMore, !reachedEnd, ChatStore.shared.account?.id == account, !Task.isCancelled {
            pendingLoadMore = false
            // This request was queued while another page was active, so it can bypass the scroll
            // debounce. Keep paging until the sidebar fills or Messenger reports its end.
            _ = await run(.through(listedChats + Self.sidebarPageSize))
        }
        return result && !Task.isCancelled
    }

    private func importList(_ web: WebSyncController, for account: String, runID: UUID, goal: Goal) async throws -> Bool {
        func checkRun() throws {
            try Task.checkCancellation()
            guard currentRun?.id == runID, ChatStore.shared.account?.id == account else { throw CancellationError() }
        }

        var observedCount = 0
        let saver = ProgressSaver()
        var progressPoll: Task<Void, Never>?
        defer { progressPoll?.cancel() }
        do {
            try checkRun()
            setStage(.reading(found: 0))
            // Save each newly loaded sidebar page before the full scan finishes. The list is
            // virtualized, so this progress snapshot is the only copy of old rows in that moment.
            progressPoll = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                    guard !Task.isCancelled else { return }
                    guard let progress = try? await web.evaluate(Self.progressScript, as: ListProgress.self),
                          !Task.isCancelled, currentRun?.id == runID else { continue }
                    if progress.total > 0 { listedChats = max(listedChats, progress.total) }
                    if progress.total != observedCount {
                        observedCount = progress.total
                        setStage(.reading(found: progress.total))
                    }
                    try? await saver.save(progress.rows)
                }
            }
            // The web app sometimes redirects/re-renders right after loading; retry a few times.
            var list = ListResult(rows: [], total: 0, reachedEnd: false, scrollExtent: nil, scrollSteps: nil)
            let attempts = goal == .all ? 1 : 3
            for attempt in 1...attempts {
                do {
                    if attempt == 1, goal != .recent {
                        try await web.navigate(toPath: WebSyncController.idlePath)
                    }
                    list = try await web.evaluate(Self.collectScript(target: goal.target), as: ListResult.self)
                    break
                } catch where attempt < attempts {
                    try await Task.sleep(for: .seconds(5))
                }
            }
            progressPoll?.cancel()
            if let progressPoll { await progressPoll.value }
            progressPoll = nil
            try checkRun()
            observedCount = list.total
            let rows = list.rows
            CoreBridge.shared.log("WebChatImporter:found \(rows.count) encrypted chats in web list (\(list.total) chats)")
            if list.total > 0 {
                // The first viewport is smaller than the saved list and must not move the
                // resume point backwards after a relaunch.
                listedChats = max(listedChats, list.total)
            }
            try await saver.save(rows)
            guard !rows.isEmpty else {
                if goal != .recent { reachedEnd = list.reachedEnd }
                let incomplete = goal == .all && !list.reachedEnd
                finish(incomplete ? "Sidebar scan incomplete after \(list.total) chats." : "Messenger web showed no encrypted chats.", failed: incomplete)
                return list.reachedEnd
            }
            setStage(.saving)
            struct Params: Encodable { let rows: [Row] }
            var result = try await CoreBridge.shared.call("web.importThreads", Params(rows: rows), as: ImportResult.self)
            var matchingTimedOut = false

            // Chats whose person couldn't be matched by avatar: open each once in the web app and
            // read the profile link from the chat header (the core caches the mapping).
            if !result.unresolved.isEmpty {
                var resolved = rows
                let unresolved = goal == .all ? result.unresolved[...] : result.unresolved.prefix(10)
                let matchDeadline = Date().addingTimeInterval(25)
                let rowByWebID = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.webID, $0.offset) })
                for (index, webID) in unresolved.enumerated() {
                    try checkRun()
                    if goal == .all, Date() >= matchDeadline {
                        matchingTimedOut = true
                        break
                    }
                    setStage(.matching(done: index, total: unresolved.count))
                    if goal == .all {
                        guard webID.utf8.allSatisfy({ (48...57).contains($0) }), !webID.isEmpty else { continue }
                        try? await web.navigate(toPath: "/messages/e2ee/t/\(webID)/")
                        try checkRun()
                    }
                    let userID = try? await web.evaluate(Self.resolveScript(webID: webID, followLink: goal != .all), as: String.self)
                    if let userID, !userID.isEmpty, let index = rowByWebID[webID] {
                        resolved[index].userID = userID
                    }
                }
                if goal == .all, Date() >= matchDeadline { matchingTimedOut = true }
                if goal != .all {
                    _ = try? await web.evaluate(Self.backToListScript, as: String.self)
                }
                try checkRun()
                setStage(.saving)
                result = try await CoreBridge.shared.call("web.importThreads", Params(rows: resolved), as: ImportResult.self)
            }
            try checkRun()
            if goal != .recent { reachedEnd = list.reachedEnd }
            CoreBridge.shared.log("WebChatImporter:imported \(result.imported), unresolved \(result.unresolved.count)")
            let completed = list.reachedEnd && !matchingTimedOut && result.unresolved.isEmpty
            if goal == .all {
                CoreBridge.shared.log("WebChatImporter: sidebar paging extent=\(list.scrollExtent ?? 0) steps=\(list.scrollSteps ?? 0)")
                let status = list.reachedEnd ? "Scanned the sidebar" : "Partial sidebar scan"
                let limit = matchingTimedOut ? " Matching reached its time limit." : ""
                let summary = "\(status) (\(list.total) chats). Matched \(result.imported) encrypted 1:1 chats, \(result.unresolved.count) unmatched.\(limit)"
                CoreBridge.shared.log("WebChatImporter: \(summary)")
                finish(summary, failed: !completed)
            } else {
                finish("Read \(rows.count) encrypted chat\(rows.count == 1 ? "" : "s") from Messenger web's chat list.")
            }
            return completed
        } catch {
            progressPoll?.cancel()
            if let progressPoll { await progressPoll.value }
            progressPoll = nil
            if goal == .all, currentRun?.id == runID {
                CoreBridge.shared.log("WebChatImporter: sidebar scan stopped after observing \(observedCount) chats")
                // Cancelling the Swift wait doesn't stop JavaScript on a retained page.
                if error is CancellationError { await web.reloadPage() }
            }
            throw error
        }
    }

    /// Opens a chat in the web app (client-side navigation) and returns the other person's user ID
    /// from the header's profile link, or "" for group chats / if not found.
    private static func resolveScript(webID: String, followLink: Bool) -> String {
        """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const link = document.querySelector('a[href="/messages/e2ee/t/\(webID)/"]');
        const path = '/messages/e2ee/t/\(webID)/';
        const atChat = () => location.pathname === path || location.pathname === path.slice(0, -1);
        if (!atChat() && \(followLink)) {
          if (!link) return JSON.stringify('');
          link.click();
        }
        for (let i = 0; i < 16; i++) {
          await sleep(500);
          if (!atChat()) continue;
          const main = document.querySelector('[role="main"]');
          if (!main) continue;
          const ids = new Set();
          const top = main.getBoundingClientRect().top;
        for (const a of main.querySelectorAll('a[href]')) {
          if (a.closest('[role="log"], [role="article"]')) continue;
            const bounds = a.getBoundingClientRect();
            if (bounds.height <= 0 || bounds.top >= top + 160) continue;
            const m = a.getAttribute('href').match(/^\\/(\\d{5,})\\/?$/) || a.getAttribute('href').match(/profile\\.php\\?id=(\\d+)/);
            if (m) ids.add(m[1]);
          }
          if (ids.size === 1) return JSON.stringify(Array.from(ids)[0]);
          if (ids.size > 1) return JSON.stringify('');
        }
        return JSON.stringify('');
        """
    }

    private static let backToListScript = """
    const link = document.querySelector('a[href^="/messages/t/"]');
    if (link) link.click();
    return JSON.stringify('');
    """

    /// Reads the visible sidebar, overlapping scroll positions so virtualization doesn't skip
    /// rows. A zero target reads the first viewport, and a negative target scans the whole list.
    private static func collectScript(target: Int, pinnedToRoute: Bool = false) -> String {
    """
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const TARGET = \(target);
    const initialPath = location.pathname;
    const samePage = () => !\(pinnedToRoute) || location.pathname === initialPath;
    const deadline = Date.now() + 75000;
    window.__mmChatList = { found: 0, total: 0, rows: [], reachedEnd: false };
    let grid = null;
    for (let i = 0; i < 120 && !grid && samePage(); i++) {
      grid = document.querySelector('[role="grid"]');
      if (!grid || !grid.querySelector('a[href^="/messages/"]')) { grid = null; await sleep(250); }
    }
    if (!grid || !samePage()) return JSON.stringify({ rows: [], total: 0, reachedEnd: false });
    await sleep(TARGET === 0 ? 1500 : 500); // let avatars and times fill in
    if (!samePage()) return JSON.stringify({ rows: [], total: 0, reachedEnd: false });
    const rows = new Map();
    // Every chat shown, encrypted or not.
    const all = new Set();
    // Text with emoji, which the page draws as <img alt="😆">.
    const textOf = node => {
      let s = '';
      for (const n of node.childNodes) {
        if (n.nodeType === Node.TEXT_NODE) s += n.nodeValue;
        else if (n.nodeName === 'IMG') s += n.getAttribute('alt') || '';
        else s += textOf(n);
      }
      return s;
    };
    const collect = () => {
      for (const row of grid.querySelectorAll('[role="row"]')) {
        const link = row.querySelector('a[href^="/messages/"]');
        const chat = link && link.getAttribute('href').match(/^\\/messages\\/(?:e2ee\\/)?t\\/\\d+/);
        if (chat) all.add(chat[0]);
        const a = row.querySelector('a[href^="/messages/e2ee/t/"]');
        if (!a) continue;
        const webID = (a.getAttribute('href').match(/\\/e2ee\\/t\\/(\\d+)/) || [])[1];
        if (!webID) continue;
        const spans = Array.from(a.querySelectorAll('span[dir="auto"]')).map(s => textOf(s).trim()).filter(Boolean);
        const abbr = a.querySelector('abbr');
        const img = a.querySelector('img');
        const entry = {
          webID,
          name: spans[0] || '',
          snippet: spans[1] || '',
          age: abbr ? (abbr.getAttribute('aria-label') || abbr.textContent || '') : '',
          avatarURL: img ? img.src : '',
        };
        // A row that just scrolled in can still be empty: keep the fullest reading (a Map keeps
        // the first insertion's place, so the order stays).
        const fullness = r => !!r.name + !!r.snippet + !!r.age + !!r.avatarURL;
        const old = rows.get(webID);
        if (!old || fullness(entry) > fullness(old)) rows.set(webID, entry);
      }
      window.__mmChatList = { found: all.size, total: all.size, rows: Array.from(rows.values()), reachedEnd: false };
    };
    // The list's overflow container can be inside the grid or one of its ancestors.
    const findScroller = () => {
      const rows = Array.from(grid.querySelectorAll('[role="row"]')).filter(row => row.getClientRects().length > 0);
      const first = rows[0];
      const last = rows[rows.length - 1];
      let fitting = null;
      for (let el = first?.parentElement || grid; el; el = el.parentElement) {
        if (el.clientHeight <= 0 || !/(auto|scroll)/.test(getComputedStyle(el).overflowY) || (last && !el.contains(last))) continue;
        if (el.scrollHeight > el.clientHeight + 2) return el;
        fitting ??= el;
      }
      // The same container can gain scroll range when its next page arrives.
      return fitting;
    };
    let scroller = TARGET === 0 ? null : findScroller();
    const originalTop = scroller?.scrollTop ?? 0;
    if (scroller && originalTop > 0) {
      scroller.scrollTop = 0;
      await sleep(500);
    }
    if (samePage()) collect();
    let reachedEnd = false;
    let scrollSteps = 0;
    let scrollExtent = 0;
    if (TARGET !== 0) {
      let quiet = 0;
      const atBottom = el => !!el && el.scrollHeight - el.clientHeight - el.scrollTop <= 2;
      const hasLoader = () => Array.from(grid.querySelectorAll('[role="progressbar"], [aria-busy="true"]'))
        .some(el => el.getClientRects().length > 0);
      while (Date.now() < deadline && samePage() && grid.isConnected && (TARGET < 0 || all.size < TARGET)) {
        if (!scroller?.isConnected || scroller.scrollHeight <= scroller.clientHeight) scroller = findScroller();
        const before = all.size, height = scroller?.scrollHeight ?? grid.scrollHeight;
        const wasAtBottom = atBottom(scroller);
        if (scroller) {
          const step = Math.max(1, Math.floor(scroller.clientHeight * 0.75));
          const oldTop = scroller.scrollTop;
          scrollExtent = Math.max(scrollExtent, Math.round(height - scroller.clientHeight));
          if (wasAtBottom && oldTop > 8 && TARGET < 0) {
            // Reenter the edge so lazy-loading can run after the previous page settles.
            scroller.scrollTop = Math.max(0, oldTop - 24);
            await sleep(120);
            if (!samePage()) break;
          }
          scroller.scrollTop = Math.min(scroller.scrollTop + step, Math.max(0, height - scroller.clientHeight));
          if (scroller.scrollTop > oldTop + 1) scrollSteps++;
        }
        const landingAtBottom = atBottom(scroller);
        await sleep(landingAtBottom ? 700 : 230);
        if (!grid.isConnected || !samePage()) break;
        collect();
        // Rows may arrive with empty labels and pictures while the viewport is being updated.
        await sleep(landingAtBottom ? 250 : 140);
        if (!grid.isConnected || !samePage()) break;
        collect();
        quiet = wasAtBottom && atBottom(scroller) && all.size > 0 && all.size === before
          && (scroller?.scrollHeight ?? grid.scrollHeight) === height && !hasLoader() ? quiet + 1 : 0;
        if (quiet >= 4) { reachedEnd = true; break; }
      }
      if (samePage() && scroller?.isConnected) scroller.scrollTop = originalTop;
    }
    window.__mmChatList = { found: all.size, total: all.size, rows: Array.from(rows.values()), reachedEnd };
    return JSON.stringify({ rows: Array.from(rows.values()), total: all.size, reachedEnd, scrollExtent, scrollSteps });
    """
    }
}
