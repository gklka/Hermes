import AppKit

/// Caches the history visible to the user's active Safari tab after an explicit import request.
final class SafariHistoryImporter {
    enum Completion { case complete, incomplete, needsPIN, wrongChat, unavailable }

    struct Report {
        let completion: Completion
        let oldest: Int64?
        let newest: Int64
        let inserted: Int
        let unrestored: Int
        let sawReadableMessages: Bool
        let summary: String
    }

    nonisolated private struct Snapshot: Decodable, Sendable {
        let messages: [WebHistoryImporter.Message]
        let viewport: WebHistoryImporter.Viewport?
        let stopped: Bool?
        let needsPIN: Bool?
        let retryPulsed: Bool?
    }

    private var task: Task<Void, Never>?
    var isRunning: Bool { task != nil }

    func start(path: String, webID: String, accountID: String, button: NSButton,
               isCurrent: @escaping () -> Bool, setStatus: @escaping (String) -> Void) {
        guard task == nil else { return }
        button.title = "Stop Safari Import"
        setStatus("Connecting to the active Messenger chat in Safari…")
        task = Task { [weak self, weak button] in
            guard let self else { return }
            defer {
                task = nil
                button?.title = "Import from Safari"
            }
            do {
                let report = try await Self.cache(path: path, webID: webID, accountID: accountID,
                                                  isCurrent: isCurrent, setStatus: setStatus)
                if isCurrent() { setStatus(report.summary) }
            } catch is CancellationError {
                if isCurrent() { setStatus("Safari import stopped. Saved messages are kept.") }
            } catch {
                if isCurrent() { setStatus(error.localizedDescription) }
            }
        }
    }

    func stop() {
        task?.cancel()
    }

    static func cache(path: String, webID: String, accountID: String, expectedThreadID: String? = nil,
                      tab: SafariJavaScript.CacheTab? = nil, isCurrent: () -> Bool,
                      setStatus: (String) -> Void) async throws -> Report {
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard isCurrent(), ChatStore.shared.account?.id == accountID else { throw CancellationError() }
        }
        struct RouteQuery: Encodable { let webID: String }
        struct Binding: Decodable { let threadID: String }
        let binding = try await CoreBridge.shared.call("web.resolveThread", RouteQuery(webID: webID), as: Binding.self)
        try checkCurrent()
        guard expectedThreadID == nil || binding.threadID == expectedThreadID,
              let chat = ChatStore.shared.conversation(binding.threadID), chat.isEncrypted, !chat.isGroup, !chat.isRequest else {
            return Report(completion: .unavailable, oldest: nil, newest: 0, inserted: 0, unrestored: 0,
                          sawReadableMessages: false, summary: "Hermes couldn’t verify this encrypted chat.")
        }

        let startCardName = chat.realName ?? chat.name
        var recentIDs: [String] = []
        var inserted = 0
        var locked = 0
        var oldest = Int64.max
        var newest: Int64 = 0
        var sawReadableMessages = false
        var previous: WebHistoryImporter.Viewport?
        var lastNudge: Int64?
        var lastProgress = ContinuousClock.now
        var advance = false
        while true {
            try checkCurrent()
            let retryAt = previous.flatMap { view in
                advance && view.atEdge && !view.startCard && view.oldest > 0 && lastNudge != view.oldest
                    && ContinuousClock.now - lastProgress >= .seconds(7) ? view.oldest : nil
            }
            let script = WebHistoryImporter.visibleSnapshotScript(userID: binding.threadID, path: path, excluding: recentIDs,
                                                                  stepOlder: advance ? true : nil, retryLoader: retryAt != nil,
                                                                  startCardName: startCardName, inspectTimeline: true,
                                                                  retryQuietAt: retryAt)
            let response: String
            if let tab { response = try await tab.collect(path: path, accountID: accountID, script: script) }
            else { response = try await SafariJavaScript.collect(path: path, accountID: accountID, script: script) }
            let snapshot = try await Task.detached(priority: .utility) {
                try JSONDecoder().decode(Snapshot.self, from: Data(response.utf8))
            }.value
            try checkCurrent()
            if snapshot.stopped == true {
                return Report(completion: .wrongChat, oldest: nil, newest: newest, inserted: inserted,
                              unrestored: locked, sawReadableMessages: sawReadableMessages,
                              summary: "Safari changed chats. Saved messages are kept.")
            }
            if snapshot.needsPIN == true {
                return Report(completion: .needsPIN, oldest: nil, newest: newest, inserted: inserted,
                              unrestored: locked, sawReadableMessages: sawReadableMessages,
                              summary: "Unlock your encrypted history in Safari, then resume the import.")
            }
            if snapshot.retryPulsed == true { lastNudge = retryAt }

            let messages = snapshot.messages.filter { !$0.text.isEmpty || !$0.images.isEmpty || !$0.links.isEmpty }
            if !messages.isEmpty {
                sawReadableMessages = true
                struct Params: Encodable {
                    let threadID: String
                    let webID: String
                    let messages: [WebHistoryImporter.Message]
                    let preserveReadState = true
                }
                struct ImportResult: Decodable { let imported: Int; let unrestored: Int }
                let saved = try await CoreBridge.shared.call(
                    "web.importMessages", Params(threadID: binding.threadID, webID: webID, messages: messages), as: ImportResult.self
                )
                try checkCurrent()
                inserted += saved.imported
                locked += saved.unrestored
                if saved.imported > 0 {
                    WebHistoryImporter.shared.receivedVisibleHistory(threadID: binding.threadID)
                    setStatus("Safari import saved \(inserted) new messages. Loading older history…")
                }
            }
            if let view = snapshot.viewport {
                if previous == nil, inserted == 0 { setStatus("Reading older messages from the active Safari chat…") }
                if let previous, view.position < previous.position - 1 || view.extent > previous.extent + 1 {
                    lastProgress = .now
                }
                previous = view
                newest = max(newest, view.newest)
                advance = view.remaining <= snapshot.messages.count && (view.extent > 0 || view.matched > 0 || view.startCard)
                let captured = advance ? messages : snapshot.messages
                recentIDs = Array((recentIDs + captured.map(\.domID)).suffix(512))
                if view.oldest > 0, view.oldest < oldest {
                    oldest = view.oldest
                    lastProgress = .now
                }
                if view.startCard && advance && !view.loading {
                    if oldest != .max, !sawReadableMessages {
                        return Report(completion: .incomplete, oldest: oldest, newest: newest, inserted: inserted,
                                      unrestored: locked, sawReadableMessages: false,
                                      summary: "Safari showed message rows whose contents Hermes couldn’t read.")
                    }
                    let summary = locked > 0
                        ? "Safari import saved \(inserted) new messages. Some history is still locked in Safari."
                        : "Safari reached the start of this chat. Saved \(inserted) new messages."
                    return Report(completion: locked > 0 ? .incomplete : .complete,
                                  oldest: oldest == .max ? nil : oldest, newest: newest, inserted: inserted,
                                  unrestored: locked, sawReadableMessages: sawReadableMessages, summary: summary)
                }
            } else {
                advance = false
            }
            let stallLimit: Duration = previous?.loading == true ? .seconds(45) : .seconds(30)
            if ContinuousClock.now - lastProgress >= stallLimit {
                let summary = oldest == .max
                    ? "Safari has yet to display encrypted messages in this chat."
                    : "Safari import saved \(inserted) new messages. Safari stopped returning older history."
                return Report(completion: .incomplete, oldest: oldest == .max ? nil : oldest,
                              newest: newest, inserted: inserted, unrestored: locked,
                              sawReadableMessages: sawReadableMessages, summary: summary)
            }
            try await Task.sleep(for: .milliseconds(350))
        }
    }
}
