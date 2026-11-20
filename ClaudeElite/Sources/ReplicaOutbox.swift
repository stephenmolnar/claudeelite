import Foundation

/// One pending replica row, backend-agnostic. `target` is "backend:table"
/// (e.g. "clickhouse:voice_dictations"); `payloadJSON` is a flat JSON object
/// shipped verbatim as a single JSONEachRow line.
struct OutboxItem {
    var id: String
    var target: String
    var payloadJSON: String
    var attempts: Int
}

/// A local-first store that keeps an append-only outbox of rows pending
/// replication. The shared `RemoteReplicaDrainer` drains every registered
/// provider on one cadence, so any durable SQLite table earns ClickHouse /
/// Postgres replication just by conforming here and being registered in the
/// drainer's provider list. Local SQLite is always the primary; remote is a
/// best-effort replica that retries forever and never blocks a write.
@MainActor
protocol ReplicaOutbox: AnyObject {
    /// Oldest un-sent rows first, capped at `limit`.
    func nextBatch(limit: Int) -> [OutboxItem]
    /// How many rows are still awaiting replication.
    func pendingCount() -> Int
    /// Stamp a row sent (never deletes — the outbox is a permanent ledger).
    func markSent(id: String)
    /// Bump attempts + record the last error, leaving the row queued.
    func markFailure(id: String, reason: String)
}
