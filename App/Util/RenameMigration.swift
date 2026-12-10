import Foundation

/// The app's earlier identities: it was called MessengerMac, and until 0.9 its bundle ID was
/// com.kristofgruber.Hermes (a personal team; now it's the owner's paid one). On the first launch
/// under a new bundle ID, preferences and the account data folder (chats, keys and log)
/// move over. Runs before anything else.
enum RenameMigration {
    private static let oldName = "MessengerMac"

    static func run() {
        guard let newID = Bundle.main.bundleIdentifier, newID.hasSuffix(".Hermes") else { return }
        let prefix = String(newID.dropLast("Hermes".count))
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        move(support.appendingPathComponent(oldName, isDirectory: true), to: Accounts.root)

        // Newest first: a setting already present is not overwritten.
        let previousIDs = ["com.kristofgruber.Hermes", "com.kristofgruber.\(oldName)", prefix + oldName]
        var seen: Set<String> = [newID]
        for oldID in previousIDs where seen.insert(oldID).inserted {
            migrate(from: oldID, to: newID)
        }
    }

    private static func migrate(from oldID: String, to newID: String) {
        // The MessengerMac key is the one earlier versions set.
        let doneKey = oldID.hasSuffix(".\(oldName)") ? "MigratedFrom\(oldName)" : "MigratedFrom \(oldID)"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        if let old = defaults.persistentDomain(forName: oldID) {
            for (key, value) in old where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: doneKey)
    }

    /// Moves it if it's there and nothing is at the new place yet.
    private static func move(_ source: URL, to destination: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: destination.path) else { return }
        try? fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.moveItem(at: source, to: destination)
    }
}
