import Foundation

/// Central pub/sub for ticket lifecycle events. Mutations on
/// `TicketStore.shared` publish here; HTTP/SSE/WebSocket subscribers
/// receive matching events. Also keeps a rolling in-memory ring so the
/// dashboard can render a "recent events" feed without round-tripping
/// the DB.
@MainActor
@Observable final class TicketEventBus {
    static let shared = TicketEventBus()

    enum EventType: String, Codable {
        case ticketCreated = "ticket.created"
        case ticketUpdated = "ticket.updated"
        case ticketDeleted = "ticket.deleted"
        case eventAttached = "event.attached"
    }

    struct Event: Identifiable, Codable, Equatable {
        let id: UUID
        let type: EventType
        let at: Date
        var ticketId: UUID?
        var shortId: String?
        var projectId: UUID?
        var kind: String?
        var status: String?
        var priority: String?
        var title: String?
        var changed: [String]?
        var body: [String: String]? // free-form extras for SSE/WS payloads
    }

    struct Subscriber: Identifiable {
        let id: UUID
        let kinds: Set<String>?
        let statuses: Set<String>?
        let projectId: UUID?
        let priorities: Set<String>?
        let deliver: @Sendable (Event) -> Void
    }

    /// Rolling buffer for the dashboard's "Recent events" feed.
    private(set) var recent: [Event] = []
    private let recentMax = 200

    private var subscribers: [Subscriber] = []

    /// Total events seen since launch (used for the throughput sparkline).
    private(set) var totalCount: Int = 0
    /// Per-minute bucket of event counts, last 60 buckets.
    private(set) var perMinute: [Int] = Array(repeating: 0, count: 60)
    private var lastBucketMinute: Int = -1

    func subscribe(
        kinds: Set<String>? = nil,
        statuses: Set<String>? = nil,
        priorities: Set<String>? = nil,
        projectId: UUID? = nil,
        deliver: @escaping @Sendable (Event) -> Void
    ) -> UUID {
        let id = UUID()
        subscribers.append(Subscriber(
            id: id, kinds: kinds, statuses: statuses, projectId: projectId,
            priorities: priorities, deliver: deliver
        ))
        return id
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeAll { $0.id == id }
    }

    var subscriberCount: Int { subscribers.count }

    func publish(_ event: Event) {
        recent.append(event)
        if recent.count > recentMax { recent.removeFirst(recent.count - recentMax) }
        totalCount += 1
        bumpBucket()
        for sub in subscribers where matches(sub, event) {
            sub.deliver(event)
        }
    }

    private func matches(_ sub: Subscriber, _ e: Event) -> Bool {
        if let kinds = sub.kinds, let k = e.kind, !kinds.contains(k) { return false }
        if let statuses = sub.statuses, let s = e.status, !statuses.contains(s) { return false }
        if let pris = sub.priorities, let p = e.priority, !pris.contains(p) { return false }
        if let pid = sub.projectId, let ep = e.projectId, ep != pid { return false }
        return true
    }

    private func bumpBucket() {
        let cal = Calendar.current
        let m = cal.component(.minute, from: Date())
            + cal.component(.hour, from: Date()) * 60
        if m != lastBucketMinute {
            // Roll the buffer forward by however many minutes elapsed (cheap; capped).
            let advance: Int
            if lastBucketMinute < 0 { advance = 1 } else {
                advance = min(60, ((m - lastBucketMinute) % (24 * 60) + (24 * 60)) % (24 * 60))
            }
            for _ in 0..<advance {
                perMinute.removeFirst()
                perMinute.append(0)
            }
            lastBucketMinute = m
        }
        if !perMinute.isEmpty {
            perMinute[perMinute.count - 1] += 1
        }
    }
}

/// Convenience builders so call sites don't have to wrangle the optional zoo.
extension TicketEventBus {
    static func builtForTicket(_ t: TicketStore.Ticket, type: EventType,
                               changed: [String]? = nil) -> Event {
        Event(
            id: UUID(), type: type, at: Date(),
            ticketId: t.id, shortId: t.shortId,
            projectId: t.projectId, kind: t.kind.rawValue,
            status: t.status.rawValue, priority: t.priority.rawValue,
            title: t.title, changed: changed, body: nil
        )
    }

    static func builtForDelete(_ t: TicketStore.Ticket) -> Event {
        Event(
            id: UUID(), type: .ticketDeleted, at: Date(),
            ticketId: t.id, shortId: t.shortId, projectId: t.projectId,
            kind: t.kind.rawValue, status: t.status.rawValue,
            priority: t.priority.rawValue, title: t.title,
            changed: nil, body: nil
        )
    }

    static func builtForAttach(ticketId: UUID, sessionId: UUID, eventId: UUID,
                               role: String) -> Event {
        Event(
            id: UUID(), type: .eventAttached, at: Date(),
            ticketId: ticketId, shortId: nil, projectId: nil,
            kind: nil, status: nil, priority: nil, title: nil,
            changed: nil,
            body: [
                "sessionId": sessionId.uuidString,
                "eventId": eventId.uuidString,
                "role": role
            ]
        )
    }
}
