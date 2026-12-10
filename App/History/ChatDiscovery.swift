import Foundation

/// The native LightSpeed connection pages regular and encrypted thread lists.
final class ChatDiscovery {
    static let shared = ChatDiscovery()
    static let listedChatsDidChange = Notification.Name("NativeChatListDidChange")
    private(set) var isLoadingMoreChats = false
    var activityItems: [EncryptedHistoryImporter.ActivityItem] {
        guard isLoadingMoreChats else { return [] }
        return [.init(threadID: nil, section: .now, kind: .running, title: "Chat list",
            status: "Loading chats…", progress: nil, date: nil, duration: nil, name: "Messenger chats")]
    }
    func start() { Task { await runOnce() } }
    func stop() { isLoadingMoreChats = false }
    func loadMore() { Task { await runOnce(loadOlder: true) } }
    func runOnce(loadOlder: Bool = false) async {
        guard !isLoadingMoreChats, !DemoMode.isOn, ChatStore.shared.connectionState == .connected else { return }
        isLoadingMoreChats = true
        notify()
        defer { isLoadingMoreChats = false; notify() }
        do { try await CoreBridge.shared.call(loadOlder ? "threads.loadMore" : "threads.refresh") }
        catch { CoreBridge.shared.log("Chat discovery failed: \(error.localizedDescription)") }
        await ChatStore.shared.loadConversations()
        if !loadOlder { EncryptedHistoryImporter.shared.chatsLoaded(refreshPreviews: true) }
    }
    private func notify() {
        NotificationCenter.default.post(name: Self.listedChatsDidChange, object: self)
        NotificationCenter.default.post(name: EncryptedHistoryImporter.activityDidChange, object: self)
    }
}
