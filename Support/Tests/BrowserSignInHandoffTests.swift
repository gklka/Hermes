import Foundation

@main
struct BrowserSignInHandoffTests {
    static func check(_ condition: Bool) { precondition(condition) }
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let cookies = ["c_user": "123", "xs": "test-session"]
        let first = try BrowserSignInHandoff.begin(accountKey: "account-one", in: directory, now: now)
        check(try !BrowserSignInHandoff.complete(id: UUID().uuidString, cookies: cookies, in: directory, now: now))
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: ["c_user": "123"], in: directory, now: now))
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now.addingTimeInterval(BrowserSignInHandoff.lifetime + 1)))
        check(try BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now))
        let mode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("result.json").path)[.posixPermissions] as? NSNumber
        check(mode?.intValue == 0o600)
        let forged = BrowserSignInHandoff.Request(id: first.id, accountKey: "another-account", createdAt: first.createdAt)
        check(BrowserSignInHandoff.take(for: forged, in: directory, now: now) == nil)
        check(BrowserSignInHandoff.take(for: first, in: directory, now: now) == cookies)
        check(BrowserSignInHandoff.take(for: first, in: directory, now: now) == nil)
        check(try !BrowserSignInHandoff.complete(id: first.id, cookies: cookies, in: directory, now: now))
        let second = try BrowserSignInHandoff.begin(accountKey: "account-two", in: directory, now: now)
        BrowserSignInHandoff.cancel(first, in: directory)
        check(BrowserSignInHandoff.pending(in: directory, now: now) == second)
        BrowserSignInHandoff.cancel(second, in: directory)
        check(BrowserSignInHandoff.pending(in: directory, now: now) == nil)
        print("Browser sign-in handoff checks passed: account binding, nonce, expiry, cancellation, replay and private files.")
    }
}
