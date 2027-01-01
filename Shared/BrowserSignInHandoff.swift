import Foundation
import Darwin

/// A short-lived, account-bound handoff between Hermes and its browser sign-in helper.
/// Neither cookies nor the request identifier are sent to a web server by this channel.
nonisolated enum BrowserSignInHandoff {
    struct Request: Codable, Equatable, Sendable {
        let id: String
        let accountKey: String
        let service: MessagingService
        let createdAt: Date
    }
    private struct Result: Codable {
        let request: Request
        let cookies: [String: String]
    }
    static let lifetime: TimeInterval = 10 * 60
    static var folder: URL? { ShareHandoff.container?.appendingPathComponent("BrowserSignIn", isDirectory: true) }

    static func begin(accountKey: String, service: MessagingService, in directory: URL, now: Date = Date()) throws -> Request {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let request = Request(id: UUID().uuidString, accountKey: accountKey, service: service, createdAt: now)
        try write(request, to: directory.appendingPathComponent("request.json"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("result.json"))
        return request
    }

    static func pending(in directory: URL, now: Date = Date()) -> Request? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("request.json")),
              let request = try? JSONDecoder().decode(Request.self, from: data),
              UUID(uuidString: request.id) != nil,
              now.timeIntervalSince(request.createdAt) >= -5,
              now.timeIntervalSince(request.createdAt) < lifetime else { return nil }
        return request
    }

    static func complete(id: String, cookies: [String: String], in directory: URL, now: Date = Date()) throws -> Bool {
        guard let request = pending(in: directory, now: now), request.id == id,
              valid(cookies, for: request.service) else { return false }
        try write(Result(request: request, cookies: cookies), to: directory.appendingPathComponent("result.json"))
        return true
    }

    static func take(for request: Request, in directory: URL, now: Date = Date()) -> [String: String]? {
        guard pending(in: directory, now: now) == request,
              let data = try? Data(contentsOf: directory.appendingPathComponent("result.json")),
              let result = try? JSONDecoder().decode(Result.self, from: data),
              result.request == request, valid(result.cookies, for: request.service) else { return nil }
        cancel(request, in: directory)
        return result.cookies
    }

    /// What the browser's session still lacks: the names of cookies, never their values.
    private struct Waiting: Codable, Equatable {
        let id: String
        let missing: [String]
    }

    static func reportMissing(_ names: [String], id: String, in directory: URL) {
        guard let request = pending(in: directory), request.id == id else { return }
        let needed = [request.service.userCookie] + request.service.sessionCookies
        let waiting = Waiting(id: id, missing: needed.filter(names.contains))
        // Reported every second: written only when it changes.
        guard waiting != readWaiting(in: directory) else { return }
        try? write(waiting, to: directory.appendingPathComponent("waiting.json"))
    }

    /// The cookies the sign-in tab lacks, or nil if the browser hasn't looked for them yet.
    static func missing(for request: Request, in directory: URL) -> [String]? {
        readWaiting(in: directory).flatMap { $0.id == request.id ? $0.missing : nil }
    }

    private static func readWaiting(in directory: URL) -> Waiting? {
        (try? Data(contentsOf: directory.appendingPathComponent("waiting.json")))
            .flatMap { try? JSONDecoder().decode(Waiting.self, from: $0) }
    }

    static func cancel(_ request: Request, in directory: URL) {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("request.json")),
              let current = try? JSONDecoder().decode(Request.self, from: data), current.id == request.id else { return }
        for file in ["request.json", "result.json", "waiting.json"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    private static func valid(_ cookies: [String: String], for service: MessagingService) -> Bool {
        guard let user = cookies[service.userCookie], !user.isEmpty, user.allSatisfy({ $0.isASCII && $0.isNumber }),
              service.sessionCookies.allSatisfy({ cookies[$0]?.isEmpty == false }), cookies.count <= 128,
              cookies.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= 131_072 else { return false }
        return cookies.allSatisfy { !$0.key.isEmpty && !$0.key.contains(where: { $0.isNewline }) && !$0.value.contains(where: { $0.isNewline }) }
    }

    private static func write<T: Encodable>(_ value: T, to destination: URL) throws {
        let data = try JSONEncoder().encode(value)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".handoff-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = try FileHandle(forWritingTo: temporary)
        do { try file.write(contentsOf: data); try file.synchronize(); try file.close() }
        catch { try? file.close(); throw error }
        guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
