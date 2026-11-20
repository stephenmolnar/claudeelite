import Foundation
import Network
import Darwin

/// Localhost JSON HTTP / SSE / WebSocket server that gives Claude and
/// external agents the same ticket interface the in-app UI uses.
///
/// HTTP: REST CRUD (create/get/list/patch/close/reopen/delete) + spec /
/// help / analytics / bulk-import / event-attach.
/// SSE:  GET /v1/events streams ticket events as `data: {...}` frames.
/// WS:   /v1/ws is full-duplex — agent can subscribe with filters and
/// also issue commands (create/patch/close/list/get/...) over the socket.
///
/// Bound to 127.0.0.1 only. Bearer-token auth via Authorization header
/// or `?token=` query (the latter lets browser EventSource/WebSocket
/// authenticate, since neither API can set custom headers).
@MainActor
@Observable
final class TicketAPIServer {
    static let shared = TicketAPIServer()

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private(set) var token: String = ""

    private static let portRange: ClosedRange<UInt16> = 47821...47829
    /// Bonjour service type advertised on the LAN for the iPhone companion to
    /// auto-discover this Mac. Gated by the `remote.lan.enabled` default.
    static let bonjourServiceType = "_claudeelite._tcp"

    /// Whether the API server binds to the LAN (and advertises Bonjour) so the
    /// iPhone companion can reach it, vs. loopback-only. Defaults ON — the
    /// companion is useless on loopback. Still bearer-token authenticated.
    static var lanEnabled: Bool {
        (UserDefaults.standard.object(forKey: "remote.lan.enabled") as? Bool) ?? true
    }

    private var sseSubscribers: [UUID: NWConnection] = [:]
    private var sseBusToken: [UUID: UUID] = [:]
    private var wsSessions: [UUID: WebSocketSession] = [:]
    private var focusObserver: NSObjectProtocol?
    private var wsBusToken: [UUID: UUID] = [:]

    // MARK: - Paths

    private var supportDir: URL {
        let url = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var tokenURL: URL { supportDir.appendingPathComponent("api-token.txt") }
    private var discoveryURL: URL { supportDir.appendingPathComponent("api.json") }

    // MARK: - Lifecycle

    func start() {
        guard listener == nil else { return }
        TicketAPIMetrics.shared.markStart()
        token = loadOrCreateToken()
        do {
            let (l, p) = try bindListener()
            listener = l
            port = p
        } catch {
            NSLog("[TicketAPIServer] failed to bind: \(error)")
            return
        }
        listener?.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener?.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                NSLog("[TicketAPIServer] listener failed: \(err)")
            }
        }
        listener?.start(queue: .global(qos: .utility))
        // Push the on-screen thread to every connected companion so it follows
        // along live.
        if focusObserver == nil {
            focusObserver = NotificationCenter.default.addObserver(
                forName: .focusChanged, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.broadcastFocus() }
            }
        }
        writeDiscoveryFile()
        if Self.lanEnabled {
            NSLog("[TicketAPIServer] listening on http://%@:%d (LAN, Bonjour %@, token at %@)",
                  Self.primaryLANIPv4() ?? "0.0.0.0", Int(port),
                  Self.bonjourServiceType, tokenURL.path)
        } else {
            NSLog("[TicketAPIServer] listening on http://127.0.0.1:%d (loopback, token at %@)",
                  Int(port), tokenURL.path)
        }
    }

    private func bindListener() throws -> (NWListener, UInt16) {
        var lastError: Error?
        let lan = Self.lanEnabled
        for candidate in Self.portRange {
            do {
                let params = NWParameters.tcp
                // LAN mode binds on all interfaces so the iPhone companion can
                // reach it; loopback mode keeps it local-only (legacy default).
                if !lan { params.requiredInterfaceType = .loopback }
                params.allowLocalEndpointReuse = true
                let nwPort = NWEndpoint.Port(rawValue: candidate)!
                let l = try NWListener(using: params, on: nwPort)
                if lan {
                    // Advertise via Bonjour for zero-config iPhone discovery.
                    let name = Host.current().localizedName ?? "ClaudeElite"
                    l.service = NWListener.Service(name: name, type: Self.bonjourServiceType)
                }
                return (l, candidate)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(domain: "TicketAPIServer", code: 1)
    }

    /// Best primary LAN IPv4 (en0/en-family, non-loopback) for showing the
    /// pairing URL the iPhone connects to. nil if offline.
    static func primaryLANIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var best: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let family = cur.pointee.ifa_addr.pointee.sa_family
            if (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
               (flags & IFF_LOOPBACK) == 0,
               family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(cur.pointee.ifa_addr, socklen_t(cur.pointee.ifa_addr.pointee.sa_len),
                               &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    let name = String(cString: cur.pointee.ifa_name)
                    if name == "en0" { best = ip }       // prefer Wi-Fi
                    else if address == nil { address = ip }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return best ?? address
    }

    /// Pairing payload the iPhone scans as a QR to connect + authenticate.
    func pairingPayloadJSON() -> String {
        let host = Self.primaryLANIPv4() ?? "127.0.0.1"
        let name = Host.current().localizedName ?? "ClaudeElite"
        let obj: [String: Any] = [
            "t": "claudeelite-pair", "host": host,
            "port": Int(port), "token": token, "name": name
        ]
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func loadOrCreateToken() -> String {
        if let s = try? String(contentsOf: tokenURL, encoding: .utf8) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        let t = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try? t.write(to: tokenURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: tokenURL.path
        )
        return t
    }

    private func writeDiscoveryFile() {
        let payload = buildSpec()
        if let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: discoveryURL, options: .atomic)
        }
    }

    // MARK: - Connection ingress (background queue)

    nonisolated private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        readRequest(conn, accumulated: Data())
    }

    nonisolated private func readRequest(_ conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                NSLog("[TicketAPIServer] receive error: \(error)")
                conn.cancel(); return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            guard let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { conn.cancel(); return }
                self.readRequest(conn, accumulated: buf)
                return
            }
            let headerData = buf.subdata(in: 0..<headerEnd.lowerBound)
            let bodyStart = headerEnd.upperBound
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                Task { @MainActor in self.send(conn, status: 400, body: "bad headers") }
                return
            }
            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                Task { @MainActor in self.send(conn, status: 400, body: "bad request") }
                return
            }
            let parts = requestLine.split(separator: " ").map(String.init)
            guard parts.count >= 2 else {
                Task { @MainActor in self.send(conn, status: 400, body: "bad request line") }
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
            let bodyHave = buf.count - bodyStart
            if bodyHave < contentLength {
                self.readRequest(conn, accumulated: buf)
                return
            }
            let body = buf.subdata(in: bodyStart..<(bodyStart + contentLength))
            let remoteDesc = "\(conn.endpoint)"
            let receivedAt = Date()
            Task { @MainActor in
                self.route(method: method, target: target, headers: headers,
                           body: body, conn: conn, remote: remoteDesc, receivedAt: receivedAt)
            }
        }
    }

    // MARK: - Routing

    enum APIError: Error {
        case badRequest(String)
        case notFound(String)
    }

    @MainActor
    private func route(method: String, target: String, headers: [String: String],
                       body: Data, conn: NWConnection, remote: String, receivedAt: Date) {
        let (path, query) = splitQuery(target)

        // WebSocket upgrade — branch BEFORE the auth check; we authenticate
        // via ?token= or Authorization header inside upgradeWebSocket().
        if method == "GET" && path == "/v1/ws" {
            upgradeWebSocket(conn: conn, headers: headers, query: query, remote: remote)
            return
        }

        // SSE — long-lived; auth via header or ?token=.
        if method == "GET" && path == "/v1/events" {
            attachSSE(conn: conn, headers: headers, query: query, remote: remote)
            return
        }

        // Health is unauthenticated.
        if method == "GET" && path == "/v1/health" {
            respond(method: method, path: path, status: 200, conn: conn,
                    remote: remote, receivedAt: receivedAt, json: buildHealth())
            return
        }
        // Spec is unauthenticated for easy bootstrap.
        if method == "GET" && path == "/v1/spec" {
            respond(method: method, path: path, status: 200, conn: conn,
                    remote: remote, receivedAt: receivedAt, json: buildSpec())
            return
        }
        if method == "GET" && path == "/v1/help" {
            let md = buildHelpMarkdown()
            send(conn, status: 200, body: Data(md.utf8),
                 contentType: "text/markdown; charset=utf-8")
            TicketAPIMetrics.shared.recordHTTP(
                method: method, path: path, status: 200,
                durationMs: Date().timeIntervalSince(receivedAt) * 1000, remote: remote
            )
            return
        }

        // Auth.
        let auth = headers["authorization"] ?? ""
        let tokenInQuery = query["token"] ?? ""
        let bearerOK = auth == "Bearer \(token)"
        let queryOK = !tokenInQuery.isEmpty && tokenInQuery == token
        guard bearerOK || queryOK else {
            respond(method: method, path: path, status: 401, conn: conn,
                    remote: remote, receivedAt: receivedAt,
                    json: ["error": "unauthorized"])
            return
        }
        // Project folder icon — served as raw PNG bytes so the phone can render
        // the same Finder folder/app-bundle icons the Mac sidebar shows.
        if method == "GET" && path.hasPrefix("/v1/projects/") && path.hasSuffix("/icon") {
            let idStr = String(path.dropFirst("/v1/projects/".count).dropLast("/icon".count))
            let status: Int
            if let data = projectIconPNG(idStr) {
                send(conn, status: 200, body: data, contentType: "image/png")
                status = 200
            } else {
                send(conn, status: 404, json: ["error": "no icon"])
                status = 404
            }
            TicketAPIMetrics.shared.recordHTTP(
                method: method, path: path, status: status,
                durationMs: Date().timeIntervalSince(receivedAt) * 1000, remote: remote
            )
            return
        }
        // Draft attachment — raw bytes of an image currently attached to a
        // thread's live composer draft (e.g. dropped/attached on the Mac). Served
        // ONLY when the requested absolute path is actually present in that
        // draft's imagePaths, so it can't be used to read arbitrary files. Lets
        // the phone render Mac-side draft images instead of just a file path.
        if method == "GET",
           path.hasPrefix("/v1/threads/"),
           path.hasSuffix("/draft-attachment") {
            let sidStr = String(path.dropFirst("/v1/threads/".count).dropLast("/draft-attachment".count))
            let wanted = query["path"]?.removingPercentEncoding ?? query["path"] ?? ""
            let status: Int
            if let (data, ctype) = draftAttachmentBytes(sessionIdStr: sidStr, path: wanted) {
                send(conn, status: 200, body: data, contentType: ctype)
                status = 200
            } else {
                send(conn, status: 404, json: ["error": "no draft attachment"])
                status = 404
            }
            TicketAPIMetrics.shared.recordHTTP(
                method: method, path: path, status: status,
                durationMs: Date().timeIntervalSince(receivedAt) * 1000, remote: remote
            )
            return
        }
        // Message attachment — raw bytes of a file the phone uploaded to a
        // thread, so the companion can render iMessage-style photo previews in
        // the sent bubble instead of showing the on-disk path.
        if method == "GET",
           path.hasPrefix("/v1/threads/"),
           let range = path.range(of: "/attachments/"),
           path[range.upperBound...].contains(where: { $0 != "/" }) {
            let sidStr = String(path[path.index(path.startIndex, offsetBy: "/v1/threads/".count)..<range.lowerBound])
            let file = String(path[range.upperBound...]).removingPercentEncoding ?? String(path[range.upperBound...])
            let status: Int
            if let (data, ctype) = attachmentBytes(sessionIdStr: sidStr, filename: file) {
                send(conn, status: 200, body: data, contentType: ctype)
                status = 200
            } else {
                send(conn, status: 404, json: ["error": "no attachment"])
                status = 404
            }
            TicketAPIMetrics.shared.recordHTTP(
                method: method, path: path, status: status,
                durationMs: Date().timeIntervalSince(receivedAt) * 1000, remote: remote
            )
            return
        }
        do {
            let (status, payload) = try dispatch(method: method, path: path,
                                                 query: query, body: body)
            respond(method: method, path: path, status: status, conn: conn,
                    remote: remote, receivedAt: receivedAt, json: payload)
        } catch let APIError.badRequest(msg) {
            respond(method: method, path: path, status: 400, conn: conn,
                    remote: remote, receivedAt: receivedAt,
                    json: ["error": msg])
        } catch let APIError.notFound(msg) {
            respond(method: method, path: path, status: 404, conn: conn,
                    remote: remote, receivedAt: receivedAt,
                    json: ["error": msg])
        } catch {
            respond(method: method, path: path, status: 500, conn: conn,
                    remote: remote, receivedAt: receivedAt,
                    json: ["error": "\(error)"])
        }
    }

    @MainActor
    private func respond(method: String, path: String, status: Int,
                         conn: NWConnection, remote: String, receivedAt: Date,
                         json: [String: Any]) {
        send(conn, status: status, json: json)
        TicketAPIMetrics.shared.recordHTTP(
            method: method, path: path, status: status,
            durationMs: Date().timeIntervalSince(receivedAt) * 1000,
            remote: remote
        )
    }

    @MainActor
    private func dispatch(method: String, path: String,
                          query: [String: String], body: Data
    ) throws -> (Int, [String: Any]) {
        switch (method, path) {

        case ("GET", "/v1/kinds"):
            return (200, [
                "kinds": TicketStore.Kind.allCases.map {
                    ["value": $0.rawValue, "label": $0.label,
                     "prefix": $0.prefix, "tagline": $0.tagline]
                },
                "priorities": TicketStore.Priority.allCases.map {
                    ["value": $0.rawValue, "label": $0.label]
                },
                "statuses": TicketStore.Status.allCases.map {
                    ["value": $0.rawValue, "label": $0.label]
                }
            ])

        // MARK: Voice / remote composer (iPhone companion)

        case ("GET", "/v1/voice/active"):
            return (200, voiceActivePayload())

        case ("POST", "/v1/voice/begin"):
            let ok = RemoteComposerBridge.shared.dictation(phase: "begin", text: "")
            return (200, ["ok": ok, "active": ok,
                          "sessionId": RemoteComposerBridge.shared.dictationTargetId?.uuidString ?? ""])

        case ("POST", "/v1/voice/partial"):
            let text = (try? parseJSON(body))?["text"] as? String ?? ""
            let ok = RemoteComposerBridge.shared.dictation(phase: "partial", text: text)
            return (200, ["ok": ok])

        case ("POST", "/v1/voice/final"):
            let text = (try? parseJSON(body))?["text"] as? String ?? ""
            let ok = RemoteComposerBridge.shared.dictation(phase: "final", text: text)
            return (200, ["ok": ok])

        case ("POST", "/v1/voice/cancel"):
            let ok = RemoteComposerBridge.shared.dictation(phase: "cancel", text: "")
            return (200, ["ok": ok])

        case ("POST", "/v1/voice/send"):
            let interrupt = ((try? parseJSON(body))?["interrupt"] as? Bool) ?? false
            // Capture the pinned dictation target BEFORE submit releases it, so the
            // phone is told which thread the message actually went to.
            let targetSid = RemoteComposerBridge.shared.dictationTargetId
            let outcome = RemoteComposerBridge.shared.submit(interrupt: interrupt)
            var out: [String: Any] = [
                "ok": outcome.status != "failed",
                "status": outcome.status,
                "wasStreaming": outcome.status == "queued" || outcome.status == "interrupted",
                "sessionId": targetSid?.uuidString ?? ""
            ]
            if let pos = outcome.queuePosition { out["queuePosition"] = pos }
            return (200, out)

        case ("POST", "/v1/voice/target"):
            let sidStr = (try? parseJSON(body))?["sessionId"] as? String ?? ""
            guard let sid = UUID(uuidString: sidStr) else {
                throw APIError.badRequest("valid sessionId required")
            }
            guard SessionStore.shared.sessions.contains(where: { $0.id == sid }) else {
                throw APIError.notFound("thread \(sidStr) not found")
            }
            // Bring the chosen thread on-screen on the Mac and make it the
            // dictation target. Focusing it is required: dictation is delivered
            // to the mounted ChatView via NotificationCenter, so a target whose
            // view isn't on-screen would receive nothing.
            NotificationCenter.default.post(name: .selectSession, object: nil,
                                            userInfo: ["sessionId": sid])
            RemoteComposerBridge.shared.setActive(sid)
            return (200, voiceActivePayload())

        case ("POST", "/v1/voice/insert"):
            let text = (try? parseJSON(body))?["text"] as? String ?? ""
            guard !text.isEmpty else { throw APIError.badRequest("text required") }
            NotificationCenter.default.post(name: .insertIntoComposer, object: nil,
                                            userInfo: ["text": text])
            return (200, ["ok": true])

        case ("POST", "/v1/voice/command"):
            // A spoken COMMAND (not dictation) from the phone's command button.
            // The recognized phrase is dispatched centrally so iPhone-triggered
            // and Mac-local commands share one vocabulary.
            let text = (try? parseJSON(body))?["text"] as? String ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw APIError.badRequest("text required")
            }
            let r = VoiceCommandHandler.shared.run(text)
            return (200, ["ok": r.ok, "matched": r.matched,
                          "command": r.command, "message": r.message])

        case ("POST", "/v1/session/new"):
            let json = (try? parseJSON(body)) ?? [:]
            var cwd = ""
            if let c = (json["cwd"] as? String)?.trimmingCharacters(in: .whitespaces), !c.isEmpty {
                cwd = (c as NSString).expandingTildeInPath
            } else if let pidStr = json["project_id"] as? String,
                      let pid = UUID(uuidString: pidStr),
                      let dir = ProjectStore.shared.primaryDirectory(for: pid) {
                cwd = dir.path
            }
            guard !cwd.isEmpty else {
                throw APIError.badRequest("cwd or project_id required")
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir),
                  isDir.boolValue else {
                throw APIError.badRequest("not an existing directory: \(cwd)")
            }
            let prompt = json["prompt"] as? String
            let sid = RemoteComposerBridge.shared.createSession(cwd: cwd, prompt: prompt)
            return (201, ["ok": true, "sessionId": sid.uuidString, "workingDir": cwd])

        case ("POST", "/v1/projects/new"):
            let json = (try? parseJSON(body)) ?? [:]
            return (201, try newProjectSession(from: json))

        case ("POST", "/v1/push/register"):
            let json = (try? parseJSON(body)) ?? [:]
            let token = json["token"] as? String ?? ""
            guard !token.isEmpty else { throw APIError.badRequest("token required") }
            let sound = json["sound"] as? String
            PushNotifier.shared.register(token: token, sound: sound)
            return (200, ["ok": true, "registered": PushNotifier.shared.tokenCount])

        case ("POST", "/v1/push/unregister"):
            let token = (try? parseJSON(body))?["token"] as? String ?? ""
            guard !token.isEmpty else { throw APIError.badRequest("token required") }
            PushNotifier.shared.unregister(token: token)
            return (200, ["ok": true])

        case ("GET", "/v1/push/status"):
            return (200, PushNotifier.shared.statusReport())

        case ("POST", "/v1/push/test"):
            let b = (try? parseJSON(body)) ?? [:]
            let title = b["title"] as? String ?? "Claude Elite"
            let text = b["body"] as? String ?? "Test notification 🎉"
            PushNotifier.shared.sendTest(title: title, body: text) { _ in }
            return (200, ["ok": true, "sentTo": PushNotifier.shared.tokenCount])

        // Force-push the Mac's current LAN endpoint to every paired phone as its
        // "remote" host. For phones whose cached LAN host has gone stale (DHCP
        // lease rotated, iOS Local Network permission dropped Bonjour so the
        // phone can't rediscover the Mac), the companion then has a working
        // candidate again on the next health poll — self-heals with no
        // reinstall and no QR re-pair. The push itself takes the APNs path, so
        // it reaches the phone even when its LAN discovery is broken.
        case ("POST", "/v1/push/announce-lan"):
            guard let ip = Self.primaryLANIPv4() else {
                throw APIError.badRequest("no primary LAN IPv4")
            }
            PushNotifier.shared.notifyHostChanged(host: ip, port: Int(port))
            return (200, ["ok": true, "host": ip, "port": Int(port),
                          "sentTo": PushNotifier.shared.tokenCount])

        case ("GET", "/v1/pair"):
            return (200, ["payload": pairingPayloadJSON(),
                          "host": Self.primaryLANIPv4() ?? "127.0.0.1",
                          "port": Int(port)])

        case ("GET", "/v1/net/remote"):
            let m = RemoteAccessManager.shared
            return (200, ["enabled": RemoteAccessManager.enabled,
                          "publicIP": m.publicIP ?? "",
                          "port": Int(m.mappedPort),
                          "lanHost": Self.primaryLANIPv4() ?? "",
                          "lastRefresh": m.lastRefresh?.timeIntervalSince1970 ?? 0,
                          "lastError": m.lastError ?? ""])

        case ("GET", "/v1/projects"):
            return (200, ["projects": ProjectStore.shared.projects.map(projectJSON)])

        case ("GET", "/v1/projects/resolve"):
            guard let cwd = query["cwd"], !cwd.isEmpty else {
                throw APIError.badRequest("cwd required")
            }
            let id = ProjectStore.shared.ensureProjectForCwd(cwd)
            guard let p = ProjectStore.shared.project(for: id) else {
                throw APIError.notFound("project not found")
            }
            return (200, projectJSON(p))

        case ("GET", "/v1/tickets"):
            return (200, listTicketsPayload(query: query))

        case ("POST", "/v1/tickets"):
            let json = try parseJSON(body)
            let t = try createFromJSON(json)
            return (201, ticketJSON(t))

        case ("POST", "/v1/tickets/bulk"):
            let json = try parseJSON(body)
            guard let arr = json["tickets"] as? [[String: Any]] else {
                throw APIError.badRequest("expected {tickets:[...]}")
            }
            var created: [[String: Any]] = []
            var errors: [[String: Any]] = []
            for (i, item) in arr.enumerated() {
                do {
                    let t = try createFromJSON(item)
                    created.append(ticketJSON(t))
                } catch let APIError.badRequest(msg) {
                    errors.append(["index": i, "error": msg])
                } catch {
                    errors.append(["index": i, "error": "\(error)"])
                }
            }
            return (201, ["created": created, "errors": errors,
                          "count": created.count])

        case ("POST", "/v1/tickets/from-messages"):
            let json = try parseJSON(body)
            return try buildFromMessagesResponse(json)

        case ("GET", "/v1/threads"):
            return (200, listThreadsPayload(query: query))

        // Context Sources — the synced email index, so the iOS companion can
        // browse the same mail the Mac agent searches. `q` filters across
        // subject/from/account/body; results carry the full body for reading.
        case ("GET", "/v1/emails"):
            return (200, listEmailsPayload(query: query))

        case ("POST", "/v1/emails/sync"):
            Task { await EmailSync.shared.syncAll() }
            return (200, ["ok": true, "syncing": EmailSync.shared.isSyncing])

        case ("GET", "/v1/search"):
            return (200, buildSearchPayload(query: query))

        // Database browser (iOS companion mirror of the Mac Database pane).
        case ("GET", "/v1/db/databases"):
            let dbs = DatabaseInspector.databases().map {
                ["name": $0.name, "bytes": $0.bytes] as [String: Any]
            }
            return (200, ["ok": true, "databases": dbs])

        case ("GET", "/v1/db/tables"):
            guard let path = resolveDBPath(query["db"]) else {
                throw APIError.badRequest("unknown db")
            }
            let tables = DatabaseInspector.tables(in: path).map {
                ["name": $0.name, "rowCount": $0.rowCount] as [String: Any]
            }
            return (200, ["ok": true, "db": query["db"] ?? "", "tables": tables])

        case ("GET", "/v1/db/rows"):
            guard let path = resolveDBPath(query["db"]) else {
                throw APIError.badRequest("unknown db")
            }
            let table = query["table"] ?? ""
            guard !table.isEmpty else { throw APIError.badRequest("table required") }
            let limit = min(500, Int(query["limit"] ?? "") ?? 200)
            let offset = max(0, Int(query["offset"] ?? "") ?? 0)
            let r = DatabaseInspector.rows(path: path, table: table,
                                           search: query["q"] ?? "", limit: limit, offset: offset)
            return (200, ["ok": true, "db": query["db"] ?? "", "table": table,
                          "columns": r.columns, "rows": r.rows,
                          "total": r.total, "limit": limit, "offset": offset])

        case ("GET", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/messages"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/messages".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            return (200, listThreadMessagesPayload(sessionId: sid, query: query))

        // Shared composer draft — read/write the same per-thread draft the Mac
        // composer uses, so a draft typed (or dictated) on either device shows
        // up on the other.
        case ("GET", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/draft"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/draft".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let d = ComposerStore.shared.draft(for: sid)
            let ts = ComposerStore.shared.draftUpdatedAt[sid]?.timeIntervalSince1970 ?? 0
            // clearedAt bumps only when a draft is cleared by a send, so the
            // companion can tell "this was sent" (clear my composer, stop the
            // mic) apart from "this was edited empty" — the difference that lets
            // a send on the Mac reliably clear the phone's draft.
            let clearedTs = ComposerStore.shared.draftClearedAt[sid]?.timeIntervalSince1970 ?? 0
            // imagePaths lets the companion render images attached on the Mac
            // (fetched by path via /draft-attachment), so a cross-device draft
            // shows every attachment, not just the phone's local ones.
            return (200, ["ok": true, "sessionId": sid.uuidString, "text": d.text,
                          "imagePaths": d.imagePaths, "updatedAt": ts, "clearedAt": clearedTs])

        // Shared "current view" focus so the phone mirrors whatever thread the
        // Mac is looking at (and vice versa) in real time. GET reads it; POST
        // (from the phone) navigates the Mac to a thread.
        // Scrub: start a leak scan (Vault + patterns + Scrub agent) and read
        // its progress. Findings are acted on in the Mac's Scrub tab.
        case ("POST", "/v1/scrub/start"):
            ScrubStore.shared.startScrub()
            return (200, ["ok": true, "runId": ScrubStore.shared.activeRun?.id ?? ""])

        case ("POST", "/v1/scrub/delete"):
            let j = (try? parseJSON(body)) ?? [:]
            guard let rid = j["runId"] as? String else { return (400, ["ok": false, "error": "runId required"]) }
            ScrubStore.shared.deleteRun(rid)
            return (200, ["ok": true])

        case ("GET", "/v1/scrub/status"):
            let store = ScrubStore.shared
            let runs: [[String: Any]] = store.runs.prefix(10).map { r in
                let fs = store.findings(for: r.id)
                var counts: [String: Int] = [:]
                for f in fs { counts["\(f.source):\(f.state)", default: 0] += 1 }
                return ["id": r.id, "status": r.status, "phase": r.phase, "vault": r.vaultStatus,
                        "keysChecked": r.keysChecked, "rowsScanned": r.rowsScanned,
                        "agentSessionId": r.agentSessionId?.uuidString ?? "",
                        "startedAt": r.startedAt.timeIntervalSince1970, "findings": counts]
            }
            return (200, ["ok": true, "runs": runs])

        case ("GET", "/v1/focus"):
            return (200, FocusStore.shared.json)

        case ("POST", "/v1/focus"):
            let j = (try? parseJSON(body)) ?? [:]
            let sidStr = (j["sessionId"] as? String) ?? ""
            let pidStr = (j["projectId"] as? String) ?? ""
            let pane = (j["pane"] as? String) ?? "chat"
            let source = (j["source"] as? String) ?? "remote"
            let sid = UUID(uuidString: sidStr)
            let pid = pidStr.isEmpty ? nil : UUID(uuidString: pidStr)
            FocusStore.shared.set(sessionId: sid, pane: pane, projectId: pid, source: source)
            if let sid {
                NotificationCenter.default.post(name: .selectSession, object: nil,
                                                userInfo: ["sessionId": sid])
            }
            return (200, ["ok": true])

        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/draft"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/draft".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let text = ((try? parseJSON(body))?["text"] as? String) ?? ""
            ComposerStore.shared.setDraftText(text, for: sid)
            NotificationCenter.default.post(name: .remoteDraftUpdated, object: nil,
                                            userInfo: ["sessionId": sid, "text": text])
            let ts = ComposerStore.shared.draftUpdatedAt[sid]?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
            return (200, ["ok": true, "sessionId": sid.uuidString, "updatedAt": ts])

        // Remove an image from the shared draft (the phone's x button on a
        // draft attachment). Deletes the file if it lives in our attachments dir.
        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/draft-attachment/remove"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/draft-attachment/remove".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let target = ((try? parseJSON(body))?["path"] as? String) ?? ""
            ComposerStore.shared.mutate(sid) { $0.imagePaths.removeAll { $0 == target } }
            let attachDir = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("ClaudeElite/attachments/\(sid.uuidString)", isDirectory: true).path
            if target.hasPrefix(attachDir) { try? FileManager.default.removeItem(atPath: target) }
            let imagePaths = ComposerStore.shared.draft(for: sid).imagePaths
            NotificationCenter.default.post(name: .remoteDraftUpdated, object: nil,
                                            userInfo: ["sessionId": sid, "text": ComposerStore.shared.draft(for: sid).text])
            return (200, ["ok": true, "sessionId": sid.uuidString, "imagePaths": imagePaths])

        // Attach an image/file uploaded from the phone to the shared draft so it
        // shows up in the Mac composer immediately (not just at send time).
        // Body: {name, dataBase64} or {attachments:[{name, dataBase64}]}.
        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/draft-attachment"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/draft-attachment".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let json = (try? parseJSON(body)) ?? [:]
            let atts: [[String: Any]]
            if let list = json["attachments"] as? [[String: Any]] { atts = list }
            else if json["dataBase64"] != nil { atts = [json] }
            else { throw APIError.badRequest("attachment required") }
            let saved = saveRemoteAttachments(atts, sessionId: sid)
            guard !saved.isEmpty else { throw APIError.badRequest("attachment could not be saved") }
            ComposerStore.shared.mutate(sid) { $0.imagePaths.append(contentsOf: saved) }
            let imagePaths = ComposerStore.shared.draft(for: sid).imagePaths
            // imagePaths is observed on the Mac via the @Observable store; posting
            // the (unchanged) text keeps a mounted ChatView's composerText aligned.
            NotificationCenter.default.post(name: .remoteDraftUpdated, object: nil,
                                            userInfo: ["sessionId": sid, "text": ComposerStore.shared.draft(for: sid).text])
            return (200, ["ok": true, "sessionId": sid.uuidString,
                          "imagePaths": imagePaths, "added": saved])

        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/send"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/send".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            guard SessionStore.shared.sessions.contains(where: { $0.id == sid }) else {
                throw APIError.notFound("thread \(mid) not found")
            }
            let json = (try? parseJSON(body)) ?? [:]
            let text = (json["text"] as? String) ?? ""
            // Optional attachments the phone just uploaded: [{name, dataBase64}]
            // — saved to disk on the Mac. Their paths are MERGED into the shared
            // draft's existing imagePaths (which may already hold images attached
            // on the Mac) so a message composed across both devices ships every
            // attachment, not just the phone's.
            var attachPaths: [String] = []
            if let atts = json["attachments"] as? [[String: Any]] {
                attachPaths = saveRemoteAttachments(atts, sessionId: sid)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let existingDraft = ComposerStore.shared.draft(for: sid)
            let mergedPaths = existingDraft.imagePaths + attachPaths
            guard !trimmed.isEmpty || !mergedPaths.isEmpty
                    || !existingDraft.pastedTexts.isEmpty || !existingDraft.linkPreviews.isEmpty
                    || !existingDraft.snippets.isEmpty else {
                throw APIError.badRequest("text or attachments required")
            }
            // Fold the phone's text + new uploads into the existing draft, render
            // the whole thing (ticket banner, @path attachment refs, snippets,
            // quote, body), then clear it so the just-sent draft can't linger or
            // re-sync to either device.
            var outgoing = existingDraft
            outgoing.text = trimmed
            outgoing.imagePaths = mergedPaths
            let payload = outgoing.rendered()
            ComposerStore.shared.clearDraft(for: sid)
            NotificationCenter.default.post(name: .remoteDraftUpdated, object: nil,
                                            userInfo: ["sessionId": sid, "text": ""])
            let streamingNow = SessionStore.shared.liveSessions[sid]?.isStreaming ?? false
            let interrupt = (json["interrupt"] as? Bool) ?? false
            let outcome = RemoteComposerBridge.shared.sendToThread(sid, text: payload, interrupt: interrupt)
            guard outcome.status != "failed" else {
                throw APIError.notFound("thread \(mid) could not be revived")
            }
            var out: [String: Any] = [
                "ok": true, "sessionId": sid.uuidString,
                "status": outcome.status,
                "wasStreaming": streamingNow,
                "attachments": mergedPaths,
                // Echo the send-clear stamp so the phone that initiated this send
                // advances its own watermark and doesn't then wipe a draft the
                // user starts typing immediately afterward.
                "clearedAt": ComposerStore.shared.draftClearedAt[sid]?.timeIntervalSince1970 ?? 0
            ]
            if let pos = outcome.queuePosition { out["queuePosition"] = pos }
            return (200, out)

        case ("GET", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/cost"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/cost".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            let c = TicketStore.shared.cost(for: t.id)
            return (200, [
                "id": t.id.uuidString,
                "shortId": t.shortId,
                "totalCostUsd": c.total,
                "byModel": c.byModel,
                "billedTurns": c.turns,
                "anyEstimated": c.anyEstimated,
                "avgCostPerTurn": c.turns > 0 ? c.total / Double(c.turns) : 0
            ] as [String: Any])

        case ("GET", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/events"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/events".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            return (200, listTicketEventsPayload(ticketId: t.id, query: query))

        case ("GET", let p) where p.hasPrefix("/v1/tickets/")
            && !p.hasSuffix("/close") && !p.hasSuffix("/reopen")
            && !p.hasSuffix("/events"):
            let key = String(p.dropFirst("/v1/tickets/".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            var obj = ticketJSON(t)
            let stats = TicketStore.shared.stats(for: t.id)
            obj["stats"] = [
                "messageCount": stats.messageCount,
                "userMessageCount": stats.userMessageCount,
                "assistantMessageCount": stats.assistantMessageCount,
                "sessionCount": stats.sessionCount,
                "attachmentCount": stats.attachmentCount,
                "durationSeconds": stats.durationSeconds,
                "totalCostUsd": stats.totalCostUsd,
                "costByModel": stats.costByModel,
                "costAnyEstimated": stats.costAnyEstimated,
                "billedTurns": stats.billedTurns
            ] as [String: Any]
            return (200, obj)

        case ("PATCH", let p) where p.hasPrefix("/v1/tickets/"):
            let key = String(p.dropFirst("/v1/tickets/".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            let json = try parseJSON(body)
            applyPatch(t.id, from: json)
            guard let updated = TicketStore.shared.ticket(id: t.id) else {
                throw APIError.notFound("ticket disappeared")
            }
            return (200, ticketJSON(updated))

        case ("POST", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/close"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/close".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            TicketStore.shared.updateTicket(t.id, status: .closed)
            return (200, ticketJSON(TicketStore.shared.ticket(id: t.id)!))

        case ("POST", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/reopen"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/reopen".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            TicketStore.shared.updateTicket(t.id, status: .open)
            return (200, ticketJSON(TicketStore.shared.ticket(id: t.id)!))

        case ("POST", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/events/bulk"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/events/bulk".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            let json = try parseJSON(body)
            return (200, try bulkAttachPayload(ticketId: t.id, json: json))

        case ("POST", let p) where p.hasPrefix("/v1/tickets/") && p.hasSuffix("/events"):
            let key = String(p.dropFirst("/v1/tickets/".count).dropLast("/events".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            let json = try parseJSON(body)
            guard
                let sidStr = json["sessionId"] as? String,
                let sid = UUID(uuidString: sidStr),
                let eidStr = json["eventId"] as? String,
                let eid = UUID(uuidString: eidStr)
            else {
                throw APIError.badRequest("sessionId and eventId required")
            }
            let role = (json["role"] as? String) ?? "user"
            TicketStore.shared.attachEvent(eid, sessionId: sid, role: role,
                                           ticketIds: [t.id])
            return (200, ["ok": true, "ticket": ticketJSON(t)])

        case ("DELETE", let p) where p.hasPrefix("/v1/tickets/") && p.contains("/events/"):
            let rest = String(p.dropFirst("/v1/tickets/".count))
            guard let r = rest.range(of: "/events/") else {
                throw APIError.badRequest("malformed event path")
            }
            let key = String(rest[..<r.lowerBound])
            let eidStr = String(rest[r.upperBound...])
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            guard let eid = UUID(uuidString: eidStr) else {
                throw APIError.badRequest("invalid eventId: \(eidStr)")
            }
            TicketStore.shared.unlinkEvent(eid, from: t.id)
            return (200, ["ok": true, "ticketId": t.id.uuidString,
                          "shortId": t.shortId, "eventId": eid.uuidString])

        case ("DELETE", let p) where p.hasPrefix("/v1/tickets/"):
            let key = String(p.dropFirst("/v1/tickets/".count))
            guard let t = resolveTicket(key) else {
                throw APIError.notFound("ticket \(key) not found")
            }
            TicketStore.shared.deleteTicket(t.id)
            return (200, ["ok": true, "id": t.id.uuidString, "shortId": t.shortId])

        case ("GET", "/v1/analytics/summary"):
            return (200, buildAnalyticsSummary(projectId: query["project_id"]))

        case ("GET", "/v1/analytics/timeseries"):
            let bucket = query["bucket"] ?? "day"
            let days = Int(query["days"] ?? "30") ?? 30
            return (200, buildTimeseries(bucket: bucket, days: days,
                                         projectId: query["project_id"]))

        case ("GET", "/v1/analytics/leaderboard"):
            return (200, buildLeaderboard())

        case ("GET", "/v1/analytics/tickets/velocity"):
            let bucket = query["bucket"] ?? "day"
            let days = Int(query["days"] ?? "30") ?? 30
            let groupBy = query["groupBy"] ?? "kind"
            return (200, buildVelocity(bucket: bucket, days: days,
                                       groupBy: groupBy,
                                       projectId: query["project_id"]))

        case ("GET", "/v1/analytics/tickets/percentiles"):
            let days = Int(query["days"] ?? "60") ?? 60
            return (200, buildClosePercentiles(days: days,
                                               projectId: query["project_id"]))

        case ("GET", "/v1/analytics/tickets/cost-leaderboard"):
            let limit = Int(query["limit"] ?? "10") ?? 10
            return (200, buildCostLeaderboard(limit: limit,
                                              projectId: query["project_id"]))

        // MARK: Updates feed (changelog: new models / Claude Code / API notes)

        case ("GET", "/v1/updates"):
            return (200, buildUpdatesPayload(query: query))

        case ("POST", "/v1/updates/read"):
            ChangelogStore.shared.markAllRead()
            return (200, ["ok": true, "unreadCount": ChangelogStore.shared.unreadCount])

        // MARK: Session defaults — phone-editable permission mode + tool allowlist
        case ("GET", "/v1/defaults"):
            return (200, sessionDefaultsPayload())

        case ("POST", "/v1/defaults"):
            let json = (try? parseJSON(body)) ?? [:]
            applySessionDefaults(json)
            return (200, sessionDefaultsPayload())

        // MARK: Emergency stop — cancel the current turn (the phone's stop button,
        // twin of the Mac's stop; sends the same interrupt the ⎋ key would).
        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/stop"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/stop".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let stopped = RemoteComposerBridge.shared.stopThread(sid)
            return (200, ["ok": true, "stopped": stopped, "sessionId": sid.uuidString])

        case ("POST", "/v1/voice/stop"):
            guard let sid = RemoteComposerBridge.shared.activeSessionId else {
                return (200, ["ok": false, "stopped": false, "reason": "no active target"])
            }
            let stopped = RemoteComposerBridge.shared.stopThread(sid)
            return (200, ["ok": true, "stopped": stopped, "sessionId": sid.uuidString])

        // MARK: Models — catalog + per-thread switching (the phone's twin of the
        // Mac chat header's quick model picker).
        case ("GET", "/v1/models"):
            return (200, modelsCatalogPayload())

        case ("POST", let p) where p.hasPrefix("/v1/threads/") && p.hasSuffix("/model"):
            let mid = String(p.dropFirst("/v1/threads/".count).dropLast("/model".count))
            guard let sid = UUID(uuidString: mid) else {
                throw APIError.badRequest("invalid sessionId: \(mid)")
            }
            let json = (try? parseJSON(body)) ?? [:]
            let model = (json["model"] as? String)?.trimmingCharacters(in: .whitespaces)
            let guest = (json["guest"] as? String)?.trimmingCharacters(in: .whitespaces)
            if let m = model, !m.isEmpty, !ClaudeModel.all.contains(where: { $0.id == m }) {
                throw APIError.badRequest("unknown model \"\(m)\" — see GET /v1/models")
            }
            if let g = guest, !g.isEmpty, GuestModelCatalog.model(forKey: g) == nil {
                throw APIError.badRequest("unknown guest key \"\(g)\" — see GET /v1/models")
            }
            guard (model?.isEmpty == false) || (guest?.isEmpty == false) else {
                throw APIError.badRequest("body must carry {model} or {guest}")
            }
            guard let cfg = RemoteComposerBridge.shared.setThreadModel(
                sid,
                model: (model?.isEmpty == false) ? model : nil,
                guestKey: (guest?.isEmpty == false) ? guest : nil
            ) else {
                return (404, ["error": "unknown thread \(sid.uuidString)"])
            }
            var out: [String: Any] = ["ok": true, "sessionId": sid.uuidString]
            addModelInfo(&out, config: cfg)
            return (200, out)

        // MARK: Background tasks — any agent/process can register work against a
        // session so it surfaces as a badge in that thread.
        case ("POST", "/v1/bg/start"):
            let json = try parseJSON(body)
            let sessionId = (json["sessionId"] as? String ?? "").lowercased()
            guard !sessionId.isEmpty else { throw APIError.badRequest("sessionId required") }
            let pid = (json["pid"] as? Int).map(Int32.init)
            // `deadline` is absolute epoch seconds; `ttlSeconds` is the friendlier
            // relative form the tracker hook sends. Either way an omitted value
            // falls back to the per-kind default — a task with no deadline is a
            // task nothing can ever escalate.
            var deadline = (json["deadline"] as? Double).map { Date(timeIntervalSince1970: $0) }
            if deadline == nil, let ttl = json["ttlSeconds"] as? Double {
                deadline = Date().addingTimeInterval(ttl)
            }
            let tid = BackgroundTaskStore.shared.start(
                id: json["id"] as? String,
                sessionId: sessionId,
                title: json["title"] as? String ?? "Background task",
                detail: json["detail"] as? String ?? "",
                kind: json["kind"] as? String ?? "custom",
                pid: pid, deadline: deadline,
                harnessId: json["harnessId"] as? String,
                outputPath: json["outputPath"] as? String)
            return (201, ["ok": true, "id": tid])

        case ("POST", "/v1/bg/update"):
            let json = try parseJSON(body)
            let id = json["id"] as? String ?? ""
            guard !id.isEmpty else { throw APIError.badRequest("id required") }
            BackgroundTaskStore.shared.update(id: id,
                detail: json["detail"] as? String, status: json["status"] as? String)
            return (200, ["ok": true, "id": id])

        case ("POST", "/v1/bg/done"):
            let json = try parseJSON(body)
            let id = json["id"] as? String ?? ""
            guard !id.isEmpty else { throw APIError.badRequest("id required") }
            BackgroundTaskStore.shared.finish(
                id: id, status: json["status"] as? String ?? "done",
                exitCode: (json["exitCode"] as? Int).map(Int32.init),
                actor: "agent", note: json["note"] as? String ?? "")
            return (200, ["ok": true, "id": id])

        // The receipt that makes escalation a closed loop. An agent claiming a
        // task is still healthy has to say so explicitly; silence is what gets
        // a task killed, not a wrong answer.
        case ("POST", "/v1/bg/ack"):
            let json = try parseJSON(body)
            let id = json["id"] as? String ?? ""
            guard !id.isEmpty else { throw APIError.badRequest("id required") }
            guard BackgroundTaskStore.shared.task(id: id) != nil else {
                throw APIError.notFound("no background task \(id)")
            }
            BackgroundTaskStore.shared.acknowledge(
                id: id, note: json["note"] as? String ?? "acknowledged", actor: "agent")
            return (200, ["ok": true, "id": id])

        case ("POST", "/v1/bg/kill"):
            let json = try parseJSON(body)
            let id = json["id"] as? String ?? ""
            guard !id.isEmpty else { throw APIError.badRequest("id required") }
            guard BackgroundTaskStore.shared.task(id: id) != nil else {
                throw APIError.notFound("no background task \(id)")
            }
            BackgroundTaskWarden.shared.terminate(
                id: id, as: .cancelled,
                reason: json["reason"] as? String ?? "killed via API")
            return (200, ["ok": true, "id": id])

        /// Force an immediate reconcile of every task against the live OS
        /// process table. The out-of-process dead-man's switch pokes this when
        /// it sees the invariant broken from outside.
        case ("POST", "/v1/bg/sweep"):
            BackgroundTaskWarden.shared.tick()
            return (200, ["ok": true,
                          "live": BackgroundTaskStore.shared.liveTasks.count,
                          "overdue": BackgroundTaskStore.shared.overdueTasks.count,
                          "violations": BackgroundTaskWarden.shared.invariantViolations])

        case ("GET", "/v1/bg/list"):
            let sessionId = (query["sessionId"] ?? "").lowercased()
            var list = sessionId.isEmpty
                ? BackgroundTaskStore.shared.tasks
                : BackgroundTaskStore.shared.tasks(for: sessionId)
            if query["state"] == "live" { list = list.filter { !$0.state.isTerminal } }
            if query["state"] == "overdue" { list = list.filter(\.isOverdue) }
            return (200, ["ok": true, "tasks": list.map(Self.bgJSON)])

        case ("GET", "/v1/bg/get"):
            let id = query["id"] ?? ""
            guard let t = BackgroundTaskStore.shared.task(id: id) else {
                throw APIError.notFound("no background task \(id)")
            }
            var out = Self.bgJSON(t)
            out["outputTail"] = BackgroundTaskWarden.shared.outputTail(t, bytes: 8192)
            out["events"] = BackgroundTaskStore.shared.events(for: t.id, limit: 100).map {
                ["at": $0.at.timeIntervalSince1970, "kind": $0.kind, "actor": $0.actor,
                 "from": $0.fromState as Any, "to": $0.toState as Any, "message": $0.message]
                    as [String: Any]
            }
            return (200, ["ok": true, "task": out])

        default:
            return (404, ["error": "no route for \(method) \(path)"])
        }
    }

    /// Wire format for a background task. `status` stays for older clients that
    /// only understand running|done|failed; everything else is the evidence the
    /// warden collected, so a caller can tell a proven success from a process
    /// that merely stopped.
    @MainActor
    static func bgJSON(_ t: BGTask) -> [String: Any] {
        var out: [String: Any] = [
            "id": t.id, "sessionId": t.sessionId, "title": t.title,
            "detail": t.detail, "status": t.status, "state": t.state.rawValue,
            "kind": t.kind,
            "startedAt": t.startedAt.timeIntervalSince1970,
            "updatedAt": t.updatedAt.timeIntervalSince1970,
            "ageSeconds": t.age,
            "isOverdue": t.isOverdue,
            "nagCount": t.nagCount,
            "outputBytes": t.outputBytes,
        ]
        if let p = t.pid {
            out["pid"] = Int(p)
            out["processAlive"] = BGProbe.alive(pid: p, startToken: t.pidStarted)
        }
        if let d = t.deadline { out["deadline"] = d.timeIntervalSince1970 }
        if let e = t.exitCode { out["exitCode"] = Int(e) }
        if let h = t.harnessId { out["harnessId"] = h }
        if let o = t.outputPath { out["outputPath"] = o }
        if let a = t.ackedAt { out["ackedAt"] = a.timeIntervalSince1970 }
        if let n = t.ackNote { out["ackNote"] = n }
        if let l = t.lastProgressAt { out["lastProgressAt"] = l.timeIntervalSince1970 }
        return out
    }

    // MARK: - Session defaults (phone-editable permission mode + tool allowlist)

    /// The default `SessionConfig` every new session seeds from, plus the full
    /// tool catalog with each tool's enabled state — shaped for the iOS Settings
    /// tab so the phone can mirror the Mac's "all tools + bypass" defaults panel.
    @MainActor
    func sessionDefaultsPayload() -> [String: Any] {
        let d = SessionDefaultsStore.shared.defaults
        let allowed = Set(d.allowedTools)
        let tools = ClaudeTool.allCases.map { t -> [String: Any] in
            ["name": t.rawValue, "group": t.group, "icon": t.icon,
             "enabled": allowed.contains(t.rawValue)]
        }
        var out: [String: Any] = [
            "permissionMode": d.permissionMode,
            "bypassPermissions": d.permissionMode == "bypassPermissions",
            "dangerouslySkipPermissions": d.dangerouslySkipPermissions,
            "allowedTools": d.allowedTools,
            "toolCount": ClaudeTool.allCases.count,
            "allTools": tools
        ]
        out["model"] = d.model
        out["modelDisplay"] = ClaudeModel.all.first(where: { $0.id == d.model })?.displayName ?? d.model
        return out
    }

    /// Patch the shared session defaults from a phone request. Understands a
    /// `bypassPermissions` boolean (flips permissionMode + the dangerous flag
    /// together, like the Mac toggle), an explicit `permissionMode`, a whole
    /// `allowedTools` array, and a single-tool `{tool, enabled}` toggle. Only
    /// affects sessions started AFTER the change (each session snapshots the
    /// defaults at creation), matching the Mac's "new sessions start …" wording.
    @MainActor
    func applySessionDefaults(_ json: [String: Any]) {
        var d = SessionDefaultsStore.shared.defaults
        if let bypass = json["bypassPermissions"] as? Bool {
            if bypass {
                d.permissionMode = "bypassPermissions"
                d.dangerouslySkipPermissions = true
            } else {
                if d.permissionMode == "bypassPermissions" { d.permissionMode = "acceptEdits" }
                d.dangerouslySkipPermissions = false
            }
        }
        if let mode = json["permissionMode"] as? String, !mode.isEmpty {
            d.permissionMode = mode
        }
        if let dsp = json["dangerouslySkipPermissions"] as? Bool {
            d.dangerouslySkipPermissions = dsp
        }
        if let m = json["model"] as? String, !m.isEmpty,
           ClaudeModel.all.contains(where: { $0.id == m }) {
            d.model = m
        }
        let valid = Set(ClaudeTool.allCases.map(\.rawValue))
        // Whole-list replace — keep canonical order so the persisted list matches
        // the one the Mac writes.
        if let tools = json["allowedTools"] as? [String] {
            d.allowedTools = ClaudeTool.allCases.map(\.rawValue).filter { tools.contains($0) }
        }
        // Single-tool toggle {tool, enabled}.
        if let tool = json["tool"] as? String, valid.contains(tool),
           let enabled = json["enabled"] as? Bool {
            var set = Set(d.allowedTools)
            if enabled { set.insert(tool) } else { set.remove(tool) }
            d.allowedTools = ClaudeTool.allCases.map(\.rawValue).filter { set.contains($0) }
        }
        SessionDefaultsStore.shared.defaults = d
    }

    // MARK: - Model catalog + per-thread model info

    /// Every model the phone can switch a thread to — the same catalog the Mac
    /// quick picker renders: Claude models grouped by family (static catalog +
    /// auto-discovered) plus the guest-agent registry.
    @MainActor
    private func modelsCatalogPayload() -> [String: Any] {
        let models = ClaudeModel.all.map { m -> [String: Any] in
            var o: [String: Any] = [
                "id": m.id,
                "displayName": m.displayName,
                "family": m.family.rawValue,
                "contextWindow": m.contextWindow,
                "is1M": m.is1M
            ]
            if let n = m.note { o["note"] = n }
            return o
        }
        let guests = GuestModelCatalog.all.map { g -> [String: Any] in
            ["key": GuestModelCatalog.key(for: g),
             "id": g.id,
             "providerId": g.providerId,
             "displayName": g.displayName,
             "tagline": g.tagline]
        }
        return [
            "models": models,
            "guests": guests,
            "families": ClaudeModel.Family.allCases.map(\.rawValue)
        ]
    }

    /// Stamp a config's model identity onto a payload: raw id, guest override
    /// key, and the human label the pickers show (guest wins when set, exactly
    /// like the Mac header pill).
    @MainActor
    private func addModelInfo(_ out: inout [String: Any], config: SessionConfig) {
        out["model"] = config.model
        out["guestModelKey"] = config.guestModelKey
        if !config.guestModelKey.isEmpty,
           let g = GuestModelCatalog.model(forKey: config.guestModelKey) {
            out["modelDisplay"] = g.displayName
            out["modelFamily"] = "guest"
        } else {
            let m = ClaudeModel.all.first(where: { $0.id == config.model })
            out["modelDisplay"] = m?.displayName ?? config.model
            out["modelFamily"] = m?.family.rawValue ?? "opus"
        }
    }

    @MainActor
    private func threadConfig(_ sid: UUID) -> SessionConfig? {
        SessionStore.shared.liveSessions[sid]?.config
            ?? SessionStore.shared.loadConfig(for: sid)
    }

    // MARK: - Mutation builder shared by HTTP and WS

    @MainActor
    private func createFromJSON(_ json: [String: Any]) throws -> TicketStore.Ticket {
        let kindStr = (json["kind"] as? String) ?? "task"
        guard let kind = TicketStore.Kind(rawValue: kindStr) else {
            throw APIError.badRequest("invalid kind: \(kindStr)")
        }
        let title = ((json["title"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { throw APIError.badRequest("title required") }
        let description = (json["description"] as? String) ?? ""
        let priorityStr = (json["priority"] as? String) ?? "med"
        guard let priority = TicketStore.Priority(rawValue: priorityStr) else {
            throw APIError.badRequest("invalid priority: \(priorityStr)")
        }
        let projectId: UUID
        if let pidStr = json["project_id"] as? String, let pid = UUID(uuidString: pidStr) {
            projectId = pid
        } else if let cwd = json["cwd"] as? String, !cwd.isEmpty {
            projectId = ProjectStore.shared.ensureProjectForCwd(cwd)
        } else {
            projectId = defaultProjectId()
        }
        return TicketStore.shared.createTicket(
            projectId: projectId, kind: kind,
            title: title, description: description, priority: priority
        )
    }

    @MainActor
    private func applyPatch(_ id: UUID, from json: [String: Any]) {
        let title = json["title"] as? String
        let desc = json["description"] as? String
        let kind: TicketStore.Kind? = (json["kind"] as? String).flatMap(TicketStore.Kind.init(rawValue:))
        let priority: TicketStore.Priority? = (json["priority"] as? String).flatMap(TicketStore.Priority.init(rawValue:))
        let status: TicketStore.Status? = (json["status"] as? String).flatMap(TicketStore.Status.init(rawValue:))
        TicketStore.shared.updateTicket(
            id, title: title, description: desc,
            kind: kind, priority: priority, status: status
        )
    }

    // MARK: - List query

    @MainActor
    private func listTicketsPayload(query: [String: String]) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = query["project_id"], let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        if let status = query["status"], !status.isEmpty {
            switch status {
            case "open":
                list = list.filter { $0.status == .open || $0.status == .inProgress }
            case "closed":
                list = list.filter { $0.status == .closed || $0.status == .wontfix }
            case "all": break
            default:
                if let s = TicketStore.Status(rawValue: status) {
                    list = list.filter { $0.status == s }
                }
            }
        }
        if let kind = query["kind"], let k = TicketStore.Kind(rawValue: kind) {
            list = list.filter { $0.kind == k }
        }
        if let pri = query["priority"], let p = TicketStore.Priority(rawValue: pri) {
            list = list.filter { $0.priority == p }
        }
        if let q = query["q"], !q.isEmpty {
            let lq = q.lowercased()
            list = list.filter {
                $0.title.lowercased().contains(lq)
                || $0.shortId.lowercased().contains(lq)
                || $0.description.lowercased().contains(lq)
            }
        }
        if let limStr = query["limit"], let lim = Int(limStr), lim > 0 {
            list = Array(list.prefix(lim))
        }
        return ["tickets": list.map(ticketJSON), "count": list.count]
    }

    // MARK: - Analytics

    @MainActor
    private func buildAnalyticsSummary(projectId: String?) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = projectId, let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        let open = list.filter { $0.status == .open || $0.status == .inProgress }
        let closed = list.filter { $0.status == .closed || $0.status == .wontfix }
        let now = Date()
        let dayAgo = now.addingTimeInterval(-24 * 3600)
        let weekAgo = now.addingTimeInterval(-7 * 24 * 3600)
        let createdToday = list.filter { $0.createdAt >= dayAgo }.count
        let closedToday = list.filter { ($0.closedAt ?? .distantPast) >= dayAgo }.count
        let createdWeek = list.filter { $0.createdAt >= weekAgo }.count
        let closedWeek = list.filter { ($0.closedAt ?? .distantPast) >= weekAgo }.count
        let durations: [TimeInterval] = closed.compactMap {
            guard let c = $0.closedAt else { return nil }
            return c.timeIntervalSince($0.createdAt)
        }
        let avgClose = durations.isEmpty ? 0 : durations.reduce(0, +) / Double(durations.count)
        let median: Double = {
            guard !durations.isEmpty else { return 0 }
            let sorted = durations.sorted()
            return sorted[sorted.count / 2]
        }()
        var byKind: [String: Int] = [:]
        for t in list { byKind[t.kind.rawValue, default: 0] += 1 }
        var byPriority: [String: Int] = [:]
        for t in open { byPriority[t.priority.rawValue, default: 0] += 1 }
        // Aging distribution (open tickets only): <1d, 1-3d, 3-7d, 7-30d, 30+d
        var aging = [0, 0, 0, 0, 0]
        for t in open {
            let days = now.timeIntervalSince(t.createdAt) / 86400
            switch days {
            case ..<1:   aging[0] += 1
            case 1..<3:  aging[1] += 1
            case 3..<7:  aging[2] += 1
            case 7..<30: aging[3] += 1
            default:     aging[4] += 1
            }
        }
        // Cost rollup — uses the batch helper so we load each session's
        // events once instead of once per ticket.
        let costMap = TicketStore.shared.costBatchAll()
        var totalCost: Double = 0
        var weekCost: Double = 0
        var costAnyEstimated = false
        for t in list {
            guard let c = costMap[t.id] else { continue }
            totalCost += c.total
            if c.anyEstimated { costAnyEstimated = true }
            if t.updatedAt >= weekAgo { weekCost += c.total }
        }
        return [
            "total": list.count,
            "open": open.count,
            "closed": closed.count,
            "createdToday": createdToday,
            "closedToday": closedToday,
            "createdWeek": createdWeek,
            "closedWeek": closedWeek,
            "avgCloseSeconds": avgClose,
            "medianCloseSeconds": median,
            "byKind": byKind,
            "byPriority": byPriority,
            "agingBuckets": [
                "<1d": aging[0], "1-3d": aging[1], "3-7d": aging[2],
                "7-30d": aging[3], "30+d": aging[4]
            ],
            "totalCostUsd": totalCost,
            "weekCostUsd": weekCost,
            "costAnyEstimated": costAnyEstimated
        ]
    }

    @MainActor
    private func buildVelocity(bucket: String, days: Int, groupBy: String,
                               projectId: String?) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = projectId, let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        let now = Date()
        let bucketSeconds: TimeInterval = bucket == "week" ? (7 * 86400) : 86400
        let count = max(1, days)
        let firstStart = now.addingTimeInterval(-Double(count - 1) * bucketSeconds)
        var labels: [TimeInterval] = []
        for i in 0..<count {
            labels.append(now.addingTimeInterval(-Double(count - 1 - i) * bucketSeconds).timeIntervalSince1970)
        }
        // series[group][bucketIdx] = count
        var series: [String: [Int]] = [:]
        let groupOf: (TicketStore.Ticket) -> String = { t in
            switch groupBy {
            case "priority": return t.priority.rawValue
            case "status":   return t.status.rawValue
            default:         return t.kind.rawValue
            }
        }
        for t in list where t.createdAt >= firstStart {
            let idx = Int(t.createdAt.timeIntervalSince(firstStart) / bucketSeconds)
            guard idx >= 0 && idx < count else { continue }
            let g = groupOf(t)
            if series[g] == nil { series[g] = [Int](repeating: 0, count: count) }
            series[g]?[idx] += 1
        }
        return [
            "bucket": bucket,
            "days": count,
            "groupBy": groupBy,
            "labels": labels,
            "series": series
        ]
    }

    @MainActor
    private func buildClosePercentiles(days: Int, projectId: String?) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = projectId, let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let closed = list.filter { ($0.closedAt ?? .distantPast) >= cutoff && $0.closedAt != nil }
        // Per-kind percentile rollup so we surface "bugs close in 2h, features drag for weeks".
        let byKind = Dictionary(grouping: closed, by: { $0.kind.rawValue })
        var perKind: [String: [String: Double]] = [:]
        for (k, items) in byKind {
            let sorted = items.compactMap { t in t.closedAt.map { $0.timeIntervalSince(t.createdAt) } }.sorted()
            guard !sorted.isEmpty else { continue }
            func pct(_ p: Double) -> Double {
                let idx = min(sorted.count - 1, Int((p / 100) * Double(sorted.count)))
                return sorted[idx]
            }
            perKind[k] = [
                "count": Double(sorted.count),
                "p50": pct(50), "p75": pct(75), "p95": pct(95),
                "min": sorted.first ?? 0, "max": sorted.last ?? 0
            ]
        }
        // Overall percentiles too.
        let allSorted = closed.compactMap { t in t.closedAt.map { $0.timeIntervalSince(t.createdAt) } }.sorted()
        var overall: [String: Double] = [:]
        if !allSorted.isEmpty {
            func pct(_ p: Double) -> Double {
                let idx = min(allSorted.count - 1, Int((p / 100) * Double(allSorted.count)))
                return allSorted[idx]
            }
            overall = [
                "count": Double(allSorted.count),
                "p50": pct(50), "p75": pct(75), "p95": pct(95)
            ]
        }
        return ["days": days, "perKind": perKind, "overall": overall]
    }

    @MainActor
    private func buildCostLeaderboard(limit: Int, projectId: String?) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = projectId, let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        struct Row { let t: TicketStore.Ticket; let cost: Double; let turns: Int; let est: Bool; let byModel: [String: Double] }
        let costMap = TicketStore.shared.costBatchAll()
        var rows: [Row] = []
        for t in list {
            guard let c = costMap[t.id], c.total > 0 else { continue }
            rows.append(Row(t: t, cost: c.total, turns: c.turns, est: c.anyEstimated, byModel: c.byModel))
        }
        let top = rows.sorted { $0.cost > $1.cost }.prefix(max(1, limit))
        return [
            "tickets": top.map { r -> [String: Any] in
                [
                    "id": r.t.id.uuidString,
                    "shortId": r.t.shortId,
                    "title": r.t.title,
                    "kind": r.t.kind.rawValue,
                    "priority": r.t.priority.rawValue,
                    "status": r.t.status.rawValue,
                    "totalCostUsd": r.cost,
                    "billedTurns": r.turns,
                    "anyEstimated": r.est,
                    "byModel": r.byModel
                ]
            }
        ]
    }

    /// Cross-session full-text search. Reuses the Mac's ⌘F FTS index and
    /// returns each hit's marked snippet (`[[matched]]`) so the phone can show
    /// the matching text in the result previews.
    @MainActor
    private func buildSearchPayload(query: [String: String]) -> [String: Any] {
        let q = (query["q"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return ["query": q, "count": 0, "hits": []] }
        let scope = SessionStore.SearchScope(rawValue: query["scope"] ?? "all") ?? .all
        let limit = max(1, min(200, Int(query["limit"] ?? "60") ?? 60))
        let hits = SessionStore.shared.search(q, scope: scope).prefix(limit)
        let out: [[String: Any]] = hits.map { h in
            var obj: [String: Any] = [
                "id": h.id.uuidString,
                "sessionId": h.sessionId.uuidString,
                "sessionTitle": h.sessionTitle,
                "kind": h.kind.rawValue,
                "snippet": h.snippet,
                "matchedColumn": h.matchedColumn,
                "timestamp": h.timestamp.timeIntervalSince1970
            ]
            if let tn = h.toolName { obj["toolName"] = tn }
            return obj
        }
        return ["query": q, "scope": scope.rawValue, "count": out.count, "hits": out]
    }

    @MainActor
    private func buildUpdatesPayload(query: [String: String]) -> [String: Any] {
        let store = ChangelogStore.shared
        var entries = store.entries
        if let src = query["source"], !src.isEmpty {
            entries = entries.filter { $0.source.rawValue == src }
        }
        let limit = max(1, min(200, Int(query["limit"] ?? "100") ?? 100))
        let lastRead = store.lastReadAt.timeIntervalSince1970
        let out: [[String: Any]] = entries.prefix(limit).map { e in
            var obj: [String: Any] = [
                "id": e.id,
                "source": e.source.rawValue,
                "sourceLabel": e.source.label,
                "icon": e.source.icon,
                "title": e.title,
                "dateText": e.dateText,
                "body": e.body,
                "sortKey": e.sortKey,
                "firstSeen": e.firstSeen.timeIntervalSince1970,
                "isNew": e.firstSeen.timeIntervalSince1970 > lastRead
            ]
            if let url = e.url { obj["url"] = url }
            return obj
        }
        // Per-source unread breakdown from the FULL feed (not the filtered subset),
        // so the phone's filter chips can each carry their own unread badge.
        var unreadBySource: [String: Int] = [:]
        for e in store.entries where e.firstSeen.timeIntervalSince1970 > lastRead {
            unreadBySource[e.source.rawValue, default: 0] += 1
        }
        return [
            "updates": out,
            "count": out.count,
            "unreadCount": store.unreadCount,
            "unreadBySource": unreadBySource,
            "lastReadAt": lastRead,
            "lastChecked": store.lastChecked?.timeIntervalSince1970 ?? 0
        ]
    }

    @MainActor
    private func buildTimeseries(bucket: String, days: Int,
                                 projectId: String?) -> [String: Any] {
        var list = TicketStore.shared.tickets
        if let pid = projectId, let pidU = UUID(uuidString: pid) {
            list = list.filter { $0.projectId == pidU }
        }
        let now = Date()
        let bucketSeconds: TimeInterval = bucket == "hour" ? 3600 : 86400
        let count = max(1, days)
        var created = [Int](repeating: 0, count: count)
        var closed  = [Int](repeating: 0, count: count)
        var labels: [TimeInterval] = []
        for i in 0..<count {
            let bucketStart = now.addingTimeInterval(-Double(count - 1 - i) * bucketSeconds)
            labels.append(bucketStart.timeIntervalSince1970)
        }
        let firstStart = now.addingTimeInterval(-Double(count - 1) * bucketSeconds)
        for t in list {
            if t.createdAt >= firstStart {
                let idx = Int(t.createdAt.timeIntervalSince(firstStart) / bucketSeconds)
                if idx >= 0 && idx < count { created[idx] += 1 }
            }
            if let c = t.closedAt, c >= firstStart {
                let idx = Int(c.timeIntervalSince(firstStart) / bucketSeconds)
                if idx >= 0 && idx < count { closed[idx] += 1 }
            }
        }
        return [
            "bucket": bucket,
            "days": count,
            "labels": labels,
            "created": created,
            "closed": closed
        ]
    }

    @MainActor
    private func buildLeaderboard() -> [String: Any] {
        var byProject: [UUID: Int] = [:]
        for t in TicketStore.shared.tickets { byProject[t.projectId, default: 0] += 1 }
        let topProjects = byProject.sorted { $0.value > $1.value }.prefix(10).map { (pid, count) -> [String: Any] in
            let name = ProjectStore.shared.project(for: pid)?.name ?? "Unknown"
            return ["projectId": pid.uuidString, "name": name, "count": count]
        }
        return ["topProjects": Array(topProjects)]
    }

    // MARK: - SSE

    @MainActor
    private func attachSSE(conn: NWConnection, headers: [String: String],
                           query: [String: String], remote: String) {
        let auth = headers["authorization"] ?? ""
        let qToken = query["token"] ?? ""
        guard auth == "Bearer \(token)" || qToken == token else {
            send(conn, status: 401, json: ["error": "unauthorized"])
            return
        }
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: text/event-stream\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "Connection: keep-alive\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "\r\n"
        head += ": connected\n\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        let id = UUID()
        sseSubscribers[id] = conn
        let kinds = parseSet(query["kinds"])
        let statuses = parseSet(query["statuses"])
        let priorities = parseSet(query["priorities"])
        let projectId = query["project_id"].flatMap(UUID.init(uuidString:))
        let busToken = TicketEventBus.shared.subscribe(
            kinds: kinds, statuses: statuses, priorities: priorities, projectId: projectId
        ) { [weak self] event in
            Task { @MainActor in self?.deliverSSE(event, to: id) }
        }
        sseBusToken[id] = busToken
        // Wire connection cleanup
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in self?.detachSSE(id) }
            default: break
            }
        }
        // Send hello
        let hello: [String: Any] = ["type": "hello", "subscriberId": id.uuidString]
        deliverSSEFrame(["type": "hello", "data": hello], to: id)
        _ = remote
    }

    @MainActor
    private func deliverSSE(_ event: TicketEventBus.Event, to id: UUID) {
        let dict: [String: Any] = [
            "type": event.type.rawValue,
            "at": event.at.timeIntervalSince1970,
            "ticketId": event.ticketId?.uuidString ?? "",
            "shortId": event.shortId ?? "",
            "kind": event.kind ?? "",
            "status": event.status ?? "",
            "priority": event.priority ?? "",
            "title": event.title ?? "",
            "changed": event.changed ?? []
        ]
        deliverSSEFrame(dict, to: id)
    }

    @MainActor
    private func deliverSSEFrame(_ obj: [String: Any], to id: UUID) {
        guard let conn = sseSubscribers[id] else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return }
        let frame = "data: \(s)\n\n"
        conn.send(content: Data(frame.utf8), completion: .contentProcessed { _ in })
    }

    @MainActor
    private func detachSSE(_ id: UUID) {
        sseSubscribers[id]?.cancel()
        sseSubscribers.removeValue(forKey: id)
        if let t = sseBusToken.removeValue(forKey: id) {
            TicketEventBus.shared.unsubscribe(t)
        }
    }

    // MARK: - WebSocket

    @MainActor
    private func upgradeWebSocket(conn: NWConnection, headers: [String: String],
                                  query: [String: String], remote: String) {
        let auth = headers["authorization"] ?? ""
        let qToken = query["token"] ?? ""
        let bearerOK = auth == "Bearer \(token)"
        let queryOK = !qToken.isEmpty && qToken == token
        guard bearerOK || queryOK else {
            send(conn, status: 401, json: ["error": "unauthorized"])
            return
        }
        guard let key = headers["sec-websocket-key"], !key.isEmpty,
              (headers["upgrade"] ?? "").lowercased().contains("websocket") else {
            send(conn, status: 400, json: ["error": "bad websocket upgrade"])
            return
        }
        let response = WebSocketSession.handshakeResponse(
            key: key, protocolHeader: headers["sec-websocket-protocol"]
        )
        conn.send(content: response, completion: .contentProcessed { _ in })

        let sid = UUID()
        let kinds = parseSet(query["kinds"])
        let statuses = parseSet(query["statuses"])
        let priorities = parseSet(query["priorities"])
        let projectId = query["project_id"].flatMap(UUID.init(uuidString:))

        let session = WebSocketSession(
            id: sid, conn: conn, queue: .global(qos: .utility),
            onText: { [weak self] msg in
                Task { @MainActor in self?.dispatchWSCommand(msg, sessionId: sid) }
            },
            onClose: { [weak self] in
                Task { @MainActor in self?.detachWS(sid) }
            }
        )
        wsSessions[sid] = session

        let metricsConn = TicketAPIMetrics.WSConnection(
            id: sid, connectedAt: Date(), remote: remote,
            kinds: kinds, statuses: statuses, priorities: priorities,
            projectId: projectId,
            msgsIn: 0, msgsOut: 0, lastActivity: Date()
        )
        TicketAPIMetrics.shared.registerWS(metricsConn)

        let busToken = TicketEventBus.shared.subscribe(
            kinds: kinds, statuses: statuses,
            priorities: priorities, projectId: projectId
        ) { [weak self] event in
            Task { @MainActor in self?.deliverWSEvent(event, to: sid) }
        }
        wsBusToken[sid] = busToken

        let hello: [String: Any] = [
            "type": "hello",
            "sessionId": sid.uuidString,
            "filters": [
                "kinds": Array(kinds ?? []),
                "statuses": Array(statuses ?? []),
                "priorities": Array(priorities ?? []),
                "projectId": projectId?.uuidString ?? ""
            ]
        ]
        sendWS(hello, to: sid)
        // Snap a freshly-connected companion to whatever thread the Mac is on.
        if FocusStore.shared.current != nil { sendWS(focusWSPayload(), to: sid) }
        session.start()
    }

    @MainActor
    private func dispatchWSCommand(_ raw: String, sessionId: UUID) {
        TicketAPIMetrics.shared.bumpWSIn(sessionId)
        guard let data = raw.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data),
              let json = any as? [String: Any] else {
            sendWS(["type": "error", "message": "invalid JSON"], to: sessionId)
            return
        }
        let type = (json["type"] as? String) ?? ""
        let ref = json["ref"] as? String
        do {
            switch type {
            case "ping":
                sendWS(["type": "pong", "ref": ref as Any], to: sessionId)
            case "subscribe":
                updateWSSubscription(sessionId, from: json)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ["subscribed": true]], to: sessionId)
            case "create":
                let payload = (json["ticket"] as? [String: Any]) ?? [:]
                let t = try createFromJSON(payload)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ticketJSON(t)], to: sessionId)
            case "patch":
                guard let key = json["id"] as? String,
                      let t = resolveTicket(key) else {
                    throw APIError.notFound("ticket not found")
                }
                let fields = (json["fields"] as? [String: Any]) ?? [:]
                applyPatch(t.id, from: fields)
                let updated = TicketStore.shared.ticket(id: t.id)!
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ticketJSON(updated)], to: sessionId)
            case "close":
                guard let key = json["id"] as? String,
                      let t = resolveTicket(key) else {
                    throw APIError.notFound("ticket not found")
                }
                TicketStore.shared.updateTicket(t.id, status: .closed)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ticketJSON(TicketStore.shared.ticket(id: t.id)!)],
                       to: sessionId)
            case "reopen":
                guard let key = json["id"] as? String,
                      let t = resolveTicket(key) else {
                    throw APIError.notFound("ticket not found")
                }
                TicketStore.shared.updateTicket(t.id, status: .open)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ticketJSON(TicketStore.shared.ticket(id: t.id)!)],
                       to: sessionId)
            case "delete":
                guard let key = json["id"] as? String,
                      let t = resolveTicket(key) else {
                    throw APIError.notFound("ticket not found")
                }
                TicketStore.shared.deleteTicket(t.id)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ["deleted": true, "shortId": t.shortId]],
                       to: sessionId)
            case "list":
                let filters = (json["filters"] as? [String: Any]) ?? [:]
                var q: [String: String] = [:]
                for (k, v) in filters { q[k] = "\(v)" }
                let payload = listTicketsPayload(query: q)
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": payload], to: sessionId)
            case "get":
                guard let key = json["id"] as? String,
                      let t = resolveTicket(key) else {
                    throw APIError.notFound("ticket not found")
                }
                sendWS(["type": "reply", "ref": ref as Any, "ok": true,
                        "result": ticketJSON(t)], to: sessionId)
            default:
                sendWS(["type": "error", "ref": ref as Any,
                        "message": "unknown type: \(type)"], to: sessionId)
            }
        } catch let APIError.badRequest(msg) {
            sendWS(["type": "error", "ref": ref as Any, "message": msg], to: sessionId)
        } catch let APIError.notFound(msg) {
            sendWS(["type": "error", "ref": ref as Any, "message": msg], to: sessionId)
        } catch {
            sendWS(["type": "error", "ref": ref as Any, "message": "\(error)"],
                   to: sessionId)
        }
    }

    @MainActor
    private func updateWSSubscription(_ sid: UUID, from json: [String: Any]) {
        let kinds = parseSetFromJSON(json["kinds"])
        let statuses = parseSetFromJSON(json["statuses"])
        let priorities = parseSetFromJSON(json["priorities"])
        let projectId = (json["projectId"] as? String).flatMap(UUID.init(uuidString:))
        TicketAPIMetrics.shared.updateWS(sid) {
            $0.kinds = kinds; $0.statuses = statuses
            $0.priorities = priorities; $0.projectId = projectId
        }
        if let oldToken = wsBusToken[sid] {
            TicketEventBus.shared.unsubscribe(oldToken)
        }
        let newToken = TicketEventBus.shared.subscribe(
            kinds: kinds, statuses: statuses, priorities: priorities, projectId: projectId
        ) { [weak self] event in
            Task { @MainActor in self?.deliverWSEvent(event, to: sid) }
        }
        wsBusToken[sid] = newToken
    }

    @MainActor
    private func deliverWSEvent(_ event: TicketEventBus.Event, to sid: UUID) {
        let payload: [String: Any] = [
            "type": "event",
            "event": [
                "type": event.type.rawValue,
                "at": event.at.timeIntervalSince1970,
                "ticketId": event.ticketId?.uuidString ?? "",
                "shortId": event.shortId ?? "",
                "kind": event.kind ?? "",
                "status": event.status ?? "",
                "priority": event.priority ?? "",
                "title": event.title ?? "",
                "changed": event.changed ?? []
            ]
        ]
        sendWS(payload, to: sid)
    }

    /// The current shared focus as a `focus` WebSocket frame.
    @MainActor
    private func focusWSPayload() -> [String: Any] {
        ["type": "focus", "focus": FocusStore.shared.focusDict as Any]
    }

    /// Send the current focus to every connected companion so it mirrors the
    /// thread the Mac is looking at.
    @MainActor
    private func broadcastFocus() {
        let payload = focusWSPayload()
        for sid in wsSessions.keys { sendWS(payload, to: sid) }
    }

    @MainActor
    private func sendWS(_ obj: [String: Any], to sid: UUID) {
        guard let session = wsSessions[sid] else { return }
        let cleaned = obj.compactMapValues { v -> Any? in
            // Drop NSNull / nil-as-Any from `ref as Any`.
            if v is NSNull { return nil }
            return v
        }
        guard let data = try? JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return }
        session.sendText(s)
        TicketAPIMetrics.shared.bumpWSOut(sid)
    }

    @MainActor
    private func detachWS(_ sid: UUID) {
        wsSessions.removeValue(forKey: sid)
        if let t = wsBusToken.removeValue(forKey: sid) {
            TicketEventBus.shared.unsubscribe(t)
        }
        TicketAPIMetrics.shared.unregisterWS(sid)
    }

    // MARK: - Threads & message attachments

    /// List ChatEvent.kind raw values mapped to a stable role string used by
    /// linked-event rows and role filters. user/assistant/tool/system.
    private static func roleForKind(_ kind: ChatEventKind) -> String {
        SessionStore.roleForKind(kind)
    }

    /// Which chat thread the Mac is currently focused on — i.e. where iPhone
    /// voice dictation will land. Drives the companion's "Dictating into: X".
    @MainActor
    private func voiceActivePayload() -> [String: Any] {
        guard let id = RemoteComposerBridge.shared.activeSessionId else {
            return ["active": false]
        }
        let row = SessionStore.shared.sessions.first { $0.id == id }
        let streaming = SessionStore.shared.liveSessions[id]?.isStreaming ?? false
        var out: [String: Any] = [
            "active": true,
            "sessionId": id.uuidString,
            "title": row?.title ?? "",
            "workingDir": row?.workingDir ?? "",
            "streaming": streaming
        ]
        if let row {
            out["createdAt"] = row.createdAt.timeIntervalSince1970
            out["updatedAt"] = row.updatedAt.timeIntervalSince1970
            if let last = row.lastReplyAt { out["lastReplyAt"] = last.timeIntervalSince1970 }
            if let pid = row.projectId {
                out["projectId"] = pid.uuidString
                if let name = ProjectStore.shared.project(for: pid)?.name {
                    out["projectName"] = name
                }
            }
        }
        if let cfg = threadConfig(id) { addModelInfo(&out, config: cfg) }
        return out
    }

    @MainActor
    private func listEmailsPayload(query: [String: String]) -> [String: Any] {
        let q = (query["q"] ?? "").lowercased()
        let limit = min(500, Int(query["limit"] ?? "") ?? 200)
        var items = EmailStore.shared.emails
        if !q.isEmpty {
            items = items.filter {
                $0.subject.lowercased().contains(q) || $0.fromAddr.lowercased().contains(q)
                    || $0.account.lowercased().contains(q) || $0.body.lowercased().contains(q)
            }
        }
        let emails: [[String: Any]] = items.prefix(limit).map { e in
            ["id": e.id, "account": e.account, "uid": e.uid, "from": e.fromAddr,
             "subject": e.subject, "date": e.date.timeIntervalSince1970,
             "snippet": e.snippet, "body": e.body]
        }
        return ["ok": true, "emails": emails, "accounts": EmailStore.shared.accounts,
                "syncing": EmailSync.shared.isSyncing,
                "lastSync": EmailSync.shared.lastSync?.timeIntervalSince1970 ?? 0,
                "lastError": EmailSync.shared.lastError ?? ""]
    }

    @MainActor
    private func listThreadsPayload(query: [String: String]) -> [String: Any] {
        var rows = SessionStore.shared.sessions
        if let pid = query["project_id"], let pidU = UUID(uuidString: pid) {
            rows = rows.filter { $0.projectId == pidU }
        }
        if let q = query["q"], !q.isEmpty {
            let lq = q.lowercased()
            rows = rows.filter {
                $0.title.lowercased().contains(lq)
                || $0.workingDir.lowercased().contains(lq)
            }
        }
        // Serve "most-recent first" (the documented contract). The in-memory
        // `sessions` array is only ORDER BY updated_at DESC at load time;
        // appendEvent mutates a row's updatedAt in place WITHOUT repositioning
        // it, so the raw array order goes stale as threads get new activity.
        // The Mac sidebar re-sorts at render, but the HTTP client (iOS) got the
        // stale order — burying freshly-active threads below the limit window.
        // Mirror the sidebar's default: streaming/draft rows first, then
        // updatedAt DESC. MUST run before the limit prefix or recent threads
        // fall outside the fetched window entirely.
        rows.sort { a, b in
            let aActive = (SessionStore.shared.liveSessions[a.id]?.isStreaming ?? false)
                || ComposerStore.shared.hasDraft(for: a.id)
            let bActive = (SessionStore.shared.liveSessions[b.id]?.isStreaming ?? false)
                || ComposerStore.shared.hasDraft(for: b.id)
            if aActive != bActive { return aActive }
            return a.updatedAt > b.updatedAt
        }
        if let limStr = query["limit"], let lim = Int(limStr), lim > 0 {
            rows = Array(rows.prefix(lim))
        }
        let out = rows.map { r -> [String: Any] in
            var obj: [String: Any] = [
                "id": r.id.uuidString,
                "title": r.title,
                "workingDir": r.workingDir,
                "createdAt": r.createdAt.timeIntervalSince1970,
                "updatedAt": r.updatedAt.timeIntervalSince1970,
                "totalCost": r.totalCost,
                // Live-activity flags so the phone can mirror the Mac sidebar:
                // an orange dot + drafts-first/active-first ordering + pencil.
                "streaming": SessionStore.shared.liveSessions[r.id]?.isStreaming ?? false,
                "hasDraft": ComposerStore.shared.hasDraft(for: r.id)
            ]
            if let last = r.lastReplyAt { obj["lastReplyAt"] = last.timeIntervalSince1970 }
            if let pid = r.projectId { obj["projectId"] = pid.uuidString }
            if let err = r.lastApiError { obj["errorCode"] = err.httpCode }
            return obj
        }
        return ["threads": out, "count": out.count]
    }

    @MainActor
    private func listThreadMessagesPayload(sessionId: UUID, query: [String: String]) -> [String: Any] {
        let title = SessionStore.shared.sessions
            .first(where: { $0.id == sessionId })?.title ?? ""
        let offset = max(0, Int(query["offset"] ?? "0") ?? 0)
        let limit = max(1, min(500, Int(query["limit"] ?? "100") ?? 100))
        // `full=1` hands back the complete message text and tool input (used by
        // the phone's thread detail so it can render diffs / expandable bodies).
        // Otherwise cap to `snippet` chars for cheap list/scroll payloads.
        let full = ["1", "true", "yes"].contains((query["full"] ?? "").lowercased())
        let snippetCap = full ? Int.max : max(60, min(4000, Int(query["snippet"] ?? "320") ?? 320))
        // Filter + tail-slice happen in SQL. Loading the whole session here and
        // slicing in memory cost hundreds of milliseconds of MainActor time per
        // poll on a long thread (it also read the huge, unused `raw` column) —
        // which, since this server runs on the MainActor, stalled the Mac UI and
        // timed the phone's 1.4s transcript poll out.
        let page = SessionStore.shared.eventsPage(
            sessionId: sessionId,
            role: query["role"].flatMap { $0.isEmpty ? nil : $0 },
            kind: query["kind"].flatMap { $0.isEmpty ? nil : ChatEventKind(rawValue: $0) },
            q: query["q"].flatMap { $0.isEmpty ? nil : $0 },
            since: query["since"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) },
            until: query["until"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) },
            limit: limit, offset: offset
        )
        // An unrecognised `kind` filter matched nothing before; preserve that
        // rather than silently dropping the filter.
        let unknownKind = !(query["kind"] ?? "").isEmpty
            && ChatEventKind(rawValue: query["kind"] ?? "") == nil
        let slice = unknownKind ? [] : page.events
        let total = unknownKind ? 0 : page.total
        let sessionTotal = unknownKind ? 0 : page.sessionTotal

        func capped(_ s: String) -> String {
            guard s.count > snippetCap else { return s }
            return String(s.prefix(snippetCap)) + "…"
        }
        let messages: [[String: Any]] = slice.map { e in
            var obj: [String: Any] = [
                "id": e.id.uuidString,
                "sessionId": e.sessionId.uuidString,
                "kind": e.kind.rawValue,
                "role": Self.roleForKind(e.kind),
                "timestamp": e.timestamp.timeIntervalSince1970,
                "snippet": capped(e.text),
                "fullLength": e.text.count
            ]
            if let tn = e.toolName { obj["toolName"] = tn }
            if let m = e.model { obj["model"] = m }
            // Tool call detail — the command/args + result correlation the phone
            // needs to render per-tool cards and unified diffs.
            if let ti = e.toolInput, !ti.isEmpty { obj["toolInput"] = capped(ti) }
            if let tuid = e.toolUseId, !tuid.isEmpty { obj["toolUseId"] = tuid }
            if e.kind == .toolResult { obj["isError"] = e.isError }
            return obj
        }
        let streaming = SessionStore.shared.liveSessions[sessionId]?.isStreaming ?? false
        var out: [String: Any] = [
            "sessionId": sessionId.uuidString,
            "title": title,
            "total": total,
            // Total ignoring since/until, so an incremental (`since`) poll can
            // still tell how much history exists behind the window it fetched.
            "sessionTotal": sessionTotal,
            "offset": offset,
            "limit": limit,
            "count": messages.count,
            "streaming": streaming,
            "messages": messages
        ]
        // Current model driving the thread, so the phone's chat header can
        // mirror the Mac's model pill on every poll.
        if let cfg = threadConfig(sessionId) { addModelInfo(&out, config: cfg) }
        return out
    }

    /// Persist base64 attachments uploaded from the phone to a per-session
    /// folder under Application Support and return their absolute paths so the
    /// composed message can reference them (Claude reads images/files by path).
    @MainActor
    private func saveRemoteAttachments(_ atts: [[String: Any]], sessionId: UUID) -> [String] {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite/attachments/\(sessionId.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var paths: [String] = []
        for att in atts.prefix(8) {
            guard let b64 = att["dataBase64"] as? String,
                  let data = Data(base64Encoded: b64), !data.isEmpty,
                  data.count <= 25_000_000 else { continue }
            var name = (att["name"] as? String) ?? "attachment"
            name = name.replacingOccurrences(of: "/", with: "_")
                       .replacingOccurrences(of: "..", with: "_")
            if name.isEmpty { name = "attachment" }
            let stamp = String(UUID().uuidString.prefix(8))
            let url = base.appendingPathComponent("\(stamp)-\(name)")
            if (try? data.write(to: url)) != nil { paths.append(url.path) }
        }
        return paths
    }

    /// Read the raw bytes of a previously-saved attachment for a session,
    /// scoped strictly to that session's attachment folder (the filename is
    /// sanitised so it can't escape the directory). Returns the data plus a
    /// best-effort content type inferred from the extension.
    private func attachmentBytes(sessionIdStr: String, filename: String) -> (Data, String)? {
        guard UUID(uuidString: sessionIdStr) != nil else { return nil }
        // Only ever a bare filename — reject anything that could traverse.
        let name = (filename as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite/attachments/\(sessionIdStr)", isDirectory: true)
        let url = base.appendingPathComponent(name)
        guard url.path.hasPrefix(base.path), let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        return (data, Self.contentType(forExtension: ext))
    }

    /// Read the raw bytes of an image attached to a session's LIVE composer
    /// draft, addressed by its absolute path. The path is validated against the
    /// draft's `imagePaths` first, so this can only ever serve a file the user
    /// actually attached to that thread — never an arbitrary path off disk.
    @MainActor
    private func draftAttachmentBytes(sessionIdStr: String, path: String) -> (Data, String)? {
        guard let sid = UUID(uuidString: sessionIdStr), !path.isEmpty else { return nil }
        let draft = ComposerStore.shared.draft(for: sid)
        guard draft.imagePaths.contains(path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty
        else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        return (data, Self.contentType(forExtension: ext))
    }

    /// Best-effort MIME type from a file extension, shared by the attachment
    /// byte endpoints.
    static func contentType(forExtension ext: String) -> String {
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "heic", "heif": return "image/heic"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    @MainActor
    private func listTicketEventsPayload(ticketId: UUID, query: [String: String]) -> [String: Any] {
        let links = TicketStore.shared.linkedEvents(for: ticketId)
        // Hydrate each link with the underlying ChatEvent text (snippet).
        // Group by sessionId so we load each session's events once.
        let bySession = Dictionary(grouping: links, by: { $0.sessionId })
        var snippetById: [UUID: (String, ChatEventKind, Date, String?)] = [:]
        for (sid, _) in bySession {
            for e in SessionStore.shared.loadEvents(for: sid) {
                snippetById[e.id] = (e.text, e.kind, e.timestamp, e.toolName)
            }
        }
        let snippetCap = max(60, min(4000, Int(query["snippet"] ?? "320") ?? 320))
        let out: [[String: Any]] = links.map { link in
            var obj: [String: Any] = [
                "id": link.id.uuidString,
                "ticketId": link.ticketId.uuidString,
                "sessionId": link.sessionId.uuidString,
                "eventId": link.eventId.uuidString,
                "role": link.role,
                "attachedAt": link.attachedAt.timeIntervalSince1970
            ]
            if let hit = snippetById[link.eventId] {
                let (text, kind, ts, toolName) = hit
                var snippet = text
                if snippet.count > snippetCap {
                    snippet = String(snippet.prefix(snippetCap)) + "…"
                }
                obj["snippet"] = snippet
                obj["fullLength"] = text.count
                obj["kind"] = kind.rawValue
                obj["timestamp"] = ts.timeIntervalSince1970
                if let tn = toolName { obj["toolName"] = tn }
            }
            return obj
        }
        return ["ticketId": ticketId.uuidString,
                "events": out, "count": out.count]
    }

    @MainActor
    private func bulkAttachPayload(ticketId: UUID, json: [String: Any]) throws -> [String: Any] {
        guard let sidStr = json["sessionId"] as? String,
              let sid = UUID(uuidString: sidStr) else {
            throw APIError.badRequest("sessionId required")
        }
        let defaultRole = (json["role"] as? String) ?? ""
        var items: [(id: UUID, role: String)] = []
        // Accept either {events:[{eventId, role?},...]} or {eventIds:[...]}.
        if let arr = json["events"] as? [[String: Any]] {
            for item in arr {
                guard let eidStr = item["eventId"] as? String,
                      let eid = UUID(uuidString: eidStr) else { continue }
                let role = (item["role"] as? String) ?? defaultRole
                items.append((eid, role.isEmpty ? "user" : role))
            }
        } else if let ids = json["eventIds"] as? [String] {
            for s in ids {
                guard let eid = UUID(uuidString: s) else { continue }
                items.append((eid, defaultRole.isEmpty ? "user" : defaultRole))
            }
        } else {
            throw APIError.badRequest("expected {events:[{eventId,role?}]} or {eventIds:[...]}")
        }
        guard !items.isEmpty else {
            throw APIError.badRequest("no valid eventIds in payload")
        }
        // If roles weren't given, look them up from session events.
        let needsRoleInference = items.contains { $0.role == "user" && defaultRole.isEmpty }
        if needsRoleInference {
            let events = SessionStore.shared.loadEvents(for: sid)
            let byId = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0.kind) })
            items = items.map { item in
                if let kind = byId[item.id] {
                    return (item.id, Self.roleForKind(kind))
                }
                return item
            }
        }
        TicketStore.shared.attachEvents(items, sessionId: sid, ticketIds: [ticketId])
        guard let t = TicketStore.shared.ticket(id: ticketId) else {
            throw APIError.notFound("ticket disappeared")
        }
        return [
            "ok": true,
            "ticket": ticketJSON(t),
            "attached": items.count,
            "linkedTotal": TicketStore.shared.linkedEvents(for: ticketId).count
        ]
    }

    @MainActor
    private func buildFromMessagesResponse(_ json: [String: Any]) throws -> (Int, [String: Any]) {
        guard let sidStr = json["sessionId"] as? String,
              let sid = UUID(uuidString: sidStr) else {
            throw APIError.badRequest("sessionId required")
        }
        let eventIds: [UUID]
        if let arr = json["eventIds"] as? [String] {
            eventIds = arr.compactMap(UUID.init(uuidString:))
        } else {
            throw APIError.badRequest("eventIds required (array of UUID strings)")
        }
        guard !eventIds.isEmpty else {
            throw APIError.badRequest("eventIds must contain at least one id")
        }
        let allEvents = SessionStore.shared.loadEvents(for: sid)
        let wanted = Set(eventIds)
        let selected = allEvents.filter { wanted.contains($0.id) }
        guard !selected.isEmpty else {
            throw APIError.badRequest("no matching events found in session")
        }
        let mode = (json["mode"] as? String) ?? "preview"

        // Build a concatenated, role-prefixed bundle of the selected messages.
        // Cap each message and the total to keep responses sane for the agent.
        let perCap = 4000
        let totalCap = 80_000
        var buf = ""
        var rawBuf = ""
        var truncated = false
        for e in selected {
            let role = Self.roleForKind(e.kind).uppercased()
            let head = "[\(role) · \(ISO8601DateFormatter().string(from: e.timestamp))]"
            var text = e.text
            if text.count > perCap {
                text = String(text.prefix(perCap)) + "…"
                truncated = true
            }
            let block = "\(head)\n\(text)\n\n"
            if buf.count + block.count > totalCap {
                truncated = true
                break
            }
            buf += block
            rawBuf += text + "\n\n"
        }
        let bundle = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawText = rawBuf.trimmingCharacters(in: .whitespacesAndNewlines)

        if mode == "create" {
            // Create ticket with explicit fields, then attach all events.
            let kindStr = (json["kind"] as? String) ?? "task"
            guard let kind = TicketStore.Kind(rawValue: kindStr) else {
                throw APIError.badRequest("invalid kind: \(kindStr)")
            }
            let title = ((json["title"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            guard !title.isEmpty else { throw APIError.badRequest("title required for mode=create") }
            let description = (json["description"] as? String) ?? bundle
            let priorityStr = (json["priority"] as? String) ?? "med"
            guard let priority = TicketStore.Priority(rawValue: priorityStr) else {
                throw APIError.badRequest("invalid priority: \(priorityStr)")
            }
            let projectId: UUID
            if let pidStr = json["project_id"] as? String, let pid = UUID(uuidString: pidStr) {
                projectId = pid
            } else if let cwd = json["cwd"] as? String, !cwd.isEmpty {
                projectId = ProjectStore.shared.ensureProjectForCwd(cwd)
            } else {
                projectId = defaultProjectId()
            }
            let ticket = TicketStore.shared.createTicket(
                projectId: projectId, kind: kind,
                title: title, description: description, priority: priority
            )
            let items: [(id: UUID, role: String)] = selected.map { ($0.id, Self.roleForKind($0.kind)) }
            TicketStore.shared.attachEvents(items, sessionId: sid, ticketIds: [ticket.id])
            return (201, [
                "mode": "create",
                "ticket": ticketJSON(ticket),
                "attached": items.count
            ])
        }

        // Preview mode: return the bundle, a heuristic draft, and the prompt
        // an agent would feed Claude to refine it. Heuristic runs on the raw
        // concatenated text (no role banners) so the title isn't a banner.
        let heuristic = SmartTicketSuggest.classify(rawText)
        let prompt = AITicketGenerator.buildPrompt(bundle)
        var draft: [String: Any] = [:]
        if let h = heuristic {
            draft = [
                "kind": h.kind.rawValue,
                "priority": h.priority.rawValue,
                "title": h.title,
                "description": h.description,
                "confidence": h.confidence,
                "reason": h.reason
            ]
        }
        let summary: [[String: Any]] = selected.map { e in
            ["eventId": e.id.uuidString,
             "role": Self.roleForKind(e.kind),
             "kind": e.kind.rawValue,
             "timestamp": e.timestamp.timeIntervalSince1970,
             "preview": String(e.text.prefix(160))]
        }
        return (200, [
            "mode": "preview",
            "sessionId": sid.uuidString,
            "selectedCount": selected.count,
            "bundleCharCount": bundle.count,
            "truncated": truncated,
            "messages": summary,
            "bundle": bundle,
            "prompt": prompt,
            "draft": draft
        ])
    }

    // MARK: - Spec / help / health builders

    @MainActor
    private func buildHealth() -> [String: Any] {
        [
            "ok": true,
            "version": "1",
            "tickets": TicketStore.shared.tickets.count,
            "projects": ProjectStore.shared.projects.count,
            "uptimeSeconds": TicketAPIMetrics.shared.uptimeSeconds,
            "wsConnections": TicketAPIMetrics.shared.wsConnections.count,
            "totalRequests": TicketAPIMetrics.shared.totalHTTP,
            "totalEvents": TicketEventBus.shared.totalCount,
            "port": Int(port)
        ]
    }

    @MainActor
    private func buildSpec() -> [String: Any] {
        let kinds = TicketStore.Kind.allCases.map { $0.rawValue }
        let priorities = TicketStore.Priority.allCases.map { $0.rawValue }
        let statuses = TicketStore.Status.allCases.map { $0.rawValue }
        let endpoints: [[String: Any]] = [
            ["id": "health", "method": "GET", "path": "/v1/health",
             "summary": "Server health + uptime + counts (no auth).", "auth": false],
            ["id": "spec", "method": "GET", "path": "/v1/spec",
             "summary": "This document. Machine-readable spec.", "auth": false],
            ["id": "help", "method": "GET", "path": "/v1/help",
             "summary": "Markdown agent guide with worked examples.", "auth": false],
            ["id": "kinds", "method": "GET", "path": "/v1/kinds",
             "summary": "Enum catalog: kinds, priorities, statuses.", "auth": true],
            ["id": "listProjects", "method": "GET", "path": "/v1/projects",
             "summary": "All projects.", "auth": true],
            ["id": "resolveProject", "method": "GET", "path": "/v1/projects/resolve",
             "summary": "Get-or-create project by cwd.", "auth": true,
             "query": ["cwd": "abspath (required)"]],
            ["id": "listTickets", "method": "GET", "path": "/v1/tickets",
             "summary": "List tickets with filters.", "auth": true,
             "query": [
                "project_id": "uuid?", "status": "open|closed|all|<raw>?",
                "kind": "enum:kinds?", "priority": "enum:priorities?",
                "q": "string?", "limit": "int?"
             ]],
            ["id": "createTicket", "method": "POST", "path": "/v1/tickets",
             "summary": "Open a new ticket.", "auth": true,
             "body": [
                "title": "string (required)",
                "kind": "enum:kinds (default task)",
                "description": "string?",
                "priority": "enum:priorities (default med)",
                "project_id": "uuid? (one of project_id|cwd; else default project)",
                "cwd": "abspath? (auto-creates implicit project)"
             ],
             "example": [
                "request": [
                    "kind": "bug", "title": "Composer drops paste",
                    "description": "Steps:\n1. Paste image\n2. Press send",
                    "priority": "high", "cwd": "/Users/me/repo"
                ]
             ]],
            ["id": "bulkCreate", "method": "POST", "path": "/v1/tickets/bulk",
             "summary": "Create many tickets in one call.",
             "auth": true, "body": ["tickets": "[<createBody>, ...]"]],
            ["id": "getTicket", "method": "GET", "path": "/v1/tickets/{id}",
             "summary": "Single ticket + stats. {id} is shortId or UUID.",
             "auth": true],
            ["id": "patchTicket", "method": "PATCH", "path": "/v1/tickets/{id}",
             "summary": "Edit any subset of {title, description, kind, priority, status}.",
             "auth": true, "body": [
                "title": "string?", "description": "string?",
                "kind": "enum:kinds?", "priority": "enum:priorities?",
                "status": "enum:statuses?"
             ]],
            ["id": "closeTicket", "method": "POST",
             "path": "/v1/tickets/{id}/close",
             "summary": "Convenience: status=closed.", "auth": true],
            ["id": "reopenTicket", "method": "POST",
             "path": "/v1/tickets/{id}/reopen",
             "summary": "Convenience: status=open.", "auth": true],
            ["id": "deleteTicket", "method": "DELETE",
             "path": "/v1/tickets/{id}", "summary": "Delete.", "auth": true],
            ["id": "attachEvent", "method": "POST",
             "path": "/v1/tickets/{id}/events",
             "summary": "Attach a chat event to a ticket.",
             "auth": true, "body": [
                "sessionId": "uuid (required)",
                "eventId": "uuid (required)",
                "role": "user|assistant (default user)"
             ]],
            ["id": "bulkAttachEvents", "method": "POST",
             "path": "/v1/tickets/{id}/events/bulk",
             "summary": "Attach many chat events to a ticket in one call. Idempotent.",
             "auth": true, "body": [
                "sessionId": "uuid (required)",
                "events": "[{eventId:uuid, role?:user|assistant|tool|system}, ...]",
                "eventIds": "[uuid] (alternative shorthand; role auto-inferred from event kind)",
                "role": "default role applied to plain ids (optional)"
             ]],
            ["id": "listTicketEvents", "method": "GET",
             "path": "/v1/tickets/{id}/events",
             "summary": "List chat events attached to a ticket, with text snippets.",
             "auth": true,
             "query": ["snippet": "int? max snippet length (default 320)"]],
            ["id": "detachEvent", "method": "DELETE",
             "path": "/v1/tickets/{id}/events/{eventId}",
             "summary": "Detach a single event from a ticket.", "auth": true],
            ["id": "fromMessages", "method": "POST",
             "path": "/v1/tickets/from-messages",
             "summary": "Build (preview) or create a ticket from a selection of thread messages. In create mode also attaches the selection.",
             "auth": true, "body": [
                "sessionId": "uuid (required)",
                "eventIds": "[uuid] (required)",
                "mode": "preview|create (default preview)",
                "kind": "enum:kinds (required if mode=create)",
                "title": "string (required if mode=create)",
                "description": "string? (defaults to the assembled bundle)",
                "priority": "enum:priorities (default med)",
                "project_id": "uuid?", "cwd": "abspath?"
             ]],
            ["id": "listThreads", "method": "GET",
             "path": "/v1/threads",
             "summary": "List chat sessions/threads (most-recent first).",
             "auth": true,
             "query": ["project_id": "uuid?", "q": "title/cwd substring?",
                       "limit": "int?"]],
            ["id": "newSession", "method": "POST", "path": "/v1/session/new",
             "summary": "Start a new chat session in a project folder, focus it on the Mac, and make it the voice target.",
             "auth": true,
             "body": [
                "cwd": "abspath? (one of cwd|project_id; auto-creates implicit project)",
                "project_id": "uuid? (uses the project's primary directory)",
                "prompt": "string? (optional first message sent to Claude)"
             ]],
            ["id": "newProject", "method": "POST", "path": "/v1/projects/new",
             "summary": "Create a new project FOLDER on disk under the configured base dir, register it as a project, and start a session in it.",
             "auth": true,
             "body": [
                "name": "string (project + folder name)",
                "base": "abspath? (parent dir; default ~/Documents/ClaudeElite Projects, override via UserDefault remote.newProjectBaseDir)",
                "prompt": "string? (optional first message sent to Claude)"
             ]],
            ["id": "threadMessages", "method": "GET",
             "path": "/v1/threads/{sessionId}/messages",
             "summary": "List/search messages within a thread. Filter by text, role, kind, time range.",
             "auth": true,
             "query": ["q": "case-insensitive substring?", "role": "user|assistant|tool|system?",
                       "kind": "ChatEventKind raw value?",
                       "since": "unix-seconds?", "until": "unix-seconds?",
                       "offset": "int (default 0)", "limit": "int (default 100, max 500)",
                       "snippet": "int? per-message snippet cap (default 320)"]],
            ["id": "events", "method": "GET", "path": "/v1/events",
             "summary": "Server-Sent Events stream of ticket events. Filter via query: kinds, statuses, priorities, project_id.",
             "auth": true, "note": "Auth via Authorization header OR ?token=."],
            ["id": "ws", "method": "GET", "path": "/v1/ws",
             "summary": "WebSocket. Bidirectional: subscribe + commands.",
             "auth": true,
             "note": "Auth via ?token= (browser WS API can't set Authorization). Send JSON {type, ref?, ...}; types: ping, subscribe, create, patch, close, reopen, delete, list, get."],
            ["id": "summary", "method": "GET",
             "path": "/v1/analytics/summary",
             "summary": "Counts, aging buckets, avg/median time-to-close.",
             "auth": true],
            ["id": "timeseries", "method": "GET",
             "path": "/v1/analytics/timeseries",
             "summary": "created+closed counts per bucket.",
             "auth": true,
             "query": ["bucket": "hour|day", "days": "int", "project_id": "uuid?"]],
            ["id": "leaderboard", "method": "GET",
             "path": "/v1/analytics/leaderboard",
             "summary": "Top projects by ticket count.", "auth": true],
            ["id": "getDefaults", "method": "GET", "path": "/v1/defaults",
             "summary": "Default permission mode + tool allowlist new sessions seed from, plus the full tool catalog with each tool's enabled state.",
             "auth": true],
            ["id": "setDefaults", "method": "POST", "path": "/v1/defaults",
             "summary": "Patch the session defaults. Affects sessions started after the change.",
             "auth": true,
             "body": [
                "bypassPermissions": "bool? (flips permissionMode + dangerous flag together)",
                "permissionMode": "default|acceptEdits|plan|bypassPermissions?",
                "allowedTools": "[string]? (whole-list replace, canonical order)",
                "tool": "string? + enabled:bool? (single-tool toggle)"
             ]],
            ["id": "stopThread", "method": "POST", "path": "/v1/threads/{sessionId}/stop",
             "summary": "Emergency stop: cancel the session's current turn (twin of the Mac stop button).",
             "auth": true],
            ["id": "voiceStop", "method": "POST", "path": "/v1/voice/stop",
             "summary": "Cancel the current turn of the active voice-target session.",
             "auth": true],
            ["id": "dbDatabases", "method": "GET", "path": "/v1/db/databases",
             "summary": "List every SQLite database file the app keeps (name + size).",
             "auth": true],
            ["id": "dbTables", "method": "GET", "path": "/v1/db/tables?db={name}",
             "summary": "List tables (with row counts) in a database.",
             "auth": true],
            ["id": "dbRows", "method": "GET", "path": "/v1/db/rows?db={name}&table={t}&q=&limit=&offset=",
             "summary": "Paginated, searchable rows of a table (columns + rows + total). Powers the Database viewer.",
             "auth": true],
            ["id": "getModels", "method": "GET", "path": "/v1/models",
             "summary": "Model catalog: Claude models grouped by family (same list as the Mac quick picker) + guest-agent registry.",
             "auth": true],
            ["id": "setThreadModel", "method": "POST", "path": "/v1/threads/{sessionId}/model",
             "summary": "Switch the model driving a thread (twin of the Mac chat header's quick model picker). Takes effect on the next turn. {model} picks a Claude model and clears any guest override; {guest} hands the thread to a guest agent.",
             "auth": true,
             "body": [
                "model": "string? (Claude model id from GET /v1/models)",
                "guest": "string? (guest key \"providerId:modelId\" from GET /v1/models)"
             ]],

            // Background tasks. These shipped undocumented, which meant the only
            // way an agent learned /v1/bg/ack existed was the warden pasting a
            // curl command into an escalation prompt — the receipt loop was
            // effectively undiscoverable through the API's own spec.
            ["id": "bgList", "method": "GET", "path": "/v1/bg/list", "auth": true,
             "summary": "Tracked background work (builds, deploys, monitors, wake-ups). Includes evidence: pid, liveness, exit code, deadline, escalation count.",
             "query": ["sessionId": "uuid?", "state": "live|overdue? (omit for all)"]],
            ["id": "bgGet", "method": "GET", "path": "/v1/bg/get", "auth": true,
             "summary": "One task in full: every field plus its output tail and complete audit trail.",
             "query": ["id": "task id (required)"]],
            ["id": "bgStart", "method": "POST", "path": "/v1/bg/start", "auth": true,
             "summary": "Register background work against a session. Omitting a deadline applies the per-kind default — work with no deadline can never be escalated.",
             "body": ["sessionId": "uuid (required)", "title": "string", "detail": "string (the command)",
                      "kind": "bash|monitor|schedule|download|custom",
                      "ttlSeconds": "number? (relative deadline)", "deadline": "number? (absolute epoch secs)",
                      "pid": "int? (skip adoption by supplying the real pid)",
                      "harnessId": "string?", "outputPath": "abspath? (progress is measured by its growth)"]],
            ["id": "bgUpdate", "method": "POST", "path": "/v1/bg/update", "auth": true,
             "summary": "Amend a task's detail or status mid-flight.",
             "body": ["id": "string (required)", "detail": "string?", "status": "enum?"]],
            ["id": "bgDone", "method": "POST", "path": "/v1/bg/done", "auth": true,
             "summary": "Mark a task finished once you have confirmed the outcome.",
             "body": ["id": "string (required)", "status": "done|failed|cancelled (default done)",
                      "exitCode": "int?", "note": "string?"]],
            ["id": "bgAck", "method": "POST", "path": "/v1/bg/ack", "auth": true,
             "summary": "Take responsibility for an overdue task: resets its escalation counter and buys another cycle. Silence — not a slow answer — is what gets a task killed.",
             "body": ["id": "string (required)", "note": "string (why it still needs time)"]],
            ["id": "bgKill", "method": "POST", "path": "/v1/bg/kill", "auth": true,
             "summary": "SIGTERM the task's process tree, grace period, then SIGKILL. Marks it cancelled.",
             "body": ["id": "string (required)", "reason": "string?"]],
            ["id": "bgSweep", "method": "POST", "path": "/v1/bg/sweep", "auth": true,
             "summary": "Force an immediate reconcile of every task against the live OS process table. Returns live/overdue counts and any warden invariant violations."]
        ]
        return [
            "version": "1",
            "baseUrl": "http://127.0.0.1:\(port)",
            "tokenPath": tokenURL.path,
            "auth": [
                "scheme": "Bearer",
                "header": "Authorization: Bearer <token>",
                "queryParam": "token (for SSE/WebSocket where headers aren't settable)",
                "publicEndpoints": ["GET /v1/health", "GET /v1/spec", "GET /v1/help"]
            ],
            "enums": [
                "kinds": kinds, "priorities": priorities, "statuses": statuses,
                "statusFilters": ["open", "closed", "all"] + statuses
            ],
            "defaults": [
                "kind": "task", "priority": "med", "status": "open"
            ],
            "shortIdFormat": "<KIND_PREFIX>-<4hex>  e.g. BUG-a4f2, IMP-e656",
            "endpoints": endpoints,
            "schemas": [
                "ticket": [
                    "id": "uuid", "shortId": "string", "projectId": "uuid",
                    "kind": "enum:kinds", "kindLabel": "string",
                    "title": "string", "description": "string",
                    "status": "enum:statuses", "statusLabel": "string",
                    "priority": "enum:priorities",
                    "createdAt": "unix-seconds", "updatedAt": "unix-seconds",
                    "closedAt": "unix-seconds?"
                ],
                "project": [
                    "id": "uuid", "name": "string", "colorHex": "string",
                    "isImplicit": "bool",
                    "directories": [["path": "string", "isPrimary": "bool"]]
                ],
                "event": [
                    "type": "ticket.created|ticket.updated|ticket.deleted|event.attached",
                    "at": "unix-seconds", "ticketId": "uuid?",
                    "shortId": "string?", "kind": "string?", "status": "string?",
                    "priority": "string?", "title": "string?",
                    "changed": "[string]?"
                ]
            ],
            "errors": [
                "400": "bad request — body validation",
                "401": "missing/invalid bearer token",
                "404": "no ticket/project for that id or shortId",
                "500": "internal — see Console.app for [TicketAPIServer]"
            ]
        ]
    }

    @MainActor
    private func buildHelpMarkdown() -> String {
        let base = "http://127.0.0.1:\(port)"
        return """
        # Claude Elite Ticket API — agent guide

        Base: `\(base)`
        Token file: `\(tokenURL.path)`

        ## TL;DR
        ```bash
        TOKEN=$(cat "\(tokenURL.path)")
        BASE=\(base)
        curl -sS "$BASE/v1/health"
        curl -sS -H "Authorization: Bearer $TOKEN" "$BASE/v1/tickets?status=open"
        ```

        ## Common phrasings → API calls

        | User says | Action |
        |---|---|
        | "open a ticket for this bug" | `POST /v1/tickets` with kind=bug, derived title, repro/stacktrace as description, priority by severity, cwd=$PWD |
        | "log this as an improvement" | `POST /v1/tickets` kind=improvement |
        | "close that ticket" | resolve shortId from `[Ticket context]` banner → `POST /v1/tickets/{shortId}/close` |
        | "edit the description" | `PATCH /v1/tickets/{shortId}` `{description: "..."}` |
        | "what's open" | `GET /v1/tickets?status=open` |
        | "show me bugs" | `GET /v1/tickets?status=open&kind=bug` |
        | "reopen BUG-a4f2" | `POST /v1/tickets/BUG-a4f2/reopen` |

        ## The `[Ticket context]` banner
        When a user message starts with `[Ticket context] … IMP-e656 …`, every reply
        in that turn is implicitly scoped to that ticket. If the user says "close it",
        "edit the description", "mark high priority" — apply to that shortId without asking.

        ## Choosing fields
        - **kind**: pick the most specific match. `task` only when truly generic.
        - **priority**: `critical` = production down / data loss. `high` = blocking.
          `med` = default. `low` = nice-to-have.
        - **title**: imperative, ≤80 chars.
        - **description**: include repro steps, expected vs actual, file:line refs.
        - **project**: prefer `cwd` over `project_id` — auto-resolves to the right
          project, creates implicit if missing.

        ## Worked examples

        ### Open a ticket
        ```bash
        curl -sS -X POST $BASE/v1/tickets \\
          -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \\
          -d '{"kind":"bug","title":"Composer drops paste","description":"...","priority":"high","cwd":"/Users/me/repo"}'
        ```

        ### Close it
        ```bash
        curl -sS -X POST $BASE/v1/tickets/BUG-a4f2/close \\
          -H "Authorization: Bearer $TOKEN"
        ```

        ### Subscribe (SSE)
        ```bash
        curl -N -H "Authorization: Bearer $TOKEN" "$BASE/v1/events?kinds=bug,security"
        ```

        ### Search messages within a thread, then bulk-attach to a ticket
        ```bash
        # 1. Find the thread you care about (by working dir or title)
        curl -sS -H "Authorization: Bearer $TOKEN" "$BASE/v1/threads?q=composer" | jq

        # 2. Search messages inside it for "paste"
        SID=<thread-uuid>
        curl -sS -H "Authorization: Bearer $TOKEN" \\
          "$BASE/v1/threads/$SID/messages?q=paste&role=user&limit=10" | jq

        # 3. Bulk-attach the matching event ids to an existing ticket
        curl -sS -X POST "$BASE/v1/tickets/BUG-a4f2/events/bulk" \\
          -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \\
          -d '{"sessionId":"'$SID'","eventIds":["<eid1>","<eid2>","<eid3>"]}'

        # 4. Or list what's already linked
        curl -sS -H "Authorization: Bearer $TOKEN" "$BASE/v1/tickets/BUG-a4f2/events" | jq
        ```

        ### Generate a ticket from a multi-message selection
        ```bash
        # Preview: the server returns a heuristic draft + the prompt an agent
        # can hand to Claude to refine title/kind/description.
        curl -sS -X POST "$BASE/v1/tickets/from-messages" \\
          -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \\
          -d '{"sessionId":"'$SID'","eventIds":["<eid1>","<eid2>"],"mode":"preview"}'

        # Create: filed atomically; the selection is attached to the new ticket.
        curl -sS -X POST "$BASE/v1/tickets/from-messages" \\
          -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \\
          -d '{"sessionId":"'$SID'","eventIds":["<eid1>","<eid2>"],"mode":"create",
               "kind":"bug","title":"Composer drops paste","priority":"high","cwd":"/Users/me/repo"}'
        ```

        ### WebSocket commands
        ```js
        const ws = new WebSocket("ws://127.0.0.1:\(port)/v1/ws?token=" + TOKEN);
        ws.onopen = () => ws.send(JSON.stringify({
          type:"create", ref:"r1",
          ticket:{kind:"bug", title:"X", priority:"high", cwd:"/path"}
        }));
        ws.onmessage = e => console.log(JSON.parse(e.data));
        ```

        ## Failure modes
        - 401 → token file is stale; restart app to regenerate, or re-read `\(tokenURL.path)`.
        - 404 on shortId → resolver is case-insensitive; verify the kind prefix.
        - "Address already in use" → an old ClaudeElite process holds the port.
          `killall ClaudeElite && open /Applications/ClaudeElite.app`.
        - Connection refused → app not running; offer to launch it.
        """
    }

    // MARK: - Helpers

    @MainActor
    private func resolveTicket(_ key: String) -> TicketStore.Ticket? {
        let k = key.removingPercentEncoding ?? key
        if let id = UUID(uuidString: k) {
            return TicketStore.shared.ticket(id: id)
        }
        return TicketStore.shared.tickets.first {
            $0.shortId.caseInsensitiveCompare(k) == .orderedSame
        }
    }

    @MainActor
    private func defaultProjectId() -> UUID {
        if let p = ProjectStore.shared.projects.first(where: { $0.name == "Claude API" }) {
            return p.id
        }
        let project = ProjectStore.shared.createProject(
            name: "Claude API", colorHex: "6BA3E0", isImplicit: false
        )
        return project.id
    }

    /// Create a brand-new project folder on disk (under the configured base
    /// directory), register it as a project, and start a session in it —
    /// optionally sending a first message. Used by the iOS "start a new
    /// project" Siri intent.
    @MainActor
    private func newProjectSession(from json: [String: Any]) throws -> [String: Any] {
        let rawName = (json["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawName.isEmpty else { throw APIError.badRequest("name required") }

        // Folder-safe version of the spoken name (spaces are fine on macOS;
        // just strip path separators and leading dots).
        let folderName = rawName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !folderName.isEmpty else { throw APIError.badRequest("invalid name") }

        // Base directory: caller override, else a user-configurable default.
        let baseRaw = (json["base"] as? String)?.trimmingCharacters(in: .whitespaces)
        let baseDefault = UserDefaults.standard.string(forKey: "remote.newProjectBaseDir")
            ?? "~/Documents/ClaudeElite Projects"
        let base = ((baseRaw?.isEmpty == false ? baseRaw! : baseDefault) as NSString)
            .expandingTildeInPath
        let folder = (base as NSString).appendingPathComponent(folderName)

        do {
            try FileManager.default.createDirectory(atPath: folder,
                                                    withIntermediateDirectories: true)
        } catch {
            throw APIError.badRequest("could not create folder: \(error.localizedDescription)")
        }

        // Register (or reuse) the project for that folder. A freshly-created
        // one comes back implicit + path-derived; promote it to the spoken name.
        let wasExisting = ProjectStore.shared.projectForCwd(folder) != nil
        let pid = ProjectStore.shared.ensureProjectForCwd(folder)
        if !wasExisting { ProjectStore.shared.renameProject(pid, to: rawName) }

        let prompt = json["prompt"] as? String
        let sid = RemoteComposerBridge.shared.createSession(cwd: folder, prompt: prompt)
        let projectName = ProjectStore.shared.project(for: pid)?.name ?? rawName
        return ["ok": true, "sessionId": sid.uuidString, "workingDir": folder,
                "projectId": pid.uuidString, "projectName": projectName,
                "created": !wasExisting]
    }

    private func projectJSON(_ p: ProjectStore.Project) -> [String: Any] {
        [
            "id": p.id.uuidString, "name": p.name,
            "colorHex": p.colorHex, "isImplicit": p.isImplicit,
            "iconPath": "/v1/projects/\(p.id.uuidString)/icon",
            "directories": (ProjectStore.shared.directories[p.id] ?? []).map {
                ["path": $0.path, "isPrimary": $0.isPrimary]
            }
        ]
    }

    /// Raw PNG bytes for a project's folder icon — the same rendered icon the
    /// Mac sidebar caches. Falls back to resolving the primary directory's
    /// Finder icon on the fly if the project hasn't cached one yet.
    @MainActor
    private func projectIconPNG(_ idStr: String) -> Data? {
        guard let id = UUID(uuidString: idStr),
              let p = ProjectStore.shared.project(for: id) else { return nil }
        if let path = p.iconPath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            return data
        }
        if let dir = ProjectStore.shared.primaryDirectory(for: id)?.path {
            return IconResolver.resolve(cwd: dir)?.data
        }
        return nil
    }

    private func ticketJSON(_ t: TicketStore.Ticket) -> [String: Any] {
        var obj: [String: Any] = [
            "id": t.id.uuidString,
            "shortId": t.shortId,
            "projectId": t.projectId.uuidString,
            "kind": t.kind.rawValue,
            "kindLabel": t.kind.label,
            "title": t.title,
            "description": t.description,
            "status": t.status.rawValue,
            "statusLabel": t.status.label,
            "priority": t.priority.rawValue,
            "createdAt": t.createdAt.timeIntervalSince1970,
            "updatedAt": t.updatedAt.timeIntervalSince1970
        ]
        if let c = t.closedAt { obj["closedAt"] = c.timeIntervalSince1970 }
        return obj
    }

    private func parseJSON(_ data: Data) throws -> [String: Any] {
        if data.isEmpty { return [:] }
        guard let any = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = any as? [String: Any] else {
            throw APIError.badRequest("body must be a JSON object")
        }
        return dict
    }

    /// Resolve a `db` query param (a bare filename like "sessions.sqlite") to a
    /// full path, but ONLY if it's a real database in the app support dir — so a
    /// client can't traverse to arbitrary files.
    private func resolveDBPath(_ name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        return DatabaseInspector.databases().first { $0.name == name }?.path
    }

    private func splitQuery(_ target: String) -> (String, [String: String]) {
        guard let q = target.firstIndex(of: "?") else { return (target, [:]) }
        let path = String(target[..<q])
        let queryString = String(target[target.index(after: q)...])
        var dict: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 {
                let key = kv[0].removingPercentEncoding ?? kv[0]
                let val = kv[1].removingPercentEncoding ?? kv[1]
                dict[key] = val
            } else if kv.count == 1 {
                dict[kv[0]] = ""
            }
        }
        return (path, dict)
    }

    private func parseSet(_ s: String?) -> Set<String>? {
        guard let s, !s.isEmpty else { return nil }
        return Set(s.split(separator: ",").map { String($0) })
    }

    private func parseSetFromJSON(_ value: Any?) -> Set<String>? {
        if let arr = value as? [String], !arr.isEmpty { return Set(arr) }
        if let s = value as? String, !s.isEmpty {
            return Set(s.split(separator: ",").map(String.init))
        }
        return nil
    }

    // MARK: - Response writers

    private func send(_ conn: NWConnection, status: Int, json: [String: Any]) {
        let data = (try? JSONSerialization.data(
            withJSONObject: json, options: [.sortedKeys]
        )) ?? Data()
        send(conn, status: status, body: data, contentType: "application/json")
    }

    private func send(_ conn: NWConnection, status: Int, body: String) {
        send(conn, status: status, body: Data(body.utf8),
             contentType: "text/plain; charset=utf-8")
    }

    private func send(_ conn: NWConnection, status: Int, body: Data, contentType: String) {
        let reason: String = {
            switch status {
            case 200: return "OK"
            case 201: return "Created"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 404: return "Not Found"
            case 500: return "Internal Server Error"
            default:  return "Status"
            }
        }()
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
