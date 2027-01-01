import Foundation
import os
import SafariServices

/// Receives messages only from this bundled Safari extension, never from web pages.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SafariSignIn", category: "SignIn")
    private static let waitingReasons: Set<String> = [
        "verification", "login-page", "login-page-with-session", "no-session", "not-accepted",
    ]

    func beginRequest(with context: NSExtensionContext) {
        var response: [String: Any] = ["allowed": false]
        if let item = context.inputItems.first as? NSExtensionItem,
           let message = item.userInfo?[SFExtensionMessageKey] as? [String: Any],
           let directory = BrowserSignInHandoff.folder,
           let pending = BrowserSignInHandoff.pending(in: directory) {
            switch message["operation"] as? String {
            case "status":
                response = ["allowed": true, "request": pending.id]
            case "authorize":
                response = ["allowed": message["request"] as? String == pending.id]
            case "complete":
                if let id = message["request"] as? String, let cookies = message["cookies"] as? [String: String] {
                    response = ["allowed": (try? BrowserSignInHandoff.complete(id: id, cookies: cookies, in: directory)) == true]
                }
            case "waiting":
                // Why sign-in hasn't continued yet: only known names, never what the page sent.
                if let reason = message["reason"] as? String, Self.waitingReasons.contains(reason) {
                    Self.logger.notice("Sign-in waiting: \(reason, privacy: .public)")
                }
            default: break
            }
        }
        let reply = NSExtensionItem()
        reply.userInfo = [SFExtensionMessageKey: response]
        context.completeRequest(returningItems: [reply])
    }
}
