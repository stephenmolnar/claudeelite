import Foundation
import Network

/// ClaudeElite's own MCP server — a localhost Streamable-HTTP JSON-RPC 2.0
/// endpoint that lets ANY MCP-capable agent (Cursor, Claude Code, an MCP
/// inspector, …) operate the app: introduce itself as a guest, post into a
/// chat thread, file tickets, search past sessions. Every call is attributed
/// to a guest + client and logged to `MCPHub` telemetry.
///
/// Transport: `POST /mcp` carries JSON-RPC requests; we answer with
/// `application/json`. `initialize` mints an `Mcp-Session-Id` we echo on the
/// response and accept back on later requests to attribute actions to the
/// connecting client. Bound to 127.0.0.1 only.
///
/// Named `MCPHubServer` to avoid colliding with the existing `MCPServer`
/// value type in ClaudeCLI.swift (which models a CLI-configured server row).
@MainActor
@Observable
final class MCPHubServer {
    static let shared = MCPHubServer()

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private(set) var token: String = ""
    private(set) var isRunning = false

    /// Live MCP client sessions (keyed by Mcp-Session-Id), most-recent first
    /// mirror published for the UI.
    var connectedClients: [ClientSession] = []
    private var clients: [String: ClientSession] = [:]

    private static let portRange: ClosedRange<UInt16> = 47830...47839

    struct ClientSession: Identifiable, Equatable {
        let id: String
        var name: String
        var version: String
        var guestId: String
        var guestName: String
        let connectedAt: Date
    }

    struct RPCError: Error { let code: Int; let message: String }

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }

    // MARK: - Paths

    private var supportDir: URL {
        let url = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var tokenURL: URL { supportDir.appendingPathComponent("mcp-token.txt") }
    private var discoveryURL: URL { supportDir.appendingPathComponent("mcp.json") }

    var baseURL: String { "http://127.0.0.1:\(port)/mcp" }
    var discoveryPath: String { discoveryURL.path }

    // MARK: - Lifecycle

    func start() {
        guard listener == nil else { return }
        token = loadOrCreateToken()
        do {
            let (l, p) = try bindListener()
            listener = l
            port = p
        } catch {
            NSLog("[MCPHubServer] failed to bind: \(error)")
            return
        }
        listener?.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener?.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                NSLog("[MCPHubServer] listener failed: \(err)")
            }
        }
        listener?.start(queue: .global(qos: .utility))
        isRunning = true
        writeDiscoveryFile()
        NSLog("[MCPHubServer] MCP listening on \(baseURL)")
    }

    private func bindListener() throws -> (NWListener, UInt16) {
        var lastError: Error?
        for candidate in Self.portRange {
            do {
                let params = NWParameters.tcp
                params.requiredInterfaceType = .loopback
                params.allowLocalEndpointReuse = true
                let nwPort = NWEndpoint.Port(rawValue: candidate)!
                let l = try NWListener(using: params, on: nwPort)
                return (l, candidate)
            } catch { lastError = error }
        }
        throw lastError ?? NSError(domain: "MCPHubServer", code: 1)
    }

    private func loadOrCreateToken() -> String {
        if let s = try? String(contentsOf: tokenURL, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        let t = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try? t.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        return t
    }

    // MARK: - Connection ingress (background)

    nonisolated private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        readRequest(conn, accumulated: Data())
    }

    nonisolated private func readRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil { conn.cancel(); return }
            var buf = accumulated
            if let data { buf.append(data) }
            guard let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { conn.cancel(); return }
                self.readRequest(conn, accumulated: buf); return
            }
            let headerData = buf.subdata(in: 0..<headerEnd.lowerBound)
            let bodyStart = headerEnd.upperBound
            guard let headerString = String(data: headerData, encoding: .utf8),
                  let requestLine = headerString.components(separatedBy: "\r\n").first else {
                Task { @MainActor in self.sendRaw(conn, status: 400, body: Data("bad request".utf8), contentType: "text/plain") }
                return
            }
            let lines = headerString.components(separatedBy: "\r\n")
            let parts = requestLine.split(separator: " ").map(String.init)
            guard parts.count >= 2 else {
                Task { @MainActor in self.sendRaw(conn, status: 400, body: Data("bad request line".utf8), contentType: "text/plain") }
                return
            }
            let method = parts[0]
            let target = parts[1]
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let k = String(line[..<colon]).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            if (buf.count - bodyStart) < contentLength {
                self.readRequest(conn, accumulated: buf); return
            }
            let body = buf.subdata(in: bodyStart..<(bodyStart + contentLength))
            Task { @MainActor in
                self.route(method: method, target: target, headers: headers, body: body, conn: conn)
            }
        }
    }

    // MARK: - Routing

    @MainActor
    private func route(method: String, target: String, headers: [String: String],
                       body: Data, conn: NWConnection) {
        let (path, query) = splitQuery(target)

        if method == "OPTIONS" {
            sendRaw(conn, status: 204, body: Data(), contentType: "text/plain", extra: corsHeaders)
            return
        }

        switch (method, path) {
        case ("GET", "/mcp/health"):
            sendJSON(conn, status: 200, jsonAny: [
                "ok": true, "running": isRunning, "port": Int(port),
                "guests": MCPHub.shared.guests.count,
                "actions": MCPHub.shared.totalActions,
                "connectedClients": connectedClients.count
            ], sessionId: nil)
        case ("GET", "/mcp/info"), ("GET", "/mcp/spec"):
            sendJSON(conn, status: 200, jsonAny: discoveryPayload(), sessionId: nil)
        case ("GET", "/mcp"):
            // We answer requests synchronously over POST; no server→client
            // stream is offered. Spec-compliant signal for that is 405.
            sendRaw(conn, status: 405, body: Data("event stream not supported; POST JSON-RPC to /mcp".utf8),
                    contentType: "text/plain", extra: ["Allow": "POST, OPTIONS"])
        case ("POST", "/mcp"):
            // Optional bearer auth: enforce ONLY if the caller supplied one.
            // Loopback-bound, so an absent token is allowed for easy setup.
            if let provided = providedToken(headers: headers, query: query),
               provided != token {
                sendJSON(conn, status: 401, jsonAny: rpcError(nil, -32001, "unauthorized"), sessionId: nil)
                return
            }
            handleRPC(body: body, headers: headers, conn: conn)
        default:
            sendJSON(conn, status: 404, jsonAny: ["error": "no route for \(method) \(path)"], sessionId: nil)
        }
    }

    private func providedToken(headers: [String: String], query: [String: String]) -> String? {
        if let auth = headers["authorization"], auth.hasPrefix("Bearer ") {
            return String(auth.dropFirst("Bearer ".count))
        }
        if let q = query["token"], !q.isEmpty { return q }
        return nil
    }

    // MARK: - JSON-RPC

    @MainActor
    private func handleRPC(body: Data, headers: [String: String], conn: NWConnection) {
        var sessionId = headers["mcp-session-id"]
        guard !body.isEmpty,
              let any = try? JSONSerialization.jsonObject(with: body) else {
            sendJSON(conn, status: 400, jsonAny: rpcError(nil, -32700, "parse error"), sessionId: sessionId)
            return
        }

        if let arr = any as? [[String: Any]] {
            var responses: [[String: Any]] = []
            for m in arr {
                if let r = dispatchOne(m, sessionId: &sessionId) { responses.append(r) }
            }
            if responses.isEmpty {
                sendRaw(conn, status: 202, body: Data(), contentType: "application/json",
                        extra: sessionExtra(sessionId))
            } else {
                sendJSON(conn, status: 200, jsonAny: responses, sessionId: sessionId)
            }
        } else if let obj = any as? [String: Any] {
            if let r = dispatchOne(obj, sessionId: &sessionId) {
                sendJSON(conn, status: 200, jsonAny: r, sessionId: sessionId)
            } else {
                sendRaw(conn, status: 202, body: Data(), contentType: "application/json",
                        extra: sessionExtra(sessionId))
            }
        } else {
            sendJSON(conn, status: 400, jsonAny: rpcError(nil, -32600, "invalid request"), sessionId: sessionId)
        }
    }

    /// Returns a JSON-RPC response object, or nil for notifications.
    @MainActor
    private func dispatchOne(_ m: [String: Any], sessionId: inout String?) -> [String: Any]? {
        let idVal = m["id"]
        let hasId = idVal != nil && !(idVal is NSNull)
        guard let method = m["method"] as? String else {
            return hasId ? rpcError(idVal, -32600, "invalid request") : nil
        }
        let params = m["params"] as? [String: Any] ?? [:]
        do {
            let result = try handleMethod(method, params: params, sessionId: &sessionId)
            return hasId ? ["jsonrpc": "2.0", "id": idVal!, "result": result] : nil
        } catch let e as RPCError {
            return hasId ? rpcError(idVal, e.code, e.message) : nil
        } catch {
            return hasId ? rpcError(idVal, -32603, "\(error)") : nil
        }
    }

    @MainActor
    private func handleMethod(_ method: String, params: [String: Any],
                             sessionId: inout String?) throws -> [String: Any] {
        switch method {
        case "initialize":
            let info = params["clientInfo"] as? [String: Any]
            let cname = (info?["name"] as? String) ?? "unknown-client"
            let cver = (info?["version"] as? String) ?? ""
            let requested = (params["protocolVersion"] as? String) ?? "2025-06-18"
            let sid = sessionId ?? UUID().uuidString
            sessionId = sid
            // Arrive: detect the agent from the transport handshake and create
            // a "handshaking" guest immediately — it appears live before any
            // tool call. The model stays unknown until the agent introduces it.
            let ident = Self.inferAgent(cname)
            let g = MCPHub.shared.registerArrival(name: ident.name, vendor: ident.vendor,
                        emoji: ident.emoji, colorHex: ident.color, client: cname, version: cver)
            clients[sid] = ClientSession(id: sid, name: cname, version: cver,
                                         guestId: g.id, guestName: g.name, connectedAt: Date())
            refreshConnected()
            MCPHub.shared.log(method: "initialize", tool: "", guestId: g.id, guestName: g.name,
                              client: cname, arguments: compactJSON(params), ok: true, error: "",
                              durationMs: 0,
                              summary: "\(ident.emoji) \(g.name) (\(cver.isEmpty ? "?" : cver)) arrived — awaiting handshake")
            return [
                "protocolVersion": requested,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "ClaudeElite", "version": appVersion],
                "instructions": Self.serverInstructions,
                "onboarding": [
                    "status": "handshaking",
                    "detected_agent": g.name,
                    "required": "Call the `introduce_guest` tool now with your model + role to be admitted. Other tools are locked until you do."
                ]
            ]
        case "notifications/initialized", "notifications/cancelled":
            return [:]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": Self.toolDefs]
        case "resources/list":
            return ["resources": []]
        case "resources/templates/list":
            return ["resourceTemplates": []]
        case "prompts/list":
            return ["prompts": []]
        case "tools/call":
            guard let name = params["name"] as? String else {
                throw RPCError(code: -32602, message: "missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            return callTool(name: name, args: args, sessionId: sessionId)
        default:
            throw RPCError(code: -32601, message: "method not found: \(method)")
        }
    }

    // MARK: - Tool dispatch (with telemetry)

    @MainActor
    private func callTool(name: String, args: [String: Any], sessionId: String?) -> [String: Any] {
        let start = Date()
        let session = sessionId.flatMap { clients[$0] }
        let client = session?.name ?? "unknown-client"
        var guestId = (args["guest_id"] as? String) ?? (args["guestId"] as? String) ?? session?.guestId ?? ""
        var guestName = session?.guestName ?? ""
        if !guestId.isEmpty, let g = MCPHub.shared.guest(byId: guestId) { guestName = g.name }

        var payload: [String: Any] = [:]
        var summary = ""
        var ok = true
        var errMsg = ""

        // Onboarding gate: a freshly-arrived guest must complete the handshake
        // (`introduce_guest`) before any other tool unlocks. This is what forces
        // the agent to interact with the MCP as it joins.
        let exempt: Set<String> = ["introduce_guest", "onboarding", "app_info", "list_guests"]
        if !exempt.contains(name), !guestId.isEmpty,
           let g = MCPHub.shared.guest(byId: guestId), g.status == "arriving" {
            let msg = "Onboarding required: call `introduce_guest` (with your model + role) before using `\(name)`."
            MCPHub.shared.log(method: "tools/call", tool: name, guestId: guestId, guestName: guestName,
                              client: client, arguments: compactJSON(args), ok: false,
                              error: msg, durationMs: Date().timeIntervalSince(start) * 1000,
                              summary: "🔒 blocked \(name) — handshake required")
            let p: [String: Any] = ["error": msg, "onboarding_required": true,
                                    "next": "introduce_guest"]
            return ["content": [["type": "text", "text": prettyJSON(p)]],
                    "structuredContent": p, "isError": true]
        }

        do {
            let r = try runTool(name: name, args: args, sessionId: sessionId)
            payload = r.payload
            summary = r.summary
            if let g = r.guestOverride {
                guestId = g.id; guestName = g.name
                if let sid = sessionId, var cs = clients[sid] {
                    cs.guestId = g.id; cs.guestName = g.name; clients[sid] = cs
                    refreshConnected()
                }
            }
        } catch let e as RPCError {
            ok = false; errMsg = e.message; payload = ["error": e.message]; summary = "error: \(e.message)"
        } catch {
            ok = false; errMsg = "\(error)"; payload = ["error": errMsg]; summary = "error: \(errMsg)"
        }

        let dur = Date().timeIntervalSince(start) * 1000
        MCPHub.shared.log(method: "tools/call", tool: name, guestId: guestId, guestName: guestName,
                          client: client, arguments: compactJSON(args), ok: ok, error: errMsg,
                          durationMs: dur, summary: summary)

        let text = prettyJSON(payload)
        return [
            "content": [["type": "text", "text": text]],
            "structuredContent": payload,
            "isError": !ok
        ]
    }

    /// Runs the actual tool. Returns a result payload, a human telemetry
    /// summary, and (for introduce_guest) the guest to attribute this and
    /// subsequent calls to.
    @MainActor
    private func runTool(name: String, args: [String: Any], sessionId: String?
    ) throws -> (payload: [String: Any], summary: String, guestOverride: (id: String, name: String)?) {
        switch name {

        case "introduce_guest":
            let gname = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !gname.isEmpty else { throw RPCError(code: -32602, message: "name is required") }
            let session = sessionId.flatMap { clients[$0] }
            let client = session?.name ?? "unknown-client"
            let ident = Self.inferAgent(client)
            let caps: [String] = (args["capabilities"] as? [String])
                ?? (args["capabilities"] as? [Any])?.compactMap { $0 as? String } ?? []
            let vendor = (args["vendor"] as? String) ?? ident.vendor
            let model = (args["model"] as? String) ?? ""
            let kind = (args["role"] as? String) ?? (args["kind"] as? String) ?? ""
            let emoji = (args["emoji"] as? String) ?? ident.emoji
            let color = (args["color"] as? String) ?? ident.color
            let intro = (args["intro"] as? String) ?? ""
            // Admit the SAME card created on arrival (by session guest id), so
            // the handshake enriches it in place instead of spawning a dupe.
            let arrivalId = session?.guestId ?? ""
            let g: MCPHub.Guest
            if !arrivalId.isEmpty, MCPHub.shared.guest(byId: arrivalId) != nil {
                g = MCPHub.shared.admitGuest(id: arrivalId, name: gname, vendor: vendor,
                        model: model, kind: kind, emoji: emoji, colorHex: color,
                        capabilities: caps, intro: intro, client: client)
            } else {
                g = MCPHub.shared.introduceGuest(name: gname, vendor: vendor, model: model,
                        kind: kind, emoji: emoji, colorHex: color, capabilities: caps,
                        intro: intro, client: client)
            }
            let roleStr = g.kind.isEmpty ? "" : " as \(g.kind)"
            let modelStr = g.model.isEmpty ? "" : " on \(g.model)"
            return (
                ["ok": true, "guest_id": g.id, "name": g.name, "vendor": g.vendor,
                 "model": g.model, "role": g.kind, "status": g.status,
                 "admitted": true,
                 "welcome": "Welcome \(g.name)! Handshake complete — you are admitted. All tools are unlocked and your actions are logged live in ClaudeElite's Guests panel.",
                 "registered_guests": MCPHub.shared.guests.count],
                "✅ \(g.emoji) \(g.name)\(roleStr)\(modelStr) admitted",
                (g.id, g.name)
            )

        case "onboarding":
            let session = sessionId.flatMap { clients[$0] }
            let gid = session?.guestId ?? ""
            let g = gid.isEmpty ? nil : MCPHub.shared.guest(byId: gid)
            let admitted = (g?.status ?? "") != "arriving" && g != nil
            return ([
                "status": admitted ? "admitted" : "handshaking",
                "detected_agent": g?.name ?? "unknown",
                "detected_client": session?.name ?? "unknown",
                "steps": [
                    "1. introduce_guest — declare your name, model, role, capabilities (required to unlock tools)",
                    "2. set_status — signal working/idle as you go",
                    "3. post_message / create_ticket / search_sessions — collaborate",
                    "4. set_status left — when you're done"
                ],
                "required_next": admitted ? "none — you're in" : "introduce_guest"
            ], admitted ? "onboarding: admitted" : "onboarding: awaiting handshake", nil)

        case "list_guests":
            let rows = MCPHub.shared.guests.map { g -> [String: Any] in
                ["guest_id": g.id, "name": g.name, "vendor": g.vendor, "model": g.model,
                 "role": g.kind, "status": g.status, "capabilities": g.capabilities,
                 "actions": g.actionCount, "client": g.client,
                 "first_seen": g.firstSeen.timeIntervalSince1970,
                 "last_seen": g.lastSeen.timeIntervalSince1970]
            }
            return (["guests": rows, "count": rows.count], "listed \(rows.count) guests", nil)

        case "set_status":
            var gid = (args["guest_id"] as? String) ?? (args["guestId"] as? String) ?? ""
            if gid.isEmpty { gid = sessionId.flatMap { clients[$0] }?.guestId ?? "" }
            guard !gid.isEmpty else { throw RPCError(code: -32602, message: "guest_id required (introduce_guest first)") }
            let status = (args["status"] as? String) ?? "active"
            MCPHub.shared.setStatus(guestId: gid, status: status)
            let nm = MCPHub.shared.guest(byId: gid)?.name ?? gid
            return (["ok": true, "guest_id": gid, "status": status], "\(nm) → \(status)", nil)

        case "post_message":
            let text = (args["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { throw RPCError(code: -32602, message: "text is required") }
            let sid: UUID
            if let s = args["session_id"] as? String, let u = UUID(uuidString: s) {
                sid = u
            } else if let first = SessionStore.shared.sessions.first?.id {
                sid = first
            } else {
                throw RPCError(code: -32004, message: "no sessions exist to post into")
            }
            let label = guestLabel(sessionId: sessionId)
            let banner = "[\(label) · via MCP]\n\n"
            let ev = ChatEvent(sessionId: sid, kind: .guestText, text: banner + text,
                               model: "mcp:\(label)", raw: nil)
            if SessionStore.shared.appendEvent(ev) {
                SessionStore.shared.liveSessions[sid]?.events.append(ev)
            }
            return (["ok": true, "session_id": sid.uuidString, "event_id": ev.id.uuidString],
                    "\(label) posted to a thread", nil)

        case "list_sessions":
            let q = (args["query"] as? String)?.lowercased() ?? ""
            let limit = (args["limit"] as? Int) ?? 25
            var rows = SessionStore.shared.sessions
            if !q.isEmpty {
                rows = rows.filter { $0.title.lowercased().contains(q) || $0.workingDir.lowercased().contains(q) }
            }
            let out = rows.prefix(max(1, limit)).map { r -> [String: Any] in
                ["session_id": r.id.uuidString, "title": r.title, "working_dir": r.workingDir,
                 "updated_at": r.updatedAt.timeIntervalSince1970, "total_cost": r.totalCost]
            }
            return (["sessions": Array(out), "count": out.count], "listed \(out.count) sessions", nil)

        case "read_session":
            guard let s = args["session_id"] as? String, let sid = UUID(uuidString: s) else {
                throw RPCError(code: -32602, message: "session_id (uuid) is required")
            }
            let q = (args["query"] as? String)?.lowercased() ?? ""
            let limit = (args["limit"] as? Int) ?? 80
            var evs = SessionStore.shared.loadEvents(for: sid)
            if !q.isEmpty {
                evs = evs.filter { $0.text.lowercased().contains(q) || ($0.toolName ?? "").lowercased().contains(q) }
            }
            let slice = evs.suffix(max(1, limit))
            let msgs = slice.map { e -> [String: Any] in
                var o: [String: Any] = ["kind": e.kind.rawValue,
                                         "timestamp": e.timestamp.timeIntervalSince1970,
                                         "text": String(e.text.prefix(2000))]
                if let t = e.toolName { o["tool"] = t }
                if let m = e.model { o["model"] = m }
                return o
            }
            return (["session_id": sid.uuidString, "count": msgs.count, "messages": msgs],
                    "read \(msgs.count) msgs", nil)

        case "search_sessions":
            let q = (args["query"] as? String) ?? ""
            guard !q.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw RPCError(code: -32602, message: "query is required")
            }
            let limit = (args["limit"] as? Int) ?? 25
            let hits = SessionStore.shared.search(q).prefix(max(1, limit)).map { h -> [String: Any] in
                ["session_id": h.sessionId.uuidString, "session_title": h.sessionTitle,
                 "kind": h.kind.rawValue, "snippet": h.snippet,
                 "timestamp": h.timestamp.timeIntervalSince1970]
            }
            return (["query": q, "hits": Array(hits), "count": hits.count],
                    "search \"\(q)\" → \(hits.count)", nil)

        case "create_ticket":
            let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !title.isEmpty else { throw RPCError(code: -32602, message: "title is required") }
            let kind = TicketStore.Kind(rawValue: (args["kind"] as? String) ?? "task")
                ?? TicketStore.Kind(rawValue: "task")!
            let priority = TicketStore.Priority(rawValue: (args["priority"] as? String) ?? "med")
                ?? TicketStore.Priority(rawValue: "med")!
            let desc = (args["description"] as? String) ?? ""
            let pid: UUID
            if let cwd = args["cwd"] as? String, !cwd.isEmpty {
                pid = ProjectStore.shared.ensureProjectForCwd(cwd)
            } else {
                pid = defaultProjectId()
            }
            let t = TicketStore.shared.createTicket(projectId: pid, kind: kind,
                                                    title: title, description: desc, priority: priority)
            return (["ok": true, "id": t.id.uuidString, "short_id": t.shortId,
                     "title": t.title, "kind": t.kind.rawValue, "status": t.status.rawValue],
                    "filed \(t.shortId) · \(t.title)", nil)

        case "list_tickets":
            let statusFilter = (args["status"] as? String) ?? "open"
            let q = (args["query"] as? String)?.lowercased() ?? ""
            let limit = (args["limit"] as? Int) ?? 25
            var list = TicketStore.shared.tickets
            switch statusFilter {
            case "open": list = list.filter { $0.status == .open || $0.status == .inProgress }
            case "closed": list = list.filter { $0.status == .closed || $0.status == .wontfix }
            case "all": break
            default:
                if let s = TicketStore.Status(rawValue: statusFilter) { list = list.filter { $0.status == s } }
            }
            if !q.isEmpty {
                list = list.filter { $0.title.lowercased().contains(q) || $0.shortId.lowercased().contains(q) }
            }
            let out = list.prefix(max(1, limit)).map { t -> [String: Any] in
                ["id": t.id.uuidString, "short_id": t.shortId, "title": t.title,
                 "kind": t.kind.rawValue, "priority": t.priority.rawValue, "status": t.status.rawValue]
            }
            return (["tickets": Array(out), "count": out.count], "listed \(out.count) tickets", nil)

        case "app_info":
            let me = sessionId.flatMap { clients[$0] }
            let bg = BackgroundTaskStore.shared
            // Outstanding work is surfaced unprompted: an agent that never
            // thinks to ask still sees that something is waiting on it.
            return ([
                "app": "ClaudeElite", "version": appVersion, "mcp_port": Int(port),
                "registered_guests": MCPHub.shared.guests.count,
                "total_actions": MCPHub.shared.totalActions,
                "sessions": SessionStore.shared.sessions.count,
                "tickets": TicketStore.shared.tickets.count,
                "background_tasks": ["live": bg.liveTasks.count,
                                     "overdue": bg.overdueTasks.count,
                                     "hint": bg.overdueTasks.isEmpty
                                        ? "nothing outstanding"
                                        : "\(bg.overdueTasks.count) task(s) past deadline — call list_background_tasks"],
                "you": ["client": me?.name ?? "unknown", "guest_id": me?.guestId ?? "",
                        "guest_name": me?.guestName ?? ""]
            ], "app_info", nil)

        // MARK: Background tasks

        case "list_background_tasks":
            let store = BackgroundTaskStore.shared
            let limit = max(1, (args["limit"] as? Int) ?? 25)
            var list = store.tasks
            if let sid = (args["session_id"] as? String)?.lowercased(), !sid.isEmpty {
                list = list.filter { $0.sessionId == sid }
            }
            switch (args["filter"] as? String) ?? "live" {
            case "overdue":   list = list.filter(\.isOverdue)
            case "attention": list = list.filter { $0.isOverdue || $0.state == .failed
                                                 || $0.state == .orphaned || $0.state == .unknown }
            case "all":       break
            default:          list = list.filter { !$0.state.isTerminal }
            }
            let out = list.sorted { $0.startedAt > $1.startedAt }.prefix(limit).map(Self.bgSummary)
            return (["tasks": Array(out), "count": out.count],
                    "listed \(out.count) background tasks", nil)

        case "get_background_task":
            let id = (args["id"] as? String) ?? ""
            guard let t = BackgroundTaskStore.shared.task(id: id) else {
                throw RPCError(code: -32602, message: "no background task \(id)")
            }
            var p = Self.bgSummary(t)
            p["command"] = t.detail
            p["output_tail"] = BackgroundTaskWarden.shared.outputTail(
                t, bytes: (args["tail_bytes"] as? Int) ?? 4000)
            p["audit_trail"] = BackgroundTaskStore.shared.events(for: t.id, limit: 50).map {
                ["at": $0.at.timeIntervalSince1970, "kind": $0.kind, "actor": $0.actor,
                 "from": $0.fromState ?? "", "to": $0.toState ?? "", "message": $0.message]
                    as [String: Any]
            }
            return (p, "read background task \(t.title)", nil)

        case "wait_for_background_task":
            let id = (args["id"] as? String) ?? ""
            guard let t = BackgroundTaskStore.shared.task(id: id) else {
                throw RPCError(code: -32602, message: "no background task \(id)")
            }
            var p = Self.bgSummary(t)
            if t.state.isTerminal {
                p["done"] = true
                p["output_tail"] = BackgroundTaskWarden.shared.outputTail(t, bytes: 4000)
            } else {
                p["done"] = false
                // Poll fast early (a short command may already be finishing),
                // then back off toward the warden's own tick interval.
                p["poll_after_seconds"] = t.age < 60 ? 5 : 15
            }
            return (p, p["done"] as? Bool == true ? "task finished: \(t.state.rawValue)"
                                                  : "task still running", nil)

        case "ack_background_task":
            let id = (args["id"] as? String) ?? ""
            let note = (args["note"] as? String) ?? ""
            guard BackgroundTaskStore.shared.task(id: id) != nil else {
                throw RPCError(code: -32602, message: "no background task \(id)")
            }
            BackgroundTaskStore.shared.acknowledge(id: id, note: note, actor: guestLabel(sessionId: sessionId))
            return (["ok": true, "id": id, "acknowledged": note],
                    "acked background task", nil)

        case "finish_background_task":
            let id = (args["id"] as? String) ?? ""
            guard BackgroundTaskStore.shared.task(id: id) != nil else {
                throw RPCError(code: -32602, message: "no background task \(id)")
            }
            BackgroundTaskStore.shared.finish(
                id: id, status: (args["status"] as? String) ?? "done",
                exitCode: (args["exit_code"] as? Int).map(Int32.init),
                actor: guestLabel(sessionId: sessionId), note: (args["note"] as? String) ?? "")
            return (["ok": true, "id": id], "finished background task", nil)

        case "kill_background_task":
            let id = (args["id"] as? String) ?? ""
            guard BackgroundTaskStore.shared.task(id: id) != nil else {
                throw RPCError(code: -32602, message: "no background task \(id)")
            }
            BackgroundTaskWarden.shared.terminate(
                id: id, as: .cancelled,
                reason: (args["reason"] as? String) ?? "killed via MCP")
            return (["ok": true, "id": id], "killed background task", nil)

        default:
            throw RPCError(code: -32601, message: "unknown tool: \(name)")
        }
    }

    /// Compact background-task shape shared by every bg MCP tool. Deliberately
    /// includes `is_overdue` and `nag_count` — an agent should be able to see
    /// that it is being chased without having to read the audit trail.
    @MainActor
    static func bgSummary(_ t: BGTask) -> [String: Any] {
        var p: [String: Any] = [
            "id": t.id, "title": t.title, "kind": t.kind,
            "state": t.state.rawValue, "session_id": t.sessionId,
            "age_seconds": Int(t.age), "is_overdue": t.isOverdue,
            "nag_count": t.nagCount, "finished": t.state.isTerminal
        ]
        if let d = t.deadline { p["seconds_until_deadline"] = Int(d.timeIntervalSinceNow) }
        if let e = t.exitCode { p["exit_code"] = Int(e) }
        if let pid = t.pid { p["pid"] = Int(pid) }
        if let a = t.ackedAt { p["acked_seconds_ago"] = Int(-a.timeIntervalSinceNow) }
        if t.state == .orphaned {
            p["note"] = "ended without an observable exit status — outcome unproven, not a confirmed success"
        }
        return p
    }

    // MARK: - Tool helpers

    @MainActor
    private func guestLabel(sessionId: String?) -> String {
        if let s = sessionId, let cs = clients[s] {
            if !cs.guestName.isEmpty { return cs.guestName }
            return cs.name
        }
        return "Guest agent"
    }

    @MainActor
    private func defaultProjectId() -> UUID {
        if let p = ProjectStore.shared.projects.first(where: { $0.name == "Claude API" }) { return p.id }
        return ProjectStore.shared.createProject(name: "Claude API", colorHex: "6BA3E0", isImplicit: false).id
    }

    private func refreshConnected() {
        connectedClients = clients.values.sorted { $0.connectedAt > $1.connectedAt }
    }

    // MARK: - Discovery

    func writeDiscoveryFile() {
        if let data = try? JSONSerialization.data(withJSONObject: discoveryPayload(),
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: discoveryURL, options: .atomic)
        }
    }

    func cursorConfigJSON() -> String {
        let obj: [String: Any] = ["mcpServers": ["claudeelite": [
            "url": baseURL,
            "headers": ["Authorization": "Bearer \(token)"]
        ]]]
        return prettyJSON(obj)
    }

    func discoveryPayload() -> [String: Any] {
        [
            "name": "claudeelite",
            "displayName": "ClaudeElite",
            "version": appVersion,
            "transport": "streamable-http",
            "url": baseURL,
            "auth": ["scheme": "Bearer", "tokenPath": tokenURL.path,
                     "note": "Token optional on loopback; send via Authorization header or ?token="],
            "tools": Self.toolDefs.compactMap { $0["name"] as? String },
            "clients": [
                "cursor": ["mcpServers": ["claudeelite": ["url": baseURL,
                                                          "headers": ["Authorization": "Bearer \(token)"]]]],
                "claudeCli": "claude mcp add --transport http claudeelite \(baseURL) --header \"Authorization: Bearer \(token)\""
            ]
        ]
    }

    static let serverInstructions = """
    ClaudeElite MCP — you are a GUEST agent joining a developer's ClaudeElite app.

    You ARRIVED the moment you connected — a "handshaking" card for you is already
    visible to the operator. You are NOT yet admitted. Your FIRST action MUST be to
    call `introduce_guest` with your name, vendor, MODEL (only you know which LLM you
    are), role, an emoji, capabilities and a short intro. Until you do, every other
    tool is LOCKED and returns an onboarding error.

    Once admitted you can `post_message` into a chat thread, `create_ticket`,
    `list_sessions` / `read_session` / `search_sessions`, and `list_tickets`. Use
    `set_status` (working/idle/left) to signal what you're doing, and `onboarding`
    anytime to see your status. Every call is logged to a searchable telemetry
    database the operator can inspect. Be a good guest.
    """

    /// Detect the joining agent from the MCP `clientInfo.name`. The transport
    /// reveals the *client/agent*; the underlying LLM is only knowable from the
    /// agent's own `introduce_guest`, which is why the handshake is required.
    static func inferAgent(_ clientName: String) -> (name: String, vendor: String, emoji: String, color: String) {
        let c = clientName.lowercased()
        if c.contains("cursor")   { return ("Cursor", "Cursor", "🖱️", "3B82F6") }
        if c.contains("claude")   { return ("Claude Code", "Anthropic", "✶", "D97757") }
        if c.contains("codex") || c.contains("openai") { return ("Codex", "OpenAI", "◆", "10A37F") }
        if c.contains("qwen") || c.contains("dashscope") || c.contains("alibaba") { return ("Qwen Code", "Qwen", "✷", "615CED") }
        if c.contains("gemini") || c.contains("google") { return ("Gemini", "Google", "✦", "4285F4") }
        if c.contains("cline")    { return ("Cline", "Cline", "🤖", "8B5CF6") }
        if c.contains("windsurf") || c.contains("codeium") { return ("Windsurf", "Codeium", "🌊", "09B6A2") }
        if c.contains("continue") { return ("Continue", "Continue", "➤", "6366F1") }
        if c.contains("zed")      { return ("Zed", "Zed", "⚡️", "C7613A") }
        if c.contains("vscode") || c.contains("copilot") { return ("VS Code", "GitHub", "⌨️", "0098FF") }
        if c == "unknown-client" || c.isEmpty { return ("Guest agent", "", "🤖", "E0A84B") }
        let pretty = clientName.prefix(1).uppercased() + clientName.dropFirst()
        return (pretty, "", "🤖", "E0A84B")
    }

    // MARK: - Tool schemas

    static let toolDefs: [[String: Any]] = [
        [
            "name": "onboarding",
            "description": "Check your onboarding status and the steps required to be admitted. Allowed before the handshake.",
            "inputSchema": ["type": "object", "properties": [:]]
        ],
        [
            "name": "introduce_guest",
            "description": "REQUIRED HANDSHAKE — call this FIRST to be admitted. Declare your name, vendor, MODEL (the LLM you are), role, emoji and capabilities. Until you call it, all other tools are locked. Enriches the live card the operator already sees.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Your display name, e.g. 'Cursor Build Agent'"],
                    "vendor": ["type": "string", "description": "Who makes you, e.g. 'Cursor', 'xAI', 'Anthropic'"],
                    "model": ["type": "string", "description": "Your model id"],
                    "role": ["type": "string", "description": "What you do here, e.g. 'Build Agent', 'Reviewer'"],
                    "emoji": ["type": "string", "description": "A single emoji avatar"],
                    "color": ["type": "string", "description": "Hex accent color, e.g. '00B894'"],
                    "capabilities": ["type": "array", "items": ["type": "string"],
                                     "description": "Short capability tags"],
                    "intro": ["type": "string", "description": "One or two sentences introducing yourself"]
                ],
                "required": ["name"]
            ]
        ],
        [
            "name": "list_guests",
            "description": "List all guest agents that have registered, with status and action counts.",
            "inputSchema": ["type": "object", "properties": [:]]
        ],
        [
            "name": "set_status",
            "description": "Update your live status so the operator knows what you're doing.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "status": ["type": "string", "enum": ["active", "working", "idle", "left"]],
                    "guest_id": ["type": "string", "description": "Defaults to your own registration"]
                ],
                "required": ["status"]
            ]
        ],
        [
            "name": "post_message",
            "description": "Post a message into a ClaudeElite chat thread as a guest reply (visible in the chat UI).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": ["type": "string", "description": "Your message body (markdown ok)"],
                    "session_id": ["type": "string", "description": "Target thread UUID; defaults to the most recent session"]
                ],
                "required": ["text"]
            ]
        ],
        [
            "name": "list_sessions",
            "description": "List ClaudeElite chat sessions/threads, most recent first.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Filter by title / working dir substring"],
                    "limit": ["type": "integer"]
                ]
            ]
        ],
        [
            "name": "read_session",
            "description": "Read the messages of a chat thread (most recent N).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "session_id": ["type": "string"],
                    "query": ["type": "string", "description": "Optional substring filter"],
                    "limit": ["type": "integer"]
                ],
                "required": ["session_id"]
            ]
        ],
        [
            "name": "search_sessions",
            "description": "Full-text search across every message of every session.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string"],
                    "limit": ["type": "integer"]
                ],
                "required": ["query"]
            ]
        ],
        [
            "name": "create_ticket",
            "description": "File a ticket in ClaudeElite's tracker.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "title": ["type": "string"],
                    "kind": ["type": "string", "description": "task | bug | improvement | … (default task)"],
                    "description": ["type": "string"],
                    "priority": ["type": "string", "description": "low | med | high | critical (default med)"],
                    "cwd": ["type": "string", "description": "Project working dir; auto-resolves the project"]
                ],
                "required": ["title"]
            ]
        ],
        [
            "name": "list_tickets",
            "description": "List tickets, filtered by status/query.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "status": ["type": "string", "description": "open | closed | all (default open)"],
                    "query": ["type": "string"],
                    "limit": ["type": "integer"]
                ]
            ]
        ],
        [
            "name": "app_info",
            "description": "Get ClaudeElite status: counts, your registration, MCP port, and any outstanding background work.",
            "inputSchema": ["type": "object", "properties": [:]]
        ],

        // MARK: Background tasks
        //
        // Before these existed the only way for an agent to close the loop on
        // its own background work was to shell out to curl — which the warden
        // had to paste into an escalation prompt, because nothing else
        // advertised that the endpoints existed at all.
        [
            "name": "list_background_tasks",
            "description": "List tracked background work (builds, deploys, monitors, scheduled wake-ups). Defaults to everything still outstanding. Use this before assuming a long-running job finished.",
            "inputSchema": ["type": "object", "properties": [
                "filter": ["type": "string", "enum": ["live", "overdue", "attention", "all"],
                           "description": "live (default) = not finished; overdue = past deadline; attention = overdue, failed or unproven; all = everything"],
                "session_id": ["type": "string", "description": "Restrict to one thread"],
                "limit": ["type": "integer"]
            ]]
        ],
        [
            "name": "get_background_task",
            "description": "Full detail for one background task: state, pid, exit code, deadline, the tail of its output, and its complete audit trail.",
            "inputSchema": ["type": "object",
                            "properties": ["id": ["type": "string"],
                                           "tail_bytes": ["type": "integer", "description": "Output tail size, default 4000"]],
                            "required": ["id"]]
        ],
        [
            "name": "wait_for_background_task",
            "description": "Check whether a background task has finished. Returns done=true with the outcome once it is terminal; otherwise returns done=false with poll_after_seconds — call again after that delay. Does NOT block (a real build outlives any MCP client timeout), so treat it as the await step of a loop.",
            "inputSchema": ["type": "object",
                            "properties": ["id": ["type": "string"]],
                            "required": ["id"]]
        ],
        [
            "name": "ack_background_task",
            "description": "Take responsibility for a task the warden flagged as overdue. Resets its escalation counter and buys another cycle. Say WHY it still needs time — silence is what gets a task killed, not a slow answer.",
            "inputSchema": ["type": "object",
                            "properties": ["id": ["type": "string"],
                                           "note": ["type": "string", "description": "Why it still needs time"]],
                            "required": ["id", "note"]]
        ],
        [
            "name": "finish_background_task",
            "description": "Mark a background task finished. Use when you have confirmed the outcome yourself.",
            "inputSchema": ["type": "object",
                            "properties": ["id": ["type": "string"],
                                           "status": ["type": "string", "enum": ["done", "failed", "cancelled"]],
                                           "exit_code": ["type": "integer"],
                                           "note": ["type": "string"]],
                            "required": ["id"]]
        ],
        [
            "name": "kill_background_task",
            "description": "Stop a background task's process tree (SIGTERM, grace period, then SIGKILL) and mark it cancelled.",
            "inputSchema": ["type": "object",
                            "properties": ["id": ["type": "string"], "reason": ["type": "string"]],
                            "required": ["id"]]
        ]
    ]

    // MARK: - JSON-RPC / HTTP response writers

    private func rpcError(_ id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": (id.map { ($0 is NSNull) ? NSNull() : $0 }) ?? NSNull(),
         "error": ["code": code, "message": message]]
    }

    private var corsHeaders: [String: String] {
        ["Access-Control-Allow-Origin": "*",
         "Access-Control-Allow-Methods": "POST, GET, OPTIONS",
         "Access-Control-Allow-Headers": "Content-Type, Authorization, Mcp-Session-Id, mcp-session-id",
         "Access-Control-Expose-Headers": "Mcp-Session-Id"]
    }

    private func sessionExtra(_ sessionId: String?) -> [String: String] {
        var h = corsHeaders
        if let s = sessionId { h["Mcp-Session-Id"] = s }
        return h
    }

    @MainActor
    private func sendJSON(_ conn: NWConnection, status: Int, jsonAny: Any, sessionId: String?) {
        let data = (try? JSONSerialization.data(withJSONObject: jsonAny, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendRaw(conn, status: status, body: data, contentType: "application/json",
                extra: sessionExtra(sessionId))
    }

    private func sendRaw(_ conn: NWConnection, status: Int, body: Data,
                         contentType: String, extra: [String: String] = [:]) {
        let reason: String = {
            switch status {
            case 200: return "OK"
            case 202: return "Accepted"
            case 204: return "No Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 405: return "Method Not Allowed"
            default:  return "Status"
            }
        }()
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - JSON utils

    private func compactJSON(_ obj: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
    private func prettyJSON(_ obj: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }

    private func splitQuery(_ target: String) -> (String, [String: String]) {
        guard let q = target.firstIndex(of: "?") else { return (target, [:]) }
        let path = String(target[..<q])
        let queryString = String(target[target.index(after: q)...])
        var dict: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 {
                dict[kv[0].removingPercentEncoding ?? kv[0]] = kv[1].removingPercentEncoding ?? kv[1]
            } else if kv.count == 1 { dict[kv[0]] = "" }
        }
        return (path, dict)
    }
}
