import Foundation
import SQLite3
import SwiftUI

private let SQLITE_TRANSIENT_DICT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Durable record of every voice dictation — Mac-native (AirPods / built-in mic)
/// AND phone-sourced (the ClaudeEliteMobile companion) — so we can see every
/// dictation from all time. Lives in the shared
/// ~/Library/Application Support/ClaudeElite/sessions.sqlite (its own connection,
/// exactly like ProjectStore / CopyAuditStore) so the in-app Database viewer sees
/// it alongside every other table.
///
/// Durability model — *no moment of dictation may be lost*:
///   1. `voice_dictation_partials` is an APPEND-ONLY journal: one row is written
///      on EVERY phase (begin/partial/final/cancel), the instant it arrives, with
///      a timestamp. So every intermediate transcript — including words that were
///      later backspaced, shortened, or belonged to a draft that was never sent —
///      is on disk immediately (WAL). A crash mid-dictation loses nothing.
///   2. `voice_dictations` is the one-row-per-cycle summary, persisted when the
///      cycle finalizes, cancels, OR is torn down by an error / app quit
///      (`flushLive` / `flushAllLive`). An aborted cycle still flushes its buffer,
///      so the in-flight draft can never be silently dropped.
///   3. `voice_dictations_outbox` mirrors the copy-audit outbox: every persisted
///      cycle is queued for background replication to ClickHouse (and optionally
///      Postgres) by `RemoteReplicaDrainer`. SQLite is the local-first primary;
///      the remote replica is best-effort and retries forever.
@MainActor
@Observable final class DictationStore: ReplicaOutbox {
    static let shared = DictationStore()

    private var db: OpaquePointer?
    private let dbPath: String = {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sessions.sqlite").path
    }()

    /// Total dictations recorded (across all time). Surfaced in the viewer header.
    private(set) var totalCount: Int = 0
    /// How many stale-tail duplicate folds the recognizer dedup has suppressed —
    /// the telemetry that proves the AirPods pause-duplication fix is working.
    private(set) var duplicatesSuppressed: Int = 0

    /// The dictation currently in flight (between begin and final/cancel). Kept
    /// in memory; the append-only journal already holds every phase on disk, so
    /// this is just the working buffer we summarize into `voice_dictations`.
    private struct Live {
        let id: UUID
        let sessionId: UUID
        let source: String        // "native" | "remote"
        let startedAt: Date
        var lastText: String = ""
        /// The longest cumulative transcript seen this cycle. A recognizer
        /// restart can emit a shorter transcript mid-cycle; summarizing with the
        /// longest seen keeps a mid-cycle reset from shrinking the visible draft.
        /// (The journal still holds the raw sequence regardless.)
        var bestText: String = ""
        var partialCount: Int = 0
        var seq: Int = 0
        var dupSuppressed: Int = 0
    }
    private var live: [UUID: Live] = [:]   // keyed by target sessionId
    /// Monotonic sequence for orphan-journalled phases (arrived with no session).
    private var orphanSeq: Int = 0

    struct Row: Identifiable {
        let id: String
        let sessionId: String
        let source: String
        let startedAt: Date
        let endedAt: Date
        let finalText: String
        let charCount: Int
        let durationMs: Double
        let partialCount: Int
        let wasSent: Bool
        let canceled: Bool
        let device: String
        let dupSuppressed: Int
    }

    init() {
        openDb()
        createSchema()
        refreshCounts()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[DictationStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        let sql = """
        CREATE TABLE IF NOT EXISTS voice_dictations (
            id             TEXT PRIMARY KEY,
            session_id     TEXT NOT NULL,
            source         TEXT NOT NULL,
            started_at     REAL NOT NULL,
            ended_at       REAL NOT NULL,
            final_text     TEXT NOT NULL DEFAULT '',
            char_count     INTEGER NOT NULL DEFAULT 0,
            duration_ms    REAL NOT NULL DEFAULT 0,
            partial_count  INTEGER NOT NULL DEFAULT 0,
            was_sent       INTEGER NOT NULL DEFAULT 0,
            sent_at        REAL,
            canceled       INTEGER NOT NULL DEFAULT 0,
            device         TEXT NOT NULL DEFAULT '',
            dup_suppressed INTEGER NOT NULL DEFAULT 0,
            end_reason     TEXT NOT NULL DEFAULT 'final'
        );
        CREATE INDEX IF NOT EXISTS idx_dict_session_ts ON voice_dictations(session_id, started_at);
        CREATE INDEX IF NOT EXISTS idx_dict_ts ON voice_dictations(started_at DESC);

        -- Append-only journal: one row per phase event, written the instant it
        -- arrives. This is the durability floor — every word ever recognized,
        -- with a timestamp, survives a crash / an unsent draft / a backspace.
        CREATE TABLE IF NOT EXISTS voice_dictation_partials (
            id            TEXT PRIMARY KEY,
            dictation_id  TEXT NOT NULL,
            session_id    TEXT NOT NULL,
            source        TEXT NOT NULL,
            seq           INTEGER NOT NULL,
            phase         TEXT NOT NULL,
            text          TEXT NOT NULL DEFAULT '',
            char_count    INTEGER NOT NULL DEFAULT 0,
            ts            REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_dict_partials_cycle ON voice_dictation_partials(dictation_id, seq);
        CREATE INDEX IF NOT EXISTS idx_dict_partials_session_ts ON voice_dictation_partials(session_id, ts);

        -- Replica outbox: one row per persisted cycle per backend, drained in the
        -- background by RemoteReplicaDrainer. Never deleted (permanent ledger).
        CREATE TABLE IF NOT EXISTS voice_dictations_outbox (
            id            TEXT PRIMARY KEY,
            target        TEXT NOT NULL,          -- 'clickhouse:voice_dictations' | ...
            created_at_ms INTEGER NOT NULL,
            sent_at_ms    INTEGER,
            attempts      INTEGER NOT NULL DEFAULT 0,
            last_error    TEXT,
            payload_json  TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_dict_outbox_pending ON voice_dictations_outbox(sent_at_ms);
        """
        sqlite3_exec(db, sql, nil, nil, nil)
        // Backfill the end_reason column on databases created before it existed.
        // Harmless "duplicate column" error if it's already present.
        sqlite3_exec(db, "ALTER TABLE voice_dictations ADD COLUMN end_reason TEXT NOT NULL DEFAULT 'final';", nil, nil, nil)
    }

    // MARK: - Recording (called from NativeDictation + RemoteComposerBridge)

    /// A single choke point for every dictation phase, from either source. The
    /// caller already fans the phase out to the composer; here we (1) journal the
    /// phase append-only so it can never be lost, and (2) fold it into the live
    /// summary that persists at end-of-cycle.
    func record(phase: String, text: String, sessionId: UUID, source: String) {
        switch phase {
        case "begin":
            let l = Live(id: UUID(), sessionId: sessionId, source: source, startedAt: Date())
            live[sessionId] = l
            journal(dictationId: l.id.uuidString, sessionId: sessionId.uuidString,
                    source: source, seq: 0, phase: phase, text: text)
        case "partial":
            if live[sessionId] == nil {
                // "begin" was missed (e.g. focus changed mid-dictation) — open one.
                live[sessionId] = Live(id: UUID(), sessionId: sessionId, source: source, startedAt: Date())
            }
            live[sessionId]?.lastText = text
            if text.count > (live[sessionId]?.bestText.count ?? 0) { live[sessionId]?.bestText = text }
            live[sessionId]?.partialCount += 1
            live[sessionId]?.seq += 1
            journal(dictationId: (live[sessionId]?.id.uuidString ?? "unknown"),
                    sessionId: sessionId.uuidString, source: source,
                    seq: live[sessionId]?.seq ?? 0, phase: phase, text: text)
        case "final":
            var rec = live[sessionId] ?? Live(id: UUID(), sessionId: sessionId, source: source, startedAt: Date())
            if !text.isEmpty { rec.lastText = text }
            if text.count > rec.bestText.count { rec.bestText = text }
            rec.seq += 1
            journal(dictationId: rec.id.uuidString, sessionId: sessionId.uuidString,
                    source: source, seq: rec.seq, phase: phase, text: text)
            persist(rec, canceled: false, endReason: "final")
            live[sessionId] = nil
        case "cancel":
            if var rec = live[sessionId] {
                rec.seq += 1
                journal(dictationId: rec.id.uuidString, sessionId: sessionId.uuidString,
                        source: source, seq: rec.seq, phase: phase, text: text)
                persist(rec, canceled: true, endReason: "cancel")
                live[sessionId] = nil
            }
        default:
            break
        }
    }

    /// A phase arrived with no routable session (e.g. focus changed and cleared
    /// the active target before the recognizer's tail flushed). We can't type it
    /// into a composer, but the audio-derived words must NOT be dropped — journal
    /// them under an "orphan" bucket so they're still recoverable with a timestamp.
    func journalOrphan(phase: String, text: String, source: String) {
        orphanSeq += 1
        journal(dictationId: "orphan", sessionId: "", source: source,
                seq: orphanSeq, phase: phase, text: text)
    }

    /// Persist an in-flight dictation that is being torn down WITHOUT a normal
    /// final/cancel — an engine error, or the app quitting. Without this the
    /// buffered draft would be lost when `live[...]` is discarded. Idempotent:
    /// clears the live entry so a later final can't double-persist.
    func flushLive(sessionId: UUID, reason: String) {
        guard let rec = live[sessionId] else { return }
        // Journal a synthetic terminal phase so the cycle is closed in the log too.
        journal(dictationId: rec.id.uuidString, sessionId: sessionId.uuidString,
                source: rec.source, seq: rec.seq + 1, phase: reason, text: rec.lastText)
        persist(rec, canceled: false, endReason: reason)
        live[sessionId] = nil
    }

    /// Flush every in-flight dictation. Called on app termination so a draft that
    /// was mid-dictation when the user quit is still captured durably.
    func flushAllLive(reason: String) {
        for sid in Array(live.keys) { flushLive(sessionId: sid, reason: reason) }
    }

    /// The recognizer's stale-tail dedup fired — count it both on the live record
    /// (so the persisted row carries it) and on the global telemetry counter.
    func noteDuplicateSuppressed(sessionId: UUID?) {
        duplicatesSuppressed += 1
        if let sid = sessionId { live[sid]?.dupSuppressed += 1 }
    }

    /// Mark the most recent dictation for `sessionId` as actually sent to Claude.
    /// Every send path (native composer, remote submit, queued drain) funnels
    /// through `ClaudeSession.send`, so hooking there catches them all.
    func noteSent(sessionId: UUID, text: String) {
        let sql = """
        UPDATE voice_dictations SET was_sent = 1, sent_at = ?
        WHERE id = (
            SELECT id FROM voice_dictations
            WHERE session_id = ? AND was_sent = 0 AND canceled = 0
              AND started_at >= ?
            ORDER BY started_at DESC LIMIT 1
        );
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 2, sessionId.uuidString, -1, SQLITE_TRANSIENT_DICT)
        // Only within the last 15 minutes so an old dictation isn't mislabeled.
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970 - 900)
        sqlite3_step(stmt)
    }

    // MARK: - Append-only journal

    private func journal(dictationId: String, sessionId: String, source: String,
                         seq: Int, phase: String, text: String) {
        let sql = """
        INSERT OR REPLACE INTO voice_dictation_partials
            (id, dictation_id, session_id, source, seq, phase, text, char_count, ts)
        VALUES (?,?,?,?,?,?,?,?,?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, "\(dictationId)/\(seq)", -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 2, dictationId, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 3, sessionId, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 4, source, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int(stmt, 5, Int32(seq))
        sqlite3_bind_text(stmt, 6, phase, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 7, text, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int(stmt, 8, Int32(text.count))
        sqlite3_bind_double(stmt, 9, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    private func persist(_ rec: Live, canceled: Bool, endReason: String) {
        let endedAt = Date()
        // Summarize with the longest transcript seen so a mid-cycle recognizer
        // reset can't shrink the recovered draft. Raw truth lives in the journal.
        let text = rec.bestText.count >= rec.lastText.count ? rec.bestText : rec.lastText
        let sql = """
        INSERT OR REPLACE INTO voice_dictations
            (id, session_id, source, started_at, ended_at, final_text, char_count,
             duration_ms, partial_count, was_sent, sent_at, canceled, device,
             dup_suppressed, end_reason)
        VALUES (?,?,?,?,?,?,?,?,?,0,NULL,?,?,?,?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, rec.id.uuidString, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 2, rec.sessionId.uuidString, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 3, rec.source, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_double(stmt, 4, rec.startedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 5, endedAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 6, text, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int(stmt, 7, Int32(text.count))
        sqlite3_bind_double(stmt, 8, endedAt.timeIntervalSince(rec.startedAt) * 1000)
        sqlite3_bind_int(stmt, 9, Int32(rec.partialCount))
        sqlite3_bind_int(stmt, 10, canceled ? 1 : 0)
        sqlite3_bind_text(stmt, 11, Self.deviceName, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int(stmt, 12, Int32(rec.dupSuppressed))
        sqlite3_bind_text(stmt, 13, endReason, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_step(stmt)
        enqueueOutbox(rec, endedAt: endedAt, finalText: text, canceled: canceled, endReason: endReason)
        refreshCounts()
        RemoteReplicaDrainer.shared.kick()
    }

    // MARK: - Replica outbox (ReplicaOutbox conformance)

    private func enqueueOutbox(_ rec: Live, endedAt: Date, finalText: String,
                               canceled: Bool, endReason: String) {
        let payload: [String: Any] = [
            "id": rec.id.uuidString,
            "session_id": rec.sessionId.uuidString,
            "source": rec.source,
            "started_at": Self.chDate(rec.startedAt),
            "ended_at": Self.chDate(endedAt),
            "final_text": finalText,
            "char_count": finalText.count,
            "duration_ms": endedAt.timeIntervalSince(rec.startedAt) * 1000,
            "partial_count": rec.partialCount,
            "was_sent": 0,
            "canceled": canceled ? 1 : 0,
            "end_reason": endReason,
            "device": Self.deviceName,
            "dup_suppressed": rec.dupSuppressed,
            "app_version": Self.appVersion,
            "user_login": NSUserName()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let pj = String(data: data, encoding: .utf8) else { return }
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        // Postgres is opt-in via an HTTP shim; ClickHouse is the default replica.
        for target in ["clickhouse:voice_dictations"] {
            insertOutbox(id: rec.id.uuidString + "/" + target, target: target,
                         createdAtMs: nowMs, payloadJSON: pj)
        }
    }

    private func insertOutbox(id: String, target: String, createdAtMs: Int, payloadJSON: String) {
        let sql = """
        INSERT OR IGNORE INTO voice_dictations_outbox
            (id, target, created_at_ms, sent_at_ms, attempts, last_error, payload_json)
        VALUES (?,?,?,NULL,0,NULL,?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 2, target, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int64(stmt, 3, Int64(createdAtMs))
        sqlite3_bind_text(stmt, 4, payloadJSON, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_step(stmt)
    }

    func nextBatch(limit: Int) -> [OutboxItem] {
        let sql = """
        SELECT id, target, payload_json, attempts FROM voice_dictations_outbox
        WHERE sent_at_ms IS NULL ORDER BY created_at_ms ASC LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var out: [OutboxItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(OutboxItem(id: col(stmt, 0), target: col(stmt, 1),
                                  payloadJSON: col(stmt, 2),
                                  attempts: Int(sqlite3_column_int(stmt, 3))))
        }
        return out
    }

    func pendingCount() -> Int {
        scalar("SELECT COUNT(*) FROM voice_dictations_outbox WHERE sent_at_ms IS NULL;")
    }

    func markSent(id: String) {
        let sql = "UPDATE voice_dictations_outbox SET sent_at_ms = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(Date().timeIntervalSince1970 * 1000))
        sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_step(stmt)
    }

    func markFailure(id: String, reason: String) {
        let sql = "UPDATE voice_dictations_outbox SET attempts = attempts + 1, last_error = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, reason, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 2, id, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_step(stmt)
    }

    // MARK: - Queries (for the Database viewer + analytics)

    private static let selectCols = "SELECT id, session_id, source, started_at, ended_at, final_text, char_count, duration_ms, partial_count, was_sent, canceled, device, dup_suppressed FROM voice_dictations"

    func recent(limit: Int = 500, search: String = "") -> [Row] {
        var sql = Self.selectCols
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { sql += " WHERE final_text LIKE ?1 OR source LIKE ?1 OR device LIKE ?1" }
        sql += " ORDER BY started_at DESC LIMIT \(max(1, limit));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if !q.isEmpty { sqlite3_bind_text(stmt, 1, "%\(q)%", -1, SQLITE_TRANSIENT_DICT) }
        var out: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(rowFrom(stmt)) }
        return out
    }

    /// Every dictation whose start falls in [start, end), oldest-first. Powers the
    /// daily review — one call gathers the whole day for the agent to read.
    func rows(from start: Date, to end: Date, limit: Int = 1000) -> [Row] {
        let sql = Self.selectCols + " WHERE started_at >= ?1 AND started_at < ?2 ORDER BY started_at ASC LIMIT \(max(1, limit));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, start.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, end.timeIntervalSince1970)
        var out: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(rowFrom(stmt)) }
        return out
    }

    /// Look up a single dictation by id — used when an action item links back to
    /// the transcript that produced it.
    func row(id: String) -> Row? {
        let sql = Self.selectCols + " WHERE id = ?1 LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT_DICT)
        return sqlite3_step(stmt) == SQLITE_ROW ? rowFrom(stmt) : nil
    }

    private func rowFrom(_ stmt: OpaquePointer?) -> Row {
        Row(
            id: col(stmt, 0),
            sessionId: col(stmt, 1),
            source: col(stmt, 2),
            startedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
            endedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
            finalText: col(stmt, 5),
            charCount: Int(sqlite3_column_int(stmt, 6)),
            durationMs: sqlite3_column_double(stmt, 7),
            partialCount: Int(sqlite3_column_int(stmt, 8)),
            wasSent: sqlite3_column_int(stmt, 9) != 0,
            canceled: sqlite3_column_int(stmt, 10) != 0,
            device: col(stmt, 11),
            dupSuppressed: Int(sqlite3_column_int(stmt, 12))
        )
    }

    private func refreshCounts() {
        totalCount = scalar("SELECT COUNT(*) FROM voice_dictations;")
    }

    private func scalar(_ sql: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    private func col(_ stmt: OpaquePointer?, _ i: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, i) else { return "" }
        return String(cString: c)
    }

    private static let deviceName: String = Host.current().localizedName ?? "Mac"

    private static let appVersion: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = (info["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (info["CFBundleVersion"] as? String) ?? "?"
        return "\(v) (\(b))"
    }()

    /// ClickHouse DateTime64(3) literal — "YYYY-MM-DD HH:MM:SS.sss" in UTC.
    private static let chFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    private static func chDate(_ d: Date) -> String { chFormatter.string(from: d) }
}
