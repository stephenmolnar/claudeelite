import Foundation
import CryptoKit
import SQLite3
import Socket

/// Leak scanning + staging ops. Both are built so secret VALUES never leave
/// Vault to a client:
///
///   • scan_* — the client names stores on disk (SQLite tables, files); the
///     daemon reads them itself and answers with key names + byte locations
///     of every stored secret it finds. Clients can't submit guesses to test.
///   • check  — "is this string (or something inside it) already in Vault?"
///     → key name or nil. Used to decide between redact vs. add-to-Vault.
///   • stage  — a client hands Vault a value it found; it waits in memory
///     until the user approves it in Vault.app (the only keychain writer).
///   • pending_list / pending_resolve — Vault.app only.
public extension VaultWire.Op {
    static let scanStart      = "scan_start"
    static let scanStatus     = "scan_status"
    static let scanResults    = "scan_results"
    static let check          = "check"
    static let stage          = "stage"
    static let stageStatus    = "stage_status"
    static let pendingList    = "pending_list"
    static let pendingResolve = "pending_resolve"
}

public enum ScanWire {

    public struct Source: Codable, Sendable {
        /// "sqlite" or "files"
        public let kind: String
        public let path: String
        // sqlite
        public let table: String?
        public let id_column: String?
        public let columns: [String]?
        public let since_column: String?
        public let since: Double?
        // files
        public let extensions: [String]?
        public let modified_since: Double?

        public init(kind: String, path: String, table: String? = nil, id_column: String? = nil,
                    columns: [String]? = nil, since_column: String? = nil, since: Double? = nil,
                    extensions: [String]? = nil, modified_since: Double? = nil) {
            self.kind = kind; self.path = path; self.table = table; self.id_column = id_column
            self.columns = columns; self.since_column = since_column; self.since = since
            self.extensions = extensions; self.modified_since = modified_since
        }
    }

    public struct StartRequest: Codable, Sendable {
        public let sources: [Source]
        public init(sources: [Source]) { self.sources = sources }
    }
    public struct StartResponse: Codable, Sendable {
        public let job_id: String
        public let keys_checked: Int
    }

    public struct JobRequest: Codable, Sendable {
        public let job_id: String
        public let offset: Int?
        public let limit: Int?
        public init(job_id: String, offset: Int? = nil, limit: Int? = nil) {
            self.job_id = job_id; self.offset = offset; self.limit = limit
        }
    }

    public struct StatusResponse: Codable, Sendable {
        public let state: String          // running | done | failed
        public let progress: String
        public let scanned_bytes: Int64
        public let match_count: Int
        public let truncated: Bool
        public let error: String?
    }

    public struct Match: Codable, Sendable {
        public let source_index: Int
        /// sqlite: value of id_column; files: absolute path
        public let location: String
        public let column: String?
        public let byte_offset: Int
        public let byte_length: Int
        /// Total byte length of the cell / file at scan time.
        public let container_length: Int
        /// sha256 (hex, first 16) of the ≤16 bytes before + ≤16 bytes after the
        /// match. Lets the client confirm the bytes haven't moved before it
        /// redacts, without Vault revealing the value itself.
        public let context_hash: String
        public let key: String
        /// "raw" or "json" (value appeared JSON-string-escaped)
        public let encoding: String
    }

    public struct ResultsResponse: Codable, Sendable {
        public let matches: [Match]
        public let total: Int
    }

    public struct CheckRequest: Codable, Sendable {
        public let candidates: [String]
        public init(candidates: [String]) { self.candidates = candidates }
    }
    public struct CheckResponse: Codable, Sendable {
        /// Parallel to `candidates`: the Vault key the candidate equals or
        /// contains, or nil.
        public let keys: [String?]
    }

    public struct StageRequest: Codable, Sendable {
        public let suggested_key: String
        public let value: String
        public let kind: String
        public let issuer: String
        public let note: String
        public let source: String
        public init(suggested_key: String, value: String, kind: String, issuer: String, note: String, source: String) {
            self.suggested_key = suggested_key; self.value = value; self.kind = kind
            self.issuer = issuer; self.note = note; self.source = source
        }
    }
    public struct StageResponse: Codable, Sendable {
        public let stage_id: String
    }
    public struct StageStatusRequest: Codable, Sendable {
        public let stage_id: String
        public init(stage_id: String) { self.stage_id = stage_id }
    }
    public struct StageStatusResponse: Codable, Sendable {
        public let state: String          // pending | stored | rejected | unknown
        public let key: String?
    }

    public struct PendingItem: Codable, Sendable, Identifiable {
        public var id: String { stage_id }
        public let stage_id: String
        public let app: String
        public let suggested_key: String
        public let value: String
        public let kind: String
        public let issuer: String
        public let note: String
        public let source: String
        public let created_at: Double
    }
    public struct PendingListResponse: Codable, Sendable {
        public let items: [PendingItem]
    }
    public struct PendingResolveRequest: Codable, Sendable {
        public let stage_id: String
        public let stored: Bool
        public let key: String?
        public init(stage_id: String, stored: Bool, key: String?) {
            self.stage_id = stage_id; self.stored = stored; self.key = key
        }
    }
}

// MARK: - Engine

final class ScanJob: @unchecked Sendable {
    let id = UUID().uuidString
    let app: String
    let createdAt = Date()
    private let lock = NSLock()
    private(set) var state = "running"
    private(set) var progress = "starting"
    private(set) var scannedBytes: Int64 = 0
    private(set) var matches: [ScanWire.Match] = []
    private(set) var truncated = false
    private(set) var error: String?
    static let maxMatches = 50_000

    init(app: String) { self.app = app }

    func set(progress p: String) { lock.lock(); progress = p; lock.unlock() }
    func add(bytes n: Int) { lock.lock(); scannedBytes += Int64(n); lock.unlock() }
    func add(_ m: ScanWire.Match) {
        lock.lock(); defer { lock.unlock() }
        if matches.count < Self.maxMatches { matches.append(m) } else { truncated = true }
    }
    func finish(error e: String? = nil) {
        lock.lock(); state = e == nil ? "done" : "failed"; error = e
        progress = e ?? "done"; lock.unlock()
    }
    func status() -> ScanWire.StatusResponse {
        lock.lock(); defer { lock.unlock() }
        return .init(state: state, progress: progress, scanned_bytes: scannedBytes,
                     match_count: matches.count, truncated: truncated, error: error)
    }
    func page(offset: Int, limit: Int) -> ScanWire.ResultsResponse {
        lock.lock(); defer { lock.unlock() }
        let lo = min(max(0, offset), matches.count)
        let hi = min(lo + max(1, limit), matches.count)
        return .init(matches: Array(matches[lo..<hi]), total: matches.count)
    }
}

struct Needle {
    let key: String
    let bytes: [UInt8]
    let encoding: String
}

enum ScanEngine {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var jobs: [String: ScanJob] = [:]
    private static let queue = DispatchQueue(label: "vault.scan", qos: .utility, attributes: .concurrent)

    static func job(_ id: String) -> ScanJob? {
        lock.lock(); defer { lock.unlock() }
        return jobs[id]
    }

    /// Every stored secret ≥ 8 bytes, as raw + JSON-escaped needles.
    static func needles() -> [Needle] {
        var out: [Needle] = []
        for account in KeychainStore.allAccounts() {
            guard let v = KeychainStore.read(account: account), v.utf8.count >= 8 else { continue }
            let raw = Array(v.utf8)
            out.append(Needle(key: account, bytes: raw, encoding: "raw"))
            let esc = jsonEscaped(v)
            if esc != v { out.append(Needle(key: account, bytes: Array(esc.utf8), encoding: "json")) }
        }
        return out
    }

    static func jsonEscaped(_ s: String) -> String {
        guard let d = try? JSONEncoder().encode(s), var str = String(data: d, encoding: .utf8) else { return s }
        str.removeFirst(); str.removeLast()
        return str
    }

    static func start(sources: [ScanWire.Source], app: String) -> (ScanJob, Int) {
        let job = ScanJob(app: app)
        let ns = needles()
        lock.lock()
        // Keep the registry small: drop finished jobs older than an hour.
        jobs = jobs.filter { $0.value.state == "running" || Date().timeIntervalSince($0.value.createdAt) < 3600 }
        jobs[job.id] = job
        lock.unlock()
        queue.async {
            for (i, src) in sources.enumerated() {
                switch src.kind {
                case "sqlite": scanSQLite(src, index: i, needles: ns, job: job)
                case "files":  scanFiles(src, index: i, needles: ns, job: job)
                default: break
                }
            }
            let st = job.status()
            job.finish()
            DispatchQueue.main.async {
                AuditLog.shared.record("scan-done", account: "", app: app,
                                       note: "job=\(job.id) matches=\(st.match_count) bytes=\(st.scanned_bytes)")
            }
        }
        return (job, Set(ns.map(\.key)).count)
    }

    static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
    }

    static func allowedPath(_ p: String) -> Bool {
        let std = (p as NSString).standardizingPath
        return std.hasPrefix(NSHomeDirectory() + "/")
    }

    private static func contextHash(_ buf: UnsafeRawBufferPointer, offset: Int, length: Int) -> String {
        let lo = max(0, offset - 16)
        let hi = min(buf.count, offset + length + 16)
        var h = SHA256()
        h.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buf[lo..<offset]))
        h.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buf[(offset + length)..<hi]))
        return h.finalize().map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// Every occurrence of every needle in `buf`.
    private static func search(_ buf: UnsafeRawBufferPointer, needles: [Needle],
                               emit: (Needle, Int, String) -> Void) {
        guard let base = buf.baseAddress, buf.count > 0 else { return }
        for n in needles where n.bytes.count <= buf.count {
            n.bytes.withUnsafeBytes { nb in
                var start = 0
                while start + n.bytes.count <= buf.count,
                      let hit = memmem(base + start, buf.count - start, nb.baseAddress!, n.bytes.count) {
                    let off = base.distance(to: UnsafeRawPointer(hit))
                    emit(n, off, contextHash(buf, offset: off, length: n.bytes.count))
                    start = off + n.bytes.count
                }
            }
        }
    }

    static func scanSQLite(_ src: ScanWire.Source, index: Int, needles: [Needle], job: ScanJob) {
        guard allowedPath(src.path), let table = src.table, isIdentifier(table),
              let idCol = src.id_column, isIdentifier(idCol),
              let cols = src.columns, !cols.isEmpty, cols.allSatisfy(isIdentifier) else {
            job.set(progress: "skipped invalid sqlite source \(index)"); return
        }
        var db: OpaquePointer?
        let uri = "file:\(src.path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            job.set(progress: "could not open \(src.path)"); sqlite3_close(db); return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var sql = "SELECT \(idCol), \(cols.joined(separator: ", ")) FROM \(table)"
        let useSince = src.since_column.map(isIdentifier) == true && src.since != nil
        if useSince { sql += " WHERE \(src.since_column!) > ?" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            job.set(progress: "bad query on \(src.path): \(String(cString: sqlite3_errmsg(db)))"); return
        }
        defer { sqlite3_finalize(stmt) }
        if useSince { sqlite3_bind_double(stmt, 1, src.since!) }
        let name = (src.path as NSString).lastPathComponent
        var rows = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows += 1
            if rows % 20_000 == 0 { job.set(progress: "\(name): \(rows) rows") }
            guard let idC = sqlite3_column_text(stmt, 0) else { continue }
            let rowID = String(cString: idC)
            for (ci, col) in cols.enumerated() {
                let c = Int32(ci + 1)
                guard let p = sqlite3_column_blob(stmt, c) else { continue }
                let n = Int(sqlite3_column_bytes(stmt, c))
                let buf = UnsafeRawBufferPointer(start: p, count: n)
                job.add(bytes: n)
                search(buf, needles: needles) { nd, off, ctx in
                    job.add(.init(source_index: index, location: rowID, column: col, byte_offset: off,
                                  byte_length: nd.bytes.count, container_length: n, context_hash: ctx,
                                  key: nd.key, encoding: nd.encoding))
                }
            }
        }
        job.set(progress: "\(name): \(rows) rows scanned")
    }

    static func scanFiles(_ src: ScanWire.Source, index: Int, needles: [Needle], job: ScanJob) {
        guard allowedPath(src.path) else { job.set(progress: "skipped path outside home"); return }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else { return }
        let exts = Set((src.extensions ?? []).map { $0.lowercased() })
        var paths: [String] = []
        if isDir.boolValue {
            let root = URL(fileURLWithPath: src.path)
            let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                                  options: [.skipsPackageDescendants])
            while let u = e?.nextObject() as? URL {
                let comps = u.pathComponents
                if comps.contains(".build") || comps.contains("node_modules") || comps.contains(".git") {
                    e?.skipDescendants(); continue
                }
                guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                if !exts.isEmpty && !exts.contains(u.pathExtension.lowercased()) { continue }
                if let since = src.modified_since,
                   let m = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   m.timeIntervalSince1970 <= since { continue }
                paths.append(u.path)
            }
        } else {
            paths = [src.path]
        }
        for (i, path) in paths.enumerated() {
            if i % 200 == 0 { job.set(progress: "\((src.path as NSString).lastPathComponent): \(i)/\(paths.count) files") }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { continue }
            job.add(bytes: data.count)
            data.withUnsafeBytes { buf in
                search(buf, needles: needles) { nd, off, ctx in
                    job.add(.init(source_index: index, location: path, column: nil, byte_offset: off,
                                  byte_length: nd.bytes.count, container_length: data.count, context_hash: ctx,
                                  key: nd.key, encoding: nd.encoding))
                }
            }
        }
    }

    /// Key whose value equals the candidate or appears inside it.
    static func check(_ candidates: [String]) -> [String?] {
        var values: [(String, String)] = []
        for account in KeychainStore.allAccounts() {
            if let v = KeychainStore.read(account: account), v.utf8.count >= 8 { values.append((account, v)) }
        }
        return candidates.map { cand in
            let c = cand.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !c.isEmpty else { return nil }
            if let hit = values.first(where: { $0.1 == c }) { return hit.0 }
            return values.first(where: { c.contains($0.1) })?.0
        }
    }
}

// MARK: - Staging (in-memory; Vault.app is the only keychain writer)

enum StageQueue {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var items: [String: ScanWire.PendingItem] = [:]
    nonisolated(unsafe) private static var resolved: [String: (stored: Bool, key: String?)] = [:]

    static func add(_ r: ScanWire.StageRequest, app: String) -> String {
        let id = UUID().uuidString
        let item = ScanWire.PendingItem(stage_id: id, app: app, suggested_key: r.suggested_key, value: r.value,
                                        kind: r.kind, issuer: r.issuer, note: r.note, source: r.source,
                                        created_at: Date().timeIntervalSince1970)
        lock.lock(); items[id] = item; lock.unlock()
        return id
    }
    static func status(_ id: String) -> ScanWire.StageStatusResponse {
        lock.lock(); defer { lock.unlock() }
        if items[id] != nil { return .init(state: "pending", key: nil) }
        if let r = resolved[id] { return .init(state: r.stored ? "stored" : "rejected", key: r.key) }
        return .init(state: "unknown", key: nil)
    }
    static func pending() -> [ScanWire.PendingItem] {
        lock.lock(); defer { lock.unlock() }
        return items.values.sorted { $0.created_at < $1.created_at }
    }
    static func resolve(_ r: ScanWire.PendingResolveRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard items.removeValue(forKey: r.stage_id) != nil else { return false }
        resolved[r.stage_id] = (r.stored, r.key)
        return true
    }
}

// MARK: - Handlers

extension VaultOps {

    static func handleScanFamily(
        request: Socket.Wire.Request,
        peer: Socket.PeerVerifier.PeerIdentity,
        sessions: Socket.SessionStore,
        inventory inv: Inventory
    ) -> Socket.Wire.Response {
        let rid = request.request_id
        let isVaultApp = peer.bundleID == inv.vault_bundle_id

        // Vault.app-only ops (it's the keychain writer; it may see staged values).
        if request.op == VaultWire.Op.pendingList || request.op == VaultWire.Op.pendingResolve {
            guard isVaultApp else {
                audit("reject-capability", account: "", app: peer.bundleID, note: request.op)
                return .errored("op reserved for Vault.app", code: Socket.Wire.ErrorCode.outOfScope, requestID: rid)
            }
            if request.op == VaultWire.Op.pendingList {
                return encodeOK(ScanWire.PendingListResponse(items: StageQueue.pending()), rid)
            }
            guard let r: ScanWire.PendingResolveRequest = decode(request) else { return badPayload(rid) }
            let ok = StageQueue.resolve(r)
            audit(r.stored ? "stage-stored" : "stage-rejected", account: r.key ?? "", app: peer.bundleID, note: "stage=\(r.stage_id)")
            return ok ? .ok(requestID: rid) : .errored("unknown stage id", code: Socket.Wire.ErrorCode.keyNotFound, requestID: rid)
        }

        if let bad = validateSession(request: request, peer: peer, sessions: sessions) { return bad }
        let caps = Set(inv.app(forBundleID: peer.bundleID)?.capabilities ?? [])
        let needs = (request.op == VaultWire.Op.stage || request.op == VaultWire.Op.stageStatus) ? "stage" : "scan"
        guard caps.contains(needs) else {
            audit("reject-capability", account: "", app: peer.bundleID, note: request.op)
            return .errored("bundle lacks \(needs) capability", code: Socket.Wire.ErrorCode.outOfScope, requestID: rid)
        }

        switch request.op {
        case VaultWire.Op.scanStart:
            guard let r: ScanWire.StartRequest = decode(request) else { return badPayload(rid) }
            let (job, keys) = ScanEngine.start(sources: r.sources, app: peer.bundleID)
            audit("scan-start", account: "", app: peer.bundleID,
                  note: "job=\(job.id) keys=\(keys) sources=\(r.sources.map { "\($0.kind):\($0.path)" }.joined(separator: ","))")
            return encodeOK(ScanWire.StartResponse(job_id: job.id, keys_checked: keys), rid)

        case VaultWire.Op.scanStatus, VaultWire.Op.scanResults:
            guard let r: ScanWire.JobRequest = decode(request) else { return badPayload(rid) }
            guard let job = ScanEngine.job(r.job_id), job.app == peer.bundleID else {
                return .errored("unknown job", code: Socket.Wire.ErrorCode.keyNotFound, requestID: rid)
            }
            if request.op == VaultWire.Op.scanStatus { return encodeOK(job.status(), rid) }
            // Responses travel as one line; 150 matches stays far below any buffer.
            return encodeOK(job.page(offset: r.offset ?? 0, limit: min(r.limit ?? 150, 150)), rid)

        case VaultWire.Op.check:
            guard let r: ScanWire.CheckRequest = decode(request) else { return badPayload(rid) }
            let keys = ScanEngine.check(r.candidates)
            audit("check", account: "", app: peer.bundleID,
                  note: "candidates=\(r.candidates.count) hits=\(keys.compactMap { $0 }.count)")
            return encodeOK(ScanWire.CheckResponse(keys: keys), rid)

        case VaultWire.Op.stage:
            guard let r: ScanWire.StageRequest = decode(request), !r.value.isEmpty else { return badPayload(rid) }
            let id = StageQueue.add(r, app: peer.bundleID)
            audit("stage", account: r.suggested_key, app: peer.bundleID, note: "stage=\(id) source=\(r.source)")
            return encodeOK(ScanWire.StageResponse(stage_id: id), rid)

        case VaultWire.Op.stageStatus:
            guard let r: ScanWire.StageStatusRequest = decode(request) else { return badPayload(rid) }
            return encodeOK(StageQueue.status(r.stage_id), rid)

        default:
            return .errored("unknown op: \(request.op)", code: Socket.Wire.ErrorCode.malformedRequest, requestID: rid)
        }
    }

    static let scanFamilyOps: Set<String> = [
        VaultWire.Op.scanStart, VaultWire.Op.scanStatus, VaultWire.Op.scanResults, VaultWire.Op.check,
        VaultWire.Op.stage, VaultWire.Op.stageStatus, VaultWire.Op.pendingList, VaultWire.Op.pendingResolve,
    ]

    /// Same session checks `get` performs. Returns an error response, or nil if valid.
    static func validateSession(request: Socket.Wire.Request, peer: Socket.PeerVerifier.PeerIdentity,
                                sessions: Socket.SessionStore) -> Socket.Wire.Response? {
        let rid = request.request_id
        guard let session = request.session, !session.isEmpty,
              let record = sessions.lookup(handle: session) else {
            return .errored("missing or unknown session", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: rid)
        }
        if !Socket.SessionStore.isPidAlive(record.peerPID) || !record.matches(peer) || record.expiresAt < Date() {
            sessions.drop(handle: session)
            return .errored("session invalid", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: rid)
        }
        return nil
    }

    private static func decode<T: Decodable>(_ request: Socket.Wire.Request) -> T? {
        guard let d = request.payload else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private static func badPayload(_ rid: String) -> Socket.Wire.Response {
        .errored("invalid payload", code: Socket.Wire.ErrorCode.malformedRequest, requestID: rid)
    }

    private static func encodeOK<T: Encodable>(_ v: T, _ rid: String) -> Socket.Wire.Response {
        guard let d = try? JSONEncoder().encode(v) else {
            return .errored("encode failed", code: Socket.Wire.ErrorCode.internalError, requestID: rid)
        }
        return .ok(requestID: rid, payload: d)
    }
}
