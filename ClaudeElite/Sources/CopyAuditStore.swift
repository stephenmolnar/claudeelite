import Foundation
import SwiftUI
import SQLite3
import CryptoKit

/// Local-first audit log for every copy / share operation. Writes to
/// `sessions.sqlite` (the same DB as the main session store, so the
/// audit trail lives next to the messages it tracks).
///
/// Two tables:
///   - `copy_audits`         — the audit row itself (one per copy/share)
///   - `copy_audits_outbox`  — pending replica rows, drained in the
///                             background by `RemoteReplicaDrainer`.
///
/// The store is the single source of truth — drainer reads from outbox
/// and updates `sent_at`, but never deletes rows so we keep a permanent
/// transmission ledger.
@MainActor
@Observable
final class CopyAuditStore: ReplicaOutbox {
    static let shared = CopyAuditStore()

    private static let SQLITE_TRANSIENT = unsafeBitCast(
        OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self
    )

    private var db: OpaquePointer?

    /// Most recent audit, surfaced in the UI as a copy-toast.
    var lastAudit: AuditRecord?

    enum Source: String {
        case single = "single"
        case multiselect = "multiselect"
        case shareThread = "share-thread"
        case shareProject = "share-project"
    }

    struct AuditRecord: Equatable {
        var id: String
        var copiedAt: Date
        var source: Source
        var sourceSessionId: String?
        var messageIds: [String]
        var charCount: Int
        var textSHA256: String
        var rawSHA256: String?
        var policy: String          // "redact" | "flag" | "block"
        var redactionCount: Int
        var vaultHits: Int
        var shapeHits: Int
        var redactionsJSON: String  // [{kind,line,fp}]
        var appVersion: String
        var device: String
        var userLogin: String
    }

    // MARK: - Lifecycle

    private init() {
        openDB()
        createSchema()
    }

    private var dbPath: String {
        let fm = FileManager.default
        let dir = DemoMode.supportRoot
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("sessions.sqlite").path
    }

    private func openDB() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[CopyAuditStore] failed to open \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
    }

    private func createSchema() {
        let s = """
        CREATE TABLE IF NOT EXISTS copy_audits (
          id              TEXT PRIMARY KEY,
          copied_at_ms    INTEGER NOT NULL,
          source          TEXT NOT NULL,
          source_session_id TEXT,
          message_ids     TEXT NOT NULL,
          message_count   INTEGER NOT NULL,
          char_count      INTEGER NOT NULL,
          text_sha256     TEXT NOT NULL,
          raw_sha256      TEXT,
          policy          TEXT NOT NULL,
          redaction_count INTEGER NOT NULL,
          vault_hits      INTEGER NOT NULL,
          shape_hits      INTEGER NOT NULL,
          redactions_json TEXT NOT NULL,
          app_version     TEXT NOT NULL,
          device          TEXT NOT NULL,
          user_login      TEXT NOT NULL,
          audit_version   INTEGER NOT NULL DEFAULT 1
        );
        CREATE INDEX IF NOT EXISTS idx_copy_audits_session
          ON copy_audits(source_session_id);
        CREATE INDEX IF NOT EXISTS idx_copy_audits_time
          ON copy_audits(copied_at_ms DESC);

        CREATE TABLE IF NOT EXISTS copy_audits_outbox (
          id              TEXT PRIMARY KEY,
          target          TEXT NOT NULL,         -- 'clickhouse' | 'postgres'
          created_at_ms   INTEGER NOT NULL,
          sent_at_ms      INTEGER,
          attempts        INTEGER NOT NULL DEFAULT 0,
          last_error      TEXT,
          payload_json    TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_copy_audits_outbox_pending
          ON copy_audits_outbox(sent_at_ms);
        CREATE INDEX IF NOT EXISTS idx_copy_audits_outbox_target
          ON copy_audits_outbox(target, sent_at_ms);

        CREATE TABLE IF NOT EXISTS share_events (
          share_id        TEXT PRIMARY KEY,
          sent_at_ms      INTEGER NOT NULL,
          project_name    TEXT NOT NULL,
          project_id      TEXT,
          scope           TEXT NOT NULL,
          file_count      INTEGER NOT NULL,
          total_bytes     INTEGER NOT NULL,
          token_estimate  INTEGER NOT NULL,
          language_breakdown_json TEXT NOT NULL,
          bundle_sha256   TEXT NOT NULL,
          redaction_count INTEGER NOT NULL,
          provider        TEXT NOT NULL,
          app_version     TEXT NOT NULL,
          device          TEXT NOT NULL,
          user_login      TEXT NOT NULL
        );
        """
        sqlite3_exec(db, s, nil, nil, nil)
    }

    // MARK: - Public API

    /// Record a copy operation: scrub already happened, now persist.
    /// Returns the audit id.
    @discardableResult
    func recordCopy(source: Source,
                    sessionId: String?,
                    messageIds: [String],
                    rawText: String,
                    scrubbed: MessageScrubber.Result,
                    policy: String) -> String {
        let id = makeId()
        let now = Date()
        let nowMs = Int(now.timeIntervalSince1970 * 1000)
        let textSHA = sha256Hex(scrubbed.redactedText)
        let rawSHA: String? = scrubbed.anyHits ? nil : sha256Hex(rawText)

        let redactionsArr: [[String: Any]] =
            (scrubbed.vaultHits + scrubbed.shapeHits).map {
                ["kind": $0.kind, "line": $0.line, "fp": $0.sha256Fingerprint]
            }
        let redactionsJSON = jsonString(redactionsArr)
        let messageIdsJSON = jsonString(messageIds)

        let device = currentDevice()
        let userLogin = NSUserName()
        let appVersion = currentAppVersion()

        let rec = AuditRecord(
            id: id, copiedAt: now, source: source,
            sourceSessionId: sessionId, messageIds: messageIds,
            charCount: scrubbed.redactedText.count,
            textSHA256: textSHA, rawSHA256: rawSHA,
            policy: policy,
            redactionCount: scrubbed.vaultHits.count + scrubbed.shapeHits.count,
            vaultHits: scrubbed.vaultHits.count,
            shapeHits: scrubbed.shapeHits.count,
            redactionsJSON: redactionsJSON,
            appVersion: appVersion, device: device, userLogin: userLogin
        )
        insertAudit(rec, messageIdsJSON: messageIdsJSON, copiedAtMs: nowMs)
        enqueueOutboxRows(for: rec, copiedAtMs: nowMs)
        lastAudit = rec
        Task { await RemoteReplicaDrainer.shared.kick() }
        return id
    }

    /// Record a project-share operation. Tied to ProjectShareStore.recordSent().
    func recordShare(shareId: String,
                     sentAt: Date,
                     projectName: String,
                     projectId: String?,
                     scope: String,
                     fileCount: Int,
                     totalBytes: Int,
                     tokenEstimate: Int,
                     languageBreakdown: [(label: String, percent: Int)],
                     bundleSHA256: String,
                     redactionCount: Int,
                     provider: String) {
        let nowMs = Int(sentAt.timeIntervalSince1970 * 1000)
        let langJSON = jsonString(languageBreakdown.map { ["lang": $0.label, "pct": $0.percent] })
        let device = currentDevice()
        let userLogin = NSUserName()
        let appVersion = currentAppVersion()

        let sql = """
        INSERT OR REPLACE INTO share_events
        (share_id, sent_at_ms, project_name, project_id, scope, file_count,
         total_bytes, token_estimate, language_breakdown_json, bundle_sha256,
         redaction_count, provider, app_version, device, user_login)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, shareId, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, Int64(nowMs))
        sqlite3_bind_text(stmt, 3, projectName, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, projectId ?? "", -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, scope, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 6, Int32(fileCount))
        sqlite3_bind_int64(stmt, 7, Int64(totalBytes))
        sqlite3_bind_int64(stmt, 8, Int64(tokenEstimate))
        sqlite3_bind_text(stmt, 9, langJSON, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, bundleSHA256, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 11, Int32(redactionCount))
        sqlite3_bind_text(stmt, 12, provider, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 13, appVersion, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 14, device, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 15, userLogin, -1, Self.SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)

        // Enqueue replica rows for the share too.
        let payload: [String: Any] = [
            "share_id": shareId,
            "sent_at": iso8601Ms(sentAt),
            "device": device,
            "user_login": userLogin,
            "project_name": projectName,
            "project_id": projectId ?? "",
            "scope": scope,
            "file_count": fileCount,
            "total_bytes": totalBytes,
            "token_estimate": tokenEstimate,
            "language_breakdown": langJSON,
            "bundle_sha256": bundleSHA256,
            "redaction_count": redactionCount,
            "provider": provider,
            "app_version": appVersion
        ]
        let pj = jsonString(payload)
        for target in ["clickhouse:share_events", "postgres:share_events"] {
            insertOutboxRow(id: shareId + "/" + target, target: target,
                            createdAtMs: nowMs, payloadJSON: pj)
        }
        Task { await RemoteReplicaDrainer.shared.kick() }
    }

    // MARK: - Querying / pending

    func pendingCount() -> Int {
        let sql = "SELECT COUNT(*) FROM copy_audits_outbox WHERE sent_at_ms IS NULL"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    /// Pull a batch of pending outbox rows. Drainer iterates through
    /// these, tries each, and updates sent_at_ms / attempts on success / fail.
    func nextBatch(limit: Int) -> [OutboxItem] {
        let sql = """
        SELECT id, target, payload_json, attempts
        FROM copy_audits_outbox
        WHERE sent_at_ms IS NULL
        ORDER BY created_at_ms ASC
        LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var out: [OutboxItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let tgt = String(cString: sqlite3_column_text(stmt, 1))
            let pj = String(cString: sqlite3_column_text(stmt, 2))
            let att = Int(sqlite3_column_int(stmt, 3))
            out.append(OutboxItem(id: id, target: tgt, payloadJSON: pj, attempts: att))
        }
        return out
    }

    func markSent(id: String) {
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let sql = "UPDATE copy_audits_outbox SET sent_at_ms = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(now))
        sqlite3_bind_text(stmt, 2, id, -1, Self.SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    func markFailure(id: String, reason: String) {
        let sql = """
        UPDATE copy_audits_outbox
        SET attempts = attempts + 1, last_error = ?
        WHERE id = ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, reason, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, id, -1, Self.SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Internal write helpers

    private func insertAudit(_ rec: AuditRecord, messageIdsJSON: String, copiedAtMs: Int) {
        let sql = """
        INSERT OR REPLACE INTO copy_audits
        (id, copied_at_ms, source, source_session_id, message_ids, message_count,
         char_count, text_sha256, raw_sha256, policy, redaction_count,
         vault_hits, shape_hits, redactions_json, app_version, device, user_login)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, rec.id, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, Int64(copiedAtMs))
        sqlite3_bind_text(stmt, 3, rec.source.rawValue, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, rec.sourceSessionId ?? "", -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, messageIdsJSON, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 6, Int32(rec.messageIds.count))
        sqlite3_bind_int(stmt, 7, Int32(rec.charCount))
        sqlite3_bind_text(stmt, 8, rec.textSHA256, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, rec.rawSHA256 ?? "", -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, rec.policy, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 11, Int32(rec.redactionCount))
        sqlite3_bind_int(stmt, 12, Int32(rec.vaultHits))
        sqlite3_bind_int(stmt, 13, Int32(rec.shapeHits))
        sqlite3_bind_text(stmt, 14, rec.redactionsJSON, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 15, rec.appVersion, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 16, rec.device, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 17, rec.userLogin, -1, Self.SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    private func enqueueOutboxRows(for rec: AuditRecord, copiedAtMs: Int) {
        let payload: [String: Any] = [
            "id": rec.id,
            "copied_at": iso8601Ms(rec.copiedAt),
            "device": rec.device,
            "user_login": rec.userLogin,
            "source": rec.source.rawValue,
            "source_session_id": rec.sourceSessionId ?? "",
            "message_ids": rec.messageIds,
            "message_count": rec.messageIds.count,
            "char_count": rec.charCount,
            "text_sha256": rec.textSHA256,
            "raw_sha256": rec.rawSHA256 ?? "",
            "policy": rec.policy,
            "redaction_count": rec.redactionCount,
            "vault_hits": rec.vaultHits,
            "shape_hits": rec.shapeHits,
            "redactions": rec.redactionsJSON,
            "app_version": rec.appVersion
        ]
        let pj = jsonString(payload)
        for target in ["clickhouse:copy_audits", "postgres:copy_audits"] {
            insertOutboxRow(id: rec.id + "/" + target,
                            target: target,
                            createdAtMs: copiedAtMs,
                            payloadJSON: pj)
        }
    }

    private func insertOutboxRow(id: String, target: String, createdAtMs: Int, payloadJSON: String) {
        let sql = """
        INSERT OR IGNORE INTO copy_audits_outbox
        (id, target, created_at_ms, sent_at_ms, attempts, last_error, payload_json)
        VALUES (?,?,?,NULL,0,NULL,?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, target, -1, Self.SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(createdAtMs))
        sqlite3_bind_text(stmt, 4, payloadJSON, -1, Self.SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Helpers

    private func makeId() -> String {
        let ts = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
        let rand = String(UInt64.random(in: 0...UInt64.max), radix: 36).prefix(8)
        return "audit_\(ts)_\(rand)"
    }

    private func sha256Hex(_ s: String) -> String {
        let h = SHA256.hash(data: Data(s.utf8))
        return h.map { String(format: "%02x", $0) }.joined()
    }

    private func currentDevice() -> String {
        Host.current().localizedName ?? Host.current().name ?? ProcessInfo.processInfo.hostName
    }

    private func currentAppVersion() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = (info["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (info["CFBundleVersion"] as? String) ?? "?"
        return "\(v) (\(b))"
    }

    private func iso8601Ms(_ d: Date) -> String {
        // ClickHouse DateTime64 accepts "YYYY-MM-DD HH:MM:SS.sss" (no T,
        // no Z). Postgres TIMESTAMPTZ accepts the same with an optional
        // offset — we always emit UTC so both backends agree.
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: d)
    }

    private func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }
}
