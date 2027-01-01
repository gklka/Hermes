import AppKit

/// Native history scheduling. LibHermes owns HTTP, backup keys, decryption and cursors.
final class EncryptedHistoryImporter {
    static let shared = EncryptedHistoryImporter()
    static let activityDidChange = Notification.Name("EncryptedHistoryActivityDidChange")
    var onStateChange: ((String) -> Void)?

    struct ActivityItem {
        enum Section { case upNext, now, done }
        enum Kind { case running, queued, waiting, done, retrying, needsRestore, failed }
        let threadID: String?
        let section: Section
        let kind: Kind
        let title: String
        let status: String
        let progress: Double?
        let date: Date?
        let duration: TimeInterval?
        var name: String? = nil
    }
    enum CacheState { case inactive, running, paused }
    private struct Job: Codable, Equatable {
        enum Mode: String, Codable { case latest, earlier, all, repair }
        let threadID: String
        let mode: Mode
    }
    private struct Saved: Codable {
        var queue: [Job] = []
        var paused = false
        var userPaused: Bool? = false
    }
    /// The Messenger account's settings and connection, which may not be the active account.
    private static let accountKey = Accounts.messengerKey
    private static func defaultsKey(_ key: String) -> String { Accounts.defaultsKey(key, for: accountKey) }
    private var isConnected: Bool { ChatStore.shared.connectionState(of: Self.accountKey) == .connected }
    private static let savedKey = defaultsKey("NativeHistoryQueue")
    private var queue: [Job] = []
    private var current: Job?
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var paused = false
    private var userPaused = false
    private var ready = false
    private var more: [String: Bool] = [:]
    private var done: [ActivityItem] = []
    private var directActivities: [String: ActivityItem] = [:]
    private var started = Date()
    private var restoring = false
    private(set) var needsRestore: Set<String> = []
    private(set) var isRestoreNeeded = false
    /// history.status has answered at least once (ready and isRestoreNeeded are real).
    private var statusKnown = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            queue = saved.queue
            paused = saved.paused
            userPaused = saved.userPaused ?? false
        } else {
            // Resume work queued by the old DOM importers, using fresh native cursors.
            struct LegacyJob: Decodable { let threadID: String; let mode: String? }
            struct Pending: Decodable { let jobs: [LegacyJob] }
            struct Bulk: Decodable { let jobs: [LegacyJob]; let pausedByUser: Bool? }
            if let data = UserDefaults.standard.data(forKey: Self.defaultsKey("WebHistoryImporterPending")),
               let legacy = try? JSONDecoder().decode(Pending.self, from: data) {
                queue = legacy.jobs.map { Job(threadID: $0.threadID, mode: $0.mode == "earlier" ? .earlier : .latest) }
            }
            if let data = UserDefaults.standard.data(forKey: Self.defaultsKey("WebHistoryBulkCache")),
               let bulk = try? JSONDecoder().decode(Bulk.self, from: data) {
                queue += bulk.jobs.map { Job(threadID: $0.threadID, mode: .all) }
                userPaused = bulk.pausedByUser ?? false
                paused = userPaused
            }
        }
        var known = Set<String>()
        queue = queue.filter { known.insert("\($0.threadID)|\($0.mode.rawValue)").inserted }
        // The old queues are in the native one now: kept, and theirs removed.
        if let data = try? JSONEncoder().encode(Saved(queue: queue, paused: paused, userPaused: userPaused)) {
            UserDefaults.standard.set(data, forKey: Self.savedKey)
            for key in ["WebHistoryImporterPending", "WebHistoryBulkCache"] {
                UserDefaults.standard.removeObject(forKey: Self.defaultsKey(key))
            }
        }
    }

    /// Set by Hermes 1.1.2 and earlier once the encrypted chats were restored with the PIN in
    /// their hidden web view. LibHermes restores them itself, so the PIN is asked for once more.
    private static let webViewRestoredKey = defaultsKey("WebRestoredAt")

    /// After updating from a version that restored the encrypted chats in its web view: asks
    /// for the PIN once, explaining why, unless the native history is already unlocked.
    private func askForPINAfterWebView() {
        guard UserDefaults.standard.object(forKey: Self.webViewRestoredKey) != nil,
              isConnected, statusKnown else { return }
        UserDefaults.standard.removeObject(forKey: Self.webViewRestoredKey)
        guard isRestoreNeeded, !ready else { return }
        showRestore(preferredThreadID: nil, reason: "Hermes now restores your encrypted chats itself, without Messenger’s web page. Enter your six-digit Messenger PIN once more to keep their history loading.")
    }

    var cacheState: CacheState {
        guard current != nil || !queue.isEmpty else { return .inactive }
        return paused ? .paused : .running
    }
    var activityItems: [ActivityItem] {
        let pending = queue.map { ActivityItem(threadID: $0.threadID, section: .upNext, kind: paused ? .waiting : .queued,
            title: title($0), status: paused ? "Paused" : "Waiting to load history", progress: nil, date: nil, duration: nil) }
        let active = current.map { [ActivityItem(threadID: $0.threadID, section: .now, kind: .running,
            title: title($0), status: "Loading encrypted history…", progress: nil, date: started, duration: nil)] } ?? []
        return pending + active + directActivities.values.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) } + done
    }
    @discardableResult
    func beginActivity(id: String = UUID().uuidString, threadID: String, title: String, status: String) -> String {
        directActivities[id] = ActivityItem(threadID: threadID, section: .now, kind: .running,
            title: title, status: status, progress: nil, date: Date(), duration: nil)
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
        return id
    }
    func finishActivity(_ id: String, status: String, error: String? = nil) {
        guard let item = directActivities.removeValue(forKey: id) else { return }
        done.insert(ActivityItem(threadID: item.threadID, section: .done, kind: error == nil ? .done : .failed,
            title: item.title, status: error ?? status, progress: nil, date: Date(),
            duration: item.date.map { Date().timeIntervalSince($0) }), at: 0)
        if done.count > 200 { done.removeLast(done.count - 200) }
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }
    func handleActivity(_ event: HistoryActivityEvent) {
        let id = "server-history:\(event.threadID)"
        if event.running {
            beginActivity(id: id, threadID: event.threadID, title: "Older messages", status: "Fetching history…")
        } else {
            finishActivity(id, status: event.count > 0 ? "Loaded \(event.count) messages" : "History request completed", error: event.error)
        }
    }
    private func title(_ job: Job) -> String {
        if job.mode == .repair { return "Repairing history gaps" }
        return job.mode == .latest ? "Newest messages" : "Older messages"
    }
    func isPending(_ threadID: String) -> Bool { current?.threadID == threadID || ready && !paused && queue.contains { $0.threadID == threadID } }
    func hasEarlier(_ threadID: String) -> Bool {
        ready && more[threadID] != false && ChatStore.shared.conversation(threadID)?.isEncrypted == true
    }
    func holdsServerHistory(_ threadID: String) -> Bool { isPending(threadID) || hasEarlier(threadID) }

    func chatsLoaded(refreshPreviews: Bool = false) {
        guard !DemoMode.isOn else { return }
        Task {
            await refreshStatus()
            askForPINAfterWebView()
            if isConnected, !userPaused { paused = false }
            if refreshPreviews, ready {
                // Inbox metadata has no plaintext preview for encrypted chats.
                // Hydrate the visible recent chats from the native backup queue.
                for chat in ChatStore.shared.conversations.prefix(20)
                    where chat.isEncrypted && chat.snippet.isEmpty {
                    enqueue(Job(threadID: chat.id, mode: .latest), priority: false)
                }
            }
            runQueue()
        }
    }
    private func refreshStatus() async {
        do {
            let status = try await CoreBridge.shared.call("history.status", as: HistoryStatus.self)
            ready = status.ready
            isRestoreNeeded = status.needsPIN
            statusKnown = true
            changed()
        } catch { CoreBridge.shared.log("Encrypted history status unavailable: \(error.localizedDescription)") }
    }

    /// `reason`: why the PIN is asked for, in place of the usual explanation.
    func showRestore(preferredThreadID: String?, restoreAll: Bool = false, reason: String? = nil) {
        guard !DemoMode.isOn, !restoring else { return }
        restoring = true
        Task {
            defer { restoring = false; changed() }
            await refreshStatus()
            if ready {
                if let threadID = preferredThreadID { importHistory(threadID: threadID) }
                else if restoreAll { restoreAllOlderChats() }
                return
            }
            let (alert, field) = Self.pinAlert(reason: reason)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            struct Params: Encodable { let pin: String }
            let pin = field.pin
            field.clear()
            guard pin.count == 6, pin.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                showError("Enter exactly six digits. No PIN attempt was made.")
                return
            }
            do {
                changed()
                let status = try await CoreBridge.shared.call("history.restore", Params(pin: pin), as: HistoryStatus.self)
                ready = status.ready
                isRestoreNeeded = status.needsPIN
                needsRestore = []
                more = [:]
                paused = false
                if let threadID = preferredThreadID { importHistory(threadID: threadID) }
                if restoreAll { restoreAllOlderChats() }
                runQueue()
                changed()
            } catch { showError(error.localizedDescription) }
        }
    }
    /// The PIN prompt (also the demo's `pin` scene): its first button restores.
    static func pinAlert(reason: String?) -> (NSAlert, PINCodeView) {
        let alert = NSAlert()
        alert.messageText = "Enter your PIN to restore your chats"
        alert.informativeText = (reason ?? "Your encrypted chats’ history is unlocked with your six-digit Messenger PIN.")
            + " An incorrect PIN uses one of Messenger’s limited recovery attempts."
        let symbol = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
            .applying(.init(paletteColors: [.white, .controlAccentColor]))
        alert.icon = NSImage(systemSymbolName: "ellipsis.rectangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbol)
        // Six cells, like Messenger's own restore screen; the sixth digit restores.
        let field = PINCodeView()
        alert.accessoryView = field
        let restore = alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        restore.isEnabled = false
        field.onChange = { restore.isEnabled = $0.count == PINCodeView.length }
        field.onComplete = { _ in restore.performClick(nil) }
        alert.window.initialFirstResponder = field
        return (alert, field)
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Encrypted history could not be restored"
        alert.informativeText = message
        alert.runModal()
    }

    func importHistory(threadID: String) { enqueue(Job(threadID: threadID, mode: .latest), priority: true) }
    func reimport(threadID: String) {
        more[threadID] = nil
        needsRestore.remove(threadID)
        queue.removeAll { $0.threadID == threadID }
        // A reset may finish while the previous request is still delivering its
        // result to the UI. Keep the new latest-page request queued after it.
        enqueue(Job(threadID: threadID, mode: .latest), priority: true, allowRunning: true)
    }
    func loadEarlier(threadID: String) {
        guard hasEarlier(threadID) else { return }
        enqueue(Job(threadID: threadID, mode: .earlier), priority: true)
    }
    func chatLeft(_ threadID: String) {
        queue.removeAll { $0.threadID == threadID && $0.mode != .all }
        changed()
    }
    func restoreAllOlderChats() {
        guard ready else { showRestore(preferredThreadID: nil, restoreAll: true); return }
        paused = false
        for chat in ChatStore.shared.conversations where chat.isEncrypted {
            enqueue(Job(threadID: chat.id, mode: .all), priority: false)
        }
        runQueue()
    }
    func pauseCache(byUser: Bool = true) { paused = true; userPaused = byUser; changed() }
    func resumeCache() { paused = false; userPaused = false; runQueue(); changed() }

    private func enqueue(_ job: Job, priority: Bool, allowRunning: Bool = false) {
        guard ChatStore.shared.conversation(job.threadID)?.isEncrypted == true,
              (allowRunning || current?.threadID != job.threadID), !queue.contains(job) else { return }
        if priority { queue.insert(job, at: 0) } else { queue.append(job) }
        changed()
        runQueue()
    }
    private func runQueue() {
        guard ready, worker == nil, !queue.isEmpty, !paused, isConnected else { return }
        let run = generation
        worker = Task {
            while !Task.isCancelled, generation == run, !queue.isEmpty, !paused {
                let job = queue.removeFirst()
                current = job
                started = Date()
                changed()
                do {
                    struct Params: Encodable { let threadID: String; let limit = 100 }
                    let result = try await CoreBridge.shared.call(job.mode == .latest ? "history.fetch" : "history.older",
                        Params(threadID: job.threadID), as: HistoryPage.self)
                    guard generation == run, !Task.isCancelled else { return }
                    more[job.threadID] = result.hasMore
                    needsRestore.remove(job.threadID)
                    // The initial visible page may have loaded before new history arrived.
                    await ChatStore.shared.historyPageLoaded(job.threadID)
                    done.insert(ActivityItem(threadID: job.threadID, section: .done, kind: .done, title: title(job),
                        status: "Loaded \(result.received) messages", progress: nil, date: Date(), duration: Date().timeIntervalSince(started)), at: 0)
                    if job.mode == .all, result.hasMore { queue.append(job) }
                    else if result.repairPending == true {
                        let repair = Job(threadID: job.threadID, mode: .repair)
                        if !queue.contains(repair) { queue.insert(repair, at: 0) }
                    }
                } catch {
                    guard generation == run else { return }
                    done.insert(ActivityItem(threadID: job.threadID, section: .done, kind: .failed, title: title(job),
                        status: error.localizedDescription, progress: nil, date: Date(), duration: Date().timeIntervalSince(started)), at: 0)
                    // Keep the failed job for an explicit Resume; never retry a PIN or spin on an error.
                    queue.insert(job, at: 0)
                    paused = true
                    await refreshStatus()
                    if !ready { needsRestore.insert(job.threadID) }
                }
                current = nil
                if done.count > 200 { done.removeLast(done.count - 200) }
                changed(job.threadID)
            }
            guard generation == run else { return }
            worker = nil
            changed()
        }
    }
    private func changed(_ threadID: String? = nil) {
        let jobs = current.map { [$0] } ?? []
        if let data = try? JSONEncoder().encode(Saved(queue: jobs + queue, paused: paused, userPaused: userPaused)) {
            UserDefaults.standard.set(data, forKey: Self.savedKey)
        }
        if let threadID { onStateChange?(threadID) }
        NotificationCenter.default.post(name: Self.activityDidChange, object: self)
    }
    func reset() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        queue = []
        current = nil
        done = []
        directActivities = [:]
        needsRestore = []
        ready = false
        more = [:]
        isRestoreNeeded = false
        paused = false
        userPaused = false
        changed()
    }
}
