import Foundation

struct PairingPayload: Codable {
    let t: String
    let host: String
    let port: Int
    let token: String
    let name: String?

    static func parse(_ raw: String) -> PairingPayload? {
        guard let data = raw.data(using: .utf8) else { return nil }
        guard let p = try? JSONDecoder().decode(PairingPayload.self, from: data) else { return nil }
        guard p.t == "claudeelite-pair", !p.host.isEmpty, p.port > 0, !p.token.isEmpty else { return nil }
        return p
    }
}

struct MacCredentials: Codable, Equatable {
    var host: String
    var port: Int
    var token: String
    var name: String
    /// Public WAN endpoint (NAT-PMP mapping on the Mac's router), learned from
    /// APNs pushes. Used to reach the Mac over cellular when the LAN host is
    /// unreachable. Optional so older stored creds decode unchanged.
    var remoteHost: String?
    var remotePort: Int?

    var baseURL: URL? { url(host: host, port: port) }

    /// WAN base URL, if a remote endpoint has been pushed.
    var remoteBaseURL: URL? {
        guard let h = remoteHost, !h.isEmpty, let p = remotePort else { return nil }
        return url(host: h, port: p)
    }

    private func url(host: String, port: Int) -> URL? {
        // Bracket IPv6 literals (they contain colons) or the URL parser rejects them.
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "http://\(h):\(port)")
    }
}

struct ThreadSummary: Codable, Identifiable, Hashable {
    let id: String
    let title: String?
    let workingDir: String?
    let updatedAt: Double?
    let totalCost: Double?
    let projectId: String?
    /// When the session was first created. (Older Mac builds omit these; all
    /// optional so stored/legacy payloads still decode.)
    var createdAt: Double? = nil
    /// When the last assistant reply landed.
    var lastReplyAt: Double? = nil
    /// True while a turn is actively streaming — drives the orange status dot
    /// and floats the thread to the top of its group.
    var streaming: Bool? = nil
    /// True when the shared composer holds an unsent draft — shows the pencil.
    var hasDraft: Bool? = nil
    /// HTTP code of the session's last API error (e.g. "529"), if any — turns
    /// the status dot red.
    var errorCode: String? = nil

    var displayTitle: String {
        if let t = title, !t.isEmpty { return t }
        return "Untitled"
    }

    var updatedDate: Date? {
        guard let updatedAt else { return nil }
        return Date(timeIntervalSince1970: updatedAt)
    }

    var createdDate: Date? {
        guard let createdAt else { return nil }
        return Date(timeIntervalSince1970: createdAt)
    }

    var lastReplyDate: Date? {
        guard let lastReplyAt else { return nil }
        return Date(timeIntervalSince1970: lastReplyAt)
    }

    var isStreaming: Bool { streaming ?? false }
    var hasActiveDraft: Bool { hasDraft ?? false }
    var hasError: Bool { !(errorCode ?? "").isEmpty }

    /// Sort key for "active first" ordering — newest of last reply / update.
    /// Take the max, not first-non-nil: sending a message bumps `updatedAt`
    /// while an older `lastReplyAt` is still set, and we want the newer one.
    var activityAt: Double { max(lastReplyAt ?? 0, updatedAt ?? 0, createdAt ?? 0) }
}

struct ThreadsResponse: Codable {
    let threads: [ThreadSummary]
    let count: Int?
}

enum MessageRole: String, Codable {
    case user, assistant, tool, system
}

struct ChatMessage: Codable, Identifiable, Hashable {
    let id: String
    let sessionId: String
    let kind: String?
    let role: String
    let timestamp: Double?
    let snippet: String?
    let fullLength: Int?
    let toolName: String?
    let model: String?
    let toolInput: String?
    let toolUseId: String?
    let isError: Bool?

    var roleEnum: MessageRole {
        MessageRole(rawValue: role) ?? .system
    }

    var date: Date? {
        guard let timestamp else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    var text: String { snippet ?? "" }

    /// The absolute path referenced by a leading attachment line, if any. Both
    /// the Mac composer (`@<path>`) and the older phone `/send` header
    /// (`Attached file: <path>`) are recognized, so previews render for messages
    /// composed on either device.
    static func attachmentPath(inLine line: Substring) -> String? {
        if line.hasPrefix("Attached file: ") {
            let p = String(line.dropFirst("Attached file: ".count)).trimmingCharacters(in: .whitespaces)
            return p.isEmpty ? nil : p
        }
        // `@/absolute/path` — Claude's own attach syntax the Mac renders.
        if line.hasPrefix("@/") {
            let p = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            return p.isEmpty ? nil : p
        }
        return nil
    }

    /// Absolute paths of any files the sender attached, parsed from the leading
    /// attachment lines. Used to render iMessage-style photo/file previews in
    /// the sent bubble.
    var attachmentPaths: [String] {
        var paths: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let p = ChatMessage.attachmentPath(inLine: line) {
                paths.append(p)
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                continue                      // blank separator between paths / body
            } else {
                break                         // first real body line ends the attachment header
            }
        }
        return paths
    }

    /// The message text with the leading attachment header stripped, so the
    /// bubble shows the user's actual words (or nothing) above the previews.
    var displayText: String {
        guard !attachmentPaths.isEmpty else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count, ChatMessage.attachmentPath(inLine: lines[i]) != nil { i += 1 }
        while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty { i += 1 }
        return lines[i...].joined(separator: "\n")
    }

    /// True when the server sent only a truncated body (list fetch, not full=1).
    var isTruncated: Bool {
        guard let len = fullLength else { return false }
        return len > text.count
    }
}

/// One parsed attachment reference in a sent message — its absolute path on the
/// Mac plus a guess at whether it's a previewable image.
struct MessageAttachment: Identifiable, Hashable {
    let path: String
    var id: String { path }
    var filename: String { (path as NSString).lastPathComponent }
    var isImage: Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp"].contains((path as NSString).pathExtension.lowercased())
    }
}

struct MessagesResponse: Codable {
    let sessionId: String
    let title: String?
    let total: Int?
    /// Total events in the thread ignoring any `since`/`until` window, so an
    /// incremental poll still knows how much history sits behind it. Older Mac
    /// builds omit it; callers fall back to `total`.
    var sessionTotal: Int? = nil
    let streaming: Bool?
    let messages: [ChatMessage]
    /// Model currently driving the thread (raw id + human label + family),
    /// so the chat header pill mirrors the Mac's. Older Mac builds omit these.
    var model: String? = nil
    var modelDisplay: String? = nil
    var modelFamily: String? = nil
    var guestModelKey: String? = nil
}

// MARK: - Model catalog (/v1/models — same list as the Mac quick picker)

/// One Claude model the Mac can drive a thread with.
struct ModelInfo: Codable, Identifiable, Hashable {
    let id: String          // what --model accepts, e.g. "claude-fable-5"
    let displayName: String
    let family: String      // mythos | opus | sonnet | haiku
    let contextWindow: Int?
    let is1M: Bool?
    let note: String?
}

/// One guest agent from the Mac's Get Agent registry (OpenAI/xAI/Ollama/…).
struct GuestModelInfo: Codable, Identifiable, Hashable {
    let key: String         // "providerId:modelId" — what POST …/model {guest} takes
    let id: String
    let providerId: String
    let displayName: String
    let tagline: String?
}

struct ModelsResponse: Codable {
    let models: [ModelInfo]
    let guests: [GuestModelInfo]
    let families: [String]?
}

/// Result of switching a thread's model — echoes the resulting config.
struct ModelSetResult: Codable {
    let ok: Bool
    let model: String?
    let guestModelKey: String?
    let modelDisplay: String?
    let modelFamily: String?
}

/// The shared per-thread composer draft, synced between Mac and iOS.
struct DraftPayload: Codable {
    var text: String = ""
    /// Absolute Mac paths of images/files attached to this draft on the Mac.
    /// Fetched by path via `/v1/threads/{id}/draft-attachment` so the phone can
    /// render them alongside its own local attachments. Older Macs omit this.
    var imagePaths: [String] = []
    var updatedAt: Double = 0
    /// When the Mac last cleared this draft *by sending it*. Bumps only on a
    /// send, so an increase is an authoritative "this draft was sent" signal:
    /// the composer clears itself (and stops a live mic) to match, instead of
    /// relying on the empty-text diff that a running recognizer suppressed.
    /// Older Macs omit it (0) → no send signal, falls back to text diffing.
    var clearedAt: Double = 0
    /// The thread this draft belongs to, echoed by the Mac. The composer verifies
    /// it matches the thread on screen before adopting any text, so a draft can
    /// never paint into a different thread. Older Macs omit it (nil) → the check
    /// falls back to trusting the URL-keyed request.
    var sessionId: String?

    enum CodingKeys: String, CodingKey { case text, imagePaths, updatedAt, clearedAt, sessionId }

    init(text: String = "", imagePaths: [String] = [], updatedAt: Double = 0, clearedAt: Double = 0, sessionId: String? = nil) {
        self.text = text; self.imagePaths = imagePaths; self.updatedAt = updatedAt
        self.clearedAt = clearedAt; self.sessionId = sessionId
    }

    // Tolerate older Macs that omit imagePaths (or any field) rather than
    // failing the whole decode and breaking draft sync.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text       = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.imagePaths = (try? c.decode([String].self, forKey: .imagePaths)) ?? []
        self.updatedAt  = (try? c.decode(Double.self, forKey: .updatedAt)) ?? 0
        self.clearedAt  = (try? c.decode(Double.self, forKey: .clearedAt)) ?? 0
        self.sessionId  = try? c.decode(String.self, forKey: .sessionId)
    }
}

/// Echoes the shared draft's imagePaths after an attach/remove on the Mac.
struct DraftAttachmentResult: Codable {
    var ok: Bool = true
    var imagePaths: [String] = []
}

struct SendResult: Codable {
    let ok: Bool
    let wasStreaming: Bool?
    /// "sent" | "queued" | "interrupted" — how the Mac handled the message.
    /// Older Mac builds omit this; treat nil as "sent".
    var status: String? = nil
    /// 1-based position in the session's composer queue when status == "queued".
    var queuePosition: Int? = nil
    /// The send-clear stamp the Mac assigned to this send. The composer advances
    /// its own watermark to this so a phone-initiated send doesn't then wipe a
    /// draft the user starts typing right afterward. Older Macs omit it.
    var clearedAt: Double? = nil

    var didQueue: Bool { status == "queued" }
    var didInterrupt: Bool { status == "interrupted" }
}

/// Result of a spoken COMMAND (not dictation) dispatched to the Mac via
/// `/v1/voice/command`. `matched` distinguishes "ran but couldn't complete"
/// from "didn't recognize the phrase at all".
struct VoiceCommandOutcome: Codable {
    let ok: Bool
    var matched: Bool? = nil
    var command: String? = nil
    var message: String? = nil
}

/// A file/image the user attached in the mobile composer, ready to upload.
struct OutgoingAttachment: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let data: Data
    let isImage: Bool
}

/// A message the user composed while a turn was still streaming (or offline),
/// held locally and flushed one-at-a-time once the thread goes idle.
struct QueuedMessage: Identifiable, Hashable {
    let id = UUID()
    var text: String
    var attachments: [OutgoingAttachment]
}

struct ProjectDir: Codable, Hashable {
    let path: String
    let isPrimary: Bool
}

struct ProjectSummary: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let colorHex: String?
    let isImplicit: Bool?
    let iconPath: String?
    let directories: [ProjectDir]?

    var primaryPath: String? {
        guard let dirs = directories, !dirs.isEmpty else { return nil }
        return (dirs.first(where: { $0.isPrimary }) ?? dirs.first)?.path
    }
}

struct ProjectsResponse: Codable {
    let projects: [ProjectSummary]
}

struct NewSessionResponse: Codable {
    let ok: Bool
    let sessionId: String
    let workingDir: String?
}

/// One synced email from the Mac's Context Sources index (`/v1/emails`).
struct EmailItem: Codable, Identifiable, Hashable {
    let id: String
    let account: String
    let from: String
    let subject: String
    let date: Double
    let snippet: String
    let body: String
    var dateValue: Date { Date(timeIntervalSince1970: date) }
}

struct EmailsResponse: Codable {
    let ok: Bool
    let emails: [EmailItem]
    let accounts: [String]
    let syncing: Bool
    let lastSync: Double
    let lastError: String
}

/// One built-in agent tool and whether new sessions may use it — mirrors the
/// Mac's ClaudeTool catalog (name, SF Symbol, group) as served by /v1/defaults.
struct ToolInfo: Codable, Identifiable, Hashable {
    let name: String
    let group: String
    let icon: String
    var enabled: Bool
    var id: String { name }
}

/// The Mac's default permission mode + tool allowlist that every new session
/// seeds from. The phone reads and edits this via /v1/defaults so the companion
/// mirrors the Mac's defaults panel.
struct SessionDefaults: Codable {
    var permissionMode: String = "acceptEdits"
    var bypassPermissions: Bool = false
    var dangerouslySkipPermissions: Bool = false
    var allowedTools: [String] = []
    var toolCount: Int = 0
    var allTools: [ToolInfo] = []
    /// Default model new sessions start on (Claude id + human label).
    var model: String? = nil
    var modelDisplay: String? = nil

    var enabledToolCount: Int { allTools.filter(\.enabled).count }
    var allToolsEnabled: Bool { !allTools.isEmpty && allTools.allSatisfy(\.enabled) }
}

struct VoiceActive: Codable {
    let active: Bool
    let sessionId: String?
    let title: String?
    let workingDir: String?
    let streaming: Bool?
    let createdAt: Double?
    let updatedAt: Double?
    let lastReplyAt: Double?
    let projectId: String?
    let projectName: String?
    /// Model driving the target thread — mirrors the Mac header pill. Older
    /// Mac builds omit these.
    var model: String? = nil
    var modelDisplay: String? = nil
    var modelFamily: String? = nil
    var guestModelKey: String? = nil

    var createdDate: Date? { createdAt.map { Date(timeIntervalSince1970: $0) } }
    var lastReplyDate: Date? {
        if let lastReplyAt { return Date(timeIntervalSince1970: lastReplyAt) }
        return updatedAt.map { Date(timeIntervalSince1970: $0) }
    }

    /// Human name for the folder being dictated into — the project name if the
    /// Mac supplied one, otherwise the last path component of the working dir.
    var folderLabel: String? {
        if let projectName, !projectName.isEmpty { return projectName }
        guard let workingDir, !workingDir.isEmpty else { return nil }
        let name = (workingDir as NSString).lastPathComponent
        return name.isEmpty ? workingDir : name
    }

    /// First 8 chars of the session UUID — enough to disambiguate at a glance.
    var shortSessionId: String? {
        guard let sessionId, !sessionId.isEmpty else { return nil }
        return String(sessionId.prefix(8))
    }
}

struct DiscoveredDevice: Identifiable, Hashable {
    let id: String        // bonjour endpoint name
    let name: String
    var host: String?
    var port: Int?
    var resolved: Bool { host != nil && port != nil }
}

// MARK: - Tickets

/// Ticket kind — rawValues mirror the Mac's TicketStore.Kind. SF Symbol + tint
/// are chosen locally so the two apps read as one product.
enum TicketKind: String, CaseIterable, Codable {
    case task, bug, feature, improvement, chore, security

    var label: String {
        switch self {
        case .task: return "Task"
        case .bug: return "Bug"
        case .feature: return "Feature"
        case .improvement: return "Improvement"
        case .chore: return "Chore"
        case .security: return "Security"
        }
    }
    var symbol: String {
        switch self {
        case .task: return "checklist"
        case .bug: return "ladybug.fill"
        case .feature: return "sparkles"
        case .improvement: return "arrow.up.forward.circle.fill"
        case .chore: return "wrench.and.screwdriver.fill"
        case .security: return "lock.shield.fill"
        }
    }
}

enum TicketPriority: String, CaseIterable, Codable {
    case critical, high, med, low

    var label: String {
        switch self {
        case .critical: return "Critical"
        case .high: return "High"
        case .med: return "Medium"
        case .low: return "Low"
        }
    }
    /// Sort weight — critical first.
    var rank: Int {
        switch self {
        case .critical: return 0
        case .high: return 1
        case .med: return 2
        case .low: return 3
        }
    }
}

enum TicketStatus: String, CaseIterable, Codable {
    case open, inProgress, closed, wontfix

    var label: String {
        switch self {
        case .open: return "Open"
        case .inProgress: return "In Progress"
        case .closed: return "Closed"
        case .wontfix: return "Won't Fix"
        }
    }
    var isOpen: Bool { self == .open || self == .inProgress }
}

struct TicketStats: Codable, Hashable {
    let messageCount: Int?
    let userMessageCount: Int?
    let assistantMessageCount: Int?
    let sessionCount: Int?
    let attachmentCount: Int?
    let durationSeconds: Double?
    let totalCostUsd: Double?
    let billedTurns: Int?
}

struct Ticket: Codable, Identifiable, Hashable {
    let id: String
    let shortId: String
    let projectId: String?
    let kind: String?
    let kindLabel: String?
    let title: String
    let description: String?
    let status: String?
    let statusLabel: String?
    let priority: String?
    let createdAt: Double?
    let updatedAt: Double?
    let closedAt: Double?
    let stats: TicketStats?

    var kindEnum: TicketKind { kind.flatMap(TicketKind.init(rawValue:)) ?? .task }
    var priorityEnum: TicketPriority { priority.flatMap(TicketPriority.init(rawValue:)) ?? .med }
    var statusEnum: TicketStatus { status.flatMap(TicketStatus.init(rawValue:)) ?? .open }
    var createdDate: Date? { createdAt.map { Date(timeIntervalSince1970: $0) } }
    var updatedDate: Date? { updatedAt.map { Date(timeIntervalSince1970: $0) } }
}

struct TicketsResponse: Codable {
    let tickets: [Ticket]
    let count: Int?
}

struct TicketEvent: Codable, Identifiable, Hashable {
    let id: String
    let sessionId: String?
    let eventId: String?
    let role: String?
    let snippet: String?
    let fullLength: Int?
    let kind: String?
    let timestamp: Double?
    let toolName: String?

    var date: Date? { timestamp.map { Date(timeIntervalSince1970: $0) } }
}

struct TicketEventsResponse: Codable {
    let events: [TicketEvent]
    let count: Int?
}

// MARK: - Analytics / Insights

struct AnalyticsSummary: Codable {
    let total: Int?
    let open: Int?
    let closed: Int?
    let createdToday: Int?
    let closedToday: Int?
    let createdWeek: Int?
    let closedWeek: Int?
    let avgCloseSeconds: Double?
    let medianCloseSeconds: Double?
    let byKind: [String: Int]?
    let byPriority: [String: Int]?
    let totalCostUsd: Double?
    let weekCostUsd: Double?
    let costAnyEstimated: Bool?
}

struct CostLeaderTicket: Codable, Identifiable, Hashable {
    let id: String
    let shortId: String
    let title: String
    let kind: String?
    let priority: String?
    let status: String?
    let totalCostUsd: Double?
    let billedTurns: Int?
    let anyEstimated: Bool?

    var kindEnum: TicketKind { kind.flatMap(TicketKind.init(rawValue:)) ?? .task }
}

struct CostLeaderboardResponse: Codable {
    let tickets: [CostLeaderTicket]
}

// MARK: - Updates feed (changelog)

struct UpdateEntry: Codable, Identifiable, Hashable {
    let id: String
    let source: String
    let sourceLabel: String?
    let icon: String?
    let title: String
    let dateText: String?
    let body: String?
    let sortKey: Double?
    let firstSeen: Double?
    let isNew: Bool?
    let url: String?

    var symbol: String {
        if let icon, !icon.isEmpty { return icon }
        switch source {
        case "model": return "sparkles"
        case "api": return "cpu"
        case "claudeCode": return "terminal"
        default: return "bell"
        }
    }
    var label: String { sourceLabel ?? source.capitalized }
    var linkURL: URL? { url.flatMap(URL.init(string:)) }
}

struct UpdatesResponse: Codable {
    let updates: [UpdateEntry]
    let count: Int?
    let unreadCount: Int?
    let unreadBySource: [String: Int]?
    let lastReadAt: Double?
    let lastChecked: Double?
}

// MARK: - Full-text search hits

/// One match from the Mac's cross-session FTS index. `snippet` carries the
/// matched run wrapped in `[[ ]]` markers so the UI can highlight it.
struct SearchHit: Codable, Identifiable, Hashable {
    let id: String              // matching event id
    let sessionId: String
    let sessionTitle: String?
    let kind: String?
    let snippet: String
    let matchedColumn: String?
    let toolName: String?
    let timestamp: Double?

    var date: Date? { timestamp.map { Date(timeIntervalSince1970: $0) } }
    var displayTitle: String {
        if let t = sessionTitle, !t.isEmpty { return t }
        return "Untitled"
    }
    /// A minimal ThreadSummary so a hit can push straight into the transcript.
    var asThread: ThreadSummary {
        ThreadSummary(id: sessionId, title: sessionTitle, workingDir: nil,
                      updatedAt: timestamp, totalCost: nil, projectId: nil)
    }
}

struct SearchResponse: Codable {
    let query: String?
    let count: Int?
    let hits: [SearchHit]
}

// MARK: - Database viewer

struct DBDatabase: Codable, Identifiable, Hashable {
    let name: String
    let bytes: Int
    var id: String { name }
}

struct DBDatabasesResponse: Codable { let databases: [DBDatabase] }

struct DBTable: Codable, Identifiable, Hashable {
    let name: String
    let rowCount: Int
    var id: String { name }
}

struct DBTablesResponse: Codable { let tables: [DBTable] }

struct DBRowsResponse: Codable {
    let columns: [String]
    let rows: [[String]]
    let total: Int
    var table: String? = nil
}
