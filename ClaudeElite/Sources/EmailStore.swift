import Foundation
import SQLite3
import Observation

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct EmailRecord: Identifiable, Hashable {
    var id: String            // "\(account)#\(uid)"
    var account: String       // mailbox address the message was fetched from
    var uid: Int
    var fromAddr: String
    var subject: String
    var date: Date
    var snippet: String       // first ~240 chars of the plain-text body
    var body: String          // full plain-text body
    var fetchedAt: Date
}

/// SQLite-backed index of recently-synced emails. Powers the Context Sources
/// UI and is the source of truth from which the on-disk markdown corpus is
/// regenerated. Mirrors `SessionStore`'s storage conventions.
@MainActor
@Observable
final class EmailStore {
    static let shared = EmailStore()

    private(set) var emails: [EmailRecord] = []
    private var db: OpaquePointer?

    private init() {
        openDb()
        createSchema()
        reload()
    }

    private func openDb() {
        if sqlite3_open(ContextSources.emailDbPath, &db) != SQLITE_OK {
            print("[EmailStore] failed to open db at \(ContextSources.emailDbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
    }

    private func createSchema() {
        sqlite3_exec(db, """
        CREATE TABLE IF NOT EXISTS emails (
            id TEXT PRIMARY KEY,
            account TEXT NOT NULL,
            uid INTEGER NOT NULL,
            from_addr TEXT NOT NULL,
            subject TEXT NOT NULL,
            date REAL NOT NULL,
            snippet TEXT NOT NULL,
            body TEXT NOT NULL,
            fetched_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_emails_date ON emails(date DESC);
        """, nil, nil, nil)
    }

    /// Insert or replace a batch of emails, then refresh the in-memory list.
    func upsert(_ records: [EmailRecord]) {
        guard db != nil, !records.isEmpty else { return }
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        let sql = """
        INSERT INTO emails (id, account, uid, from_addr, subject, date, snippet, body, fetched_at)
        VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
            from_addr=excluded.from_addr, subject=excluded.subject, date=excluded.date,
            snippet=excluded.snippet, body=excluded.body, fetched_at=excluded.fetched_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for r in records {
                sqlite3_bind_text(stmt, 1, r.id, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, r.account, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(r.uid))
                sqlite3_bind_text(stmt, 4, r.fromAddr, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, r.subject, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 6, r.date.timeIntervalSince1970)
                sqlite3_bind_text(stmt, 7, r.snippet, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 8, r.body, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 9, r.fetchedAt.timeIntervalSince1970)
                sqlite3_step(stmt)
                sqlite3_reset(stmt)
            }
        }
        sqlite3_finalize(stmt)
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        reload()
    }

    /// Keep only the newest `keep` rows per account (bounds disk + corpus size).
    func prune(perAccount keep: Int) {
        guard db != nil else { return }
        sqlite3_exec(db, """
        DELETE FROM emails WHERE id IN (
            SELECT id FROM (
                SELECT id, ROW_NUMBER() OVER (PARTITION BY account ORDER BY date DESC) AS rn
                FROM emails
            ) WHERE rn > \(keep)
        );
        """, nil, nil, nil)
        reload()
    }

    func reload() {
        var out: [EmailRecord] = []
        let sql = "SELECT id, account, uid, from_addr, subject, date, snippet, body, fetched_at FROM emails ORDER BY date DESC LIMIT 500;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(EmailRecord(
                    id: str(stmt, 0), account: str(stmt, 1), uid: Int(sqlite3_column_int(stmt, 2)),
                    fromAddr: str(stmt, 3), subject: str(stmt, 4),
                    date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                    snippet: str(stmt, 6), body: str(stmt, 7),
                    fetchedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))))
            }
        }
        sqlite3_finalize(stmt)
        emails = out
    }

    var accounts: [String] { Array(Set(emails.map { $0.account })).sorted() }

    private func str(_ stmt: OpaquePointer?, _ col: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: c)
    }
}
