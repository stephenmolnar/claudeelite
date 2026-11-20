import Foundation

/// Background drainer that pulls pending rows from
/// `copy_audits_outbox` and forwards them to:
///   - ClickHouse (HTTP, default `127.0.0.1:8123` → database `claudeelite`)
///   - Postgres   (via an HTTP shim if configured; otherwise marked
///                  as "skipped" so the row stays in the outbox until
///                  a shim is wired)
///
/// Cadence: every `ReplicaConfig.shared.drainIntervalSec` seconds plus
/// a `kick()` after each new audit. The drainer never blocks the UI;
/// failures stay queued and retry forever.
@MainActor
final class RemoteReplicaDrainer {
    static let shared = RemoteReplicaDrainer()

    private var task: Task<Void, Never>?
    private var kicked = false

    /// Every local-first store with a replica outbox. Drained on one cadence so
    /// adding a durable table (voice dictations, …) earns replication for free.
    private let providers: [ReplicaOutbox] = [
        CopyAuditStore.shared,
        DictationStore.shared,
    ]

    func start() {
        guard task == nil else { return }
        task = Task { @MainActor in
            while !Task.isCancelled {
                let interval = max(1, ReplicaConfig.shared.drainIntervalSec)
                if ReplicaConfig.shared.drainerEnabled {
                    await drainOnce()
                }
                // Sleep, but break early on a kick().
                let deadline = Date().addingTimeInterval(TimeInterval(interval))
                while Date() < deadline {
                    if kicked { kicked = false; break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Wakes the drainer immediately (next loop iteration runs now).
    func kick() {
        kicked = true
    }

    // MARK: - Drain pass

    private func drainOnce() async {
        let cfg = ReplicaConfig.shared
        for store in providers {
            await drain(store: store, cfg: cfg)
        }
        cfg.pendingCount = providers.reduce(0) { $0 + $1.pendingCount() }
    }

    private func drain(store: ReplicaOutbox, cfg: ReplicaConfig) async {
        let batch = store.nextBatch(limit: cfg.batchSize)
        guard !batch.isEmpty else { return }

        for row in batch {
            let parts = row.target.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                store.markFailure(id: row.id, reason: "bad-target")
                continue
            }
            let backend = parts[0]
            let table = parts[1]

            do {
                switch backend {
                case "clickhouse":
                    if !cfg.clickhouseEnabled {
                        // Skip silently, leave queued.
                        continue
                    }
                    try await postClickhouse(table: table, payloadJSON: row.payloadJSON)
                case "postgres":
                    if !cfg.postgresEnabled {
                        continue
                    }
                    try await postPostgres(table: table, payloadJSON: row.payloadJSON)
                default:
                    throw NSError(domain: "Replica", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "unknown-backend: \(backend)"])
                }
                store.markSent(id: row.id)
                cfg.sentTotal += 1
                cfg.lastSuccessAt = Date()
                cfg.lastFailureReason = nil
            } catch {
                store.markFailure(id: row.id, reason: error.localizedDescription)
                cfg.lastFailureAt = Date()
                cfg.lastFailureReason = error.localizedDescription
            }
        }
    }

    // MARK: - ClickHouse

    private func postClickhouse(table: String, payloadJSON: String) async throws {
        let cfg = ReplicaConfig.shared
        let url = URL(string: "\(cfg.clickhouseURL)/?query=INSERT%20INTO%20\(cfg.clickhouseDatabase).\(table)%20FORMAT%20JSONEachRow")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        // Re-shape payload: we stored it as a flat JSON object — pass it
        // through verbatim (one row per request keeps the wire simple).
        let body = payloadJSON + "\n"
        req.httpBody = body.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "Replica", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "no http response"])
        }
        if !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "Replica", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                            "ch \(http.statusCode): \(body.prefix(200))"])
        }
    }

    // MARK: - Postgres (via HTTP shim if configured)

    private func postPostgres(table: String, payloadJSON: String) async throws {
        let cfg = ReplicaConfig.shared
        let proxy = cfg.postgresHTTPProxy.trimmingCharacters(in: .whitespaces)
        guard !proxy.isEmpty else {
            // No shim configured — leave row queued (don't mark failure
            // every cycle, that would spam attempts). We just return —
            // markSent isn't called, so the row stays NULL-sent. Skip
            // by silently succeeding — but only if user explicitly
            // disabled postgres.
            throw NSError(domain: "Replica", code: 3,
                          userInfo: [NSLocalizedDescriptionKey:
                            "postgres http shim not configured (set ReplicaConfig.postgresHTTPProxy)"])
        }
        let url = URL(string: "\(proxy)/insert?table=\(table)")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payloadJSON.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "Replica", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "no http response"])
        }
        if !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "Replica", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                            "pg \(http.statusCode): \(body.prefix(200))"])
        }
    }
}
