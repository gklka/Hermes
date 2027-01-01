import AppKit
import Darwin

/// The Messenger and Instagram accounts on this Mac (File › Add Account, the Account menu). The app
/// runs the active one, chosen at launch (switching relaunches it), together with its `companion`:
/// an account on the other network, whose chats are in the same list. Each has its own data
/// folder and account-specific settings (`defaultsKey`). The first one keeps the
/// original places (Application Support/Hermes and settings without
/// a suffix). The main account (the first to log in) is the only one in Spotlight, Siri and
/// Shortcuts, the share sheet and the widget.
nonisolated struct StoredAccount: Codable, Hashable {
    /// Names its data folder, Application Support/Hermes/Accounts/<key> (empty: Hermes itself).
    let key: String
    /// Set once it has logged in.
    var userID: String?
    var name: String?
    /// The network it's on. Nil until chosen (a new account), and for Messenger accounts from
    /// before Hermes had Instagram.
    var service: MessagingService?
    /// Who the session cookies name, when that isn't `userID` (Instagram).
    var sessionUserID: String?
}

nonisolated enum Accounts {
    private static let listKey = "Accounts"
    private static let activeKey = "ActiveAccount"
    private static let mainKey = "MainAccount"
    private static let chatToOpenKey = "AccountChatToOpen"
    private static var defaults: UserDefaults { .standard }

    static let root = DemoMode.folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Hermes", isDirectory: true)

    static var all: [StoredAccount] {
        get { defaults.data(forKey: listKey).flatMap { try? JSONDecoder().decode([StoredAccount].self, from: $0) } ?? [] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: listKey) }
    }

    /// The ones that have logged in, as the Account menu lists them.
    static var loggedIn: [StoredAccount] { all.filter { $0.userID != nil } }

    /// The key of the account this run of the app is for.
    static let active: String = {
        var list = all
        if list.isEmpty {
            list = [StoredAccount(key: "")]
            all = list
        }
        let key = list.first { $0.key == defaults.string(forKey: activeKey) }?.key ?? list[0].key
        defaults.set(key, forKey: activeKey)
        return key
    }()

    static var current: StoredAccount? { all.first { $0.key == active } }

    /// The active account's network.
    static var service: MessagingService { current?.service ?? .messenger }

    /// Chooses the network the active account signs in to, before it has logged in.
    static func setService(_ service: MessagingService) {
        var list = all
        guard !DemoMode.isOn, let index = list.firstIndex(where: { $0.key == active }), list[index].userID == nil else { return }
        list[index].service = service
        all = list
    }

    /// The account shown together with the active one: the first on the other network (the main
    /// one if it is). Only one per network, as two accounts there can have chats with the same
    /// person, which have the same ID.
    static var companion: StoredAccount? {
        guard !DemoMode.isOn, let current, current.userID != nil else { return nil }
        let others = loggedIn.filter { ($0.service ?? .messenger) != service }
        return others.first { isMainAccount($0) } ?? others.first
    }

    /// Whether a Messenger account runs (Instagram has no encrypted chats to restore).
    static var hasMessenger: Bool { service == .messenger || companion != nil }

    /// The Messenger account that runs: the active one or its companion.
    static var messengerKey: String {
        service == .messenger ? active : companion?.key ?? active
    }

    static func folder(for key: String) -> URL {
        key.isEmpty ? root : root.appendingPathComponent("Accounts/\(key)", isDirectory: true)
    }

    /// A setting of an account's, by default the active one (the first one's are without a suffix).
    static func defaultsKey(_ key: String, for account: String = active) -> String {
        account.isEmpty ? key : "\(key).\(account)"
    }

    /// Whether the main account's chats are shown (it's the active one or its companion). If so,
    /// the chats shown are in Spotlight, Siri and Shortcuts.
    static var isMain: Bool {
        guard !DemoMode.isOn, let main = defaults.string(forKey: mainKey) else { return DemoMode.isOn }
        return main == active || main == companion?.key
    }

    static func isMainAccount(_ account: StoredAccount) -> Bool { defaults.string(forKey: mainKey) == account.key }

    static var main: StoredAccount? { all.first { isMainAccount($0) } }

    /// The account's picture, as the Account menu shows it.
    static func pictureFile(for key: String) -> URL { folder(for: key).appendingPathComponent("account.png") }

    // MARK: - Changes

    /// Logged in (or reconnected): remembers who it is. The first account to log in is the main one.
    @MainActor
    static func recordLogin(_ account: Account, for key: String = active) {
        guard !DemoMode.isOn else { return }
        var list = all
        guard let index = list.firstIndex(where: { $0.key == key }) else { return }
        list[index].userID = account.id
        list[index].name = account.name
        list[index].service = account.service ?? .messenger
        list[index].sessionUserID = account.sessionUserID
        all = list
        if main == nil { defaults.set(key, forKey: mainKey) }
    }

    /// Demo mode's sample accounts (their pictures are in their folders already); the first is
    /// the active and main one.
    static func showDemo(_ accounts: [StoredAccount]) {
        guard DemoMode.isOn, let first = accounts.first else { return }
        all = accounts
        defaults.set(first.key, forKey: mainKey)
    }

    /// Saves the account's picture for the Account menu.
    @MainActor
    static func savePicture(of account: Account) async {
        guard !DemoMode.isOn else { return }
        guard let url = account.avatarURL.flatMap(URL.init(string:)) else {
            CoreBridge.shared.log("Accounts: no picture for the account")
            return
        }
        guard let image = await ImageCache.shared.image(for: url),
              let png = RoundAvatar.image(image, name: account.name, size: 64).pngData else {
            CoreBridge.shared.log("Accounts: couldn't load the account's picture")
            return
        }
        do {
            try png.write(to: pictureFile(for: active))
        } catch {
            CoreBridge.shared.log("Accounts: couldn't save the account's picture: \(error)")
        }
    }

    /// The account that logged in in this one's place, if it's already on this Mac.
    static func existing(for cookies: [String: String], service: MessagingService) -> StoredAccount? {
        guard let userID = cookies[service.userCookie] else { return nil }
        return all.first {
            $0.key != active && ($0.service ?? .messenger) == service && ($0.sessionUserID ?? $0.userID) == userID
        }
    }

    /// The relaunched core validates the fresh session before saving it, preserving
    /// this account's messages and backup keys instead of logging in from scratch.
    static func stageBrowserSession(_ cookies: [String: String], for account: StoredAccount) throws {
        guard let userID = account.sessionUserID ?? account.userID,
              cookies[(account.service ?? .messenger).userCookie] == userID else { throw CocoaError(.validationMissingMandatoryProperty) }
        struct Session: Encodable { let userID: String; let createdAt: TimeInterval; let cookies: [String: String] }
        let directory = folder(for: account.key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".session-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let data = try JSONEncoder().encode(Session(userID: userID, createdAt: Date().timeIntervalSince1970, cookies: cookies))
        let file = try FileHandle(forWritingTo: temporary)
        do { try file.write(contentsOf: data); try file.synchronize(); try file.close() }
        catch { try? file.close(); throw error }
        guard rename(temporary.path, directory.appendingPathComponent("browser-session.json").path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Adds a new account on the network and relaunches with it, showing the login.
    @MainActor
    static func add(_ service: MessagingService) {
        let account = StoredAccount(key: String(UUID().uuidString.prefix(8)).lowercased(), service: service)
        all.append(account)
        switchTo(account.key)
    }

    /// Relaunches the app with the account; `chat` ("<thread ID>" or "<thread ID>|<message ID>")
    /// opens once its chats are loaded. A new account that didn't log in isn't kept.
    @MainActor
    static func switchTo(_ key: String, openingChat chat: String? = nil) {
        if key != active, current?.userID == nil {
            remove(active)
        }
        defaults.set(key, forKey: activeKey)
        defaults.set(chat, forKey: chatToOpenKey)
        relaunch()
    }

    /// The chat to open after switching accounts, once.
    static func takeChatToOpen() -> (threadID: String, messageID: String?)? {
        guard let chat = defaults.string(forKey: chatToOpenKey) else { return nil }
        defaults.removeObject(forKey: chatToOpenKey)
        let parts = chat.split(separator: "|", maxSplits: 1).map(String.init)
        guard let threadID = parts.first else { return nil }
        return (threadID, parts.count > 1 ? parts[1] : nil)
    }

    /// The active account logged out: it's forgotten, unless it's the only one (then its folder
    /// waits for the next login). Returns the account to switch to.
    static func loggedOut() -> StoredAccount? {
        try? FileManager.default.removeItem(at: pictureFile(for: active))
        guard loggedIn.contains(where: { $0.key != active }) else {
            var list = all
            if let index = list.firstIndex(where: { $0.key == active }) {
                list[index].userID = nil
                list[index].name = nil
                // The next login chooses again.
                list[index].service = nil
                list[index].sessionUserID = nil
            }
            all = list
            return nil
        }
        remove(active)
        // The main account first.
        return main ?? loggedIn.first
    }

    /// Forgets the account. Its folder is removed at the next launch.
    static func remove(_ key: String) {
        guard all.contains(where: { $0.key == key }) else { return }
        all = all.filter { $0.key != key }
        if defaults.string(forKey: mainKey) == key {
            // The next one to have logged in becomes the main account.
            defaults.set(loggedIn.first?.key, forKey: mainKey)
        }
    }

    /// At launch: deletes what's left of removed accounts.
    @MainActor
    static func cleanUp() {
        guard !DemoMode.isOn else { return }
        let keys = Set(all.map(\.key))
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root.appendingPathComponent("Accounts", isDirectory: true), includingPropertiesForKeys: nil)) ?? []
        for folder in folders where !keys.contains(folder.lastPathComponent) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Opens the app again once this copy has quit, so only one account ever runs.
    @MainActor
    private static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
            Bundle.main.bundlePath, String(ProcessInfo.processInfo.processIdentifier),
        ]
        do {
            try process.run()
        } catch {
            CoreBridge.shared.log("Accounts: couldn't relaunch: \(error)")
        }
        NSApp.terminate(nil)
    }
}

private extension NSImage {
    var pngData: Data? {
        guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}
