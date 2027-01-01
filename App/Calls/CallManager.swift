import AppKit

/// Calling stays in the user's browser; incoming signals come from LibHermes.
final class CallManager {
    static let shared = CallManager()
    private var panel: IncomingCallPanel?
    private var callID: String?
    private var dismissTimer: Timer?

    func startCall(threadID: String, video: Bool) {
        Task {
            guard let url = await ChatStore.shared.webURL(for: threadID) else { return }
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
        let banner = IncomingCallPanel(name: caller?.name ?? conversation?.name ?? "Messenger",
            detail: IncomingCallPanel.detail(video: event.isVideo), conversation: conversation,
            imageURL: caller?.avatarURL, buttons: IncomingCallPanel.messengerButtons) { [weak self] button in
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
