import AppKit

/// Calling stays in the user's browser; incoming signals come from LibHermes.
final class CallManager {
    static let shared = CallManager()
    private var panel: IncomingCallPanel?
    private var callID: String?
    private var dismissTimer: Timer?

    func startCall(threadID: String, video: Bool) {
        Task {
            struct Params: Encodable { let threadID: String }
            struct Result: Decodable { let path: String }
            let path = (try? await CoreBridge.shared.call("threads.browserPath", Params(threadID: threadID), as: Result.self).path)
                ?? "/messages/t/\(threadID)/"
            guard let url = URL(string: "https://www.facebook.com\(path)") else { return }
            NSWorkspace.shared.open(url)
        }
    }

    func handle(_ event: IncomingCallEvent) {
        guard event.isRinging else {
            if event.id == callID { endSession() }
            return
        }
        guard event.id != callID else { return }
        endSession()
        callID = event.id
        let conversation = ChatStore.shared.conversation(event.threadID)
        let caller = ChatStore.shared.conversation(event.callerID)
        let buttons = [
            IncomingCallPanel.Button(index: 0, label: "Open Messenger", tone: "open"),
            IncomingCallPanel.Button(index: 1, label: "Dismiss", tone: ""),
        ]
        let banner = IncomingCallPanel(name: caller?.name ?? conversation?.name ?? "Messenger",
            detail: event.isVideo ? "Video call · answer in your browser" : "Audio call · answer in your browser",
            conversation: conversation, imageURL: caller?.avatarURL, buttons: buttons) { [weak self] button in
                if button.index == 0 { self?.startCall(threadID: event.threadID, video: event.isVideo) }
                self?.endSession()
            }
        panel = banner
        banner.present(ring: true)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.endSession() }
        }
    }

    func endSession() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        panel?.close()
        panel = nil
        callID = nil
    }
}
