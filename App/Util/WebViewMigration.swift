import Foundation

/// Hermes 1.1.2 and earlier ran Messenger's web app in a hidden web view and read the encrypted
/// chats' history from its page. LibHermes now does that natively, so on an updated Mac:
/// - the web view's data (its Messenger sign-in and restored chats, often hundreds of MB) goes,
/// - so do the web importers' settings, for every account.
///
/// What else carries over is handled where it's used: the importers' queued work moves to the
/// native queue and the PIN is asked for once more (EncryptedHistoryImporter); messages read from
/// the page are replaced by the backup's copies as the history loads (LibHermes putMessage).
enum WebViewMigration {
    /// The web importers' settings: "<name>" for the first account, "<name>.<key>" for others.
    /// (WebRestoredAt stays until the account has been asked for its PIN.)
    private static let obsoleteSettings = ["WebDataVersion", "WebHistoryImporterState", "WebListedChats", "WebLoadOnDemand", "WebNetLog"]

    /// At launch. Nothing in the app uses WebKit any more, so the web view's data isn't open.
    static func run() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys
        where obsoleteSettings.contains(where: { key == $0 || key.hasPrefix($0 + ".") }) {
            defaults.removeObject(forKey: key)
        }
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let webData = library.appendingPathComponent("WebKit/\(bundleID)", isDirectory: true)
        guard FileManager.default.fileExists(atPath: webData.path) else { return }
        // Off the main thread: it can be many files.
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: webData)
        }
    }
}
