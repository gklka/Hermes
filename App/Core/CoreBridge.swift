import Foundation

/// The active account's data folder (Accounts), Application Support/Hermes for the first one:
/// the core's databases, media and log, and the app's own caches.
enum AppData {
    nonisolated static let folder = DemoMode.folder ?? Accounts.folder(for: Accounts.active)
}

/// Thin JSON-RPC bridge to the Go core, which runs an engine per connected account (by its
/// `StoredAccount.key`).
///
/// Swift → Go: `MMRequest(account, {"id":…, "method":…, "params":…})`.
/// Go → Swift: a single C callback receiving the account and either
///   `{"type":"response","id":…,"result":…}` / `{"type":"response","id":…,"error":"…"}` or
///   `{"type":"event","event":"…","data":…}`.
final class CoreBridge {
    static let shared = CoreBridge()

    struct CoreError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    nonisolated struct Empty: Codable {}

    /// Called on the main thread for every event an account's engine emits.
    var onEvent: ((_ account: String, _ name: String, _ payload: Data) -> Void)?

    /// What a request is about, which tells the account it's for.
    struct Subject: Decodable {
        var threadID: String?
        var userID: String?
        var userIDs: [String]?
    }

    /// The account a request is for when the caller doesn't say (ChatStore knows whose chats and
    /// people are whose).
    var accountFor: ((_ method: String, _ subject: Subject) -> String)?

    private var nextID: Int64 = 0
    private var pending: [Int64: CheckedContinuation<Data, Error>] = [:]
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private init() {}

    func start(account: String, dataDirectory: URL) {
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        if DemoMode.isOn {
            DemoCore.shared.start()
            return
        }
        account.withCString { account in
            dataDirectory.path.withCString { path in
                MMStart(UnsafeMutablePointer(mutating: account), UnsafeMutablePointer(mutating: path), coreCallback)
            }
        }
    }

    /// `account`: whose engine; by default the one owning the chat or person in `params`.
    func call<Result: Decodable>(
        _ method: String,
        _ params: some Encodable = Empty(),
        account: String? = nil,
        as type: Result.Type
    ) async throws -> Result {
        let data = try await send(method, params, account: account)
        return try decoder.decode(ResultBox<Result>.self, from: data).result
    }

    func call(_ method: String, _ params: some Encodable = Empty(), account: String? = nil) async throws {
        _ = try await send(method, params, account: account)
    }

    private func subject(of params: some Encodable) -> Subject {
        (try? encoder.encode(params)).flatMap { try? decoder.decode(Subject.self, from: $0) } ?? Subject()
    }

    private func send(_ method: String, _ params: some Encodable, account: String?) async throws -> Data {
        let account = account ?? accountFor?(method, subject(of: params)) ?? Accounts.active
        nextID += 1
        let id = nextID
        let request = try encoder.encode(Request(id: id, method: method, params: params))
        if DemoMode.isOn {
            return DemoCore.shared.respond(method, try encoder.encode(params))
        }
        let json = String(decoding: request, as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            // Go copies the strings synchronously, so the pointers only need to live for the call.
            let sent = account.withCString { account in
                json.withCString { MMRequest(UnsafeMutablePointer(mutating: account), UnsafeMutablePointer(mutating: $0)) }
            }
            if sent == 0 {
                pending.removeValue(forKey: id)?.resume(throwing: CoreError(message: "This account isn't connected."))
            }
        }
    }

    fileprivate func handle(_ account: String, _ data: Data) {
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            NSLog("CoreBridge: undecodable message from core")
            return
        }
        switch envelope.type {
        case "response":
            guard let id = envelope.id, let continuation = pending.removeValue(forKey: id) else { return }
            if let error = envelope.error {
                continuation.resume(throwing: CoreError(message: error))
            } else {
                continuation.resume(returning: data)
            }
        case "event":
            if let name = envelope.event {
                onEvent?(account, name, data)
            }
        default:
            break
        }
    }

    /// Writes a line to the active account's log file (Application Support/Hermes/core.log).
    func log(_ text: String) {
        struct Params: Encodable { let text: String }
        Task { try? await call("log", Params(text: text), account: Accounts.active) }
    }

    /// Decodes the `data` field of an event envelope.
    func decodeEvent<T: Decodable>(_ type: T.Type, from payload: Data) -> T? {
        do {
            return try decoder.decode(EventBox<T>.self, from: payload).data
        } catch {
            NSLog("CoreBridge: failed to decode event \(T.self): \(error)")
            return nil
        }
    }

    private struct Request<P: Encodable>: Encodable {
        let id: Int64
        let method: String
        let params: P
    }

    private struct Envelope: Decodable {
        let type: String
        let id: Int64?
        let event: String?
        let error: String?
    }

    private struct ResultBox<R: Decodable>: Decodable {
        let result: R
    }

    private struct EventBox<T: Decodable>: Decodable {
        let data: T
    }
}

/// Invoked by Go on arbitrary threads. The strings are only valid during the call, so copy them first.
private nonisolated func coreCallback(_ account: UnsafePointer<CChar>?, _ message: UnsafePointer<CChar>?) {
    guard let account, let message else { return }
    let key = String(cString: account)
    let data = Data(bytes: message, count: strlen(message))
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            CoreBridge.shared.handle(key, data)
        }
    }
}
