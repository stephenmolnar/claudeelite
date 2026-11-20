import Foundation
import AppIntents

/// Errors surfaced to Siri / Shortcuts. Conforms to
/// `CustomLocalizedStringResourceConvertible` so the spoken/typed failure
/// message reads naturally instead of dumping a Swift error.
enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case notPaired
    case unreachable
    case noActiveSession
    case noReplyYet
    case server(Int)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notPaired:       return "This iPhone isn't paired with your Mac yet. Open ClaudeElite and scan the pairing code."
        case .unreachable:     return "I couldn't reach your Mac. Make sure ClaudeElite is running."
        case .noActiveSession: return "There's no active session right now. Start one first."
        case .noReplyYet:      return "Claude hasn't replied in that session yet."
        case .server(let c):   return "Your Mac returned an error (\(c))."
        }
    }
}

/// Standalone network client used only by App Intents. It deliberately does
/// NOT reuse the live `MacLink` — Siri fires intents cold (app not running),
/// so there's no warm `activeBase` or health-poll loop to lean on. This client
/// reads the stored credentials straight from the Keychain and re-resolves a
/// reachable base URL (LAN first, then the pushed WAN endpoint) on demand.
actor IntentLink {
    static let shared = IntentLink()

    private let session: URLSession
    private var cachedBase: URL?

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: LocalTLSDelegate(), delegateQueue: nil)
    }

    // MARK: Base resolution

    private func creds() throws -> MacCredentials {
        guard let c = Keychain.load() else { throw IntentError.notPaired }
        return c
    }

    /// Find a base URL that answers `/v1/health`. Prefers whatever last worked,
    /// then the LAN address, then the WAN address pushed by the Mac. Once a base
    /// is cached it's reused without re-probing (so a burst of requests — e.g.
    /// fetching every project icon — doesn't fire a health check each time); a
    /// failed request clears the cache so the next call re-resolves.
    private func resolveBase() async throws -> (URL, MacCredentials) {
        let c = try creds()
        if let a = cachedBase { return (a, c) }

        var candidates: [URL] = []
        if let lan = c.baseURL { candidates.append(lan) }
        if let wan = c.remoteBaseURL { candidates.append(wan) }
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.absoluteString).inserted }

        for base in candidates where await healthOK(base) {
            cachedBase = base
            return (base, c)
        }
        throw IntentError.unreachable
    }

    private func healthOK(_ base: URL) async -> Bool {
        guard let url = URL(string: "/v1/health", relativeTo: base) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    // MARK: Generic requests

    private func request(_ path: String, method: String = "GET", json: [String: Any]? = nil) async throws -> Data {
        let (base, c) = try await resolveBase()
        guard let url = URL(string: path, relativeTo: base) else { throw IntentError.unreachable }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            // The cached base may have gone stale (Mac IP rotated, LAN↔WAN
            // switch). Drop it so the next call re-resolves a reachable base.
            cachedBase = nil
            throw error
        }
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw IntentError.server(http.statusCode)
        }
        return data
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await request(path))
    }

    // MARK: Projects

    /// Rehydrate specific projects by id (used after the user has already picked
    /// one). No icon/recency enrichment — this path isn't shown as a list.
    func projectEntities(ids: [String]) async throws -> [ProjectEntity] {
        let resp = try await get(ProjectsResponse.self, "/v1/projects")
        let want = Set(ids)
        return resp.projects
            .filter { want.contains($0.id) }
            .map { ProjectEntity(id: $0.id, name: $0.name, path: $0.primaryPath) }
    }

    /// The project list shown in Siri's "which project?" picker. Each entity
    /// carries its Finder folder icon (PNG bytes) and is sorted by the most
    /// recent chat activity — mirroring the Mac sidebar / History grouping.
    func projectEntitiesForPicker(matching filter: String? = nil) async throws -> [ProjectEntity] {
        var summaries = try await get(ProjectsResponse.self, "/v1/projects").projects
        if let filter, !filter.isEmpty {
            summaries = summaries.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        }
        // Most-recent thread activity per project (same signal History uses).
        let recency = (try? await sessionRecency()) ?? [:]
        // Fetch every icon concurrently; the network waits overlap because each
        // `session.data` await suspends the actor.
        let icons = await withTaskGroup(of: (String, Data?).self) { group -> [String: Data] in
            for s in summaries { group.addTask { (s.id, await self.projectIcon(id: s.id)) } }
            var out: [String: Data] = [:]
            for await (id, data) in group where data != nil { out[id] = data }
            return out
        }
        let entities = summaries.map { s in
            ProjectEntity(id: s.id, name: s.name, path: s.primaryPath,
                          iconData: icons[s.id], lastActivity: recency[s.id])
        }
        return entities.sorted { lhs, rhs in
            switch (lhs.lastActivity, rhs.lastActivity) {
            case let (l?, r?): return l > r
            case (_?, nil):    return true
            case (nil, _?):    return false
            case (nil, nil):   return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// Raw Finder folder/app-bundle icon PNG for a project (nil on any error).
    private func projectIcon(id: String) async -> Data? {
        let pid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try? await request("/v1/projects/\(pid)/icon")
    }

    /// Map of project id → newest thread `updatedAt`.
    private func sessionRecency() async throws -> [String: Double] {
        let resp = try await get(ThreadsResponse.self, "/v1/threads?limit=300")
        var map: [String: Double] = [:]
        for t in resp.threads {
            guard let pid = t.projectId, let u = t.updatedAt else { continue }
            map[pid] = max(map[pid] ?? 0, u)
        }
        return map
    }

    // MARK: Sessions / threads

    func sessionEntities(limit: Int = 60, query: String = "") async throws -> [SessionEntity] {
        var path = "/v1/threads?limit=\(limit)"
        if !query.isEmpty, let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&q=\(enc)"
        }
        let resp = try await get(ThreadsResponse.self, path)
        return resp.threads.map { SessionEntity(from: $0) }
    }

    func sessionEntities(ids: [String]) async throws -> [SessionEntity] {
        let all = try await sessionEntities(limit: 200)
        let want = Set(ids)
        return all.filter { want.contains($0.id) }
    }

    /// Start a new session in a project, optionally with a first message.
    func startSession(projectId: String, prompt: String?) async throws -> NewSessionResponse {
        var body: [String: String] = ["project_id": projectId]
        if let prompt, !prompt.isEmpty { body["prompt"] = prompt }
        return try JSONDecoder().decode(
            NewSessionResponse.self,
            from: try await request("/v1/session/new", method: "POST", json: body))
    }

    struct NewProjectResult: Decodable, Sendable {
        let sessionId: String
        let workingDir: String?
        let projectId: String?
        let projectName: String?
        let created: Bool?
    }

    /// Create a brand-new project FOLDER on the Mac (under its configured base
    /// dir), register it, and start a session in it — optionally with a first
    /// message. Powers the "start a new project" Siri intent.
    func createProjectSession(name: String, prompt: String?) async throws -> NewProjectResult {
        var body: [String: String] = ["name": name]
        if let prompt, !prompt.isEmpty { body["prompt"] = prompt }
        return try JSONDecoder().decode(
            NewProjectResult.self,
            from: try await request("/v1/projects/new", method: "POST", json: body))
    }

    // MARK: Active session + messaging

    func activeSession() async throws -> VoiceActive {
        try await get(VoiceActive.self, "/v1/voice/active")
    }

    struct SendOutcome: Sendable {
        let status: String   // "sent" | "queued" | "interrupted"
        let folder: String?
        let queuePosition: Int?
    }

    /// Send text into the session currently targeted for voice dictation.
    func sendToActive(text: String, interrupt: Bool) async throws -> SendOutcome {
        let active = try await activeSession()
        guard let sid = active.sessionId, !sid.isEmpty else { throw IntentError.noActiveSession }
        let result = try await sendToSession(id: sid, text: text, interrupt: interrupt)
        return SendOutcome(status: result.status ?? "sent", folder: active.folderLabel, queuePosition: result.queuePosition)
    }

    /// Send text into a specific thread. Returns the raw send result.
    func sendToSession(id: String, text: String, interrupt: Bool) async throws -> SendResult {
        let sid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        var body: [String: Any] = ["text": text]
        if interrupt { body["interrupt"] = true }
        let data = try await request("/v1/threads/\(sid)/send", method: "POST", json: body)
        return (try? JSONDecoder().decode(SendResult.self, from: data))
            ?? SendResult(ok: true, wasStreaming: nil)
    }

    /// Make a session the on-screen + voice-dictation target on the Mac.
    @discardableResult
    func focusSession(id: String) async throws -> VoiceActive {
        try JSONDecoder().decode(
            VoiceActive.self,
            from: try await request("/v1/voice/target", method: "POST", json: ["sessionId": id]))
    }

    /// The latest assistant reply text in a session (full body).
    func latestReply(sessionId: String) async throws -> String {
        let sid = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let resp = try await get(MessagesResponse.self, "/v1/threads/\(sid)/messages?limit=40&full=1&role=assistant")
        guard let last = resp.messages.last(where: { $0.roleEnum == .assistant }),
              !last.text.isEmpty else { throw IntentError.noReplyYet }
        return last.text
    }

    // MARK: Tickets

    func ticketEntities(status: String = "open", query: String = "") async throws -> [TicketEntity] {
        var path = "/v1/tickets?status=\(status)&limit=200"
        if !query.isEmpty, let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&q=\(enc)"
        }
        let resp = try await get(TicketsResponse.self, path)
        return resp.tickets.map { TicketEntity(from: $0) }
    }

    func ticketEntities(ids: [String]) async throws -> [TicketEntity] {
        let all = try await ticketEntities(status: "all")
        let want = Set(ids)
        return all.filter { want.contains($0.id) }
    }

    @discardableResult
    func createTicket(title: String, kind: TicketKind, priority: TicketPriority,
                      description: String, projectId: String?) async throws -> Ticket {
        var body: [String: Any] = ["title": title, "kind": kind.rawValue, "priority": priority.rawValue]
        if !description.isEmpty { body["description"] = description }
        if let projectId, !projectId.isEmpty { body["project_id"] = projectId }
        return try JSONDecoder().decode(
            Ticket.self,
            from: try await request("/v1/tickets", method: "POST", json: body))
    }

    @discardableResult
    func closeTicket(id: String) async throws -> Ticket {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try JSONDecoder().decode(
            Ticket.self,
            from: try await request("/v1/tickets/\(tid)/close", method: "POST"))
    }

    func analytics() async throws -> AnalyticsSummary {
        try await get(AnalyticsSummary.self, "/v1/analytics/summary")
    }

    // MARK: Updates

    func unreadUpdates() async throws -> (count: Int, headline: String?) {
        let resp = try await get(UpdatesResponse.self, "/v1/updates?limit=5")
        let headline = resp.updates.first(where: { $0.isNew == true })?.title
            ?? resp.updates.first?.title
        return (resp.unreadCount ?? 0, headline)
    }

    // MARK: Search

    func search(query: String, limit: Int = 20) async throws -> [SearchHit] {
        let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        return try await get(SearchResponse.self, "/v1/search?q=\(enc)&limit=\(limit)").hits
    }
}
