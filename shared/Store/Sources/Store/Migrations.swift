import Foundation

public struct Migration: Sendable {
    public let version: UInt64
    public let name: String
    public let sql: String

    public init(version: UInt64, name: String, sql: String) {
        self.version = version
        self.name = name
        self.sql = sql
    }
}

public struct Migrations {
    public let client: ClickHouseClient
    public let table: String

    public init(client: ClickHouseClient, table: String = "_migrations") {
        self.client = client
        self.table = table
    }

    public func apply(_ migrations: [Migration]) async throws {
        try await client.exec("CREATE DATABASE IF NOT EXISTS \(client.database)")
        try await client.exec("""
        CREATE TABLE IF NOT EXISTS \(client.database).\(table)
        (
            version    UInt64,
            name       String,
            applied_at DateTime64(3, 'UTC') DEFAULT now64(3)
        )
        ENGINE = MergeTree
        ORDER BY version
        """)

        let applied = try await appliedVersions()
        let sorted = migrations.sorted { $0.version < $1.version }
        for m in sorted where !applied.contains(m.version) {
            try await client.exec(m.sql)
            try await client.exec("""
            INSERT INTO \(client.database).\(table) (version, name) VALUES (\(m.version), \(ClickHouseClient.sqlString(m.name)))
            """)
        }
    }

    private struct VersionRow: Decodable {
        let version: UInt64
    }

    public func appliedVersions() async throws -> Set<UInt64> {
        let sql = "SELECT version FROM \(client.database).\(table) ORDER BY version"
        let rows = try await client.query(sql, as: VersionRow.self)
        return Set(rows.map { $0.version })
    }
}
