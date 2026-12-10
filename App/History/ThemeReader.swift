import Foundation

/// Themes and quick reactions come from native thread metadata and the HTTP theme catalog.
final class ThemeReader {
    static let shared = ThemeReader()
    private var reading: Set<String> = []
    func reset() { reading = [] }
    func refresh(threadID: String) async {
        guard !DemoMode.isOn, reading.insert(threadID).inserted else { return }
        defer { reading.remove(threadID) }
        struct Params: Encodable { let threadID: String }
        do { try await CoreBridge.shared.call("threads.refreshTheme", Params(threadID: threadID)) }
        catch { CoreBridge.shared.log("Theme refresh failed: \(error.localizedDescription)") }
    }
}
