import Foundation

@main
struct BrowserSignInHandoffTests {
    static func check(_ condition: Bool) { precondition(condition) }
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let cookies = ["c_user": "123", "xs": "test-session"]
        let first = try BrowserSignInHandoff.begin(accountKey: "account-one", service: .messenger, in: directory, now: now)
        check(try !BrowserSignInHandoff.complete(id: UUID().uuidString, cookies: cookies, in: directory, now: now))
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: ["c_user": "123"], in: directory, now: now))
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now.addingTimeInterval(BrowserSignInHandoff.lifetime + 1)))
        check(try BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now))
        let mode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("result.json").path)[.posixPermissions] as? NSNumber
        check(mode?.intValue == 0o600)
        let forged = BrowserSignInHandoff.Request(id: first.id, accountKey: "another-account", service: .messenger, createdAt: first.createdAt)
        check(BrowserSignInHandoff.take(for: forged, in: directory, now: now) == nil)
        check(BrowserSignInHandoff.take(for: first, in: directory, now: now) == cookies)
        check(BrowserSignInHandoff.take(for: first, in: directory, now: now) == nil)
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now))
        let second = try BrowserSignInHandoff.begin(accountKey: "account-two", service: .instagram, in: directory, now: now)
        BrowserSignInHandoff.cancel(first, in: directory)
        check(BrowserSignInHandoff.pending(in: directory, now: now) == second)
        // An Instagram sign-in only takes a whole Instagram session.
        let instagram = ["ds_user_id": "456", "sessionid": "test-session", "csrftoken": "token"]
        check(try !BrowserSignInHandoff.complete(id: second.id, cookies: cookies, in: directory, now: now))
        check(try !BrowserSignInHandoff.complete(id: second.id, cookies: instagram.filter { $0.key != "csrftoken" }, in: directory, now: now))
        check(try BrowserSignInHandoff.complete(id: second.id, cookies: instagram, in: directory, now: now))
        check(BrowserSignInHandoff.take(for: second, in: directory, now: now) == instagram)
        let third = try BrowserSignInHandoff.begin(accountKey: "account-three", service: .instagram, in: directory, now: now)
        BrowserSignInHandoff.cancel(third, in: directory)
        check(BrowserSignInHandoff.pending(in: directory, now: now) == nil)
        print("Browser sign-in handoff checks passed: account and service binding, nonce, expiry, cancellation, replay and private files.")
    }
}
