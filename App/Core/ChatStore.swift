import Combine
import Foundation
import UniformTypeIdentifiers

/// In-memory view model shared by all windows. The Go core is the source of truth
/// (it persists everything); this store mirrors what the UI currently needs.
final class ChatStore {
    static let shared = ChatStore()

    enum Change: Hashable {
        case connection
        case conversations
        case messages(threadID: String)
        case typing(threadID: String)
        case presence(userID: String)
    }

    let changes = PassthroughSubject<Change, Never>()
    /// Every message event from the core (new, edited or backfilled), for all threads.
    let messageEvents = PassthroughSubject<ChatMessage, Never>()
    /// Others' reactions to your messages (for notifications).
    let reactionEvents = PassthroughSubject<ReactionEvent, Never>()
    /// Chats read here or on another device (for notifications).
    let threadReadEvents = PassthroughSubject<ThreadReadEvent, Never>()

    /// The active account (Accounts) and its connection. Its companion's are in `connections`.
    var connectionState: ConnectionState { connectionState(of: Accounts.active) }
    var account: Account? { connections[Accounts.active]?.account }

    private struct Connection {
        var state: ConnectionState = .disconnected
        var account: Account?
    }
    /// The accounts that run, by key.
    private var connections: [String: Connection] = [:]
    /// The account shown together with the active one (Accounts.companion), once it was started.
    private(set) var companionKey: String?
    /// Which account each chat is in, and each person found by a search.
    private var threadAccounts: [String: String] = [:]
    private var personAccounts: [String: String] = [:]

    /// The chats, sorted by most recent activity. Not message requests: they're in `requests`
    /// (shown under the Requests filter, not counted in the Dock or offered in Shortcuts and
    /// the Share menu). `conversation(_:)` finds both.
    private(set) var conversations: [Conversation] = []
    /// Message requests (someone you're not connected with wrote), most recent first.
    private(set) var requests: [Conversation] = []
    private var conversationsByID: [String: Conversation] = [:]
    private var conversationRevision: UInt64 = 0
    private var conversationChanges: [String: UInt64] = [:]
    private var conversationListRequests: [String: UInt64] = [:]

    private func noteConversationChange(_ id: String) {
        conversationRevision &+= 1
        conversationChanges[id] = conversationRevision
    }
    /// Whether the chat list is complete enough to open its first chat: saved chats were loaded
    /// at launch, or (after a new login) Messenger's chat lists were read. Until then, the
    /// first chat may be just the first one synced.
    private(set) var isChatListLoaded = false

    /// Messages per thread, sorted oldest → newest. Only populated for opened threads.
    private var messagesByThread: [String: [ChatMessage]] = [:]
    private var hasMoreHistory: [String: Bool] = [:]
    private var loadingHistory: Set<String> = []

    /// threadID → set of userIDs currently typing.
    private(set) var typing: [String: Set<String>] = [:]
    private var typingTimers: [String: Timer] = [:]

    /// userID → latest online status / last-seen time (only for 1:1 chats that were opened).
    private(set) var presence: [String: PresenceEvent] = [:]

    private let core = CoreBridge.shared
    private var queuedChanges: [Change] = []
    private var conversationsDirty = false

    private init() {
        core.onEvent = { [weak self] account, name, payload in
            self?.handleEvent(name, payload, from: account)
        }
        core.accountFor = { [weak self] method, subject in
            self?.accountKey(method: method, subject: subject) ?? Accounts.active
        }
    }

    // MARK: - Accounts

    /// The accounts that are logged in, the active one first.
    private var runningKeys: [String] {
        ([Accounts.active] + (companionKey.map { [$0] } ?? [])).filter { connections[$0]?.account != nil }
    }

    /// Chats of two networks are in the list, so it shows which one each is on.
    var showsServices: Bool { runningKeys.count > 1 }

    /// What the app shows, as a window title: the network, or the app's name for both.
    var title: String { showsServices ? "Hermes" : Accounts.service.name }

    func isRunning(_ key: String) -> Bool { runningKeys.contains(key) }

    func connectionState(of key: String) -> ConnectionState { connections[key]?.state ?? .disconnected }

    /// The account a chat is in.
    func accountKey(of threadID: String) -> String { threadAccounts[threadID] ?? Accounts.active }

    func account(in threadID: String) -> Account? { connections[accountKey(of: threadID)]?.account }

    /// Whether the chat's account is connected.
    func isConnected(_ threadID: String) -> Bool { connectionState(of: accountKey(of: threadID)) == .connected }

    /// Your own user ID in the chat.
    func selfID(in threadID: String) -> String? { account(in: threadID)?.id }

    /// Whether the user ID is yours, on either network.
    func isSelf(_ userID: String) -> Bool { connections.values.contains { $0.account?.id == userID } }

    func service(of threadID: String) -> MessagingService { service(ofAccount: accountKey(of: threadID)) }

    func service(ofPerson userID: String) -> MessagingService { service(ofAccount: accountKey(ofPerson: userID)) }

    private func service(ofAccount key: String) -> MessagingService {
        guard let account = connections[key]?.account else { return Accounts.service }
        return account.service ?? .messenger
    }

    /// The account someone is known in: a 1:1 chat has their ID, or they're in a chat or a search.
    private func accountKey(ofPerson userID: String) -> String {
        threadAccounts[userID] ?? personAccounts[userID]
            ?? conversationsByID.values.first { $0.participants.contains { $0.id == userID } }.map { accountKey(of: $0.id) }
            ?? Accounts.active
    }

    /// The account a request is for: the chat's or person's it's about.
    private func accountKey(method: String, subject: CoreBridge.Subject) -> String {
        if let threadID = subject.threadID { return accountKey(of: threadID) }
        if let userID = subject.userID ?? subject.userIDs?.first { return accountKey(ofPerson: userID) }
        // The encrypted backup is Messenger's.
        if method.hasPrefix("history.") { return Accounts.messengerKey }
        return Accounts.active
    }

    /// Starts the active account's companion, once that one is logged in.
    func startCompanion() {
        guard companionKey == nil, let companion = Accounts.companion else { return }
        companionKey = companion.key
        core.start(account: companion.key, dataDirectory: Accounts.folder(for: companion.key))
    }

    // MARK: - Queries

    /// Waits until the app is logged in with its chats loaded: a Shortcuts action, a
    /// notification's button or a share can launch it. False if it isn't logged in by then.
    func waitUntilReady(seconds: Int = 60) async -> Bool {
        for _ in 0..<(seconds * 2) where account == nil || conversations.isEmpty {
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                // Cancelled.
                return false
            }
        }
        return account != nil
    }

    func conversation(_ id: String) -> Conversation? { conversationsByID[id].map(display) }

    func messages(in threadID: String) -> [ChatMessage] { messagesByThread[threadID] ?? [] }

    func participantName(_ userID: String, in threadID: String) -> String {
        if isSelf(userID) { return "You" }
        guard let participant = conversationsByID[threadID]?.participants.first(where: { $0.id == userID }) else { return "Unknown" }
        return withNickname(participant).name
    }

    func participant(_ userID: String, in threadID: String) -> Participant? {
        conversationsByID[threadID]?.participants.first { $0.id == userID }.map(withNickname)
    }

    // MARK: - Prefer Nicknames

    /// Applies the Prefer Nicknames preference (View menu) when handing data to the UI: a
    /// contact's nickname replaces each participant's name, and a 1:1 chat's name follows the
    /// other person's. The stored data (conversationsByID) stays as the core sent it.
    private func display(_ conversation: Conversation) -> Conversation {
        guard ContactCards.shared.prefersNicknames else { return conversation }
        var result = conversation
        let originalName = conversation.name
        var otherNickname: String?
        // A group whose name was composed from the members' names gets each member's nickname
        // swapped in; a name set on Facebook (hasCustomName) is kept as-is.
        var groupName = conversation.name
        for index in result.participants.indices {
            let original = result.participants[index]
            let named = withNickname(original)
            result.participants[index] = named
            guard named.name != original.name else { continue }
            if !isSelf(original.id) { otherNickname = named.name }
            if conversation.isGroup, !conversation.hasCustomName, !original.name.isEmpty {
                groupName = groupName.replacingOccurrences(of: original.name, with: named.name)
            }
        }
        if !result.isGroup {
            if let otherNickname {
                result.name = otherNickname
                result.realName = originalName
            }
        } else if !conversation.hasCustomName, groupName != originalName {
            result.name = groupName
            result.realName = originalName
        }
        return result
    }

    /// The participant with their contact nickname (keeping their real name for the tooltip), if
    /// Prefer Nicknames is on and they have one.
    private func withNickname(_ participant: Participant) -> Participant {
        guard let nickname = ContactCards.shared.nickname(userID: participant.id, name: participant.name) else { return participant }
        var result = participant
        result.name = nickname
        result.realName = participant.name
        return result
    }

    /// Re-emits every chat and open thread so the UI (and the widget) pick up a change to the
    /// Prefer Nicknames preference. Nothing stored changes; only what the accessors return does.
    func reapplyNicknames() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.conversationsDirty = true
            self.notify(.conversations)
            for threadID in self.messagesByThread.keys {
                self.notify(.messages(threadID: threadID))
            }
        }
    }

    // MARK: - Commands

    func start() {
        core.start(account: Accounts.active, dataDirectory: AppData.folder)
    }

    func login(cookies: [String: String]) async throws {
        struct Params: Encodable { let cookies: [String: String] }
        try await core.call("login", Params(cookies: cookies), account: Accounts.active)
    }

    func logout(account key: String = Accounts.active) async {
        try? await core.call("logout", account: key)
        forgetAccount(key)
    }

    /// Drops everything of an account that was logged in (logged out, or its session ended).
    private func forgetAccount(_ key: String) {
        connections[key]?.account = nil
        conversationListRequests[key, default: 0] &+= 1
        if key == Accounts.active { isChatListLoaded = false }
        let isGone = { (threadID: String) in self.accountKey(of: threadID) == key }
        for id in conversationsByID.keys.filter(isGone) {
            conversationsByID[id] = nil
            noteConversationChange(id)
        }
        messagesByThread = messagesByThread.filter { !isGone($0.key) }
        hasMoreHistory = hasMoreHistory.filter { !isGone($0.key) }
        typing = typing.filter { !isGone($0.key) }
        markedUnread = markedUnread.filter { !isGone($0) }
        unseenReactions = unseenReactions.filter { !isGone($0.key) }
        personAccounts = personAccounts.filter { $0.value != key }
        resortConversations()
    }

    func userAgent() async -> String? {
        struct Result: Decodable { let userAgent: String }
        return try? await core.call("userAgent", as: Result.self).userAgent
    }

    func loadConversations() async {
        for key in runningKeys { await loadConversations(of: key) }
    }

    private func loadConversations(of key: String) async {
        conversationListRequests[key, default: 0] &+= 1
        let request = conversationListRequests[key]
        let revision = conversationRevision
        do {
            let list = try await core.call("threads.list", account: key, as: [Conversation].self)
            guard request == conversationListRequests[key] else { return }
            for conversation in list { threadAccounts[conversation.id] = key }
            let snapshot = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            // The list is complete for this account; the other one's chats stay.
            let own = ConversationSnapshot.merge(snapshot, current: conversationsByID,
                changes: conversationChanges.filter { accountKey(of: $0.key) == key }, since: revision)
            conversationsByID = conversationsByID.filter { accountKey(of: $0.key) != key }.merging(own) { $1 }
            if !list.isEmpty, key == Accounts.active { isChatListLoaded = true }
            resortConversations()
        } catch {
            core.log("threads.list failed: \(error)")
        }
    }

    func searchContacts(_ query: String) async -> [Participant] {
        await search("contacts.search", query, in: runningKeys)
    }

    /// Everyone found by the name who can be messaged, not only people you've chatted with: on
    /// both networks, or only on a chat's (to add them to it).
    func searchPeople(_ query: String, for threadID: String? = nil) async -> [Participant] {
        await search("contacts.searchPeople", query, in: threadID.map { [accountKey(of: $0)] } ?? runningKeys)
    }

    /// Searches the accounts at once, and alternates their results so both show at the top.
    private func search(_ method: String, _ query: String, in keys: [String]) async -> [Participant] {
        struct Params: Encodable { let text: String }
        let searches = keys.map { key in
            Task { (key, (try? await core.call(method, Params(text: query), account: key, as: [Participant].self)) ?? []) }
        }
        var found: [[Participant]] = []
        for search in searches {
            let (key, people) = await search.value
            for person in people { personAccounts[person.id] = key }
            found.append(people)
        }
        return (0..<(found.map(\.count).max() ?? 0))
            .flatMap { index in found.compactMap { $0.indices.contains(index) ? $0[index] : nil } }
            .map(withNickname)
    }

    /// Opens (creating if needed) the 1:1 chat with a contact.
    func openDirectChat(with userID: String) async throws -> Conversation {
        struct Params: Encodable { let userID: String }
        let key = accountKey(ofPerson: userID)
        let conversation = try await core.call("threads.open", Params(userID: userID), account: key, as: Conversation.self)
        threadAccounts[conversation.id] = key
        conversationsByID[conversation.id] = conversation
        noteConversationChange(conversation.id)
        resortConversations()
        return display(conversation)
    }

    /// Creates (and opens) a group chat with the given people.
    func createGroup(userIDs: [String]) async throws -> Conversation {
        struct Params: Encodable { let userIDs: [String] }
        let keys = Set(userIDs.map(accountKey(ofPerson:)))
        guard keys.count == 1, let key = keys.first else {
            throw CoreBridge.CoreError(message: "A group can’t have people from both Messenger and Instagram.")
        }
        let conversation = try await core.call("threads.createGroup", Params(userIDs: userIDs), account: key, as: Conversation.self)
        threadAccounts[conversation.id] = key
        conversationsByID[conversation.id] = conversation
        noteConversationChange(conversation.id)
        resortConversations()
        return display(conversation)
    }

    /// Adds people to a group chat; the updated member list arrives as a conversation event.
    func addParticipants(to threadID: String, userIDs: [String]) async throws {
        struct Params: Encodable { let threadID: String; let userIDs: [String] }
        try await core.call("threads.addParticipants", Params(threadID: threadID, userIDs: userIDs))
    }

    func loadMoreConversations() async {
        await callAll("threads.loadMore")
    }

    /// Sends a request to every connected account at once, and waits for them. A failure in one
    /// doesn't keep the other from being used; it's logged.
    func callAll(_ method: String, _ params: some Encodable = CoreBridge.Empty()) async {
        let calls = runningKeys.filter { connectionState(of: $0) == .connected }.map { key in
            Task {
                do { try await core.call(method, params, account: key) }
                catch { core.log("\(method) failed for \(service(ofAccount: key).name): \(error.localizedDescription)") }
            }
        }
        for call in calls { await call.value }
    }

    /// Loads the newest page for a thread (from the local database; the core
    /// fetches from the server in the background if it has nothing yet).
    func openThread(_ threadID: String) async {
        guard messagesByThread[threadID] == nil else { return }
        await loadPage(threadID, before: nil)
        fetchThreadExtras(threadID)
    }

    private var themesRefreshed: Set<String> = []

    /// Asks for the chat's thread row, whose theme ID lets the catalog's real gradient stops
    /// replace whatever a web read sampled. Once per chat per session.
    func refreshTheme(_ threadID: String) {
        guard themesRefreshed.insert(threadID).inserted else { return }
        Task {
            do {
                try await core.call("threads.refreshTheme", ThreadParams(threadID: threadID))
            } catch {
                themesRefreshed.remove(threadID)
            }
        }
    }

    /// Threads this session has already asked Messenger for extra data (active polls).
    private var fetchedExtras: Set<String> = []

    /// Pulls a group chat's active polls (not in history pages), once per chat per session, after
    /// its messages are loaded so a poll can anchor to one. The polls arrive as later events.
    private func fetchThreadExtras(_ threadID: String) {
        // Groups only (polls live in groups); proceed when the conversation isn't loaded yet.
        let conv = conversationsByID[threadID]
        guard conv == nil || (conv!.isGroup && !conv!.isEncrypted),
              fetchedExtras.insert(threadID).inserted else { return }
        Task { try? await core.call("threads.fetchExtras", ThreadParams(threadID: threadID)) }
    }

    /// Conversation › Refresh: throws away the chat's stored messages and loads them again from
    /// Messenger through LibHermes, including encrypted history.
    func resync(_ threadID: String) async {
        do {
            try await core.call("threads.resync", ThreadParams(threadID: threadID))
        } catch {
            core.log("threads.resync failed: \(error)")
            return
        }
        messagesByThread[threadID] = []
        hasMoreHistory[threadID] = nil
        notify(.messages(threadID: threadID))
        // First, so the page below doesn't fetch the server's history (an encrypted chat's
        // unencrypted past) before the native archive has loaded its latest page.
        if conversationsByID[threadID]?.isEncrypted == true {
            EncryptedHistoryImporter.shared.reimport(threadID: threadID)
        }
        await loadPage(threadID, before: nil)
        fetchedExtras.remove(threadID)
        fetchThreadExtras(threadID)
    }

    /// Lets loadOlderMessages try again after it found the start (more history may have been
    /// fetched into the database since, e.g. by a search).
    func resetHistoryEnd(_ threadID: String) {
        hasMoreHistory[threadID] = nil
    }

    /// Archive events update stored rows; reveal them through the next local page
    /// so a distant archive page cannot jump over cached, undisplayed messages.
    func historyPageLoaded(_ threadID: String) async {
        resetHistoryEnd(threadID)
        guard messagesByThread[threadID] != nil else { return }
        if messagesByThread[threadID]?.isEmpty == true {
            await loadPage(threadID, before: nil)
        } else {
            await loadOlderMessages(threadID)
        }
    }

    /// Whether the chat has older messages to load (stored, or on Messenger).
    func hasOlderMessages(_ threadID: String) -> Bool {
        hasMoreHistory[threadID] == true
    }

    /// Whether everything stored (and on Messenger's servers) is loaded.
    func reachedHistoryStart(_ threadID: String) -> Bool {
        hasMoreHistory[threadID] == false
    }

    /// Loads an older page. Returns false when there is nothing more to load.
    @discardableResult
    func loadOlderMessages(_ threadID: String) async -> Bool {
        guard hasMoreHistory[threadID] != false, !loadingHistory.contains(threadID) else { return false }
        let oldest = messagesByThread[threadID]?.first?.timestamp
        await loadPage(threadID, before: oldest)
        return true
    }

    /// The chat on facebook.com or instagram.com; the inbox there if its address can't be found.
    func webURL(for threadID: String) async -> URL? {
        struct Result: Decodable { let path: String }
        let path = try? await core.call("threads.browserPath", ThreadParams(threadID: threadID), as: Result.self).path
        let service = service(of: threadID)
        return service.url(path ?? service.inboxPath)
    }

    private var listingURLs: [String: URL] = [:]
    private var listingFetches: [String: Task<URL?, Never>] = [:]

    /// A Marketplace chat's listing on facebook.com (read from the chat's banner once, then kept).
    func listingURL(for threadID: String) async -> URL? {
        if let url = listingURLs[threadID] { return url }
        if let fetch = listingFetches[threadID] { return await fetch.value }
        let fetch = Task { () -> URL? in
            struct Result: Decodable { let url: String }
            let result = try? await core.call("threads.marketplaceListing", ThreadParams(threadID: threadID), as: Result.self)
            return result.flatMap { URL(string: $0.url) }
        }
        listingFetches[threadID] = fetch
        let url = await fetch.value
        listingFetches[threadID] = nil
        if let url { listingURLs[threadID] = url }
        return url
    }

    private var listingPrefetched: Set<String> = []

    /// Looks up the listing ahead of time, so its button opens it right away. A failed lookup
    /// (e.g. before connecting) is tried again the next time the chat's toolbar updates.
    func prefetchListingURL(for threadID: String) {
        guard connectionState(of: accountKey(of: threadID)) == .connected, listingPrefetched.insert(threadID).inserted else { return }
        Task {
            if await listingURL(for: threadID) == nil { listingPrefetched.remove(threadID) }
        }
    }

    // MARK: - Search

    /// The chat's stored messages containing the text (ignoring case and accents), oldest
    /// first; `hasMore` if Messenger has older history to fetch (fetchOlderForSearch).
    func searchMessages(in threadID: String, text: String) async -> MessagesPage? {
        struct Params: Encodable { let threadID: String; let text: String; let limit: Int }
        return try? await core.call("messages.search", Params(threadID: threadID, text: text, limit: 500), as: MessagesPage.self)
    }

    /// Fetches one page of older history from Messenger into the database (not into the
    /// loaded messages), so a search can find it.
    func fetchOlderForSearch(_ threadID: String) async -> FetchOlderResult? {
        try? await core.call("messages.fetchOlder", ThreadParams(threadID: threadID), as: FetchOlderResult.self)
    }

    /// The chat's newest stored messages, without fetching history or touching what the UI shows.
    func storedMessages(in threadID: String, limit: Int) async -> [ChatMessage] {
        struct Params: Encodable { let threadID: String; let limit: Int }
        let page = try? await core.call("messages.stored", Params(threadID: threadID, limit: limit), as: MessagesPage.self)
        return page?.messages ?? []
    }

    private func loadPage(_ threadID: String, before: Int64?) async {
        struct Params: Encodable { let threadID: String; let before: Int64?; let limit: Int; let noServer: Bool }
        loadingHistory.insert(threadID)
        defer { loadingHistory.remove(threadID) }
        let activity = before.map { _ in
            EncryptedHistoryImporter.shared.beginActivity(threadID: threadID, title: "Older saved messages", status: "Reading saved messages…")
        }
        // Read the encrypted archive before continuing into the conversation's unencrypted past.
        let noServer = conversationsByID[threadID]?.isEncrypted == true && EncryptedHistoryImporter.shared.holdsServerHistory(threadID)
        do {
            let page = try await core.call(
                "messages.list", Params(threadID: threadID, before: before, limit: 50, noServer: noServer), as: MessagesPage.self
            )
            hasMoreHistory[threadID] = page.hasMore
            var existing = messagesByThread[threadID] ?? []
            let known = Set(existing.map(\.id))
            if let activity {
                let count = page.messages.filter { !known.contains($0.id) }.count
                EncryptedHistoryImporter.shared.finishActivity(activity, status: "Loaded \(count) saved messages")
            }
            existing.append(contentsOf: page.messages.filter { !known.contains($0.id) })
            existing.sort { $0.timestamp < $1.timestamp }
            messagesByThread[threadID] = existing
            notify(.messages(threadID: threadID))
        } catch {
            if let activity { EncryptedHistoryImporter.shared.finishActivity(activity, status: "", error: error.localizedDescription) }
            core.log("messages.list failed: \(error)")
        }
    }

    /// Sends the attachments, then the text (like Messages). Photos and videos go together as one
    /// message (an album); other files each as their own. The reply target and the tagged people
    /// apply to the text.
    func send(text: String, mentions: [Mention] = [], attachments: [URL] = [], in threadID: String, replyTo: String? = nil) {
        struct TextParams: Encodable { let threadID: String; let text: String; let replyTo: String?; let mentions: [Mention] }
        struct MediaParams: Encodable { let threadID: String; let paths: [String] }
        Task {
            var album: [URL] = []
            var others: [URL] = []
            for url in attachments {
                do {
                    let prepared = try await Task.detached { try OutgoingMedia.prepare(url) }.value
                    if Self.isAlbumMedia(prepared) { album.append(prepared) } else { others.append(prepared) }
                } catch {
                    core.log("preparing \(url.lastPathComponent) failed: \(error)")
                }
            }
            let groups = (album.isEmpty ? [] : [album]) + others.map { [$0] }
            for group in groups {
                do {
                    try await core.call("messages.sendMedia", MediaParams(threadID: threadID, paths: group.map(\.path)))
                } catch {
                    core.log("messages.sendMedia failed for \(group.count) file(s): \(error)")
                }
            }
            guard !text.isEmpty else { return }
            do {
                try await core.call("messages.send", TextParams(threadID: threadID, text: text, replyTo: replyTo, mentions: mentions))
            } catch {
                core.log("messages.send failed: \(error)")
            }
        }
    }

    /// Photos and videos (not GIFs, which Messenger sends on their own).
    private static func isAlbumMedia(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension), type != .gif else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    /// Removes a message that failed to send (it only exists in this view model).
    func discard(_ message: ChatMessage) {
        messagesByThread[message.threadID]?.removeAll { $0.id == message.id }
        notify(.messages(threadID: message.threadID))
    }

    /// Sends a failed message again, with its text, files and reply target.
    func resend(_ message: ChatMessage) {
        discard(message)
        let files = message.attachments.compactMap { $0.localPath.map { URL(fileURLWithPath: $0) } }
        send(text: message.text, mentions: message.mentions ?? [], attachments: files, in: message.threadID,
             replyTo: message.replyTo?.messageID)
    }

    /// Pass an empty emoji to remove your reaction.
    func react(to message: ChatMessage, with emoji: String) {
        post("messages.react", MessageParams(message, emoji: emoji))
    }

    func edit(_ message: ChatMessage, text: String) async throws {
        try await core.call("messages.edit", MessageParams(message, text: text))
    }

    func unsend(_ message: ChatMessage) {
        post("messages.unsend", MessageParams(message))
    }

    /// Pins or unpins a message. Shown at once; syncs to Messenger.
    func setPinned(_ message: ChatMessage, pinned: Bool) {
        post("messages.setPinned", MessageParams(message, pinned: pinned))
    }

    /// The chat's pinned messages, newest pin first, fetched from the database (so old pins show
    /// even when their message isn't loaded).
    func pinnedMessages(in threadID: String) async -> [ChatMessage] {
        let page = try? await core.call("messages.pinned", ThreadParams(threadID: threadID), as: MessagesPage.self)
        return page?.messages ?? []
    }

    /// The chat's stored messages with pictures or videos, oldest first (the media viewer's list).
    func mediaMessages(in threadID: String) async -> [ChatMessage] {
        let page = try? await core.call("messages.media", ThreadParams(threadID: threadID), as: MessagesPage.self)
        return page?.messages ?? []
    }

    /// Whether the chat has any pinned messages (from the conversation, synchronously).
    func hasPinnedMessages(in threadID: String) -> Bool {
        !(conversation(threadID)?.pinnedMessageIDs ?? []).isEmpty
    }

    /// A request about one message.
    private struct MessageParams: Encodable {
        let threadID: String
        let messageID: String
        var emoji: String?
        var text: String?
        var pinned: Bool?

        init(_ message: ChatMessage, emoji: String? = nil, text: String? = nil, pinned: Bool? = nil) {
            threadID = message.threadID
            messageID = message.id
            self.emoji = emoji
            self.text = text
            self.pinned = pinned
        }
    }

    /// Sends a request the UI doesn't wait for (its result arrives as events). A failure is in
    /// the core's log.
    /// Connects to Messenger again at once if it's disconnected (ConnectionWatcher), instead of
    /// waiting for the next try. `reason` goes to the log.
    func reconnectNow(reason: String) {
        struct Params: Encodable { let text: String }
        for key in runningKeys where connectionState(of: key) == .disconnected {
            post("connection.reconnect", Params(text: reason), account: key)
        }
    }

    private func post(_ method: String, _ params: some Encodable, account: String? = nil) {
        Task { try? await core.call(method, params, account: account) }
    }

    // MARK: - Unseen reactions

    private static let unseenReactionsKey = Accounts.defaultsKey("UnseenReactions")

    /// Chats with reactions to your messages you haven't seen, with the newest one's time (ms).
    /// Messenger doesn't count reactions as unread and doesn't sync seeing them; the Dock badge
    /// counts them (DockBadge). Seeing them reads the chat (`markRead`), which other devices
    /// running Hermes get as a read at or after them. Kept across launches.
    private(set) var unseenReactions: [String: Int64] =
        (UserDefaults.standard.dictionary(forKey: unseenReactionsKey) as? [String: Int64]) ?? [:] {
        didSet { UserDefaults.standard.set(unseenReactions, forKey: Self.unseenReactionsKey) }
    }

    /// Reactions older than this aren't new (e.g. they came with backfilled messages).
    private static let unseenReactionMaxAge: Int64 = 24 * 60 * 60 * 1000

    private func noteUnseenReaction(_ event: ReactionEvent) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard now - event.timestamp < Self.unseenReactionMaxAge else { return }
        unseenReactions[event.threadID] = max(unseenReactions[event.threadID] ?? 0, event.timestamp)
        notify(.conversations)
    }

    /// Seen: the chat was viewed here (no `upTo`), or read anywhere at or after the reactions.
    func clearUnseenReactions(_ threadID: String, upTo timestamp: Int64 = .max) {
        guard let newest = unseenReactions[threadID], newest <= timestamp else { return }
        unseenReactions[threadID] = nil
        notify(.conversations)
    }

    /// Unread, or with reactions you haven't seen: marked in the chat list and the Dock badge.
    func isUnread(_ conversation: Conversation) -> Bool {
        conversation.unreadCount > 0 || unseenReactions[conversation.id] != nil
    }

    func markRead(_ threadID: String) {
        let hadUnseenReactions = unseenReactions[threadID] != nil
        clearUnseenReactions(threadID)
        markedUnread.remove(threadID)
        guard var conversation = conversationsByID[threadID] else { return }
        if conversation.unreadCount > 0 {
            conversation.unreadCount = 0
            conversationsByID[threadID] = conversation
            noteConversationChange(threadID)
            resortConversations()
        } else if !hadUnseenReactions {
            return
        }
        // Also when only reactions were new: the read moves past them, so the other devices
        // running Hermes clear them too ("threadRead").
        post("threads.markRead", ThreadParams(threadID: threadID))
    }

    func setTyping(_ isTyping: Bool, in threadID: String) {
        struct Params: Encodable { let threadID: String; let isTyping: Bool }
        post("threads.typing", Params(threadID: threadID, isTyping: isTyping))
    }

    // MARK: - Chat list actions

    private struct ToggleParams: Encodable { let threadID: String; let enabled: Bool }
    private struct ThreadParams: Encodable { let threadID: String }

    /// Chats the user marked unread: the open chat isn't marked read again until it's reopened
    /// or answered.
    private(set) var markedUnread: Set<String> = []

    func clearMarkedUnread(_ threadID: String) {
        markedUnread.remove(threadID)
    }

    /// Mark as Read / Mark as Unread (the menus).
    /// Chats (not requests) that are unread, marked unread or have reactions you haven't seen.
    var unreadConversations: [Conversation] {
        conversations.filter { !$0.isRequest && isUnread($0) }
    }

    /// Chat › Mark All as Read.
    func markAllRead() {
        for conversation in unreadConversations {
            markRead(conversation.id)
        }
    }

    func toggleRead(_ conversation: Conversation) {
        if isUnread(conversation) {
            markRead(conversation.id)
        } else {
            setUnread(true, threadID: conversation.id)
        }
    }

    func setUnread(_ unread: Bool, threadID: String) {
        if unread {
            markedUnread.insert(threadID)
        } else {
            markedUnread.remove(threadID)
        }
        post("threads.setUnread", ToggleParams(threadID: threadID, enabled: unread))
    }

    func setMuted(_ muted: Bool, threadID: String) {
        post("threads.mute", ToggleParams(threadID: threadID, enabled: muted))
    }

    /// Fetches a page of a request list from Messenger (the newest, or `more`: the next one);
    /// its chats arrive as updates.
    func loadRequests(_ list: RequestList, more: Bool = false) async {
        struct Params: Encodable { let requestList: String; let more: Bool }
        await callAll("requests.load", Params(requestList: list.rawValue, more: more))
    }

    // MARK: Polls

    /// Polls can be created in group chats that aren't encrypted, like on Messenger's web app
    /// (Instagram's has none).
    func canCreatePoll(in threadID: String) -> Bool {
        guard service(of: threadID) == .messenger, let conversation = conversation(threadID) else { return false }
        return conversation.isGroup && !conversation.isEncrypted && !conversation.isRequest
    }

    func createPoll(in threadID: String, question: String, options: [String]) async throws {
        struct Params: Encodable { let threadID: String; let text: String; let options: [String] }
        try await core.call("polls.create", Params(threadID: threadID, text: question, options: options))
    }

    /// Votes in a poll, or adds choices to it: `selected` is every option voted for (not only
    /// the changes); `added` are new options.
    func vote(in pollID: String, threadID: String, selected: [String], added: [NewPollOption]) async throws {
        struct Params: Encodable { let threadID: String; let pollID: String; let selected: [String]; let added: [NewPollOption] }
        try await core.call("polls.vote", Params(threadID: threadID, pollID: pollID, selected: selected, added: added))
    }

    /// Accepts a message request: the chat moves to your chats.
    func acceptRequest(_ threadID: String) async throws {
        try await core.call("requests.accept", ThreadParams(threadID: threadID))
        // One of your chats now, right away (the core's update comes after), so selecting it
        // shows it in the chat list.
        conversationsByID[threadID]?.requestList = nil
        noteConversationChange(threadID)
        resortConversations()
        flushChanges()
    }

    func deleteThread(_ threadID: String) async throws {
        try await core.call("threads.delete", ThreadParams(threadID: threadID))
    }

    func leaveThread(_ threadID: String) async throws {
        try await core.call("threads.leave", ThreadParams(threadID: threadID))
    }

    func renameGroup(_ threadID: String, to name: String) async throws {
        struct Params: Encodable { let threadID: String; let text: String }
        try await core.call("threads.rename", Params(threadID: threadID, text: name))
    }

    func block(userID: String) async throws {
        struct Params: Encodable { let userID: String }
        try await core.call("users.block", Params(userID: userID))
    }

    private struct EnabledParams: Encodable { let enabled: Bool }

    /// Tells Messenger whether the app is in use (it sends contacts' active status only then).
    func setAppActive(_ active: Bool) {
        for key in runningKeys { post("app.setActive", EnabledParams(enabled: active), account: key) }
    }

    /// Starts receiving the contact's online status for a 1:1 chat.
    func subscribePresence(_ threadID: String) {
        post("threads.subscribePresence", ThreadParams(threadID: threadID))
    }

    /// Files downloaded this session, by "messageID|attachmentID" (message events may predate the download).
    private var downloadedFiles: [String: URL] = [:]

    /// The attachment's local file if it's already downloaded, without downloading it.
    func downloadedFile(for attachment: Attachment, in message: ChatMessage) -> URL? {
        if let path = attachment.localPath, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        guard let url = downloadedFiles["\(message.id)|\(attachment.id)"],
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Returns a local file URL for an attachment, downloading (and decrypting) it if needed.
    func localFile(for attachment: Attachment, in message: ChatMessage) async throws -> URL {
        if let url = downloadedFile(for: attachment, in: message) {
            return url
        }
        struct Params: Encodable { let threadID: String; let messageID: String; let attachmentID: String }
        struct Result: Decodable { let path: String }
        let result = try await core.call(
            "media.download",
            Params(threadID: message.threadID, messageID: message.id, attachmentID: attachment.id),
            as: Result.self
        )
        let url = URL(fileURLWithPath: result.path)
        downloadedFiles["\(message.id)|\(attachment.id)"] = url
        return url
    }

    // MARK: - Events

    private func handleEvent(_ name: String, _ payload: Data, from key: String) {
        switch name {
        case "state":
            guard let event = core.decodeEvent(StateEvent.self, from: payload) else { return }
            connections[key, default: Connection()].state = event.state
            if event.state == .loggedOut {
                forgetAccount(key)
            } else if let account = event.account {
                let isNew = connections[key]?.account == nil
                connections[key]?.account = account
                if key == companionKey {
                    Accounts.recordLogin(account, for: key)
                    // The active account's are loaded by AppDelegate, which opens the window for them.
                    if isNew { Task { await loadConversations(of: key) } }
                }
            }
            notify(.connection)

        case "thread":
            guard let conversation = core.decodeEvent(Conversation.self, from: payload) else { return }
            threadAccounts[conversation.id] = key
            conversationsByID[conversation.id] = conversation
            noteConversationChange(conversation.id)
            resortConversations()

        case "historyActivity":
            if let activity = core.decodeEvent(HistoryActivityEvent.self, from: payload) {
                EncryptedHistoryImporter.shared.handleActivity(activity)
            }
        case "threadsLoaded":
            guard !isChatListLoaded, key == Accounts.active else { return }
            isChatListLoaded = true
            notify(.conversations)

        case "threadRemoved":
            guard let event = core.decodeEvent(ThreadRemovedEvent.self, from: payload) else { return }
            conversationsByID[event.threadID] = nil
            noteConversationChange(event.threadID)
            messagesByThread[event.threadID] = nil
            resortConversations()

        case "message", "historyMessage":
            guard let message = core.decodeEvent(ChatMessage.self, from: payload) else { return }
            upsert(message, historical: name == "historyMessage")
            if name == "message" { messageEvents.send(message) }

        case "incomingCall":
            guard let account = connections[key]?.account,
                  let event = core.decodeEvent(IncomingCallEvent.self, from: payload) else { return }
            if !event.isRinging || event.callerID != account.id { CallManager.shared.handle(event) }

        case "reaction":
            guard let event = core.decodeEvent(ReactionEvent.self, from: payload) else { return }
            // Also in the chat on screen, which marks it read (ChatViewController), so the
            // other devices learn it was seen.
            noteUnseenReaction(event)
            reactionEvents.send(event)

        case "threadRead":
            guard let event = core.decodeEvent(ThreadReadEvent.self, from: payload) else { return }
            clearUnseenReactions(event.threadID, upTo: event.timestamp)
            threadReadEvents.send(event)

        case "messageRemoved":
            guard let event = core.decodeEvent(MessageRemovedEvent.self, from: payload) else { return }
            messagesByThread[event.threadID]?.removeAll { $0.id == event.messageID }
            notify(.messages(threadID: event.threadID))

        case "pendingResolved":
            guard let event = core.decodeEvent(PendingResolvedEvent.self, from: payload) else { return }
            guard var list = messagesByThread[event.threadID],
                  let index = list.firstIndex(where: { $0.id == event.pendingID }) else { return }
            if event.error != nil {
                list[index].status = .failed
            } else if let messageID = event.messageID, list.contains(where: { $0.id == messageID }) {
                // The real message already arrived; drop the local echo.
                list.remove(at: index)
            }
            messagesByThread[event.threadID] = list
            notify(.messages(threadID: event.threadID))

        case "typing":
            guard let event = core.decodeEvent(TypingEvent.self, from: payload) else { return }
            setRemoteTyping(event)

        case "presence":
            guard var event = core.decodeEvent(PresenceEvent.self, from: payload) else { return }
            // Going offline without a time: keep the last time we saw them online.
            if !event.isOnline, event.lastSeen == 0, presence[event.userID]?.isOnline == true {
                event = PresenceEvent(userID: event.userID, isOnline: false,
                                      lastSeen: Int64(Date().timeIntervalSince1970 * 1000))
            } else if !event.isOnline, event.lastSeen == 0, let previous = presence[event.userID] {
                event = PresenceEvent(userID: event.userID, isOnline: false, lastSeen: previous.lastSeen)
            }
            presence[event.userID] = event
            notify(.presence(userID: event.userID))

        case "readReceipt":
            guard let event = core.decodeEvent(ReadReceiptEvent.self, from: payload),
                  var conversation = conversationsByID[event.threadID],
                  let index = conversation.participants.firstIndex(where: { $0.id == event.readerID }) else { return }
            conversation.participants[index].readWatermark = event.timestamp
            conversationsByID[event.threadID] = conversation
            noteConversationChange(event.threadID)
            notify(.messages(threadID: event.threadID))

        default:
            break
        }
    }

    private func upsert(_ message: ChatMessage, historical: Bool = false) {
        // Only keep messages for threads the UI has opened; the list view only needs the snippet.
        guard var list = messagesByThread[message.threadID] else { return }
        if let index = list.firstIndex(where: { $0.id == message.id }) {
            // Updates (a reaction, an edit) don't carry the local echo's ID; keep it, as the chat
            // knows the message by it (a new key would make it zoom in again as if arriving).
            var message = message
            if message.pendingID == nil { message.pendingID = list[index].pendingID }
            list[index] = message
        } else {
            if !HistoryMessageWindow.canInsert(timestamp: message.timestamp, oldestLoaded: list.first?.timestamp, historical: historical) {
                resetHistoryEnd(message.threadID)
                notify(.messages(threadID: message.threadID))
                return
            }
            // A confirmed outgoing message carries the ID of its local echo; replace the echo.
            if let pendingID = message.pendingID, pendingID != message.id {
                list.removeAll { $0.id == pendingID }
            }
            let insertAt = list.lastIndex(where: { $0.timestamp <= message.timestamp }).map { $0 + 1 } ?? 0
            list.insert(message, at: insertAt)
        }
        messagesByThread[message.threadID] = list
        if message.isFromMe == false {
            clearTyping(message.senderID, in: message.threadID)
        }
        notify(.messages(threadID: message.threadID))
    }

    private func setRemoteTyping(_ event: TypingEvent) {
        let key = "\(event.threadID)|\(event.senderID)"
        typingTimers[key]?.invalidate()
        if event.isTyping {
            typing[event.threadID, default: []].insert(event.senderID)
            // Messenger doesn't always send a "stopped typing" event.
            typingTimers[key] = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearTyping(event.senderID, in: event.threadID)
                }
            }
            notify(.typing(threadID: event.threadID))
        } else {
            clearTyping(event.senderID, in: event.threadID)
        }
    }

    private func clearTyping(_ userID: String, in threadID: String) {
        typingTimers.removeValue(forKey: "\(threadID)|\(userID)")?.invalidate()
        guard typing[threadID]?.remove(userID) != nil else { return }
        notify(.typing(threadID: threadID))
    }

    private func resortConversations() {
        conversationsDirty = true
        notify(.conversations)
    }

    /// Changes are coalesced and delivered on the next run loop pass, so a burst of
    /// sync events results in a single UI update.
    private func notify(_ change: Change) {
        if queuedChanges.isEmpty {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.flushChanges() }
            }
        }
        if !queuedChanges.contains(change) {
            queuedChanges.append(change)
        }
    }

    private func flushChanges() {
        if conversationsDirty {
            conversationsDirty = false
            let sorted = conversationsByID.values.sorted { $0.lastActivity > $1.lastActivity }
            conversations = sorted.filter { !$0.isRequest }.map(display)
            requests = sorted.filter(\.isRequest).map(display)
        }
        let pending = queuedChanges
        queuedChanges = []
        for change in pending {
            changes.send(change)
        }
    }
}
