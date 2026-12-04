import AppKit
import WebKit

/// Saves history the user has exposed in the foreground Messenger window.
final class VisibleHistoryImporter: NSObject {
    private struct Route: Equatable {
        let webID: String
        var path: String { "/messages/e2ee/t/\(webID)/" }

        init?(_ url: URL?) {
            guard let url, url.scheme == "https", url.host == "www.facebook.com" || url.host == "facebook.com" else { return nil }
            let components = url.path.split(separator: "/")
            guard components.count == 4, components[0] == "messages", components[1] == "e2ee", components[2] == "t",
                  components[3].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            webID = String(components[3])
        }
    }

    nonisolated private struct Snapshot: Decodable, Sendable {
        let messages: [WebHistoryImporter.Message]
        let stopped: Bool?
        let needsPIN: Bool?
        let viewport: WebHistoryImporter.Viewport?
        let observedDOMIDs: [String]?
        let restoreDiagnostics: RestoreDiagnostics?
        let retryPulsed: Bool?
    }

    nonisolated private struct RestoreDiagnostics: Decodable, Sendable {
        let ready: String
        let visibility: String
        let domRows: Int
        let visibleRows: Int
        let matchingRows: Int
        let payloadRows: Int
        let loader: String
        let requests: Int
        let requestStatuses: Int
        let requestErrors: Int

        var description: String {
            "document=\(ready)/\(visibility) rows=\(domRows)/\(visibleRows) matching=\(matchingRows) "
                + "payload=\(payloadRows) loader=\(loader) recentCompletedRequests=\(requests) "
                + "knownStatuses=\(requestStatuses) httpErrors=\(requestErrors)"
        }
    }

    private weak var page: WKWebView?
    private unowned let web: WebSyncController
    private let accountID: String
    private let setStatus: (String) -> Void
    private let safariHistory = SafariHistoryImporter()
    private var task: Task<Void, Never>?
    private var route: Route?
    private var threadID: String?
    private var nextLookup = Date.distantPast
    private var knownRows: [String] = []
    private var newMessages = 0
    private var requested = false
    private var previousViewport: WebHistoryImporter.Viewport?
    private var viewportDrained = false
    private var lastMovement = ContinuousClock.now
    private var pulseAtOldest: Int64?
    private var hasScrolledOlder = false
    private var lastReloadAnchor: Int64?
    private var returningTo: (timestamp: Int64, deadline: ContinuousClock.Instant)?
    private var reportedTimeline = false
    private var reportedOldestAtEdge: Int64?
    private var reportedLoaderAtEdge: String?

    init(web: WebSyncController, page: WKWebView, accountID: String, setStatus: @escaping (String) -> Void) {
        self.web = web
        self.page = page
        self.accountID = accountID
        self.setStatus = setStatus
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.capture()
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        safariHistory.stop()
    }

    @objc func importNow(_ sender: Any?) {
        requested = true
        nextLookup = .distantPast
    }

    @objc func importFromSafari(_ sender: NSButton) {
        if safariHistory.isRunning {
            safariHistory.stop()
            return
        }
        guard !WebHistoryImporter.shared.isSafariCacheRunning else {
            setStatus("Pause the encrypted chat cache in Activity to import a single Safari chat.")
            return
        }
        guard validPage, let current = Route(page?.url) else {
            setStatus("Open the same encrypted chat in Hermes and in Safari’s active tab.")
            return
        }
        safariHistory.start(path: current.path, webID: current.webID, accountID: accountID, button: sender,
                           isCurrent: { [weak self] in
                               guard let self else { return false }
                               return self.page === self.web.liveWebView && self.web.window?.isVisible == true
                                   && self.page?.window === self.web.window && Route(self.page?.url) == current
                           }, setStatus: setStatus)
    }

    /// After a PIN unlock, the same message IDs may contain richer rendered history.
    func restored() {
        knownRows.removeAll()
        previousViewport = nil
        viewportDrained = false
        pulseAtOldest = nil
        lastReloadAnchor = nil
        requested = true
    }

    private var validPage: Bool {
        guard let page, page === web.liveWebView, web.window?.isVisible == true,
              page.window === web.window, ChatStore.shared.account?.id == accountID else { return false }
        return !Task.isCancelled
    }

    private func capture() async {
        guard validPage, !safariHistory.isRunning else { return }
        let currentRoute = Route(page?.url)
        if currentRoute != route {
            route = currentRoute
            threadID = nil
            nextLookup = .distantPast
            knownRows.removeAll()
            newMessages = 0
            previousViewport = nil
            viewportDrained = false
            lastMovement = .now
            pulseAtOldest = nil
            hasScrolledOlder = false
            lastReloadAnchor = nil
            returningTo = nil
            reportedTimeline = false
            reportedOldestAtEdge = nil
            reportedLoaderAtEdge = nil
            setStatus("Scroll back to save older messages to Hermes.")
        }
        let force = requested
        requested = false
        guard let currentRoute else {
            if force { setStatus("Open an encrypted one-to-one chat to import messages.") }
            return
        }

        do {
            let canMove = web.allowsRestoreHistoryRecovery && !force
            let seekOlder = canMove && viewportDrained && previousViewport?.atEdge == false
                && returningTo.map { $0.deadline > .now } == true
            let boundThread = threadID
            let chat = boundThread.flatMap { ChatStore.shared.conversation($0) }
            let startCardName = chat?.realName ?? chat?.name
            let deadline = Date().addingTimeInterval(5)
            let script = WebHistoryImporter.visibleSnapshotScript(userID: boundThread ?? "", path: currentRoute.path,
                                                                  excluding: force ? [] : knownRows, stepOlder: seekOlder ? true : nil,
                                                                  startCardName: startCardName, inspectTimeline: true)
            let result = try await web.runJavaScript(script, in: .defaultClient, giveUpWhen: {
                !self.validPage || Route(self.page?.url) != currentRoute || Date() >= deadline
            })
            guard let json = result as? String else { return }
            let snapshot = try await Task.detached(priority: .utility) {
                try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
            }.value
            guard validPage, !safariHistory.isRunning, Route(page?.url) == currentRoute, snapshot.stopped != true else { return }
            if snapshot.needsPIN == true {
                previousViewport = nil
                viewportDrained = false
                returningTo = nil
                setStatus("Unlock this chat in Messenger to save its history.")
                return
            }
            let exhaustedViewport = boundThread == nil || (snapshot.viewport?.remaining ?? 0) <= snapshot.messages.count
            if let boundThread {
                if !reportedTimeline, let diagnostic = snapshot.restoreDiagnostics, diagnostic.domRows > 0 {
                    reportedTimeline = true
                    CoreBridge.shared.log("WebHistoryImporter: restore timeline \(diagnostic.description)")
                }
                try await save(snapshot.messages, in: boundThread, route: currentRoute, force: force)
            } else if force || Date() >= nextLookup {
                nextLookup = Date().addingTimeInterval(3)
                struct Params: Encodable { let webID: String; let observedDOMIDs: [String] }
                struct Binding: Decodable { let threadID: String }
                let proof = snapshot.observedDOMIDs ?? []
                let binding = try await CoreBridge.shared.call("web.resolveThread", Params(webID: currentRoute.webID, observedDOMIDs: proof), as: Binding.self)
                guard validPage, Route(page?.url) == currentRoute else { return }
                if !binding.threadID.isEmpty {
                    threadID = binding.threadID
                    requested = requested || force
                    CoreBridge.shared.log("WebHistoryImporter: matched the open restore chat")
                    return
                }
                if snapshot.viewport?.loading != true {
                    setStatus("Hermes couldn’t match this encrypted chat yet.")
                }
            }
            guard validPage, Route(page?.url) == currentRoute else { return }
            viewportDrained = exhaustedViewport
            if let viewport = snapshot.viewport, viewport.oldest > 0 {
                try await observe(viewport, diagnostic: snapshot.restoreDiagnostics, route: currentRoute, startCardName: startCardName,
                                  recover: canMove && exhaustedViewport)
            } else if let target = returningTo, target.deadline <= .now {
                returningTo = nil
                setStatus("Messenger couldn’t return to the older messages after reloading.")
            }
        } catch {
            guard validPage, Route(page?.url) == currentRoute else { return }
            threadID = nil
            nextLookup = Date().addingTimeInterval(3)
            setStatus("Couldn’t import this view. Scroll again or choose Import Visible Messages.")
            CoreBridge.shared.log("WebHistoryImporter: visible import failed")
        }
    }

    private func save(_ rows: [WebHistoryImporter.Message], in threadID: String, route: Route, force: Bool) async throws {
        let messages = rows.filter { !$0.text.isEmpty || !$0.images.isEmpty || !$0.links.isEmpty }
        guard !messages.isEmpty else {
            if force { setStatus("No importable messages in view. Scroll up to reveal more.") }
            return
        }
        struct Params: Encodable {
            let threadID: String
            let webID: String
            let messages: [WebHistoryImporter.Message]
            let preserveReadState = true
        }
        struct ImportResult: Decodable { let imported: Int; let unrestored: Int }
        let saved = try await CoreBridge.shared.call(
            "web.importMessages", Params(threadID: threadID, webID: route.webID, messages: messages), as: ImportResult.self
        )
        guard validPage, Route(page?.url) == route else { return }
        knownRows = Array((knownRows + messages.map(\.domID)).suffix(512))
        newMessages += saved.imported
        if saved.imported > 0 {
            WebHistoryImporter.shared.receivedVisibleHistory(threadID: threadID)
            setStatus("Saved \(newMessages) new message\(newMessages == 1 ? "" : "s") to Hermes from this chat.")
        } else if force {
            setStatus(saved.unrestored > 0 ? "Some messages are still locked in Messenger." : "The messages in view are already saved.")
        }
    }

    private func observe(_ viewport: WebHistoryImporter.Viewport, diagnostic: RestoreDiagnostics?, route: Route,
                         startCardName: String?, recover: Bool) async throws {
        let previous = previousViewport
        previousViewport = viewport
        if previous?.oldest != viewport.oldest || previous?.position != viewport.position || previous?.loading != viewport.loading {
            lastMovement = .now
        }
        if let previous, viewport.oldest < previous.oldest { hasScrolledOlder = true }

        if let target = returningTo {
            if viewport.oldest <= target.timestamp {
                returningTo = nil
                setStatus("Returned to the older messages.")
            } else if target.deadline <= .now {
                returningTo = nil
                setStatus("Messenger couldn’t return to the same point after reloading.")
            }
        }
        let waiting = ContinuousClock.now - lastMovement
        if waiting >= .seconds(8), viewport.atEdge || viewport.loading, let diagnostic,
           reportedOldestAtEdge != viewport.oldest || reportedLoaderAtEdge != diagnostic.loader {
            reportedOldestAtEdge = viewport.oldest
            reportedLoaderAtEdge = diagnostic.loader
            CoreBridge.shared.log("WebHistoryImporter: restore history stopped advancing oldest=\(viewport.oldest) "
                + "position=\(viewport.position) extent=\(viewport.extent) atEdge=\(viewport.atEdge) "
                + "startCard=\(viewport.startCard) bound=\(threadID != nil) \(diagnostic.description)")
        }
        guard !safariHistory.isRunning, viewport.atEdge, !viewport.startCard, viewport.extent > 8,
              viewport.loading || (hasScrolledOlder && startCardName != nil),
              recover, web.allowsRestoreHistoryRecovery else { return }
        if pulseAtOldest != viewport.oldest, waiting >= .seconds(8) {
            lastMovement = .now
            setStatus("Retrying the older messages in Messenger…")
            let script = WebHistoryImporter.visibleSnapshotScript(userID: "", path: route.path, excluding: [],
                                                                  stepOlder: true, retryLoader: true, startCardName: startCardName,
                                                                  inspectTimeline: true, retryQuietAt: viewport.oldest)
            let deadline = ContinuousClock.now + .seconds(5)
            let result = try await web.runJavaScript(script, in: .defaultClient, giveUpWhen: {
                !self.validPage || Route(self.page?.url) != route || .now >= deadline
            })
            if validPage, Route(page?.url) == route, let json = result as? String,
               (try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8)))?.retryPulsed == true {
                pulseAtOldest = viewport.oldest
                CoreBridge.shared.log("WebHistoryImporter: retried a stalled older edge in the restore window")
            }
        } else if pulseAtOldest == viewport.oldest, waiting >= .seconds(12), returningTo == nil {
            guard lastReloadAnchor == nil || viewport.oldest < (lastReloadAnchor ?? .max) else {
                setStatus("Messenger is still waiting for older messages. Saved messages are kept.")
                return
            }
            lastReloadAnchor = viewport.oldest
            setStatus("Reloading Messenger and returning to the older messages…")
            CoreBridge.shared.log("WebHistoryImporter: reloading a stalled restore chat")
            try await web.navigate(toPath: route.path, fresh: true)
            guard validPage, Route(page?.url) == route else { return }
            knownRows.removeAll()
            previousViewport = nil
            viewportDrained = false
            lastMovement = .now
            pulseAtOldest = nil
            returningTo = (viewport.oldest, .now + .seconds(60))
        }
    }
}
