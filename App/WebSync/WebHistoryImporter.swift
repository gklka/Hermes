import Foundation
import WebKit

/// Imports the history of encrypted 1:1 chats from Messenger's web app (after it has been
/// restored there with your PIN). The web app shows each message with its real message ID,
/// so imported messages line up with ones the live connection delivers.
///
/// The open chat takes priority over a bulk cache. Each chat remembers the stretch that's imported
/// (its coverage, kept across launches), so opening it again only reads what's newer, and
/// scrolling to its top reads the next batch before it, again and again until the chat's start.
/// The page always loads a chat from its newest message back, so an import scrolls past the
/// imported stretch without reading it again.
///
/// For a while after a restore the web app is still downloading the history, so a chat is
/// imported again every few minutes until nothing older turns up.
///
/// The Activity window shows the queue, the running import and a log of the finished ones.
final class WebHistoryImporter {
    static let shared = WebHistoryImporter()

    /// Called on the main thread when a chat's import is queued, starts or ends.
    var onStateChange: ((_ threadID: String) -> Void)?
    /// Posted when anything the Activity window shows changes (also the running import's progress).
    static let activityDidChange = Notification.Name("WebHistoryImporterActivityDidChange")

    enum Mode: String, Codable {
        /// What's newer than the imported stretch (the first time: a batch from the newest back).
        case latest
        /// The batch before the imported stretch (and what's newer, which is read on the way).
        case earlier
    }

    private struct Job: Codable {
        let threadID: String
        var mode: Mode
        /// Asked for by opening the chat (not in the background, e.g. after a restore): only
        /// needed while the chat is shown.
        var opened = true
    }

    enum CacheState { case inactive, running, paused }
    private enum CacheSource: String, Codable { case embedded, safari }

    private struct CacheJob: Codable {
        let threadID: String
        var triedAgain = false
    }

    private struct CacheRun: Codable {
        var id = UUID()
        var revision: Int? = 9
        var paused = false
        var pauseReason: String?
        var consecutivePageFailures: Int?
        var discovered = false
        var reachedListEnd = false
        var jobs: [CacheJob] = []
        var total = 0
        var cached = 0
        var incomplete = 0
        var source: CacheSource?
    }

    private final class SafariCacheSession {
        private var tab: SafariJavaScript.CacheTab?
        private var path: String?

        func open(path: String, accountID: String) async throws -> SafariJavaScript.CacheTab {
            if let tab {
                if self.path != path {
                    try await tab.navigate(to: path)
                }
                self.path = path
                return tab
            }
            let opened = try await SafariJavaScript.openCache(path: path, accountID: accountID)
            tab = opened
            self.path = path
            // Keep the reference before claiming the route. If Messenger is still redirecting,
            // the retry can repair this same tab instead of closing it and flashing another.
            try await opened.claimInitial()
            try Task.checkCancellation()
            return opened
        }

        func close() async {
            let owned = tab
            tab = nil
            path = nil
            await owned?.close()
        }

        /// A Safari tab can lose its route while Messenger is switching chats. Restore the
        /// route in the existing Hermes-owned window; repeated close/reopen retries made the
        /// window flash and could race Messenger's own page transitions.
        func restart(path: String, accountID: String) async throws -> SafariJavaScript.CacheTab {
            if let tab {
                CoreBridge.shared.log("WebHistoryImporter: recovering the encrypted chat route in the existing Safari cache window")
                try await tab.recover(path: path)
                self.path = path
                return tab
            }
            return try await open(path: path, accountID: accountID)
        }
    }

    var cacheState: CacheState {
        guard let cache else { return .inactive }
        return cache.paused ? .paused : .running
    }
    var isSafariCacheRunning: Bool { cache?.source == .safari && cacheState == .running }
    private var queueTask: Task<Void, Never>?
    private var closingSafariForQuit = false
    private var safariQueueOwnsWindow = false
    var hasSafariCacheAtQuit: Bool { queueTask != nil && (safariQueueOwnsWindow || isSafariCacheRunning) }

    private var cache: CacheRun? {
        didSet {
            let data = cache.flatMap { try? JSONEncoder().encode($0) }
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }
    private var cacheResult: ActivityItem?
    private var currentIsCacheJob = false
    private var cacheDiscovery: Task<Bool, Never>?
    private var cacheImport: Task<(Outcome, String), Never>?
    private static let cacheKey = Accounts.defaultsKey("WebHistoryBulkCache")

    /// Chats whose history the web app couldn't show (not restored there with the PIN yet).
    private(set) var needsRestore: Set<String> = []
    /// Whether the encrypted chats need restoring with the PIN: the last import that found out
    /// couldn't show a chat's history (the chat list shows a banner for it). Posts activityDidChange.
    private(set) var isRestoreNeeded = false
    /// Chats already tried for the startup restore check.
    private var done: Set<String> = []
    /// Waiting to be imported, the next first.
    private var queue: [Job] = []
    /// Being imported now, since when.
    private var current: Job?
    private var currentStarted = Date()
    private var isRunning = false
    /// Waiting to be imported again (more history may still arrive): when, and how often each was.
    private var retryAt: [String: Date] = [:]
    private var tries: [String: Int] = [:]
    /// The oldest message collected per chat (ms), to tell when an import found nothing older.
    private var oldest: [String: Int64] = [:]
    /// Changes when the account logs out, so the work for it stops.
    private var generation = 0
    /// Where the running import is.
    private var stage: Stage = .startingWebApp

    private static let retryDelay: TimeInterval = 120
    private static let maxTries = 6
    /// How many messages an import reads (new ones; the imported stretch is skipped).
    private static let batchSize = 400
    /// For a brief restore check, enough to tell whether the web app can show recent messages.
    private static let backgroundBatchSize = 40
    /// Checkpoint long runs and keep each message and image transfer smaller.
    /// For this long after a restore, the web app may still be downloading the history.
    private static let restoringPeriod: TimeInterval = 30 * 60
    private static let restoredAtKey = Accounts.defaultsKey("WebRestoredAt")

    // MARK: - Kept across launches

    /// The imported stretch of a chat's history (message times, ms).
    private struct Coverage: Codable {
        var oldest: Int64
        var newest: Int64
    }

    /// One import in the Activity window's log.
    struct Record {
        enum Result { case done, retrying, needsRestore, failed }
        let threadID: String
        let mode: Mode
        let started: Date
        let ended: Date
        let result: Result
        let summary: String
    }

    /// The imports finished since launch, the latest first (the Activity window's log).
    private var log: [Record] = []

    private struct Saved: Codable {
        var coverage: [String: Coverage] = [:]
        /// Chats whose start the web app showed: there's nothing older to read.
        var reachedStart: Set<String> = []
        /// A start verified in a prior pass. Kept when Cache All starts a fresh pass so a later
        /// Safari stall doesn't discard proof that Hermes already has the full history.
        var verifiedStart: Set<String>? = []
        /// Chats whose server history is exhausted (including the unencrypted past of E2EE chats).
        var serverReachedStart: Set<String>? = []
        var checkedOlderStart: Bool? = true
        var pagingVersion: Int? = 1
    }

    private static let savedKey = Accounts.defaultsKey("WebHistoryImporterState")

    private var saved: Saved {
        didSet {
            if let data = try? JSONEncoder().encode(saved) {
                UserDefaults.standard.set(data, forKey: Self.savedKey)
            }
        }
    }

    private init() {
        saved = UserDefaults.standard.data(forKey: Self.savedKey)
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        if saved.checkedOlderStart != true {
            // Earlier builds could infer an end from a single newly rendered row.
            saved.reachedStart.removeAll()
            saved.verifiedStart = []
            saved.coverage = saved.coverage.filter { $0.value.oldest < $0.value.newest }
            saved.checkedOlderStart = true
        }
        if saved.pagingVersion != 1 {
            saved.reachedStart.removeAll()
            saved.verifiedStart = []
            saved.pagingVersion = 1
        }
        if saved.verifiedStart == nil {
            saved.verifiedStart = saved.reachedStart
        }
        cache = UserDefaults.standard.data(forKey: Self.cacheKey)
            .flatMap { try? JSONDecoder().decode(CacheRun.self, from: $0) }
        deferredRefresh = Set(UserDefaults.standard.stringArray(forKey: Self.deferredRefreshKey) ?? [])
        if var previous = cache, previous.revision != 9 {
            previous.discovered = false
            previous.revision = 9
            cache = previous
        }
    }

    /// The imports still to do (running, queued, or waiting to be tried again), kept so that
    /// quitting doesn't lose them: they go on at the next launch. One stopped part way is read
    /// again (what was read of it isn't kept).
    private struct Pending: Codable {
        var jobs: [Job] = []
        var retryAt: [String: Date] = [:]
    }

    private static let pendingKey = Accounts.defaultsKey("WebHistoryImporterPending")
    private static let deferredRefreshKey = Accounts.defaultsKey("WebHistoryImporterDeferredRefresh")
    private var deferredRefresh = Set<String>()

    private func saveDeferredRefresh() {
        UserDefaults.standard.set(deferredRefresh.sorted(), forKey: Self.deferredRefreshKey)
    }

    private func savePending() {
        let openJobs = currentIsCacheJob ? [] : current.map { [$0] } ?? []
        let pending = Pending(jobs: openJobs + queue, retryAt: retryAt)
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: Self.pendingKey)
        }
    }

    /// At launch: what the last run left to do goes on.
    private func resumePending() {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingKey),
              let pending = try? JSONDecoder().decode(Pending.self, from: data) else { return }
        // Not older messages: scrolling up in the chat asks for them.
        for job in pending.jobs where job.mode == .latest && !isPending(job.threadID) {
            queue.append(job)
            stateChanged(job.threadID)
        }
        for (threadID, date) in pending.retryAt where !isPending(threadID) {
            retryLater(threadID, at: date)
            stateChanged(threadID)
        }
        if !pending.jobs.isEmpty || !pending.retryAt.isEmpty {
            CoreBridge.shared.log("WebHistoryImporter: resuming \(pending.jobs.count) imports, \(pending.retryAt.count) to check again")
        }
        runQueue()
    }

    /// When the encrypted chats were restored here last (kept across launches).
    private var restoredAt: Date? {
        get { UserDefaults.standard.object(forKey: Self.restoredAtKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: Self.restoredAtKey) }
    }

    private var isRestoring: Bool {
        restoredAt.map { Date().timeIntervalSince($0) < Self.restoringPeriod } ?? false
    }

    /// Queued, being imported, or waiting to be imported again: the chat shows it's loading.
    func isPending(_ threadID: String) -> Bool {
        current?.threadID == threadID || queue.contains { $0.threadID == threadID } || retryAt[threadID] != nil
    }

    /// Whether the web app has messages older than the imported ones (scrolling to the top of
    /// the chat reads them: loadEarlier).
    func hasEarlier(_ threadID: String) -> Bool {
        saved.coverage[threadID] != nil && !saved.reachedStart.contains(threadID)
    }

    /// The web app is still reading the chat's history (or has more of it): the server's
    /// history, only the chat's unencrypted past, waits until it's read back to the start, so
    /// the chat shows its latest messages first and goes back in order. (Never read, e.g.
    /// without the PIN restore, the server's history is all there is.)
    func holdsServerHistory(_ threadID: String) -> Bool {
        isPending(threadID) || hasEarlier(threadID)
    }

    // What the collect script returns (decoded off the main actor).
    nonisolated private struct Result: Decodable, Sendable {
        let messages: [Message]
        let error: String?
        /// The page showed the chat's first message.
        let reachedStart: Bool?
        /// It scrolled back into the imported stretch (so everything newer is read).
        let overlap: Bool?
        let touchedCoverage: Bool?
        let stopped: Bool?
        let paging: Paging?
        let viewport: Viewport?
        let needsPIN: Bool?
        /// Messages imported before that show reactions.
        let reacted: [Reacted]?
    }

    nonisolated struct Viewport: Decodable, Equatable, Sendable {
        let position: Int
        let extent: Int
        let oldest: Int64
        let newest: Int64
        let matched: Int
        let remaining: Int
        let atEdge: Bool
        let loading: Bool
        let startCard: Bool
    }

    /// Structural diagnostics for blank batches. No message content or row IDs.
    nonisolated private struct Paging: Decodable, Sendable {
        let layout: String
        let initialRows: Int
        let coveredRows: Int
        let olderRows: Int
        let steps: Int
        let moved: Bool
        let atEdge: Bool
        let extent: Int
    }

    /// The reactions on a message imported before.
    nonisolated struct Reacted: Codable, Sendable {
        let domID: String
        let fromMe: Bool
        let reactions: [Reaction]
    }

    nonisolated struct Message: Codable, Sendable {
        let domID: String
        let fromMe: Bool
        let text: String
        let images: [Image]
        /// Shared links' cards (their pictures aren't in `images`).
        let links: [Link]
        let reactions: [Reaction]
    }

    /// A reaction pill: its emoji and how many people reacted (the page doesn't say who).
    nonisolated struct Reaction: Codable, Sendable {
        let emojis: [String]
        let count: Int
    }

    nonisolated struct Link: Codable, Sendable {
        let url: String
        let title: String
        let description: String
        let image: Image?
    }

    nonisolated struct Image: Codable, Sendable {
        let data: String
        let mimeType: String
        let width: Int
        let height: Int
    }

    /// The user exposed these rows by scrolling in Messenger. A snapshot can cover
    /// disconnected pages, so keep the saved messages without extending coverage.
    func receivedVisibleHistory(threadID: String) {
        needsRestore.remove(threadID)
        isRestoreNeeded = !needsRestore.isEmpty
        clearReachedStart(threadID)
        stateChanged(threadID)
    }

    /// Forgets everything (the account logged out). An import still reading the page may never
    /// finish (the page is closed), so it doesn't block the next account's.
    func reset() {
        generation += 1
        needsRestore = []
        isRestoreNeeded = false
        done = []
        deferredRefresh = []
        UserDefaults.standard.removeObject(forKey: Self.deferredRefreshKey)
        queue = []
        current = nil
        currentIsCacheJob = false
        isRunning = false
        cacheDiscovery?.cancel()
        cacheDiscovery = nil
        cacheImport?.cancel()
        cacheImport = nil
        cache = nil
        cacheResult = nil
        retryAt = [:]
        tries = [:]
        oldest = [:]
        saved = Saved()
        log = []
        restoredAt = nil
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }

    private func stateChanged(_ threadID: String) {
        savePending()
        onStateChange?(threadID)
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }

    /// The chat was opened: what's new in it is imported next.
    func importHistory(threadID: String) {
        guard !DemoMode.isOn else { return }
        // A background check of this chat is only a small batch. If the user opens it while
        // that check is running, stop the background work and replace it with an open-chat read.
        if current?.threadID == threadID, current?.opened == true { return }
        yieldBackgroundWorkToChatOpen()
        if deferredRefresh.remove(threadID) != nil { saveDeferredRefresh() }
        // Sidebar and live E2EE activity can both lag the server. Check Messenger directly when
        // a chat is opened, even if its cached stretch was complete on the previous visit.
        done.remove(threadID)
        enqueueFirst(Job(threadID: threadID, mode: .latest))
    }

    /// Let a user-opened chat take the history queue and WebView before background work.
    private func yieldBackgroundWorkToChatOpen() {
        cacheDiscovery?.cancel()
        if currentIsCacheJob {
            // The cache job stays at the front of its saved checkpoint when cancelled.
            cacheImport?.cancel()
            return
        }
        guard let current, !current.opened, !currentStopped else { return }
        currentStopped = true
        CoreBridge.shared.log("WebHistoryImporter: yielding background import for an opened chat")
        // The collect script checks this flag and exits its current page read.
        Task { _ = try? await WebSyncController.shared.evaluate("window.__mmImportStop = true; return JSON.stringify(true)", as: Bool.self) }
    }

    /// A sidebar scan found activity newer than the locally cached stretch. Re-read just those
    /// private chats, and retry deferred chats, unless opening them in the hidden page could clear
    /// an unread state.
    func refreshLatest(threadIDs: [String]) {
        guard !DemoMode.isOn else { return }
        var candidates = threadIDs
        var seen = Set(threadIDs)
        candidates += deferredRefresh.sorted().filter { seen.insert($0).inserted }
        for threadID in candidates.reversed() {
            guard let chat = ChatStore.shared.conversation(threadID), chat.isEncrypted,
                  !chat.isGroup, !chat.isRequest, saved.coverage[threadID] != nil,
                  !needsRestore.contains(threadID), current?.threadID != threadID,
                  !queue.contains(where: { $0.threadID == threadID }) else { continue }
            let latestLocal = ChatStore.shared.messages(in: threadID).last?.timestamp ?? 0
            if latestLocal > 0, latestLocal >= chat.lastActivity {
                if deferredRefresh.remove(threadID) != nil { saveDeferredRefresh() }
                continue
            }
            let readWatermark = chat.participants.first(where: { $0.id == ChatStore.shared.account?.id })?.readWatermark ?? 0
            if chat.unreadCount > 0 || (readWatermark > 0 && chat.lastActivity > readWatermark),
               WebSyncController.shared.isChatShown?(threadID) != true {
                deferredRefresh.insert(threadID)
                saveDeferredRefresh()
                continue
            }
            if deferredRefresh.remove(threadID) != nil { saveDeferredRefresh() }
            done.remove(threadID)
            retryAt[threadID] = nil
            queue.insert(Job(threadID: threadID, mode: .latest, opened: false), at: 0)
            stateChanged(threadID)
        }
        runQueue()
    }

    /// The chat's stored messages were thrown away (Refresh): its history is read again from the
    /// newest message back.
    func reimport(threadID: String) {
        saved.coverage[threadID] = nil
        clearReachedStart(threadID)
        done.remove(threadID)
        deferredRefresh.remove(threadID)
        saveDeferredRefresh()
        oldest[threadID] = nil
        // Also while it's being read: it's read again after that.
        enqueueFirst(Job(threadID: threadID, mode: .latest))
    }

    /// A resync deletes the locally cached server pages, so the all-chat cache must fetch them
    /// again on its next run.
    func serverHistoryWasReset(_ threadID: String) {
        var reachedStart = saved.serverReachedStart ?? []
        guard reachedStart.remove(threadID) != nil else { return }
        saved.serverReachedStart = reachedStart
    }

    /// Scrolled to the top of the chat: the batch before the imported messages is read next.
    func loadEarlier(threadID: String, followingUserScroll: Bool = false) {
        guard !DemoMode.isOn, let chat = ChatStore.shared.conversation(threadID),
              chat.isEncrypted, !chat.isGroup else { return }
        if followingUserScroll {
            // The first batch may still be queued or may not have found any history yet.
            guard !saved.reachedStart.contains(threadID),
                  !queue.contains(where: { $0.threadID == threadID && $0.mode == .earlier }),
                  current?.threadID != threadID || current?.mode != .earlier || currentIsCacheJob else { return }
        } else {
            guard hasEarlier(threadID), !isPending(threadID) else { return }
        }
        enqueueFirst(Job(threadID: threadID, mode: .earlier))
        if !isSafariCacheRunning {
            cacheDiscovery?.cancel()
            cacheImport?.cancel()
        }
    }

    /// The chat isn't shown anymore (another one was opened, or its window closed): what opening
    /// it asked for is dropped, and stopped if it's being read (it's read again next time).
    /// Background imports go on.
    func chatLeft(_ threadID: String) {
        guard WebSyncController.shared.isChatShown?(threadID) != true else { return }
        let before = queue.count
        queue.removeAll { $0.threadID == threadID && $0.opened }
        if let current, current.threadID == threadID, current.opened, !currentStopped {
            currentStopped = true
            CoreBridge.shared.log("WebHistoryImporter: \(threadID) closed, stopping its import")
            // The collect script checks this flag and returns early.
            Task { _ = try? await WebSyncController.shared.evaluate("window.__mmImportStop = true; return JSON.stringify(true)", as: Bool.self) }
        } else if queue.count == before {
            return
        }
        stateChanged(threadID)
    }

    /// The running import was stopped (its chat was closed): its result is thrown away.
    private var currentStopped = false
    /// The running import is the chat's first read (nothing imported yet: opened for the first
    /// time, or after Refresh).
    private var currentIsFirstRead = false

    /// How far a chat's first read is (0…1; nil when none is going on), for the chat's progress
    /// bar. Queued, it's at the start.
    func firstReadProgress(_ threadID: String) -> Double? {
        if let current, current.threadID == threadID {
            return currentIsFirstRead ? stage.overall : nil
        }
        let queued = queue.contains { $0.threadID == threadID && $0.mode == .latest }
        return queued && saved.coverage[threadID] == nil ? 0 : nil
    }

    private func enqueueFirst(_ job: Job) {
        var job = job
        // Reading earlier messages also reads the new ones on the way.
        if let queued = queue.first(where: { $0.threadID == job.threadID }), queued.mode == .earlier {
            job.mode = .earlier
        }
        queue.removeAll { $0.threadID == job.threadID }
        queue.insert(job, at: 0)
        retryAt[job.threadID] = nil
        stateChanged(job.threadID)
        runQueue()
    }

    /// The PIN restore can expose older history, so scan the available chats again.
    func restoreFinished() {
        CoreBridge.shared.log("WebHistoryImporter: restore finished")
        restoredAt = Date()
        needsRestore = []
        isRestoreNeeded = false
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
        done = []
        tries = [:]
        oldest = [:]
        // The restore can bring older messages.
        saved.reachedStart = []
        saved.verifiedStart = []
        guard cache?.source != .safari else { return }
        cache = nil
        startCache(source: .embedded)
    }

    /// Keep embedded recovery available, but start Safari only after a user action.
    func chatsLoaded() {
        if isSafariCacheRunning {
            // A browser session always starts from an explicit Cache or Resume action.
            pauseCache()
        } else if cacheState == .running {
            runQueue()
        }
        resumePending()
        if restoredAt == nil, cacheState == .inactive { checkRestore() }
    }

    /// Finds out early whether the encrypted chats need the PIN (e.g. after a new login), so the
    /// chat list can say so: the newest encrypted chat's latest messages are imported, unless an
    /// import already is.
    private func checkRestore() {
        let generation = self.generation
        Task {
            // The chat list maps the chats to the web app's (and the chats have synced by then).
            await WebChatImporter.shared.runOnce()
            guard generation == self.generation, queue.isEmpty, current == nil,
                  let newest = ChatStore.shared.conversations.first(where: { $0.isEncrypted && !$0.isGroup }),
                  !done.contains(newest.id) else { return }
            queue.append(Job(threadID: newest.id, mode: .latest, opened: false))
            stateChanged(newest.id)
            runQueue()
        }
    }

    func cacheAllChats() {
        startCache(source: .safari, restartingFromBeginning: true)
    }

    func resumeCache() {
        guard let cache else { return }
        startCache(source: .safari)
    }

    private func startCache(source: CacheSource, restartingFromBeginning: Bool = false) {
        guard !DemoMode.isOn, ChatStore.shared.account != nil else { return }
        if restartingFromBeginning {
            // A new File → Cache All Chats action always makes a fresh pass. Keep the
            // imported messages and coverage; only clear the end-of-history checkpoints so
            // discovery queues every chat again. Message IDs make the repeated imports safe.
            cacheDiscovery?.cancel()
            cacheImport?.cancel()
            saved.reachedStart.removeAll()
            saved.serverReachedStart = []
            cache = CacheRun(source: source)
            CoreBridge.shared.log("WebHistoryImporter: restarting Cache All Chats from the beginning; preserving imported history")
        } else if var run = cache, (run.source ?? .embedded) == source {
            run.paused = false
            run.pauseReason = nil
            run.consecutivePageFailures = nil
            cache = run
        } else {
            // Keep the pending order from the embedded queue. Safari can also revisit chats
            // that previously ended at an incomplete boundary. Database IDs prevent duplicates.
            cache = CacheRun(jobs: cache?.jobs.map { CacheJob(threadID: $0.threadID) } ?? [], source: source)
        }
        cacheResult = nil
        notifyActivity()
        runQueue()
    }

    func pauseCache() {
        cache?.paused = true
        cacheDiscovery?.cancel()
        cacheImport?.cancel()
        notifyActivity()
    }

    /// Give the foreground PIN flow the page. The interrupted batch stays queued.
    func yieldToRestore() {
        guard !isSafariCacheRunning else { return }
        cacheDiscovery?.cancel()
        cacheImport?.cancel()
    }

    func resumeAfterRestore() {
        if cacheState == .running { runQueue() }
    }

    func closeSafariCacheForQuit() async {
        closingSafariForQuit = true
        pauseCache()
        await queueTask?.value
    }

    private func notifyActivity() {
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }

    private func discoverCacheChats(generation: Int, safari: SafariCacheSession) async {
        guard let id = cache?.id else { return }
        let usingSafari = cache?.source == .safari
        // The core fills the chat list in the background, a page at a time. Don't take a
        // snapshot until its threadsLoaded event confirms that paging reached the end.
        for _ in 0..<600 where !ChatStore.shared.isChatListLoaded {
            guard generation == self.generation, cache?.id == id, cacheState == .running else { return }
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
        }
        guard ChatStore.shared.isChatListLoaded else {
            guard var run = cache, run.id == id else { return }
            run.paused = true
            run.pauseReason = "The full chat list hasn’t finished syncing. Check your connection and resume."
            cache = run
            notifyActivity()
            return
        }
        await ChatStore.shared.loadConversations()
        guard generation == self.generation, var run = cache, run.id == id else { return }
        let chats = ChatStore.shared.conversations.filter { !$0.isRequest }
        let encryptedDirectChats = chats.filter { $0.isEncrypted && !$0.isGroup }
        let encryptedChatsNeedingSafari = encryptedDirectChats.filter { !saved.reachedStart.contains($0.id) }
        var reachedListEnd = usingSafari
        // Encrypted direct chats need their restored web history. Scan Safari once to resolve
        // the Messenger routes; ordinary chats will be paged from the core below regardless of
        // whether Safari is available.
        if usingSafari, !encryptedChatsNeedingSafari.isEmpty, let accountID = ChatStore.shared.account?.id {
            safariQueueOwnsWindow = true
            let preferredThreadID = encryptedChatsNeedingSafari.first?.id
            let task = Task { () -> Bool in
                var path = WebSyncController.idlePath
                if let preferredThreadID,
                   let candidate = await ChatStore.shared.webPath(for: preferredThreadID),
                   candidate.hasPrefix("/messages/e2ee/t/") {
                    path = candidate
                }
                do {
                    try Task.checkCancellation()
                    let tab = try await safari.open(path: path, accountID: accountID)
                    return try await WebChatImporter.shared.discoverAll(in: tab, path: path, accountID: accountID)
                } catch let failure as SafariJavaScript.Failure {
                    if case .chat = failure {
                        CoreBridge.shared.log("WebHistoryImporter: Safari lost the encrypted chat route during discovery; reopening its cache tab")
                        do {
                            let tab = try await safari.restart(path: path, accountID: accountID)
                            return try await WebChatImporter.shared.discoverAll(in: tab, path: path, accountID: accountID)
                        } catch {
                            CoreBridge.shared.log("WebHistoryImporter: Safari route discovery retry failed: \(error.localizedDescription)")
                            return false
                        }
                    }
                    CoreBridge.shared.log("WebHistoryImporter: Safari route discovery failed: \(failure.localizedDescription)")
                    return false
                } catch {
                    if !(error is CancellationError) {
                        CoreBridge.shared.log("WebHistoryImporter: Safari route discovery failed: \(error.localizedDescription)")
                    }
                    return false
                }
            }
            cacheDiscovery = task
            let sidebarWasComplete = await task.value
            cacheDiscovery = nil
            guard generation == self.generation, cache?.id == id, cacheState == .running else { return }
            if !sidebarWasComplete {
                CoreBridge.shared.log("WebHistoryImporter: Safari sidebar scan was partial; continuing through Hermes' complete chat list")
            }
            await ChatStore.shared.loadConversations()
            guard generation == self.generation, let refreshedRun = cache, refreshedRun.id == id else { return }
            run = refreshedRun
        } else if !usingSafari {
            let task = Task { await WebChatImporter.shared.discoverAll() }
            cacheDiscovery = task
            reachedListEnd = await task.value
            cacheDiscovery = nil
            guard generation == self.generation, cache?.id == id, cacheState == .running else { return }
        }

        let currentChats = ChatStore.shared.conversations.filter { !$0.isRequest }
        let chatsToCache = usingSafari ? currentChats : currentChats.filter { $0.isEncrypted && !$0.isGroup }
        let serverDone = saved.serverReachedStart ?? []
        let uncached = chatsToCache.filter { chat in
            guard usingSafari else { return !saved.reachedStart.contains(chat.id) }
            let needsSafari = chat.isEncrypted && !chat.isGroup
            return !serverDone.contains(chat.id) || (needsSafari && !saved.reachedStart.contains(chat.id))
        }
        run.total = chatsToCache.count
        run.cached = chatsToCache.count - uncached.count
        run.incomplete = 0
        let available = Set(uncached.map(\.id))
        let previousJobs = Dictionary(run.jobs.map { ($0.threadID, $0) }, uniquingKeysWith: { first, _ in first })
        var planned = Set<String>()
        let ids = (run.jobs.map(\.threadID) + uncached.map(\.id))
            .filter { available.contains($0) && planned.insert($0).inserted }
        if usingSafari {
            let encryptedDirectIDs = Set(currentChats.filter { $0.isEncrypted && !$0.isGroup }.map(\.id))
            let encryptedDirect = ids.filter { encryptedDirectIDs.contains($0) }
            let ordinary = ids.filter { !encryptedDirectIDs.contains($0) }
            run.jobs = (encryptedDirect + ordinary).map { previousJobs[$0] ?? CacheJob(threadID: $0) }
            CoreBridge.shared.log("WebHistoryImporter: queued \(encryptedDirect.count) encrypted chats before \(ordinary.count) other chats")
        } else {
            run.jobs = ids.map { previousJobs[$0] ?? CacheJob(threadID: $0) }
        }
        run.discovered = true
        run.reachedListEnd = reachedListEnd
        cache = run
        notifyActivity()
    }

    /// Imports the queued chats one after the other.
    private func runQueue() {
        guard !isRunning, !closingSafariForQuit else { return }
        isRunning = true
        let generation = self.generation
        queueTask = Task {
            let safari = SafariCacheSession()
            let retainsWebPage = !isSafariCacheRunning
            let run: @MainActor () async -> Void = { [self] in
                while generation == self.generation, !closingSafariForQuit {
                    // A Safari cache can pause itself when the selected Messenger chat is
                    // unavailable, or when the user presses Pause. Leave its saved job in
                    // place and let a later Cache All Chats click restart the queue. Without
                    // this check the loop repeatedly retries the same paused job, leaving
                    // `isRunning` set and causing subsequent clicks to be ignored.
                    if queue.isEmpty, cache?.paused == true { break }
                    // A request for Safari may arrive during one ordinary WebKit import.
                    if retainsWebPage, isSafariCacheRunning { break }
                    if !isSafariCacheRunning, safariQueueOwnsWindow {
                        await safari.close()
                        if generation == self.generation { safariQueueOwnsWindow = false }
                    }
                    if queue.isEmpty, cacheState != .running { break }
                    if queue.isEmpty, !isSafariCacheRunning, WebSyncController.shared.restoreIsRequested { break }
                    if queue.isEmpty, cache?.discovered == false {
                        await discoverCacheChats(generation: generation, safari: safari)
                        continue
                    }
                    let nextCacheJob = cache?.jobs.first
                    let nextCacheIsEncrypted: Bool
                    if cache?.source == .safari, let nextCacheJob,
                       let chat = ChatStore.shared.conversation(nextCacheJob.threadID) {
                        nextCacheIsEncrypted = chat.isEncrypted && !chat.isGroup
                    } else {
                        nextCacheIsEncrypted = false
                    }
                    // User-opened chats keep priority, but encrypted cache work goes ahead
                    // of background retries and startup reads so slow Safari imports begin first.
                    let shouldRunCacheJob = queue.isEmpty || (nextCacheIsEncrypted && queue.first?.opened != true)
                    let cacheJob = shouldRunCacheJob ? nextCacheJob : nil
                    if queue.isEmpty, cacheJob == nil {
                        finishCacheRun()
                        break
                    }
                    let cacheID = cache?.id
                    let job = cacheJob.map { Job(threadID: $0.threadID, mode: .earlier, opened: false) } ?? queue.removeFirst()
                    let previousOldest = saved.coverage[job.threadID]?.oldest
                    current = job
                    currentIsCacheJob = cacheJob != nil
                    currentStarted = Date()
                    currentStopped = false
                    currentIsFirstRead = job.mode == .latest && previousOldest == nil
                    stage = .startingWebApp
                    stateChanged(job.threadID)
                    let result: (Outcome, String)
                    if cacheJob != nil {
                        let usingSafari = isSafariCacheRunning
                        if usingSafari { safariQueueOwnsWindow = true }
                        let task = Task {
                            if usingSafari {
                                let chat = ChatStore.shared.conversation(job.threadID)
                                let needsSafari = chat?.isEncrypted == true && chat?.isGroup == false && chat?.isRequest == false
                                var safariResult: (Outcome, String)?
                                if needsSafari, !saved.reachedStart.contains(job.threadID) {
                                    safariResult = await cacheSafariHistory(threadID: job.threadID, cacheID: cacheID,
                                                                            generation: generation, safari: safari)
                                    if let safariResult, case .paused = safariResult.0 { return safariResult }
                                }
                                let serverResult = await cacheServerHistory(threadID: job.threadID, cacheID: cacheID,
                                                                            generation: generation)
                                guard let safariResult else { return serverResult }
                                if case .complete = serverResult.0, case .complete = safariResult.0 {
                                    return (.complete, "\(safariResult.1) \(serverResult.1)")
                                }
                                if case .complete = safariResult.0 {
                                    return (serverResult.0, "\(serverResult.1) \(safariResult.1)")
                                }
                                return (safariResult.0, "\(safariResult.1) \(serverResult.1)")
                            }
                            return await cacheVisibleHistory(threadID: job.threadID, cacheID: cacheID, generation: generation)
                        }
                        cacheImport = task
                        result = await task.value
                        if generation == self.generation { cacheImport = nil }
                    } else {
                        result = await importOnce(job)
                    }
                    guard generation == self.generation else { return }
                    let (outcome, summary) = result
                    current = nil
                    currentIsCacheJob = false
                    if let cacheJob {
                        if cache?.id == cacheID {
                            finishCacheJob(cacheJob, outcome, summary: summary)
                        }
                    } else if currentStopped {
                        // Nothing changes: the chat is read again when it's opened.
                        CoreBridge.shared.log("WebHistoryImporter: \(job.threadID) import stopped")
                    } else {
                        finish(job, outcome, summary: summary)
                    }
                    stateChanged(job.threadID)
                }
            }
            if retainsWebPage { await WebSyncController.shared.withRetainedPage(run) }
            else { await run() }
            await safari.close()
            if generation == self.generation {
                safariQueueOwnsWindow = false
                isRunning = false
                queueTask = nil
                if !queue.isEmpty || isSafariCacheRunning { runQueue() }
            }
        }
    }

    private func pauseSafariCache(reason: String, cacheID: UUID?) {
        guard cache?.id == cacheID, cache?.source == .safari else { return }
        cache?.paused = true
        cache?.pauseReason = reason
        notifyActivity()
    }

    private func finishCacheJob(_ job: CacheJob, _ outcome: Outcome, summary: String) {
        guard var run = cache, run.jobs.first?.threadID == job.threadID else { return }
        run.jobs.removeFirst()
        let result: Record.Result
        if case .notReady = outcome {
            run.consecutivePageFailures = (run.consecutivePageFailures ?? 0) + 1
        } else if case .complete = outcome {
            run.consecutivePageFailures = nil
        }
        switch outcome {
        case .complete:
            run.cached += 1
            result = .done
        case .moreMayCome:
            if !job.triedAgain {
                var retry = job
                retry.triedAgain = true
                run.jobs.append(retry)
                result = .retrying
            } else {
                run.incomplete += 1
                result = .failed
            }
        case .needsRestore:
            // Keep the checkpoint. Resuming after entering the PIN will retry this chat.
            run.paused = true
            run.jobs.insert(job, at: 0)
            needsRestore.insert(job.threadID)
            isRestoreNeeded = true
            result = .needsRestore
        case .failed:
            run.incomplete += 1
            result = .failed
        case .notReady:
            if (run.consecutivePageFailures ?? 0) >= 3 {
                run.paused = true
                run.pauseReason = "Paused after repeated Messenger page failures. Resume to retry."
                run.jobs.insert(job, at: 0)
                result = .failed
            } else if !job.triedAgain {
                var retry = job
                retry.triedAgain = true
                run.jobs.append(retry)
                result = .retrying
            } else {
                run.incomplete += 1
                result = .failed
            }
        case .paused:
            return
        }
        cache = run
        record(threadID: job.threadID, mode: .earlier, result: result, summary: summary)
    }

    private func finishCacheRun() {
        guard let run = cache else { return }
        var status = "Cached \(run.cached) of \(run.total) chats."
        if run.incomplete > 0 { status += " \(run.incomplete) could not be fully cached." }
        if !run.reachedListEnd { status += " Some encrypted chats could not be matched to Messenger history." }
        cacheResult = ActivityItem(threadID: nil, section: .done,
                                   kind: run.incomplete == 0 && run.reachedListEnd ? .done : .failed,
                                   title: "All chat histories",
                                   status: status, progress: nil, date: Date(),
                                   duration: nil, name: "All Chats")
        cache = nil
        notifyActivity()
    }

    private enum Outcome {
        /// Everything asked for is imported.
        case complete
        /// The web app may still be downloading older messages: import it again later.
        case moreMayCome
        /// The web app doesn't show the chat's history (it isn't restored with the PIN).
        case needsRestore
        /// Something went wrong; it's tried again when the chat is opened.
        case failed
        /// Messenger did not load the intended chat or show its history.
        case notReady
        /// The queued batch was paused before it opened a page.
        case paused
    }

    /// The page showed no messages, or placeholders instead of them. Right after it loads, the
    /// web app can still be decrypting (and shows its "couldn't restore" placeholder meanwhile),
    /// so once restored here, the chat is read again a few times before the PIN is asked for.
    private func notRestoredOutcome(_ threadID: String) -> Outcome {
        if isRestoring { return .moreMayCome }
        if restoredAt != nil, tries[threadID, default: 0] + 1 < Self.maxTries { return .moreMayCome }
        return .needsRestore
    }

    private func finish(_ job: Job, _ outcome: Outcome, summary: String) {
        let threadID = job.threadID
        let result: Record.Result
        switch outcome {
        case .complete:
            needsRestore.remove(threadID)
            isRestoreNeeded = false
            tries[threadID] = nil
            // Nothing imported yet (an empty chat): opening it reads it again.
            if saved.coverage[threadID] != nil {
                done.insert(threadID)
            }
            result = .done
        case .needsRestore:
            needsRestore.insert(threadID)
            isRestoreNeeded = true
            result = .needsRestore
        case .moreMayCome:
            needsRestore.remove(threadID)
            isRestoreNeeded = false
            let tried = tries[threadID, default: 0] + 1
            tries[threadID] = tried
            if tried < Self.maxTries {
                retryLater(threadID)
                result = .retrying
            } else {
                done.insert(threadID)
                result = .done
            }
        case .failed, .notReady:
            result = .failed
        case .paused:
            return
        }
        record(threadID: threadID, mode: job.mode, result: result, summary: summary)
    }

    private func record(threadID: String, mode: Mode, result: Record.Result, summary: String) {
        log.insert(Record(threadID: threadID, mode: mode, started: currentStarted, ended: Date(), result: result, summary: summary), at: 0)
        if log.count > 100 { log.removeLast() }
    }

    /// Imports the chat again at `date` (by default after `retryDelay`).
    private func retryLater(_ threadID: String, at date: Date? = nil) {
        let date = date ?? Date().addingTimeInterval(Self.retryDelay)
        retryAt[threadID] = date
        let generation = self.generation
        Task {
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            // Opened meanwhile (imported then), or logged out.
            guard generation == self.generation, retryAt[threadID] == date else { return }
            retryAt[threadID] = nil
            if !queue.contains(where: { $0.threadID == threadID }) {
                queue.append(Job(threadID: threadID, mode: .latest, opened: false))
            }
            stateChanged(threadID)
            runQueue()
        }
    }

    private func setStage(_ stage: Stage) {
        self.stage = stage
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }

    /// Visits a chat through the core and stores every server page without retaining all chats in
    /// the UI's in-memory message arrays. Encrypted direct-chat web history is imported first.
    private func cacheServerHistory(threadID: String, cacheID: UUID?, generation: Int) async -> (Outcome, String) {
        guard let accountID = ChatStore.shared.account?.id else { return (.paused, "Cache paused.") }
        func stillCaching() -> Bool {
            !Task.isCancelled && generation == self.generation && ChatStore.shared.account?.id == accountID
                && cache?.id == cacheID && cacheState == .running
        }
        guard stillCaching() else { return (.paused, "Cache paused.") }
        if (saved.serverReachedStart ?? []).contains(threadID) {
            return (.complete, "Server history is already cached.")
        }

        struct ListParams: Encodable {
            let threadID: String
            let before: Int64? = nil
            let limit = 50
            let noServer = false
        }
        struct ThreadParams: Encodable { let threadID: String }

        do {
            setStage(.openingChat)
            // This is the same initial history request Hermes makes when opening a chat.
            // Keep the returned page transient so a large batch doesn't grow UI memory.
            _ = try await CoreBridge.shared.call("messages.list", ListParams(threadID: threadID), as: MessagesPage.self)
            guard stillCaching() else { return (.paused, "Cache paused.") }

            var page = 0
            var totalFetched = 0
            var consecutiveEmptyPages = 0
            while stillCaching() {
                page += 1
                setStage(.serverHistory(page: page, messages: totalFetched))
                let result = try await CoreBridge.shared.call("messages.fetchOlder", ThreadParams(threadID: threadID),
                                                              as: FetchOlderResult.self)
                guard stillCaching() else { return (.paused, "Cache paused.") }
                totalFetched += result.fetched
                if !result.hasMore {
                    var complete = saved.serverReachedStart ?? []
                    complete.insert(threadID)
                    saved.serverReachedStart = complete
                    return (.complete, "Reached the start of available history (\(totalFetched) older messages fetched).")
                }
                if result.fetched == 0 {
                    consecutiveEmptyPages += 1
                    if consecutiveEmptyPages >= 2 {
                        // HasMoreBefore can remain true even when Messenger repeats an empty
                        // page for legacy, non-encrypted history. Two consecutive no-progress
                        // responses finish this pass without claiming the server start; a later
                        // cache run or an opened chat can try the cursor again.
                        return (.complete,
                                "Messenger returned no new older messages on two attempts (\(totalFetched) older messages fetched). Existing history is kept, and this chat can be retried later.")
                    }
                } else {
                    consecutiveEmptyPages = 0
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            return (.paused, "Cache paused.")
        } catch {
            guard stillCaching() else { return (.paused, "Cache paused.") }
            CoreBridge.shared.log("WebHistoryImporter: server history failed for \(threadID): \(error.localizedDescription)")
            return (.notReady, error.localizedDescription)
        }
    }

    private func cacheSafariHistory(threadID: String, cacheID: UUID?, generation: Int,
                                   safari: SafariCacheSession) async -> (Outcome, String) {
        guard let accountID = ChatStore.shared.account?.id else { return (.paused, "Cache paused.") }
        func stillCaching() -> Bool {
            !Task.isCancelled && generation == self.generation && ChatStore.shared.account?.id == accountID
                && cache?.id == cacheID && isSafariCacheRunning
        }
        guard stillCaching() else { return (.paused, "Cache paused.") }
        do {
            guard let path = await ChatStore.shared.webPath(for: threadID), path.hasPrefix("/messages/e2ee/t/"),
                  let webID = path.split(separator: "/").last.map(String.init) else {
                return (.failed, "Hermes couldn’t find a verified Messenger route for this chat.")
            }
            guard stillCaching() else { throw CancellationError() }
            func readHistory() async throws -> SafariHistoryImporter.Report {
                let tab = try await safari.open(path: path, accountID: accountID)
                return try await SafariHistoryImporter.cache(path: path, webID: webID, accountID: accountID,
                                                              expectedThreadID: threadID, tab: tab, isCurrent: stillCaching) {
                    if stillCaching() { self.setStage(.safari($0)) }
                }
            }
            setStage(.safari("Opening the chat in Safari…"))
            var report: SafariHistoryImporter.Report
            do {
                report = try await readHistory()
            } catch let failure as SafariJavaScript.Failure {
                guard case .chat = failure else { throw failure }
                CoreBridge.shared.log("WebHistoryImporter: Safari lost the route for an encrypted chat; reopening its cache tab")
                _ = try await safari.restart(path: path, accountID: accountID)
                guard stillCaching() else { throw CancellationError() }
                report = try await readHistory()
            }
            guard stillCaching() else { throw CancellationError() }
            if case .wrongChat = report.completion {
                CoreBridge.shared.log("WebHistoryImporter: Safari showed a different encrypted chat; reopening its cache tab")
                _ = try await safari.restart(path: path, accountID: accountID)
                guard stillCaching() else { throw CancellationError() }
                report = try await readHistory()
            }
            guard stillCaching() else { throw CancellationError() }
            switch report.completion {
            case .complete:
                if let oldest = report.oldest {
                    struct Params: Encodable { let threadID: String }
                    struct Oldest: Decodable { let timestamp: Int64 }
                    let stored = try await CoreBridge.shared.call("web.oldestEncrypted", Params(threadID: threadID), as: Oldest.self)
                    guard stillCaching() else { throw CancellationError() }
                    if stored.timestamp > 0, stored.timestamp < oldest - 5000 {
                        return (.moreMayCome, "Safari stopped above older messages already saved in Hermes.")
                    }
                    saved.coverage[threadID] = Coverage(oldest: oldest, newest: report.newest)
                }
                markReachedStart(threadID)
                return (.complete, report.summary)
            case .incomplete:
                guard let safariOldest = report.oldest else {
                    return (.moreMayCome, report.summary)
                }
                struct Params: Encodable { let threadID: String }
                struct Oldest: Decodable { let timestamp: Int64 }
                let stored = try await CoreBridge.shared.call(
                    "web.oldestEncrypted", Params(threadID: threadID), as: Oldest.self
                )
                guard stillCaching() else { throw CancellationError() }

                // A fresh Cache All pass deliberately revisits every chat. Preserve a prior
                // verified completion when Safari stalls above that already-cached boundary.
                // The timestamp guard rejects newly exposed history older than the old boundary.
                if (saved.verifiedStart ?? []).contains(threadID),
                   let previousCoverage = saved.coverage[threadID] {
                    let hasSameCachedBoundary = stored.timestamp > 0
                        && stored.timestamp <= previousCoverage.oldest + 5_000
                    let foundNoNewOlderHistory = safariOldest >= previousCoverage.oldest - 5_000
                    if hasSameCachedBoundary && foundNoNewOlderHistory {
                        markReachedStart(threadID)
                        return (.complete,
                                "Hermes already has this chat cached through its previously verified start. \(report.summary)")
                    }
                }

                // Safari can stall after it has read rows that Hermes already imported on an
                // earlier pass. Count that as cached for this run when every readable row was
                // already present and the local encrypted history extends to the stalled edge.
                // Keep reachedStart unset so opening the chat or a later cache pass can retry.
                let hasLocalHistoryAtEdge = stored.timestamp > 0
                    && stored.timestamp <= safariOldest + 5_000
                if report.inserted == 0, report.unrestored == 0, report.sawReadableMessages,
                   hasLocalHistoryAtEdge {
                    return (.complete,
                            "No new encrypted messages were found. Hermes already has encrypted history at or before Safari’s oldest loaded message. Safari stopped paging; the chat can be retried later.")
                }
                return (.moreMayCome, report.summary)
            case .unavailable: return (.failed, report.summary)
            case .needsPIN:
                pauseSafariCache(reason: report.summary, cacheID: cacheID)
                return (.paused, report.summary)
            case .wrongChat:
                // A single moved Safari tab must not stop the entire all-chat pass.
                return (.failed, report.summary)
            }
        } catch {
            guard stillCaching() else { return (.paused, "Cache paused.") }
            if let safariError = error as? SafariJavaScript.Failure {
                switch safariError {
                case .timeout, .snapshot: return (.notReady, error.localizedDescription)
                case .chat:
                    return (.failed, "Safari could not keep this encrypted chat open after reopening its cache tab.")
                default:
                    pauseSafariCache(reason: error.localizedDescription, cacheID: cacheID)
                    return (.paused, error.localizedDescription)
                }
            }
            return (.notReady, error.localizedDescription)
        }
    }

    /// Use the same visible-page parser as Import Visible Messages. Acknowledge each
    /// snapshot in the database before scrolling, without skipping timestamp ranges.
    private func cacheVisibleHistory(threadID: String, cacheID: UUID?, generation: Int) async -> (Outcome, String) {
        let account = ChatStore.shared.account?.id
        let web = WebSyncController.shared
        func stillCaching() -> Bool {
            !Task.isCancelled && generation == self.generation && ChatStore.shared.account?.id == account
                && cache?.id == cacheID && cacheState == .running && !web.restoreIsRequested
        }
        guard stillCaching() else { return (.paused, "Cache paused.") }
        setStage(.waitingForPage)
        do {
            guard let path = await ChatStore.shared.webPath(for: threadID),
                  path.hasPrefix("/messages/e2ee/t/"),
                  let webID = path.split(separator: "/").last.map(String.init),
                  webID.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return (.failed, "The chat isn’t mapped to Messenger web.")
            }
            let conversation = ChatStore.shared.conversation(threadID)
            let startCardName = conversation?.realName ?? conversation?.name
            CoreBridge.shared.log("WebHistoryImporter: starting automatic visible history")
            return try await web.withExclusiveAccess(parks: false, foregroundCache: true, shouldStart: stillCaching) {
                setStage(.openingChat)
                try await web.navigate(toPath: path, fresh: true)
                guard let page = web.liveWebView, stillCaching() else { throw CancellationError() }
                setStage(.finding)
                let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                func sameChat() -> Bool {
                    guard let url = page.url, url.scheme == "https",
                          url.host == "www.facebook.com" || url.host == "facebook.com" else { return false }
                    return url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == trimmedPath
                }
                var recentIDs: [String] = []
                var advance = false
                var missing = 0
                var stationary = 0
                var quietEdge = 0
                var previous: Viewport?
                var moved = false
                var observed = 0
                var readable = 0
                var inserted = 0
                var locked = 0
                var lastNewMessage = ContinuousClock.now
                var pulseWhileLoading = false
                var lastReloadOldest = Int64.max
                var reloads = 0
                var oldest = Int64.max
                var passOldest = Int64.max
                var newest: Int64 = 0
                @MainActor func retryAtOldestEdge() async throws -> Bool {
                    guard oldest < lastReloadOldest else { return false }
                    lastReloadOldest = oldest
                    reloads += 1
                    CoreBridge.shared.log("WebHistoryImporter: refreshing a stalled Messenger chat (attempt \(reloads))")
                    try await web.navigate(toPath: path, fresh: true)
                    advance = false
                    previous = nil
                    missing = 0
                    stationary = 0
                    quietEdge = 0
                    if locked > 0 { recentIDs.removeAll() }
                    locked = 0
                    pulseWhileLoading = false
                    lastNewMessage = .now
                    passOldest = .max
                    return true
                }
                while stillCaching(), page === web.liveWebView {
                    let retryLoader = advance && previous?.atEdge == true && previous?.loading == true
                        && !pulseWhileLoading && ContinuousClock.now - lastNewMessage >= .seconds(8)
                    pulseWhileLoading = pulseWhileLoading || retryLoader
                    let script = Self.visibleSnapshotScript(userID: threadID, path: path, excluding: recentIDs,
                                                           stepOlder: advance, retryLoader: retryLoader, startCardName: startCardName)
                    let deadline = Date().addingTimeInterval(8)
                    let value = try await web.runJavaScript(script) { !stillCaching() || Date() >= deadline }
                    guard let json = value as? String else { return (.notReady, "Messenger returned an unreadable history snapshot.") }
                    let result = try await Task.detached(priority: .utility) {
                        try JSONDecoder().decode(Result.self, from: Data(json.utf8))
                    }.value
                    guard stillCaching(), page === web.liveWebView else { throw CancellationError() }
                    if result.needsPIN == true { return (.needsRestore, "Messenger web is asking to unlock this history.") }
                    guard result.stopped != true else { return (.notReady, "Messenger changed chats during import.") }
                    guard sameChat(), let viewport = result.viewport, viewport.matched > 0 || viewport.startCard else {
                        missing += 1
                        if missing >= 15 { return (.notReady, result.error ?? "Messenger web didn’t show this chat’s message list.") }
                        try await Task.sleep(for: .milliseconds(400))
                        continue
                    }
                    missing = 0
                    if viewport.oldest > 0 { oldest = min(oldest, viewport.oldest) }
                    if viewport.oldest > 0, viewport.oldest < passOldest {
                        passOldest = viewport.oldest
                        lastNewMessage = .now
                    }
                    newest = max(newest, viewport.newest)
                    let messages = result.messages.filter(Self.hasReadableContent)
                    readable += messages.count
                    if !messages.isEmpty {
                        lastNewMessage = .now
                        pulseWhileLoading = false
                        struct Params: Encodable {
                            let threadID: String
                            let webID: String
                            let messages: [Message]
                            let preserveReadState = true
                        }
                        struct ImportResult: Decodable { let imported: Int; let unrestored: Int }
                        let committed = try await CoreBridge.shared.call(
                            "web.importMessages", Params(threadID: threadID, webID: webID, messages: messages), as: ImportResult.self
                        )
                        inserted += committed.imported
                        locked += committed.unrestored
                    }
                    guard stillCaching(), page === web.liveWebView, sameChat() else { throw CancellationError() }
                    // Bound the overlapping viewport cache. The database also deduplicates rows
                    // across retries and app launches.
                    // Leave unreadable rows eligible for an overlapping viewport after they render.
                    let captured = viewport.remaining > result.messages.count ? result.messages : messages
                    recentIDs = Array((recentIDs + captured.map(\.domID)).suffix(512))
                    observed += messages.count
                    setStage(.scrollingBack(mode: .earlier, hasCoverage: false, fresh: observed, older: observed, skipped: 0))
                    let changed = previous.map {
                        $0.position != viewport.position || $0.extent != viewport.extent || $0.oldest != viewport.oldest
                    } ?? true
                    moved = moved || (previous != nil && changed)
                    let exhaustedViewport = viewport.remaining <= result.messages.count
                    let confirmedStart = viewport.startCard && exhaustedViewport && !viewport.loading
                    quietEdge = viewport.atEdge && exhaustedViewport && !viewport.loading && !changed ? quietEdge + 1 : 0
                    stationary = !changed && exhaustedViewport && messages.isEmpty ? stationary + 1 : 0
                    if confirmedStart || quietEdge >= 7 {
                        if !confirmedStart, viewport.extent > 0, try await retryAtOldestEdge() { continue }
                        if locked > 0 {
                            return (.moreMayCome, "Saved \(inserted) new messages. Messenger hasn’t unlocked some rows yet.")
                        }
                        guard readable > 0 else {
                            return (.notReady, "Messenger web did not show readable messages in this chat.")
                        }
                        struct Params: Encodable { let threadID: String }
                        struct Oldest: Decodable { let timestamp: Int64 }
                        let stored = try await CoreBridge.shared.call("web.oldestEncrypted", Params(threadID: threadID), as: Oldest.self)
                        guard stillCaching(), page === web.liveWebView, sameChat() else { throw CancellationError() }
                        guard oldest < .max, confirmedStart || moved || viewport.extent == 0,
                              stored.timestamp == 0 || stored.timestamp >= oldest - 5000 else {
                            return (.failed, "Saved \(inserted) new messages. Messenger didn’t expose the previously cached start of this chat.")
                        }
                        saved.coverage[threadID] = Coverage(oldest: oldest, newest: newest)
                        markReachedStart(threadID)
                        needsRestore.remove(threadID)
                        isRestoreNeeded = !needsRestore.isEmpty
                        let edge = confirmedStart ? "the conversation start card" : "a quiet edge"
                        CoreBridge.shared.log("WebHistoryImporter: automatic visible history reached \(edge), observed=\(observed) inserted=\(inserted)")
                        if confirmedStart { return (.complete, "Reached the start of the chat. Saved \(inserted) new messages.") }
                        return (.complete, "Saved \(inserted) new messages from Messenger’s available history.")
                    }
                    if stationary >= 15 || ContinuousClock.now - lastNewMessage >= .seconds(45) {
                        if try await retryAtOldestEdge() { continue }
                        CoreBridge.shared.log("WebHistoryImporter: automatic visible history stopped advancing, atEdge=\(viewport.atEdge) loading=\(viewport.loading)")
                        return (.moreMayCome, "Saved \(inserted) new messages before Messenger stopped loading older history.")
                    }
                    previous = viewport
                    advance = exhaustedViewport
                }
                return (.paused, "Cache paused.")
            }
        } catch {
            if !stillCaching() { return (.paused, "Cache paused.") }
            CoreBridge.shared.log("WebHistoryImporter: automatic visible history interrupted: \(error.localizedDescription)")
            return (.notReady, error.localizedDescription)
        }
    }

    /// Reads the chat from the web app and stores what's new; also says what it found.
    private func importOnce(_ job: Job) async -> (Outcome, String) {
        let threadID = job.threadID
        let account = ChatStore.shared.account?.id
        let generation = self.generation
        func currentAccount() -> Bool {
            generation == self.generation && ChatStore.shared.account?.id == account
        }
        do {
            struct Params: Encodable { let threadID: String }
            struct PathResult: Decodable { let path: String }
            let params = Params(threadID: threadID)
            var path = try await CoreBridge.shared.call("web.threadPath", params, as: PathResult.self).path
            guard generation == self.generation, !currentStopped else { throw CancellationError() }
            if path.isEmpty {
                // A newly opened chat may not have a saved web ID. Discover it on demand.
                await WebChatImporter.shared.runOnce()
                path = try await CoreBridge.shared.call("web.threadPath", params, as: PathResult.self).path
            }
            guard generation == self.generation, !currentStopped else { throw CancellationError() }
            guard !path.isEmpty else {
                CoreBridge.shared.log("WebHistoryImporter: no web chat known for \(threadID)")
                return (.needsRestore, "The chat isn't mapped to Messenger web.")
            }
            let web = WebSyncController.shared
            let coverage = saved.coverage[threadID]
            CoreBridge.shared.log("WebHistoryImporter: \(threadID) → \(path), reading \(job.mode.rawValue)")
            setStage(.waitingForPage)
            let batch = job.opened ? Self.batchSize : Self.backgroundBatchSize
            let script = Self.collectScript(userID: threadID, path: path, mode: job.mode, batch: batch, coverage: coverage)
            let json = try await web.withExclusiveAccess(prioritizing: job.opened, shouldStart: {
                currentAccount() && !self.currentStopped
            }) {
                // Closed while it waited for the page.
                guard !currentStopped else { throw CancellationError() }
                setStage(.openingChat)
                try await web.navigate(toPath: path, fresh: true)
                setStage(.finding)
                // The collect script reports where it is in window.__mmImport.
                var lastProgress: Progress?
                var lastChange = Date()
                let poll = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled else { return }
                        guard let progress = try? await web.evaluate("return JSON.stringify(window.__mmImport || {})", as: Progress.self),
                              !Task.isCancelled else { continue }
                        if progress != lastProgress {
                            lastProgress = progress
                            lastChange = Date()
                        }
                        apply(progress, mode: job.mode, hasCoverage: coverage != nil)
                    }
                }
                defer { poll.cancel() }
                do {
                    // No progress for a while: the script is stuck (or its page was replaced).
                    let value = try await web.runJavaScript(script) {
                        self.currentStopped || Date().timeIntervalSince(lastChange) > Self.stallTimeout
                    }
                    guard let json = value as? String else { throw CoreBridge.CoreError(message: "Script returned no JSON") }
                    return json
                } catch {
                    if generation == self.generation { await web.reloadPage() }
                    throw error
                }
            }
            guard generation == self.generation, !currentStopped else { throw CancellationError() }
            let result = try await Task.detached(priority: .userInitiated) {
                try JSONDecoder().decode(Result.self, from: Data(json.utf8))
            }.value
            try Task.checkCancellation()
            if let error = result.error {
                CoreBridge.shared.log("WebHistoryImporter: \(threadID): \(error)")
                return (.notReady, error)
            }
            if result.stopped == true { return (.notReady, "Messenger changed chats before the batch could be read.") }
            if job.mode == .earlier, let paging = result.paging {
                CoreBridge.shared.log("WebHistoryImporter: older paging layout=\(paging.layout) extent=\(paging.extent)"
                    + " steps=\(paging.steps) moved=\(paging.moved) edge=\(paging.atEdge)"
                    + " initial=\(paging.initialRows) covered=\(paging.coveredRows) older=\(paging.olderRows)")
            }
            let readable = result.messages.contains(where: Self.hasReadableContent)
            if !readable, !result.messages.isEmpty, result.touchedCoverage != true {
                return (.notReady, "Messenger web only rendered rows without readable messages.")
            }
            // Logged out (or in as someone else) while the page was read.
            guard currentAccount() else { return (.failed, "Logged out while the chat was read.") }
            // Stopped part way: what was read is incomplete, so none of it is kept.
            guard !currentStopped else { return (.failed, "Stopped: the chat was closed.") }
            setStage(.saving(result.messages.count))
            struct ImportParams: Encodable { let threadID: String; let messages: [Message] }
            struct ImportResult: Decodable { let imported: Int; let unrestored: Int }
            let imported = try await CoreBridge.shared.call(
                "web.importMessages", ImportParams(threadID: threadID, messages: result.messages),
                as: ImportResult.self
            )
            guard currentAccount() else { return (.failed, "Logged out while the chat was saved.") }
            CoreBridge.shared.log("WebHistoryImporter: \(threadID): collected \(result.messages.count), imported \(imported.imported), not restored \(imported.unrestored)")
            if let reacted = result.reacted, !reacted.isEmpty {
                struct ReactedParams: Encodable { let threadID: String; let reacted: [Reacted] }
                try await CoreBridge.shared.call("web.importReactions", ReactedParams(threadID: threadID, reacted: reacted))
            }
            guard currentAccount() else { return (.failed, "Logged out while the chat was saved.") }
            // The core emits each stored message as an event, so open chats update by themselves.

            if imported.unrestored > 0 {
                let summary = "\(imported.unrestored) message\(imported.unrestored == 1 ? " isn't" : "s aren't") restored on Messenger web yet."
                // Real messages next to the placeholders: the chat is restored, and the web app
                // can't decrypt those (or not yet). It's read again a few times (finish caps the
                // tries), but the PIN isn't asked for.
                if imported.unrestored < result.messages.count {
                    return (.moreMayCome, summary)
                }
                return (notRestoredOutcome(threadID), summary)
            }
            // Loading older messages can stall on the page and look like the chat's start; it
            // isn't if an older encrypted message is stored (the page shows all of those). Stored
            // times are whole seconds and the page's come from message IDs, so the same message
            // can differ by up to a few seconds.
            // A short first read can be just the newest row while older history is loading.
            let hasHistoryEvidence = result.touchedCoverage == true || result.messages.filter(Self.hasReadableContent).count > 1
            var reachedStart = result.reachedStart == true && hasHistoryEvidence
            if reachedStart {
                struct Oldest: Decodable { let timestamp: Int64 }
                let oldestStored = try await CoreBridge.shared.call("web.oldestEncrypted", Params(threadID: threadID), as: Oldest.self).timestamp
                guard currentAccount() else { return (.failed, "Logged out while the chat was saved.") }
                let oldestRead = result.messages.compactMap { Self.timestamp(ofDOMID: $0.domID) }.min() ?? coverage?.oldest ?? .max
                if oldestStored > 0, oldestStored < min(oldestRead, coverage?.oldest ?? .max) - 5000 {
                    CoreBridge.shared.log("WebHistoryImporter: \(threadID): loading stalled, not the chat's start")
                    reachedStart = false
                }
            }
            updateCoverage(threadID, job: job, result: result, reachedStart: reachedStart)
            if job.mode == .earlier, !readable, !reachedStart {
                return (.failed, "Messenger web returned no older messages. Scroll up to retry.")
            }
            let summary = Self.summary(job: job, result: result, reachedStart: reachedStart, imported: imported.imported, hadCoverage: coverage != nil)
            guard job.mode == .latest, isRestoring else { return (.complete, summary) }
            // Nothing new: the web app has all of it now (an empty chat is read again when it's
            // opened, in case its history comes later).
            if imported.imported == 0 { return (.complete, summary) }
            // Nothing older than last time: that's all there is.
            let oldestNow = result.messages.compactMap { Self.timestamp(ofDOMID: $0.domID) }.min()
            defer { oldest[threadID] = oldestNow }
            if let oldestNow, oldestNow == oldest[threadID] { return (.complete, summary) }
            return (.moreMayCome, summary)
        } catch {
            CoreBridge.shared.log("WebHistoryImporter: \(threadID): \(error)")
            return (.failed, error.localizedDescription)
        }
    }

    /// Adds what was read to the chat's imported stretch.
    private func updateCoverage(_ threadID: String, job: Job, result: Result, reachedStart: Bool) {
        let stamps = result.messages.filter(Self.hasReadableContent).compactMap { Self.timestamp(ofDOMID: $0.domID) }
        if let low = stamps.min(), let high = stamps.max() {
            if var coverage = saved.coverage[threadID], job.mode == .earlier || result.overlap == true {
                coverage.oldest = min(coverage.oldest, low)
                coverage.newest = max(coverage.newest, high)
                saved.coverage[threadID] = coverage
            } else {
                // The first import, or a batch of new messages that didn't reach the imported
                // stretch: a gap, so the stretch starts over from here.
                saved.coverage[threadID] = Coverage(oldest: low, newest: high)
                clearReachedStart(threadID)
            }
        }
        if reachedStart {
            markReachedStart(threadID)
        }
    }

    private func markReachedStart(_ threadID: String) {
        saved.reachedStart.insert(threadID)
        var verified = saved.verifiedStart ?? []
        verified.insert(threadID)
        saved.verifiedStart = verified
    }

    private func clearReachedStart(_ threadID: String) {
        saved.reachedStart.remove(threadID)
        var verified = saved.verifiedStart ?? []
        verified.remove(threadID)
        saved.verifiedStart = verified
    }

    nonisolated private static func hasReadableContent(_ message: Message) -> Bool {
        !message.text.isEmpty || !message.images.isEmpty || !message.links.isEmpty
    }

    private static func summary(job: Job, result: Result, reachedStart: Bool, imported: Int, hadCoverage: Bool) -> String {
        let read = result.messages.count
        let plural = { (n: Int, word: String) in "\(n) \(word)\(n == 1 ? "" : "s")" }
        var text: String
        if read == 0 {
            text = job.mode == .earlier ? "No older messages." : "Up to date, nothing new."
        } else if job.mode == .earlier {
            text = "Read \(plural(read, "message")) (\(imported) new)."
        } else if hadCoverage, result.overlap == true {
            text = "Up to date: read \(plural(read, "newer message")) (\(imported) new)."
        } else {
            text = "Read \(plural(read, "message")) (\(imported) new)."
        }
        let readable = result.messages.contains { !$0.text.isEmpty || !$0.images.isEmpty || !$0.links.isEmpty }
        if read > 0, !readable {
            text = "Only Messenger's “end-to-end encrypted” notice, no messages to import."
        }
        if reachedStart {
            text += " Reached the start of the chat."
        } else if result.reachedStart == true {
            text += " Messenger web stopped loading older messages; scroll to the top to try again."
        }
        return text
    }

    /// The collect script's progress report.
    /// Seconds without progress after which reading a chat is given up.
    private static let stallTimeout: TimeInterval = 120

    nonisolated private struct Progress: Decodable, Equatable {
        let phase: String?
        /// Messages read (not imported before).
        let fresh: Int?
        /// Of those, the ones older than the imported stretch.
        let older: Int?
        /// Imported before, scrolled past.
        let skipped: Int?
        let fraction: Double?
        let done: Int?
        let total: Int?
    }

    private func apply(_ progress: Progress, mode: Mode, hasCoverage: Bool) {
        switch progress.phase {
        case "back":
            setStage(.scrollingBack(mode: mode, hasCoverage: hasCoverage, fresh: progress.fresh ?? 0,
                                    older: progress.older ?? 0, skipped: progress.skipped ?? 0))
        case "forward": setStage(.rendering(fraction: progress.fraction ?? 0, read: progress.fresh ?? 0))
        case "pictures": setStage(.pictures(done: progress.done ?? 0, total: progress.total ?? 0))
        default: break
        }
    }

    // MARK: - Activity

    /// Where the running import is.
    private enum Stage {
        case startingWebApp
        case safari(String)
        /// Another reader (the chat list, a chat's theme) is using the page.
        case waitingForPage
        case openingChat
        case serverHistory(page: Int, messages: Int)
        /// Waiting for the chat's messages to show on the page.
        case finding
        case scrollingBack(mode: Mode, hasCoverage: Bool, fresh: Int, older: Int, skipped: Int)
        /// Going through the chat again so every message renders fully.
        case rendering(fraction: Double, read: Int)
        case pictures(done: Int, total: Int)
        case saving(Int)

        var text: String {
            switch self {
            case .startingWebApp: return "Starting Messenger web…"
            case .waitingForPage: return WebChatImporter.shared.isReading
                ? "Waiting for the chat list to be read…"
                : "Waiting for Messenger web to finish another task…"
            case .openingChat: return "Opening chat…"
            case .serverHistory(let page, let messages): return "Loading older messages (page \(page); \(messages) added)…"
            case .safari(let status): return status
            case .finding: return "Waiting for the messages to appear…"
            case .scrollingBack(let mode, let hasCoverage, let fresh, let older, let skipped):
                switch mode {
                case .earlier where older == 0:
                    return "Scrolling past the \(skipped) messages imported before…"
                case .earlier:
                    return "Reading older messages: \(older) of \(WebHistoryImporter.batchSize)"
                case .latest where hasCoverage:
                    return "Scrolling back to the messages imported before: \(fresh) new so far"
                case .latest:
                    return "Scrolling back: \(fresh) of up to \(WebHistoryImporter.batchSize) messages read"
                }
            case .rendering(_, let read): return "Reading \(read) messages in full (pictures, links, reactions)"
            case .pictures(let done, let total): return "Copying pictures: message \(done) of \(total)"
            case .saving(let count): return "Saving \(count) messages…"
            }
        }

        /// How far the whole import is (0…1), roughly: opening the chat, scrolling back (most of
        /// it), reading in full, copying pictures, saving.
        var overall: Double {
            switch self {
            case .startingWebApp, .waitingForPage: return 0.02
            case .openingChat: return 0.05
            case .serverHistory: return 0.12
            case .safari: return 0.08
            case .finding: return 0.08
            case .scrollingBack: return 0.1 + 0.55 * (progress ?? 0)
            case .rendering(let fraction, _): return 0.65 + 0.2 * min(1, fraction)
            case .pictures: return 0.85 + 0.12 * (progress ?? 0)
            case .saving: return 0.98
            }
        }

        /// Nil while it can't be measured.
        var progress: Double? {
            switch self {
            case .scrollingBack(let mode, let hasCoverage, let fresh, let older, _):
                switch mode {
                case .earlier: return older > 0 ? min(1, Double(older) / Double(WebHistoryImporter.batchSize)) : nil
                case .latest: return hasCoverage ? nil : min(1, Double(fresh) / Double(WebHistoryImporter.batchSize))
                }
            case .rendering(let fraction, _): return min(1, fraction)
            case .pictures(let done, let total): return total > 0 ? Double(done) / Double(total) : nil
            default: return nil
            }
        }
    }

    /// A row in the Activity window.
    struct ActivityItem {
        enum Section { case upNext, now, done }
        enum Kind { case running, queued, waiting, done, retrying, needsRestore, failed }
        /// The chat read; nil for work on the whole chat list (see `name`).
        let threadID: String?
        let section: Section
        let kind: Kind
        /// What the import reads ("Newest messages", "Older messages").
        let title: String
        let status: String
        /// For a running import: how far it is (nil: indeterminate).
        let progress: Double?
        /// When it started (running) or ended (done).
        let date: Date?
        /// How long a finished import took.
        let duration: TimeInterval?
        /// The row's name when it isn't about one chat.
        var name: String? = nil
    }

    private static func title(_ mode: Mode) -> String {
        mode == .earlier ? "Older messages" : "Newest messages"
    }

    /// Up next (the queue in order, then the chats waiting to be imported again), the running
    /// import, then the log of finished ones, the latest first.
    var activityItems: [ActivityItem] {
        var items: [ActivityItem] = []
        if let cache {
            let status: String
            if cache.paused, let reason = cache.pauseReason {
                status = reason
            } else if cache.paused, currentIsCacheJob {
                status = "Pausing after the current batch…"
            } else if !cache.discovered {
                status = cache.paused ? "Paused before finishing the chat list."
                    : !ChatStore.shared.isChatListLoaded ? "Waiting for the full chat list to sync…"
                    : cache.source == .safari ? "Finding encrypted chats in Safari…" : "Finding chats on Messenger web…"
            } else {
                let prefix = cache.paused ? "Paused. " : ""
                status = "\(prefix)\(cache.cached) of \(cache.total) chats cached."
                    + (cache.incomplete > 0 ? " \(cache.incomplete) incomplete." : "")
            }
            let completed = cache.cached + cache.incomplete
            items.append(ActivityItem(threadID: nil, section: cache.paused ? .upNext : .now,
                                      kind: cache.paused ? .waiting : .running,
                                      title: "All chat histories",
                                      status: status, progress: cache.total > 0 ? Double(completed) / Double(cache.total) : nil,
                                      date: nil, duration: nil, name: "All Chats"))
        } else if let cacheResult {
            items.append(cacheResult)
        }
        for (index, job) in queue.enumerated() {
            let ahead = index + (current == nil ? 0 : 1)
            let status = ahead == 0 ? "Next" : "Waiting, \(ahead) before it"
            items.append(ActivityItem(threadID: job.threadID, section: .upNext, kind: .queued, title: Self.title(job.mode),
                                      status: status, progress: nil, date: nil, duration: nil))
        }
        for (threadID, date) in retryAt.sorted(by: { $0.value < $1.value }) {
            let seconds = max(0, Int(date.timeIntervalSinceNow.rounded()))
            let status = "Checking again in \(seconds / 60):\(String(format: "%02d", seconds % 60)) (try \(tries[threadID, default: 0] + 1) of \(Self.maxTries)): Messenger web may still be downloading its history."
            items.append(ActivityItem(threadID: threadID, section: .upNext, kind: .waiting, title: Self.title(.latest),
                                      status: status, progress: nil, date: nil, duration: nil))
        }
        if let current {
            items.append(ActivityItem(threadID: current.threadID, section: .now, kind: .running, title: Self.title(current.mode),
                                      status: stage.text, progress: stage.progress, date: currentStarted, duration: nil))
        }
        for record in log {
            let kind: ActivityItem.Kind
            var status = record.summary
            switch record.result {
            case .done: kind = .done
            case .retrying: kind = .retrying
            case .needsRestore:
                kind = .needsRestore
                status += " Restore your encrypted chats with your PIN (File › Restore Encrypted Chats…)."
            case .failed:
                kind = .failed
                status += " It's tried again when you open the chat."
            }
            items.append(ActivityItem(threadID: record.threadID, section: .done, kind: kind, title: Self.title(record.mode),
                                      status: status, progress: nil, date: record.ended,
                                      duration: record.ended.timeIntervalSince(record.started)))
        }
        return items
    }

    /// The time of a message from its web ID ("<user>@msgr.<message ID>"): Messenger message IDs
    /// are milliseconds << 22 | random (as in the core's webMessageID).
    /// Nil for elements whose ID isn't a message ID (the time would be decades off).
    private static func timestamp(ofDOMID domID: String) -> Int64? {
        guard let dot = domID.lastIndex(of: "."), let id = UInt64(domID[domID.index(after: dot)...]) else { return nil }
        let timestamp = Int64(id >> 22)
        return timestamp > minTimestamp ? timestamp : nil
    }

    /// 2010 (ms): message times before it come from IDs that aren't message IDs.
    private static let minTimestamp: Int64 = 1_262_304_000_000

    // MARK: - Reading the page

    /// Scrolls the open chat back and returns the messages that aren't imported yet: their ID,
    /// direction, text and inline images (as base64; the page already shows them decrypted).
    /// `latest` stops on reaching the imported stretch (or after a batch), `earlier` scrolls
    /// past it and stops after a batch of older messages. Both stop at the chat's start.
    static func visibleSnapshotScript(userID: String, path: String, excluding ids: [String],
                                      stepOlder: Bool? = nil, retryLoader: Bool = false, startCardName: String? = nil,
                                      inspectTimeline: Bool = false, retryQuietAt: Int64? = nil) -> String {
        let excludes = (try? JSONEncoder().encode(ids)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let name = (try? JSONEncoder().encode(startCardName)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return collectScript(userID: userID, path: path, mode: .latest, batch: 36, coverage: nil,
                             visibleExcludes: excludes, stepOlder: stepOlder.map { $0 ? "true" : "false" } ?? "null",
                             retryLoader: retryLoader, startCardName: name, inspectTimeline: inspectTimeline,
                             retryQuietAt: retryQuietAt.map(String.init) ?? "null")
    }

    private static func collectScript(userID: String, path: String, mode: Mode, batch: Int, coverage: Coverage?,
                                      visibleExcludes: String = "null", stepOlder: String = "null", retryLoader: Bool = false,
                                      startCardName: String = "null", inspectTimeline: Bool = false,
                                      retryQuietAt: String = "null") -> String {
        let webID = path.split(separator: "/").last.map(String.init) ?? userID
        let route = path.hasSuffix("/") ? String(path.dropLast()) : path
        return """
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const MODE = '\(mode.rawValue)', BATCH = \(batch);
        const EXCLUDED = \(visibleExcludes);
        const STEP_OLDER = \(stepOlder);
        const RETRY_LOADER = \(retryLoader);
        const START_CARD_NAME = \(startCardName);
        const INSPECT_TIMELINE = \(inspectTimeline);
        const RETRY_QUIET_AT = \(retryQuietAt);
        const AUTO = STEP_OLDER !== null;
        const SNAPSHOT = EXCLUDED !== null;
        const alreadySaved = new Set(EXCLUDED || []);
        // The imported stretch (message times): messages in it are skipped.
        const COV_FROM = \(coverage?.oldest ?? 0), COV_TO = \(coverage?.newest ?? -1);
        // Message IDs are milliseconds << 22 | random; 0 for IDs that aren't (before 2010).
        const tsOf = domID => {
          try {
            const ts = Number(BigInt(domID.slice(domID.lastIndexOf('.') + 1)) >> 22n);
            return ts > \(minTimestamp) ? ts : 0;
          } catch (e) { return 0; }
        };
        const covered = ts => ts >= COV_FROM && ts <= COV_TO;
        // Read by the app while this runs (the Activity window).
        const progress = p => { if (!SNAPSHOT) window.__mmImport = p; };
        // Set by the app when the chat is closed (WebHistoryImporter.chatLeft): stop early.
        if (!SNAPSHOT) window.__mmImportStop = false;
        const STOPPED = JSON.stringify({ messages: [], stopped: true });
        let log = null;
        const atChat = () => location.pathname.replace(new RegExp('/+$'), '') === '\(route)';
        const stopped = () => (!SNAPSHOT && window.__mmImportStop === true) || (log !== null && (!log.isConnected || !atChat()));
        const messageElements = root => Array.from(root.querySelectorAll('[data-message-id]')).filter(el => {
          const id = el.getAttribute('data-message-id');
          return (id.startsWith('\(userID)@msgr.') || id.startsWith('\(webID)@msgr.')) && tsOf(id) > 0;
        });
        const timelineElements = root => INSPECT_TIMELINE
          ? Array.from(root.querySelectorAll('[data-message-id]')).filter(el => tsOf(el.getAttribute('data-message-id')) > 0)
          : messageElements(root);
        // Resource timing can observe completed main-page requests without intercepting them.
        // Workers, requests still pending, and unavailable HTTP status codes are outside it.
        const restoreProbe = (counts, payloadRows) => {
          if (!INSPECT_TIMELINE) return undefined;
          let requests = 0, requestStatuses = 0, requestErrors = 0;
          const clock = globalThis.performance;
          if (clock?.getEntriesByType) {
            const since = clock.now() - 12000;
            for (const entry of clock.getEntriesByType('resource')) {
              if (!['fetch', 'xmlhttprequest'].includes(entry.initiatorType) || !entry.responseEnd || entry.responseEnd < since) continue;
              requests++;
              if (entry.responseStatus > 0) requestStatuses++;
              if (entry.responseStatus >= 400) requestErrors++;
            }
          }
          return { ready: document.readyState || 'unknown', visibility: document.visibilityState || 'unknown',
                   ...counts, payloadRows, requests, requestStatuses, requestErrors };
        };
        const noMessages = error => {
          const counts = INSPECT_TIMELINE && atChat() ? {
            domRows: document.querySelectorAll('[role="main"] [data-message-id]').length,
            visibleRows: 0, matchingRows: 0, loader: 'unavailable'
          } : null;
          return JSON.stringify({ messages: [], error, restoreDiagnostics: counts ? restoreProbe(counts, 0) : undefined });
        };
        const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
        if ((AUTO || INSPECT_TIMELINE) && document.querySelectorAll('[role="dialog"], [role="alertdialog"]').length > 0) {
          const dialogs = Array.from(document.querySelectorAll('[role="dialog"], [role="alertdialog"]'));
          if (dialogs.some(d => shown(d) && (d.querySelector('input[type="password"],input[autocomplete="one-time-code"],input[inputmode="numeric"]')
              || /\\bPIN\\b/i.test(d.innerText || '')))) return JSON.stringify({ messages: [], needsPIN: true });
        }
        progress({ phase: 'finding' });
        for (let i = 0; i < (SNAPSHOT ? 1 : 32); i++) {
          if (stopped()) return STOPPED;
          if (atChat()) {
            const logs = Array.from(document.querySelectorAll('[role="main"] [role="log"]'));
            const main = Array.from(document.querySelectorAll('[role="main"]'));
            log = [...logs, ...main].find(candidate => timelineElements(candidate).length > 0) || null;
            if (log) break;
          }
          if (!SNAPSHOT) await sleep(400);
        }
        if (!log) {
          if (!atChat()) return noMessages('Messenger web redirected away from the requested chat.');
          if (document.querySelector('[role="main"] [data-message-id]')) {
            return noMessages('Messenger web showed message IDs that do not match this chat.');
          }
          return noMessages('Messenger web did not load this chat’s message list.');
        }
        if (!SNAPSHOT) await sleep(400);
        if (stopped()) return STOPPED;
        const findScroller = () => {
          const rows = timelineElements(log);
          const middle = rows[Math.floor(rows.length / 2)];
          let scrollable = null;
          for (let el = middle?.parentElement || log; el; el = el.parentElement) {
            if (el.clientHeight <= 0 || !/(auto|scroll)/.test(getComputedStyle(el).overflowY)) continue;
            if (rows.length > 1 && el.contains && (!el.contains(rows[0]) || !el.contains(rows[rows.length - 1]))) continue;
            if (el.scrollHeight > el.clientHeight + 2) return el;
            scrollable ??= el;
          }
          return scrollable;
        };
        let scroller = findScroller();
        if (MODE === 'earlier' && (!scroller || scroller.scrollHeight <= scroller.clientHeight)) {
          await sleep(1200);
          if (stopped()) return STOPPED;
          scroller = findScroller();
        }
        const reverse = !!scroller && (scroller.scrollTop < -2 || getComputedStyle(scroller).flexDirection === 'column-reverse');
        const scrollExtent = () => scroller ? Math.max(0, scroller.scrollHeight - scroller.clientHeight) : 0;
        const olderEdge = () => reverse ? -scrollExtent() : 0;
        const newerEdge = () => reverse ? 0 : scrollExtent();
        const atOlderEdge = () => !!scroller && scroller.scrollTop <= olderEdge() + 2;
        const historyPane = scroller || log;
        const inView = el => {
          const view = scroller?.getBoundingClientRect() || { top: 0, bottom: innerHeight };
          const r = el.getBoundingClientRect();
          return r.height > 0 && r.bottom > view.top && r.top < view.bottom;
        };
        const historyLoading = () => {
          const box = historyPane.getBoundingClientRect();
          return historyPane.getAttribute('aria-busy') === 'true' ||
            Array.from(historyPane.querySelectorAll('[role="progressbar"],[aria-busy="true"]')).some(el => {
              const r = el.getBoundingClientRect();
              return r.width > 0 && r.height > 0 && r.bottom > box.top && r.top < box.bottom;
            });
        };
        // Some Messenger layouts draw the top spinner as an animated ring with no ARIA role.
        const restoreLoader = () => {
          const box = historyPane.getBoundingClientRect();
          const visible = (el, r) => {
            const style = getComputedStyle(el);
            return r.width > 0 && r.height > 0 && r.bottom > box.top && r.top < box.bottom &&
              style.visibility !== 'hidden' && style.visibility !== 'collapse' && style.opacity !== '0';
          };
          if (historyPane.getAttribute('aria-busy') === 'true') return 'aria-busy';
          for (const marker of historyPane.querySelectorAll('[role="progressbar"],[aria-busy="true"]')) {
            if (visible(marker, marker.getBoundingClientRect())) {
              return marker.getAttribute?.('aria-busy') === 'true' ? 'aria-busy' : 'progressbar';
            }
          }
          const center = box.left + box.width / 2;
          const limit = Math.min(box.bottom, box.top + 64);
          const animated = el => el.getAnimations?.().some(animation => animation.playState === 'running') ||
            (getComputedStyle(el).animationName || '').split(',').some(name => name.trim() && name.trim() !== 'none');
          const scope = historyPane.parentElement?.parentElement || historyPane.parentElement || historyPane;
          for (const ring of scope.querySelectorAll('svg, [role="status"], div[style]')) {
            const r = ring.getBoundingClientRect();
            if (r.width < 12 || r.width > 64 || r.height < 9 || r.height > 64 || r.width / r.height > 2.1 || r.top < box.top - 3 || r.bottom > limit + 3 ||
                Math.abs(r.left + r.width / 2 - center) > Math.min(28, box.width / 10) || !visible(ring, r) ||
                ring.closest('[data-message-id], [role="toolbar"], [role="banner"], [role="complementary"]')) continue;
            const parts = Array.from(ring.querySelectorAll('circle, path, animate, animateTransform'));
            const border = getComputedStyle(ring);
            const drawsRing = parts.length > 0 || (parseFloat(border.borderTopWidth) > 0 && parseFloat(border.borderRadius) >= r.width / 3);
            if (!drawsRing) continue;
            const parents = [ring.parentElement, ring.parentElement?.parentElement].filter(el => el && el !== historyPane && el !== scope);
            const hasAnimation = animated(ring) || parents.some(animated) ||
              parts.some(el => el.localName?.toLowerCase().startsWith('animate') || animated(el));
            if (hasAnimation) return 'animated-ring';
          }
          return 'none';
        };
        const restoreAtOlderEdge = loader => atOlderEdge() || (!!scroller && loader !== 'none' && scroller.scrollTop <= olderEdge() + 24);
        const normalizeName = value => value.normalize('NFKC').trim().replace(/\\s+/g, ' ');
        const expectedName = START_CARD_NAME ? normalizeName(START_CARD_NAME) : '';
        const atStartCard = () => {
          if (!expectedName || (scroller ? !atOlderEdge() : log.getAttribute('role') !== 'log')) return false;
          // The start card appears inside the timeline, above the first message. The name
          // and avatar in the fixed header and the info pane are visible during loading too.
          const box = historyPane.getBoundingClientRect();
          const center = box.left + box.width / 2;
          let before = box.bottom;
          for (const row of historyPane.querySelectorAll('[data-message-id]')) {
            const r = row.getBoundingClientRect();
            if (r.width > 0 && r.height > 0 && r.bottom > box.top) before = Math.min(before, r.top);
          }
          const centeredAboveMessages = r => r.width > 0 && r.height > 0 && r.top >= box.top - 2 &&
            r.bottom <= before + 2 && Math.abs(r.left + r.width / 2 - center) <= 32;
          const eligible = el => {
            if (el.closest('[data-message-id], [role="toolbar"], [role="banner"], [role="complementary"]')) return false;
            for (let ancestor = el; ancestor && ancestor !== historyPane; ancestor = ancestor.parentElement) {
              if (/^(fixed|sticky)$/.test(getComputedStyle(ancestor).position)) return false;
            }
            return centeredAboveMessages(el.getBoundingClientRect());
          };
          const names = Array.from(historyPane.querySelectorAll('[dir="auto"], [role="heading"], h1, h2, h3, h4, h5, h6'))
            .filter(el => normalizeName(el.innerText || el.textContent || '') === expectedName && eligible(el));
          if (!names.length) return false;
          return Array.from(historyPane.querySelectorAll('img, svg[role="img"], svg:has(image), [role="img"]')).some(avatar => {
            if (!eligible(avatar)) return false;
            const r = avatar.getBoundingClientRect();
            return r.width >= 48 && r.width <= 112 && Math.abs(r.width - r.height) <= 6 && names.some(name => {
              const gap = name.getBoundingClientRect().top - r.bottom;
              if (gap < -2 || gap > 48) return false;
              for (let card = avatar.parentElement; card && card !== historyPane; card = card.parentElement) {
                if (card.contains(name)) return !card.querySelector('[data-message-id]');
              }
              return false;
            });
          });
        };
        let retryPulsed = false;
        if (AUTO && STEP_OLDER) {
          const loader = INSPECT_TIMELINE ? restoreLoader() : 'none';
          const atEdge = INSPECT_TIMELINE ? restoreAtOlderEdge(loader) : atOlderEdge();
          const sameOldest = RETRY_QUIET_AT === null || Math.min(...timelineElements(log).filter(inView)
            .map(row => tsOf(row.getAttribute('data-message-id')))) === RETRY_QUIET_AT;
          if (scroller && !atOlderEdge() && !(INSPECT_TIMELINE && RETRY_LOADER)) {
            scroller.scrollTop = Math.max(olderEdge(), scroller.scrollTop - Math.max(1, scroller.clientHeight * 0.75));
            await sleep(300);
          } else if (!INSPECT_TIMELINE || (RETRY_LOADER && atEdge && sameOldest && (loader !== 'none' || RETRY_QUIET_AT !== null))) {
            // Move beyond the lazy loader's trigger area, then return to the oldest edge.
            // Leave a request already in flight undisturbed.
            if (scroller && scrollExtent() > 8 && !atStartCard() && (RETRY_LOADER || !historyLoading())) {
              scroller.scrollTop = Math.min(newerEdge(), olderEdge() + Math.max(96, scroller.clientHeight * 0.65));
              const pulsePosition = scroller.scrollTop;
              await sleep(250);
              if (stopped()) return STOPPED;
              // Safari may move the anchor when the next page arrives. In that case leave
              // its position alone and let the caller save the newly visible rows.
              if (!INSPECT_TIMELINE || Math.abs(scroller.scrollTop - pulsePosition) <= 2) {
                scroller.scrollTop = olderEdge();
                retryPulsed = true;
              }
            }
            await sleep(1200);
          }
          if (stopped()) return STOPPED;
        }
        // Pictures are read as soon as they're seen: blob: URLs can be revoked once a message
        // scrolls out of the (virtualized) list.
        const toBase64 = async src => {
          // data: URLs already hold the picture (and Facebook's content security policy blocks
          // fetching them).
          const comma = src.indexOf(',');
          if (src.startsWith('data:') && comma > 0 && src.slice(0, comma).endsWith(';base64')) {
            const data = src.slice(comma + 1);
            return { data, size: Math.floor(data.length * 3 / 4) };
          }
          const bytes = new Uint8Array(await (await fetch(src)).arrayBuffer());
          let bin = '';
          for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          return { data: btoa(bin), size: bytes.length };
        };
        let snapshotBytes = 0;
        const encode = async img => {
          try {
            if (SNAPSHOT && !img.src.startsWith('data:') && !img.src.startsWith('blob:')) return null;
            const { data, size } = await toBase64(img.src);
            if (SNAPSHOT) {
              if (snapshotBytes + size > 16 * 1024 * 1024) return null;
              snapshotBytes += size;
            }
            const mimeType = img.src.startsWith('data:') ? img.src.slice(5, img.src.indexOf(';')) : 'image/jpeg';
            let { width, height } = img;
            // Facebook's pictures (link cards) aren't loaded in the page (WebSyncController's
            // rules): their size is the downloaded picture's.
            if (!width || !height) {
              const probe = new Image();
              probe.src = `data:${mimeType};base64,${data}`;
              await probe.decode();
              width = probe.naturalWidth;
              height = probe.naturalHeight;
            }
            return size < 15 * 1024 * 1024 ? { data, mimeType, width, height } : null;
          } catch (e) { return null; }
        };
        // Text with emoji, which the page draws as <img alt="😆">.
        const textOf = node => {
          let s = '';
          for (const n of node.childNodes) {
            if (n.nodeType === Node.TEXT_NODE) s += n.nodeValue;
            else if (n.nodeName === 'IMG') s += n.getAttribute('alt') || '';
            else if (n.nodeName === 'BR') s += '\\n';
            else s += textOf(n);
          }
          return s;
        };
        const isPicture = i => {
          const r = i.getBoundingClientRect();
          return r.width >= 60 && r.height >= 60 && !i.closest('[role="toolbar"]');
        };

        // Reactions: a button labelled "<count> <emoji> …" with the emoji as images.
        const reactionsOf = el => {
          const reactions = [];
          for (const button of el.querySelectorAll('[role="button"][aria-label]')) {
            const count = parseInt(button.getAttribute('aria-label'), 10);
            if (!(count > 0) || button.closest('[role="toolbar"]')) continue;
            const emojis = Array.from(button.querySelectorAll('img[alt]')).map(i => i.getAttribute('alt')).filter(Boolean);
            if (emojis.length) reactions.push({ emojis, count });
          }
          return reactions;
        };
        // Which side the message hugs: all its bubbles and pictures together, since an album
        // staggers its photos left and right (one photo's center can be on the wrong side).
        const isFromMe = (el, logRect) => {
          let left = Infinity, right = -Infinity;
          for (const part of [...el.querySelectorAll('div[dir="auto"]'), ...el.querySelectorAll('img')]) {
            const r = part.getBoundingClientRect();
            if (r.width < 20 || part.closest('[role="toolbar"]')) continue;
            left = Math.min(left, r.left);
            right = Math.max(right, r.right);
          }
          return left === Infinity
            ? (r => r.width > 0 && (r.left + r.width / 2) > logRect.left + logRect.width / 2)(el.getBoundingClientRect())
            : (logRect.right - right) < (left - logRect.left);
        };

        const seen = new Map();
        const skipped = new Set();
        // Messages imported before that show reactions: they may have come while the app was
        // offline (the live connection doesn't deliver those later).
        const reacted = new Map();
        let oldestTs = Infinity;
        let viewport = null;
        let observedDOMIDs = null;
        let restoreCounts = null;
        const richness = m => m.text.length + 1000 * (m.images.length + m.links.length) + 10 * m.reactions.length;
        const collect = () => {
          const logRect = log.getBoundingClientRect();
          let rows = messageElements(log);
          if (SNAPSHOT) {
            rows = rows.filter(inView);
            const pending = rows.filter(el => !alreadySaved.has(el.getAttribute('data-message-id')));
            if (AUTO || INSPECT_TIMELINE) {
              const timeline = INSPECT_TIMELINE ? timelineElements(log).filter(inView) : rows;
              const times = timeline.map(el => tsOf(el.getAttribute('data-message-id')));
              const loader = INSPECT_TIMELINE ? restoreLoader() : 'none';
              if (INSPECT_TIMELINE) {
                restoreCounts = { domRows: log.querySelectorAll('[data-message-id]').length,
                                  visibleRows: timeline.length, matchingRows: rows.length, loader };
              }
              if (INSPECT_TIMELINE && !'\(userID)') {
                const ids = timelineElements(log).map(el => el.getAttribute('data-message-id'))
                  .filter(id => /^[0-9]+@msgr[.][0-9]+$/.test(id));
                observedDOMIDs = Array.from(new Set(ids)).slice(0, 24);
              }
              viewport = { position: Math.round(scroller?.scrollTop ?? 0), extent: Math.round(scrollExtent()),
                           oldest: times.length ? Math.min(...times) : 0, newest: times.length ? Math.max(...times) : 0,
                           matched: timeline.length, remaining: pending.length, atEdge: INSPECT_TIMELINE ? restoreAtOlderEdge(loader) : !scroller || atOlderEdge(),
                           loading: INSPECT_TIMELINE ? loader !== 'none' : historyLoading(), startCard: atStartCard() };
            }
            // The unbound restore window can inspect and recover scrolling without reading payloads.
            rows = INSPECT_TIMELINE && !'\(userID)' ? [] : pending.slice(0, BATCH);
          }
          for (const el of rows) {
            const domID = el.getAttribute('data-message-id');
            const ts = tsOf(domID);
            if (ts > 0) oldestTs = Math.min(oldestTs, ts);
            if (covered(ts)) {
              skipped.add(domID);
              const reactions = reactionsOf(el);
              if (reactions.length && !reacted.has(domID)) reacted.set(domID, { domID, fromMe: isFromMe(el, logRect), reactions });
              continue;
            }
            // Shared links' cards: <a href> with a title (and description, picture) inside. Links
            // in the message text sit in its div[dir=auto]; links around a bare photo are photos.
            const cards = Array.from(el.querySelectorAll('a[href^="http"]')).filter(a =>
              !a.closest('[role="toolbar"]') && !a.closest('div[dir="auto"]') && a.querySelector('span[dir="auto"]'));
            // A shared location is a map picture wrapped in a link to Maps, with no caption — so
            // it isn't a card. Keep the link (its coordinates) rather than scraping a bare photo.
            const isMapHref = u => /maps\\.app\\.goo\\.gl|maps\\.google|google\\.[a-z.]+\\/maps|\\/maps\\/|[?&](?:q|ll|center|query|daddr|destination)=[-\\d]/i.test(u || '');
            const mapAnchors = Array.from(el.querySelectorAll('a[href^="http"]')).filter(a =>
              !a.closest('[role="toolbar"]') && !a.closest('div[dir="auto"]') && isMapHref(a.href) &&
              Array.from(a.querySelectorAll('img')).some(isPicture));
            // A pinned location has no link: it's a button wrapping a map picture and an address.
            // Open it in Maps by that address (there are no coordinates in the page).
            const placeButtons = Array.from(el.querySelectorAll('[role="button"]')).filter(b =>
              !b.closest('[role="toolbar"]') && Array.from(b.querySelectorAll('img')).some(isPicture) &&
              b.querySelector('span[dir="auto"], div[dir="auto"]'));
            const inCard = node => cards.some(a => a.contains(node)) || mapAnchors.some(a => a.contains(node)) ||
              placeButtons.some(b => b.contains(node));
            // The text (big single emoji included): each outermost div[dir=auto].
            const texts = Array.from(el.querySelectorAll('div[dir="auto"]'))
              .filter(t => !t.closest('[role="toolbar"]') && !inCard(t) && !t.parentElement.closest('div[dir="auto"]'))
              .map(t => textOf(t).trim()).filter(Boolean);
            const links = cards.map(a => {
              const spans = Array.from(a.querySelectorAll('span[dir="auto"]')).map(s => s.innerText.trim()).filter(Boolean);
              const img = Array.from(a.querySelectorAll('img')).find(isPicture);
              return { url: a.href, title: spans[0] || '', description: spans[1] || '',
                       image: img ? { src: img.src, width: img.naturalWidth, height: img.naturalHeight } : null };
            }).concat(mapAnchors.map(a => {
              const img = Array.from(a.querySelectorAll('img')).find(isPicture);
              return { url: a.href, title: (a.getAttribute('aria-label') || '').trim(), description: '',
                       image: img ? { src: img.src, width: img.naturalWidth, height: img.naturalHeight } : null };
            })).concat(placeButtons.map(b => {
              // The address is the longest of the card's text lines (the other is a label).
              const lines = Array.from(b.querySelectorAll('span[dir="auto"], div[dir="auto"]'))
                .map(t => t.innerText.trim()).filter(Boolean).sort((x, y) => y.length - x.length);
              const address = lines[0] || '';
              const img = Array.from(b.querySelectorAll('img')).find(isPicture);
              return address ? { url: 'http://maps.apple.com/?q=' + encodeURIComponent(address), title: address,
                       description: '', image: img ? { src: img.src, width: img.naturalWidth, height: img.naturalHeight } : null } : null;
            }).filter(Boolean));
            const images = Array.from(el.querySelectorAll('img')).filter(i => isPicture(i) && !inCard(i))
              .map(i => ({ src: i.src, width: i.naturalWidth, height: i.naturalHeight }));
            const entry = { domID, ts, text: texts.join('\\n'), images, links, reactions: reactionsOf(el) };
            const old = seen.get(domID);
            // Keep the fullest version: pictures decrypt and cards render after the message appears.
            if (old && richness(old) >= richness(entry)) continue;
            entry.fromMe = old ? old.fromMe : isFromMe(el, logRect);
            entry.imagesReady = Promise.all(images.slice(0, 6).map(encode));
            entry.linksReady = Promise.all(links.slice(0, 3).map(async l => ({ ...l, image: l.image ? await encode(l.image) : null })));
            seen.set(domID, entry);
          }
        };
        // Older than the imported stretch.
        const older = () => { let n = 0; for (const m of seen.values()) if (m.ts < COV_FROM) n++; return n; };
        const enough = () => MODE === 'earlier' && COV_TO >= 0 ? older() >= BATCH : seen.size >= BATCH;
        // Scrolled back into the imported stretch: everything newer has been seen.
        const overlap = () => MODE === 'latest' && COV_TO >= 0 && oldestTs <= COV_TO;
        const report = () => progress({ phase: 'back', fresh: seen.size, older: older(), skipped: skipped.size });
        const rowsSeen = () => seen.size + skipped.size;
        if (AUTO && (!INSPECT_TIMELINE || '\(userID)')) {
          // Give newly revealed encrypted photos time to acquire their local blob URLs.
          const loadingPictures = () => messageElements(log).some(row => inView(row)
            && !alreadySaved.has(row.getAttribute('data-message-id'))
            && Array.from(row.querySelectorAll('img')).some(i => isPicture(i) && (!i.complete || !i.naturalWidth)));
          for (let waited = 0; waited < 900 && loadingPictures(); waited += 150) {
            await sleep(150);
            if (stopped()) return STOPPED;
          }
        }
        collect();
        const initialRows = rowsSeen();
        report();
        // Older messages can take a moment to load (longer while the web app is still restoring);
        // scrolling back again before they came makes the page stop loading them. So it waits
        // for them (up to 2 s), and goes on as soon as they're there.
        const waitForMore = async (count, ms) => {
          for (let waited = 0; waited < ms; waited += 150) {
            if (stopped()) return false;
            await sleep(150);
            collect();
            if (rowsSeen() > count) return true;
          }
          return false;
        };
        let stable = 0;
        let reachedStart = false, moved = false, steps = 0;
        for (let i = 0; !SNAPSHOT && i < 3000 && scroller && !enough() && !overlap(); i++) {
          if (stopped()) return STOPPED;
          const before = rowsSeen(), top = scroller.scrollTop, height = scroller.scrollHeight;
          const step = Math.max(1, Math.floor(scroller.clientHeight * 0.75));
          scroller.scrollTop = Math.max(olderEdge(), top - step);
          steps++;
          await sleep(150);
          if (stopped()) return STOPPED;
          collect();
          const advanced = scroller.scrollTop < top - 1;
          moved ||= advanced;
          if (atOlderEdge() && rowsSeen() === before) {
            await waitForMore(before, 2000);
          }
          if (stopped()) return STOPPED;
          report();
          // A viewport that moves or grows may still be loading. A stalled read over the
          // cache alone does not establish that the web page reached the chat's beginning.
          stable = advanced || scroller.scrollHeight !== height || rowsSeen() > before ? 0 : stable + 1;
          if (stable >= 3) {
            const readEarlier = COV_TO >= 0 ? older() > 0 : rowsSeen() > initialRows;
            reachedStart = atOlderEdge() && readEarlier;
            break;
          }
        }
        const backAtEdge = atOlderEdge();
        const backExtent = Math.round(scrollExtent());
        // The first message on screen, to stop the second pass once it's in the imported stretch.
        const firstVisibleTs = () => {
          const view = scroller.getBoundingClientRect();
          let first = Infinity, firstY = Infinity;
          for (const el of messageElements(log)) {
            const r = el.getBoundingClientRect();
            if (r.bottom > view.top && r.top < view.bottom && r.top < firstY) {
              first = tsOf(el.getAttribute('data-message-id'));
              firstY = r.top;
            }
          }
          return first;
        };
        // Pictures on screen still loading (they decrypt after the message appears).
        const picturesLoading = () => {
          const view = scroller.getBoundingClientRect();
          return Array.from(log.querySelectorAll('img')).some(i => {
            const r = i.getBoundingClientRect();
            return r.bottom > view.top && r.top < view.bottom && isPicture(i) && !i.complete;
          });
        };
        // Until the pictures on screen have loaded (at most `ms`).
        const settle = async ms => {
          await sleep(200);
          for (let waited = 200; waited < ms && picturesLoading(); waited += 100) await sleep(100);
          collect();
        };
        // Second pass, forward through what was read, so every message gets time to render fully.
        if (!SNAPSHOT && scroller) {
          const lastBackOffset = scroller.scrollTop;
          for (let i = 0; i < 400 && scroller.scrollTop < newerEdge() - 2; i++) {
            if (stopped()) return STOPPED;
            if (MODE === 'earlier' && COV_TO >= 0 && covered(firstVisibleTs())) break;
            const previous = scroller.scrollTop;
            scroller.scrollTop = Math.min(newerEdge(), previous + Math.max(1, scroller.clientHeight * 0.7));
            await settle(700);
            if (scroller.scrollTop <= previous + 1) break;
            progress({ phase: 'forward', fresh: seen.size,
                       fraction: (scroller.scrollTop - lastBackOffset) / Math.max(1, newerEdge() - lastBackOffset) });
          }
          await settle(1000);
        }
        const messages = [];
        for (const m of seen.values()) {
          if (stopped()) return STOPPED;
          progress({ phase: 'pictures', done: messages.length + 1, total: seen.size });
          const images = (await m.imagesReady).filter(Boolean);
          const links = await m.linksReady;
          if (stopped()) return STOPPED;
          messages.push({ domID: m.domID, fromMe: m.fromMe, text: m.text, images, links, reactions: m.reactions });
        }
        const paging = { layout: !scroller ? 'none' : reverse ? 'reverse' : 'normal', initialRows,
                         coveredRows: skipped.size, olderRows: older(), steps, moved,
                         atEdge: backAtEdge, extent: backExtent };
        const restoreDiagnostics = restoreCounts
          ? restoreProbe(restoreCounts, messages.filter(message => message.text || message.images.length || message.links.length).length)
          : undefined;
        return JSON.stringify({ messages, reachedStart, overlap: overlap(), touchedCoverage: skipped.size > 0, paging, viewport, observedDOMIDs, restoreDiagnostics, retryPulsed,
                                reacted: Array.from(reacted.values()) });
        """
    }
}
