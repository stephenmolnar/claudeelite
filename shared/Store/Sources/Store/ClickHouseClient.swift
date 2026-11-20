import Foundation

public enum ClickHouseError: Error, CustomStringConvertible {
    case http(status: Int, body: String)
    case decode(message: String)
    case transport(underlying: Error)
    case empty

    public var description: String {
        switch self {
        case .http(let s, let b):       return "ClickHouse HTTP \(s): \(b.prefix(200))"
        case .decode(let m):            return "ClickHouse decode: \(m)"
        case .transport(let e):         return "ClickHouse transport: \(e.localizedDescription)"
        case .empty:                    return "ClickHouse empty response"
        }
    }
}

public struct ClickHouseConfig: Sendable {
    public let readURL: URL
    public let writeURL: URL
    public let database: String

    public init(readURL: URL, writeURL: URL, database: String) {
        self.readURL = readURL
        self.writeURL = writeURL
        self.database = database
    }

    public init(host: String = "127.0.0.1",
                readPort: Int = 8123,
                writePort: Int,
                database: String) {
        self.readURL = URL(string: "http://\(host):\(readPort)/")!
        self.writeURL = URL(string: "http://\(host):\(writePort)/")!
        self.database = database
    }
}

public struct ClickHouseClient: Sendable {
    public let config: ClickHouseConfig
    public var readURL: URL { config.readURL }
    public var writeURL: URL { config.writeURL }
    public var database: String { config.database }
    public var baseURL: URL { config.readURL }

    public init(config: ClickHouseConfig) {
        self.config = config
    }

    private static let pooledSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Must exceed the wall-clock of a cold `FINAL` merge on the
        // largest canonical_* tables (~55 s for canonical_evm with 3k+
        // rows when the parts are unmerged and MergeTree has to
        // reconcile at read time). Callers apply their own SQL-level
        // `SETTINGS max_execution_time = 30` where they want to bound
        // the server-side work; this URLSession timeout is the outer
        // envelope so a genuinely slow query surfaces as "timed out at
        // CH" (HTTP 200 with a plaintext error body) rather than as
        // "URLSession aborted the request".
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 180
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()
    private var urlSession: URLSession { Self.pooledSession }

    public func exec(_ sql: String) async throws {
        var req = URLRequest(url: readURL)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = sql.data(using: .utf8)
        let (data, resp) = try await dataTask(req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ClickHouseError.http(status: http.statusCode,
                                          body: String(data: data, encoding: .utf8) ?? "")
        }
    }

    public func insert<T: Encodable>(table: String, rows: [T]) async throws {
        guard !rows.isEmpty else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .formatted(Self.chDateTime64Formatter)
        var body = Data()
        for row in rows {
            let chunk = try enc.encode(row)
            body.append(chunk)
            body.append(0x0a)
        }
        var url = URLComponents(url: writeURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "query", value: "INSERT INTO \(database).\(table) FORMAT JSONEachRow"),
            URLQueryItem(name: "date_time_input_format", value: "best_effort"),
        ]
        var req = URLRequest(url: url.url!)
        req.httpMethod = "POST"
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await dataTask(req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ClickHouseError.http(status: http.statusCode,
                                          body: String(data: data, encoding: .utf8) ?? "")
        }
    }

    public func insertBatch(table: String, rows: [Data]) async throws {
        guard !rows.isEmpty else { return }
        var body = Data()
        for r in rows {
            body.append(r)
            body.append(0x0a)
        }
        var url = URLComponents(url: writeURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "query", value: "INSERT INTO \(database).\(table) FORMAT JSONEachRow"),
            URLQueryItem(name: "date_time_input_format", value: "best_effort"),
        ]
        var req = URLRequest(url: url.url!)
        req.httpMethod = "POST"
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await dataTask(req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ClickHouseError.http(status: http.statusCode,
                                          body: String(data: data, encoding: .utf8) ?? "")
        }
    }

    public func query<T: Decodable>(_ sql: String, as type: T.Type) async throws -> [T] {
        var url = URLComponents(url: readURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "database", value: database),
            URLQueryItem(name: "default_format", value: "JSONEachRow"),
            URLQueryItem(name: "date_time_output_format", value: "iso"),
        ]
        var req = URLRequest(url: url.url!)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = sql.data(using: .utf8)
        let (data, resp) = try await dataTask(req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ClickHouseError.http(status: http.statusCode,
                                          body: String(data: data, encoding: .utf8) ?? "")
        }
        guard !data.isEmpty else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let str = try decoder.singleValueContainer().decode(String.self)
            if let d = Self.chDateTime64Formatter.date(from: str) { return d }
            if let d = ISO8601DateFormatter().date(from: str) { return d }
            throw ClickHouseError.decode(message: "bad date \(str)")
        }
        var out: [T] = []
        for line in data.split(separator: 0x0a) where !line.isEmpty {
            do {
                out.append(try dec.decode(T.self, from: Data(line)))
            } catch {
                throw ClickHouseError.decode(message: "\(error) in line: \(String(data: Data(line), encoding: .utf8) ?? "")")
            }
        }
        return out
    }

    public func queryJSON(_ sql: String) async throws -> Data {
        var url = URLComponents(url: readURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "database", value: database),
            URLQueryItem(name: "default_format", value: "JSONEachRow"),
            URLQueryItem(name: "date_time_output_format", value: "iso"),
        ]
        var req = URLRequest(url: url.url!)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = sql.data(using: .utf8)
        let (data, resp) = try await dataTask(req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw ClickHouseError.http(status: http.statusCode,
                                          body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    public func ping() async -> Bool {
        var url = URLComponents(url: readURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "query", value: "SELECT 1")]
        var req = URLRequest(url: url.url!)
        req.timeoutInterval = 3
        return (try? await URLSession.shared.data(for: req).0) != nil
    }

    public struct TablePartStats: Decodable, Hashable, Sendable {
        public let table: String
        public let rows: UInt64
        public let bytes: UInt64
        public let parts: UInt64
    }

    public func tablePartStats() async throws -> [TablePartStats] {
        let sql = """
        SELECT
            table,
            sum(rows) AS rows,
            sum(bytes_on_disk) AS bytes,
            count() AS parts
        FROM system.parts
        WHERE database = \(Self.sqlString(database)) AND active = 1
        GROUP BY table
        ORDER BY table
        """
        return try await query(sql, as: TablePartStats.self)
    }

    private func dataTask(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await urlSession.data(for: req) }
        catch { throw ClickHouseError.transport(underlying: error) }
    }

    public static let chDateTime64Formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .iso8601)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    public static func sqlString(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
                       .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }
}
