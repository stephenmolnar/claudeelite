import Foundation
import Network

/// In-memory metrics for the API dashboard. Holds:
///  • a rolling per-minute counter of HTTP + WS messages for sparklines,
///  • a recent request log (method, path, status, duration),
///  • the live WebSocket connection registry (peer info, subscription
///    filters, message counters, connected-since timestamp).
@MainActor
@Observable final class TicketAPIMetrics {
    static let shared = TicketAPIMetrics()

    struct RequestLog: Identifiable {
        let id = UUID()
        let at: Date
        let method: String
        let path: String
        let status: Int
        let durationMs: Double
        let remote: String
    }

    struct WSConnection: Identifiable, Equatable {
        let id: UUID
        let connectedAt: Date
        var remote: String
        var kinds: Set<String>?
        var statuses: Set<String>?
        var priorities: Set<String>?
        var projectId: UUID?
        var msgsIn: Int
        var msgsOut: Int
        var lastActivity: Date
    }

    private(set) var startedAt: Date = Date()
    private(set) var requests: [RequestLog] = []
    private let maxRequests = 200

    /// HTTP request count per minute, last 60 buckets.
    private(set) var httpPerMinute: [Int] = Array(repeating: 0, count: 60)
    /// WS frames per minute (in+out), last 60 buckets.
    private(set) var wsPerMinute: [Int] = Array(repeating: 0, count: 60)
    private var lastMinuteKey: Int = -1

    private(set) var totalHTTP: Int = 0
    private(set) var totalWSIn: Int = 0
    private(set) var totalWSOut: Int = 0

    private(set) var wsConnections: [WSConnection] = []

    // MARK: - Public API

    func recordHTTP(method: String, path: String, status: Int,
                    durationMs: Double, remote: String) {
        totalHTTP += 1
        rollMinuteIfNeeded()
        httpPerMinute[httpPerMinute.count - 1] += 1
        let log = RequestLog(at: Date(), method: method, path: path,
                             status: status, durationMs: durationMs, remote: remote)
        requests.append(log)
        if requests.count > maxRequests {
            requests.removeFirst(requests.count - maxRequests)
        }
    }

    func registerWS(_ conn: WSConnection) {
        wsConnections.append(conn)
    }

    func updateWS(_ id: UUID, _ mutate: (inout WSConnection) -> Void) {
        guard let i = wsConnections.firstIndex(where: { $0.id == id }) else { return }
        var c = wsConnections[i]
        mutate(&c)
        wsConnections[i] = c
    }

    func unregisterWS(_ id: UUID) {
        wsConnections.removeAll { $0.id == id }
    }

    func bumpWSIn(_ id: UUID) {
        totalWSIn += 1
        rollMinuteIfNeeded()
        wsPerMinute[wsPerMinute.count - 1] += 1
        updateWS(id) { $0.msgsIn += 1; $0.lastActivity = Date() }
    }

    func bumpWSOut(_ id: UUID) {
        totalWSOut += 1
        rollMinuteIfNeeded()
        wsPerMinute[wsPerMinute.count - 1] += 1
        updateWS(id) { $0.msgsOut += 1; $0.lastActivity = Date() }
    }

    var uptimeSeconds: TimeInterval { Date().timeIntervalSince(startedAt) }

    func markStart() { startedAt = Date() }

    // MARK: - Internals

    private func rollMinuteIfNeeded() {
        let cal = Calendar.current
        let now = Date()
        let key = cal.component(.minute, from: now)
            + cal.component(.hour, from: now) * 60
            + cal.component(.day, from: now) * 60 * 24
        if lastMinuteKey == -1 {
            lastMinuteKey = key
            return
        }
        if key != lastMinuteKey {
            let advance = min(60, max(1, key - lastMinuteKey))
            for _ in 0..<advance {
                httpPerMinute.removeFirst(); httpPerMinute.append(0)
                wsPerMinute.removeFirst();   wsPerMinute.append(0)
            }
            lastMinuteKey = key
        }
    }
}
