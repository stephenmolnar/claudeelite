import Foundation
import Socket

/// Client for the Vault daemon's peer-verified Unix socket
/// (~/Library/Application Support/Vault/secrets.sock). Vault verifies us by
/// our pinned "ClaudeElite Dev" certificate (inventory entry
/// `com.claudeelite.app`); we verify it's really Vault (team W2R9K924TP).
///
/// Secret values never come back from scan/check — only key names and
/// locations. `get` returns values, but only for keys in our inventory scope.
/// All calls block on socket I/O: call from a background task.
enum VaultClient {

    struct VaultError: Error, LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { "\(message) [\(code)]" }
    }

    struct Source: Codable {
        var kind: String
        var path: String
        var table: String? = nil
        var id_column: String? = nil
        var columns: [String]? = nil
        var since_column: String? = nil
        var since: Double? = nil
        var extensions: [String]? = nil
        var modified_since: Double? = nil
    }

    struct ScanStatus: Codable {
        let state: String
        let progress: String
        let scanned_bytes: Int64
        let match_count: Int
        let truncated: Bool
        let error: String?
    }

    struct Match: Codable, Hashable {
        let source_index: Int
        let location: String
        let column: String?
        let byte_offset: Int
        let byte_length: Int
        let container_length: Int
        let context_hash: String
        let key: String
        let encoding: String
    }

    private static let config = SocketClientConfig(
        socketPath: "\(NSHomeDirectory())/Library/Application Support/Vault/secrets.sock",
        expectedServerBundleID: "com.stephen.vault",
        teamID: "W2R9K924TP"
    )

    private static let lock = NSLock()
    nonisolated(unsafe) private static var session: String?

    static var socketExists: Bool { FileManager.default.fileExists(atPath: config.socketPath) }

    // MARK: Transport

    private static func call(_ op: String, payload: Encodable? = nil, needsSession: Bool = true) throws -> Data? {
        func once(_ sess: String?) throws -> Socket.Wire.Response {
            let body = try payload.map { try JSONEncoder().encode($0) }
            let req = Socket.Wire.Request(op: op, request_id: UUID().uuidString, session: sess, payload: body)
            return try Socket.SocketClient.send(req, config: config)
        }
        var resp = try once(needsSession ? try currentSession() : nil)
        if !resp.ok, needsSession, resp.error_code == Socket.Wire.ErrorCode.sessionInvalid {
            lock.lock(); session = nil; lock.unlock()
            resp = try once(try currentSession())
        }
        guard resp.ok else {
            throw VaultError(code: resp.error_code ?? "error", message: resp.error ?? "Vault request failed")
        }
        return resp.payload
    }

    private static func currentSession() throws -> String {
        lock.lock(); let s = session; lock.unlock()
        if let s { return s }
        let req = Socket.Wire.Request(op: "enroll", request_id: UUID().uuidString, payload: try JSONEncoder().encode([String: String]()))
        let resp = try Socket.SocketClient.send(req, config: config)
        guard resp.ok, let h = resp.session else {
            throw VaultError(code: resp.error_code ?? "enroll", message: resp.error ?? "Vault enroll failed")
        }
        lock.lock(); session = h; lock.unlock()
        return h
    }

    private static func decode<T: Decodable>(_ t: T.Type, _ d: Data?) throws -> T {
        guard let d else { throw VaultError(code: "empty", message: "empty Vault response") }
        return try JSONDecoder().decode(T.self, from: d)
    }

    // MARK: Ops

    /// Enroll and report reachability. nil = ready; otherwise a reason.
    static func probe() -> String? {
        guard socketExists else { return "Vault daemon socket not found — is Vault installed?" }
        do { lock.lock(); session = nil; lock.unlock(); _ = try currentSession(); return nil }
        catch { return "\(error.localizedDescription)" }
    }

    static func get(_ key: String) throws -> String {
        struct R: Decodable { let value: String }
        return try decode(R.self, call("get", payload: ["key": key])).value
    }

    static func scanStart(_ sources: [Source]) throws -> (jobID: String, keysChecked: Int) {
        struct Req: Encodable { let sources: [Source] }
        struct R: Decodable { let job_id: String; let keys_checked: Int }
        let r = try decode(R.self, call("scan_start", payload: Req(sources: sources)))
        return (r.job_id, r.keys_checked)
    }

    static func scanStatus(_ job: String) throws -> ScanStatus {
        try decode(ScanStatus.self, call("scan_status", payload: ["job_id": job]))
    }

    static func scanResults(_ job: String) throws -> [Match] {
        struct Req: Encodable { let job_id: String; let offset: Int; let limit: Int }
        struct R: Decodable { let matches: [Match]; let total: Int }
        var out: [Match] = []
        while true {
            let r = try decode(R.self, call("scan_results", payload: Req(job_id: job, offset: out.count, limit: 150)))
            out += r.matches
            if r.matches.isEmpty || out.count >= r.total { return out }
        }
    }

    /// For each candidate: the Vault key it equals or contains, else nil.
    static func check(_ candidates: [String]) throws -> [String?] {
        struct R: Decodable { let keys: [String?] }
        var out: [String?] = []
        // Requests are capped at 64 KB per line — send in small batches.
        var batch: [String] = []
        var size = 0
        func flush() throws {
            guard !batch.isEmpty else { return }
            out += try decode(R.self, call("check", payload: ["candidates": batch])).keys
            batch = []; size = 0
        }
        for c in candidates {
            let n = min(c.utf8.count, 8_000)
            if size + n > 30_000 { try flush() }
            batch.append(String(c.prefix(8_000))); size += n
        }
        try flush()
        return out
    }

    static func stage(suggestedKey: String, value: String, kind: String, issuer: String,
                      note: String, source: String) throws -> String {
        struct Req: Encodable { let suggested_key, value, kind, issuer, note, source: String }
        struct R: Decodable { let stage_id: String }
        return try decode(R.self, call("stage", payload: Req(suggested_key: suggestedKey, value: value, kind: kind,
                                                             issuer: issuer, note: note, source: source))).stage_id
    }

    /// pending | stored | rejected | unknown (+ the key it was saved under)
    static func stageStatus(_ id: String) throws -> (state: String, key: String?) {
        struct R: Decodable { let state: String; let key: String? }
        let r = try decode(R.self, call("stage_status", payload: ["stage_id": id]))
        return (r.state, r.key)
    }
}
