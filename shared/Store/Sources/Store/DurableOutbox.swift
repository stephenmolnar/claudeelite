import Foundation
import SQLite3

/// Per-process, on-disk transactional outbox for inserts that must not be lost.
///
/// Model A boundary: the *client* side of "scraper → outbox → chproxy → WAL → CH".
/// Every row enqueued here is fsynced to local SQLite (in WAL mode) before
/// `enqueue` returns. A background worker drains by POSTing to the configured
/// chproxy endpoint; on 2xx the row is deleted, on non-2xx the attempt count is
/// bumped and `next_retry_at` is set with exponential backoff capped at 5 minutes.
///
/// Why SQLite + not just in-memory: process crashes between `archive(...)` and
/// HTTP completion would otherwise lose the row. Disk-first means even a SIGKILL
/// can't lose data once `enqueue` has returned.
///
/// Why not in chproxy itself: chproxy is downstream of the wire. The wire (or
/// chproxy itself, or WAL-full) can fail. The producer needs durability before
/// the wire so any of those failure modes is recoverable on the next tick.
///
/// Singleton-per-app, identified by an arbitrary `name` so the GUI and headless
/// daemon can share or split outboxes as they prefer.
public final class DurableOutbox: @unchecked Sendable {

    public struct PostgresConfig: Sendable {
        public let host: String
        public let port: Int
        public let user: String
        public let database: String
        public let psqlPath: String
        public init(host: String = "127.0.0.1", port: Int = 5432,
                    user: String = NSUserName(), database: String = "archive",
                    psqlPath: String = "/usr/local/opt/postgresql@15/bin/psql") {
            self.host = host; self.port = port; self.user = user
            self.database = database; self.psqlPath = psqlPath
        }
    }

    public struct Config: Sendable {
        public let dbPath: String
        public let chproxyPort: Int
        public let database: String
        public let host: String
        public let drainIntervalSec: Double
        public let maxBackoffSec: Double
        /// If set, every row enqueued is also dual-written to Postgres
        /// (independent retry tracked by destination='postgres' rows).
        public let postgres: PostgresConfig?
        public init(dbPath: String, chproxyPort: Int, database: String,
                    host: String = "127.0.0.1",
                    drainIntervalSec: Double = 1.0,
                    maxBackoffSec: Double = 300.0,
                    postgres: PostgresConfig? = nil) {
            self.dbPath = dbPath
            self.chproxyPort = chproxyPort
            self.database = database
            self.host = host
            self.drainIntervalSec = drainIntervalSec
            self.maxBackoffSec = maxBackoffSec
            self.postgres = postgres
        }
    }

    public struct Status: Sendable, Equatable {
        public var pendingRows: Int = 0
        public var oldestEnqueuedAt: Date?
        public var totalEnqueued: UInt64 = 0
        public var totalFlushed: UInt64 = 0
        public var totalRetries: UInt64 = 0
        public var lastFlushAt: Date?
        public var lastError: String?
        public var draining: Bool = false
        public init() {}
    }

    private let config: Config
    private let queue = DispatchQueue(label: "outbox.worker", qos: .utility)
    private var db: OpaquePointer?
    private let dbLock = NSLock()
    private var statusLock = NSLock()
    private var _status = Status()
    private var workerTimer: DispatchSourceTimer?

    public init(config: Config) {
        self.config = config
        try? FileManager.default.createDirectory(
            atPath: (config.dbPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        openDB()
        prepareSchema()
        refreshStatusLocked()
    }

    public var status: Status {
        statusLock.lock(); defer { statusLock.unlock() }
        return _status
    }

    /// Append a single row's serialized JSON to the outbox. Synchronous —
    /// returns only after fsync. Use this from any code path that previously
    /// called `ClickHouseClient.insert` directly.
    @discardableResult
    public func enqueue(table: String, payloadJSON: String) -> Bool {
        // Dual-write: one outbox row per destination so each retries
        // independently. chproxy always; postgres only if configured.
        var ok = enqueueOne(table: table, payloadJSON: payloadJSON, destination: "chproxy")
        if config.postgres != nil {
            ok = enqueueOne(table: table, payloadJSON: payloadJSON, destination: "postgres") && ok
        }
        return ok
    }

    private func enqueueOne(table: String, payloadJSON: String, destination: String) -> Bool {
        dbLock.lock(); defer { dbLock.unlock() }
        let sql = "INSERT INTO outbox (enqueued_at, table_name, payload_json, attempts, next_retry_at, destination) VALUES (?, ?, ?, 0, 0, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 2, table, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, payloadJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, destination, -1, SQLITE_TRANSIENT)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else { return false }
        statusLock.lock()
        _status.totalEnqueued &+= 1
        _status.pendingRows &+= 1
        if _status.oldestEnqueuedAt == nil { _status.oldestEnqueuedAt = Date() }
        statusLock.unlock()
        return true
    }

    /// Same as enqueue(table:payloadJSON:) but accepts a list of rows that
    /// share a table. Each row gets its own outbox entry so they retry
    /// independently — small batches, low coupling.
    @discardableResult
    public func enqueue<T: Encodable>(table: String, rows: [T]) -> Int {
        var ok = 0
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        for row in rows {
            guard let data = try? enc.encode(row),
                  let s = String(data: data, encoding: .utf8) else { continue }
            if enqueue(table: table, payloadJSON: s) { ok += 1 }
        }
        return ok
    }

    /// Start the background drain loop. Idempotent.
    public func start() {
        if workerTimer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: config.drainIntervalSec)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        workerTimer = t
    }

    public func stop() {
        workerTimer?.cancel()
        workerTimer = nil
    }

    // MARK: - drain tick

    private func tick() {
        statusLock.lock(); _status.draining = true; statusLock.unlock()
        defer {
            statusLock.lock(); _status.draining = false; statusLock.unlock()
        }
        // Pick up to 64 rows that are due (next_retry_at <= now), oldest first.
        let due: [(id: Int64, table: String, payload: String, attempts: Int, dest: String)] = {
            dbLock.lock(); defer { dbLock.unlock() }
            let sql = "SELECT id, table_name, payload_json, attempts, destination FROM outbox WHERE next_retry_at <= ? ORDER BY enqueued_at ASC LIMIT 64"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
            var out: [(Int64, String, String, Int, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let table = String(cString: sqlite3_column_text(stmt, 1))
                let payload = String(cString: sqlite3_column_text(stmt, 2))
                let attempts = Int(sqlite3_column_int(stmt, 3))
                let dest = String(cString: sqlite3_column_text(stmt, 4))
                out.append((id, table, payload, attempts, dest))
            }
            return out
        }()
        guard !due.isEmpty else { return }
        // Group by (destination, table) for efficient batching per destination.
        var byKey: [String: [(Int64, String, String, Int)]] = [:]
        for (id, table, payload, attempts, dest) in due {
            let k = "\(dest)|\(table)"
            byKey[k, default: []].append((id, table, payload, attempts))
        }
        for (key, rows) in byKey {
            let parts = key.split(separator: "|", maxSplits: 1)
            let dest = String(parts[0])
            let table = String(parts[1])
            switch dest {
            case "chproxy":
                postBatchChproxy(table: table, rows: rows.map { ($0.0, $0.2, $0.3) })
            case "postgres":
                postBatchPostgres(table: table, rows: rows.map { ($0.0, $0.2, $0.3) })
            default:
                NSLog("DurableOutbox: unknown destination \(dest), dropping \(rows.count) rows")
                removeIDs(rows.map { $0.0 })
            }
        }
    }

    private func postBatchChproxy(table: String, rows: [(Int64, String, Int)]) {
        // Build a JSONEachRow body — chproxy decodes this directly.
        let body = rows.map { $0.1 }.joined(separator: "\n")
        let queryEnc = "INSERT INTO \(table) FORMAT JSONEachRow"
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let urlStr = "http://\(config.host):\(config.chproxyPort)/?database=\(config.database)&query=\(queryEnc)"
        guard let url = URL(string: urlStr) else { return }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        let sem = DispatchSemaphore(value: 0)
        var status: Int = 0
        var errMsg: String?
        let task = URLSession.shared.dataTask(with: req) { _, resp, err in
            if let err = err { errMsg = "\(err)" }
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 12)

        let ids = rows.map { $0.0 }
        if (200..<300).contains(status) {
            // 2xx — chproxy WAL-acked. Delete the rows.
            removeIDs(ids)
            statusLock.lock()
            _status.totalFlushed &+= UInt64(ids.count)
            _status.lastFlushAt = Date()
            _status.lastError = nil
            _status.pendingRows = max(0, _status.pendingRows - ids.count)
            if _status.pendingRows == 0 { _status.oldestEnqueuedAt = nil }
            statusLock.unlock()
        } else {
            // Non-2xx — bump attempts + schedule next retry.
            bumpRetries(ids, error: errMsg ?? "HTTP \(status)")
            statusLock.lock()
            _status.totalRetries &+= UInt64(ids.count)
            _status.lastError = errMsg ?? "HTTP \(status)"
            statusLock.unlock()
        }
    }

    /// Drain rows targeting the configured Postgres destination by piping
    /// `INSERT INTO <table> SELECT (jsonb_populate_record(NULL::<table>, $JSON)).*`
    /// statements into psql. Each batch is one psql invocation with all rows
    /// in stdin so we don't pay per-row process overhead. ON CONFLICT DO
    /// NOTHING handles retry idempotency for tables with a uniqueness key.
    private func postBatchPostgres(table: String, rows: [(Int64, String, Int)]) {
        guard let pg = config.postgres else {
            // Postgres not configured — drop these rows so they don't sit forever.
            removeIDs(rows.map { $0.0 })
            return
        }
        // Build a single SQL stream: each row's payload becomes one INSERT.
        // Postgres single-quote escape: '' replaces '. JSONB payloads should
        // already be valid JSON; we just escape single quotes inside.
        var sql = "BEGIN;\n"
        for row in rows {
            let escaped = row.1.replacingOccurrences(of: "'", with: "''")
            // The unique key on coin_requests_archive is (request_id, fetched_at);
            // basket_audit's primary key is id. Both have UNIQUE/PK constraints
            // we can hang ON CONFLICT off to make retries idempotent.
            let conflict: String
            switch table {
            case "basket_audit":          conflict = " ON CONFLICT (id) DO NOTHING"
            case "coin_requests_archive": conflict = " ON CONFLICT (request_id, fetched_at) DO NOTHING"
            // DeviceBackup audit tables — at-least-once delivery semantics:
            // every event has a unique key (event_id for lifecycle/event
            // tables; composite (scan_id, side, rel_path) for the
            // high-volume scan_observations + diff_results). Without ON
            // CONFLICT, a single duplicate row in a 64-row batch fails
            // the whole COMMIT and the outbox retries forever.
            case "app_lifecycle",
                 "error_events",
                 "device_observations",
                 "scans",
                 "backup_events",
                 "file_copy_events",
                 "merge_events":          conflict = " ON CONFLICT (event_id) DO NOTHING"
            case "scan_observations",
                 "diff_results":          conflict = " ON CONFLICT (scan_id, side, rel_path) DO NOTHING"
            default:                      conflict = ""
            }
            sql += "INSERT INTO \(table) SELECT (jsonb_populate_record(NULL::\(table), '\(escaped)'::jsonb)).*\(conflict);\n"
        }
        sql += "COMMIT;\n"

        // Write the SQL to a temp file rather than piping through stdin.
        // Stdin pipes deadlock when the batch exceeds the kernel pipe buffer
        // (~64KB on macOS) — psql consumes lazily, our write() blocks, the
        // worker queue stalls. -f reads the file directly and never blocks.
        let tmp = NSTemporaryDirectory() + "outbox_\(UUID().uuidString).sql"
        do {
            try sql.write(toFile: tmp, atomically: false, encoding: .utf8)
        } catch {
            statusLock.lock(); _status.lastError = "tmp write: \(error)"; statusLock.unlock()
            bumpRetries(rows.map { $0.0 }, error: "tmp write: \(error)")
            return
        }
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pg.psqlPath)
        proc.arguments = [
            "-h", pg.host, "-p", String(pg.port),
            "-U", pg.user, "-d", pg.database,
            "-v", "ON_ERROR_STOP=1",
            "-q",
            "-f", tmp,
        ]
        let outPipe = Pipe()
        proc.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        proc.standardOutput = outPipe
        proc.standardError = outPipe
        do {
            try proc.run()
        } catch {
            statusLock.lock()
            _status.lastError = "psql spawn: \(error)"
            statusLock.unlock()
            bumpRetries(rows.map { $0.0 }, error: "psql spawn: \(error)")
            return
        }
        proc.waitUntilExit()

        let ids = rows.map { $0.0 }
        if proc.terminationStatus == 0 {
            removeIDs(ids)
            statusLock.lock()
            _status.totalFlushed &+= UInt64(ids.count)
            _status.lastFlushAt = Date()
            _status.lastError = nil
            _status.pendingRows = max(0, _status.pendingRows - ids.count)
            if _status.pendingRows == 0 { _status.oldestEnqueuedAt = nil }
            statusLock.unlock()
        } else {
            let errBytes = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
            let errMsg = String(data: errBytes ?? Data(), encoding: .utf8) ?? "psql exit \(proc.terminationStatus)"
            bumpRetries(ids, error: errMsg.prefix(400).description)
            statusLock.lock()
            _status.totalRetries &+= UInt64(ids.count)
            _status.lastError = errMsg.prefix(200).description
            statusLock.unlock()
        }
    }

    private func removeIDs(_ ids: [Int64]) {
        dbLock.lock(); defer { dbLock.unlock() }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let sql = "DELETE FROM outbox WHERE id IN (\(placeholders))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, id) in ids.enumerated() {
            sqlite3_bind_int64(stmt, Int32(i + 1), id)
        }
        _ = sqlite3_step(stmt)
    }

    private func bumpRetries(_ ids: [Int64], error: String) {
        dbLock.lock(); defer { dbLock.unlock() }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let now = Date().timeIntervalSince1970
        // Read current attempts to compute backoff per row.
        let q = "SELECT id, attempts FROM outbox WHERE id IN (\(placeholders))"
        var qstmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, q, -1, &qstmt, nil) == SQLITE_OK else { return }
        for (i, id) in ids.enumerated() {
            sqlite3_bind_int64(qstmt, Int32(i + 1), id)
        }
        var nextRetry: [Int64: Double] = [:]
        var newAttempts: [Int64: Int32] = [:]
        while sqlite3_step(qstmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(qstmt, 0)
            let attempts = sqlite3_column_int(qstmt, 1) + 1
            // Exponential backoff: 1, 2, 4, 8, 16, 32, 64, 128, 300 (capped).
            let backoff = min(config.maxBackoffSec, pow(2.0, Double(min(attempts, 30))))
            nextRetry[id] = now + backoff
            newAttempts[id] = attempts
        }
        sqlite3_finalize(qstmt)

        let upd = "UPDATE outbox SET attempts = ?, last_error = ?, next_retry_at = ? WHERE id = ?"
        var ustmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, upd, -1, &ustmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(ustmt) }
        for id in ids {
            sqlite3_reset(ustmt)
            sqlite3_bind_int(ustmt, 1, newAttempts[id] ?? 1)
            sqlite3_bind_text(ustmt, 2, error, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(ustmt, 3, nextRetry[id] ?? (now + 60))
            sqlite3_bind_int64(ustmt, 4, id)
            _ = sqlite3_step(ustmt)
        }
    }

    // MARK: - schema

    private func openDB() {
        var pdb: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(config.dbPath, &pdb, flags, nil)
        guard rc == SQLITE_OK else {
            NSLog("DurableOutbox: failed to open \(config.dbPath): rc=\(rc)")
            return
        }
        db = pdb
        // WAL mode + synchronous=FULL for durability across crashes.
        exec("PRAGMA journal_mode = WAL")
        exec("PRAGMA synchronous = FULL")
        exec("PRAGMA busy_timeout = 5000")
    }

    private func prepareSchema() {
        exec("""
        CREATE TABLE IF NOT EXISTS outbox (
            id            INTEGER PRIMARY KEY AUTOINCREMENT,
            enqueued_at   REAL NOT NULL,
            table_name    TEXT NOT NULL,
            payload_json  TEXT NOT NULL,
            attempts      INTEGER NOT NULL DEFAULT 0,
            last_error    TEXT,
            next_retry_at REAL NOT NULL DEFAULT 0,
            destination   TEXT NOT NULL DEFAULT 'chproxy'
        )
        """)
        // Idempotent ALTER for outboxes created before the destination column
        // existed. SQLite has no IF NOT EXISTS for ADD COLUMN, but we can
        // detect via PRAGMA and only run when missing.
        var hasDest = false
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(outbox)", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let col = String(cString: sqlite3_column_text(stmt, 1))
                if col == "destination" { hasDest = true; break }
            }
            sqlite3_finalize(stmt)
        }
        if !hasDest {
            exec("ALTER TABLE outbox ADD COLUMN destination TEXT NOT NULL DEFAULT 'chproxy'")
        }
        exec("CREATE INDEX IF NOT EXISTS idx_outbox_due ON outbox(next_retry_at, enqueued_at)")
        exec("CREATE INDEX IF NOT EXISTS idx_outbox_dest ON outbox(destination, next_retry_at)")
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        var err: UnsafeMutablePointer<CChar>?
        sqlite3_exec(db, sql, nil, nil, &err)
        if let e = err {
            NSLog("DurableOutbox: exec err: \(String(cString: e))")
            sqlite3_free(e)
        }
    }

    private func refreshStatusLocked() {
        dbLock.lock(); defer { dbLock.unlock() }
        let sql = "SELECT count(*), min(enqueued_at) FROM outbox"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            let n = Int(sqlite3_column_int(stmt, 0))
            statusLock.lock()
            _status.pendingRows = n
            if n > 0 {
                _status.oldestEnqueuedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            }
            statusLock.unlock()
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
