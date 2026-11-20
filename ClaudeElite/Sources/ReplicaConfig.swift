import Foundation

/// Configuration for the local-first / remote-replica flow.
///
/// Default endpoints match the developer machine's running services
/// (ClickHouse on 8123, Postgres on 5432). Both are toggleable; the local
/// SQLite write is always primary and never gated on remote success.
@MainActor
@Observable
final class ReplicaConfig {
    static let shared = ReplicaConfig()

    private let d = UserDefaults.standard

    private let kClickhouseEnabled = "replica.clickhouse.enabled"
    private let kClickhouseURL     = "replica.clickhouse.url"
    private let kClickhouseDB      = "replica.clickhouse.database"
    private let kPostgresEnabled   = "replica.postgres.enabled"
    private let kPostgresURL       = "replica.postgres.url"
    private let kPostgresHTTPProxy = "replica.postgres.httpproxy"
    private let kDrainerEnabled    = "replica.drainer.enabled"
    private let kDrainIntervalSec  = "replica.drainer.intervalSec"
    private let kBatchSize         = "replica.drainer.batchSize"

    var clickhouseEnabled: Bool {
        get { d.object(forKey: kClickhouseEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: kClickhouseEnabled) }
    }
    var clickhouseURL: String {
        get { d.string(forKey: kClickhouseURL) ?? "http://127.0.0.1:8123" }
        set { d.set(newValue, forKey: kClickhouseURL) }
    }
    var clickhouseDatabase: String {
        get { d.string(forKey: kClickhouseDB) ?? "claudeelite" }
        set { d.set(newValue, forKey: kClickhouseDB) }
    }

    var postgresEnabled: Bool {
        get { d.object(forKey: kPostgresEnabled) as? Bool ?? false }
        set { d.set(newValue, forKey: kPostgresEnabled) }
    }
    /// Connection string. We prefer talking through an HTTP shim because
    /// linking libpq from Swift adds dynamic-lib pain on signed app
    /// bundles. If `postgresHTTPProxy` is set, we POST JSON there and let
    /// the shim do the libpq work.
    var postgresURL: String {
        get { d.string(forKey: kPostgresURL) ?? "postgres://\(NSUserName())@127.0.0.1:5432/claudeelite" }
        set { d.set(newValue, forKey: kPostgresURL) }
    }
    var postgresHTTPProxy: String {
        get { d.string(forKey: kPostgresHTTPProxy) ?? "" }
        set { d.set(newValue, forKey: kPostgresHTTPProxy) }
    }

    var drainerEnabled: Bool {
        get { d.object(forKey: kDrainerEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: kDrainerEnabled) }
    }
    var drainIntervalSec: Int {
        get { d.object(forKey: kDrainIntervalSec) as? Int ?? 5 }
        set { d.set(newValue, forKey: kDrainIntervalSec) }
    }
    var batchSize: Int {
        get { d.object(forKey: kBatchSize) as? Int ?? 50 }
        set { d.set(newValue, forKey: kBatchSize) }
    }

    /// Live status reported by the drainer.
    var lastSuccessAt: Date?
    var lastFailureAt: Date?
    var lastFailureReason: String?
    var pendingCount: Int = 0
    var sentTotal: Int = 0

    private init() {}
}
