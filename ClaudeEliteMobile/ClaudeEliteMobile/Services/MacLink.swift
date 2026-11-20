import Foundation
import SwiftUI

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
}

enum MacLinkError: LocalizedError {
    case notPaired
    case badURL
    case http(Int)
    case decode

    var errorDescription: String? {
        switch self {
        case .notPaired: return "Not paired with a Mac yet."
        case .badURL: return "Invalid server address."
        case .http(let code): return "Server returned HTTP \(code)."
        case .decode: return "Could not read server response."
        }
    }
}

@MainActor
@Observable
final class MacLink {
    private(set) var credentials: MacCredentials?
    var status: ConnectionStatus = .disconnected
    var lastError: String?
    /// True when the last thread/transcript load came from the on-device
    /// ConversationCache because the Mac was unreachable.
    var showingCached = false
    /// Progress of the background "cache every transcript" sync, nil when idle.
    var cacheSync: (done: Int, total: Int)?
    private var cacheSyncTask: Task<Void, Never>?

    let browser = BonjourBrowser()

    private let session: URLSession
    private var healthTask: Task<Void, Never>?

    var isPaired: Bool { credentials != nil }
    var macName: String { credentials?.name ?? "ClaudeElite Mac" }
    var hostDisplay: String {
        guard let c = credentials else { return "—" }
        return "\(c.host):\(c.port)"
    }

    init() {
        let cfg = URLSessionConfiguration.default
        // A first transcript load pulls a few hundred full messages — a
        // multi-megabyte body that a weak Wi-Fi link can easily need more
        // than a handful of seconds for. 12s here surfaced as a constant
        // "The request timed out" when opening a long chat.
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg, delegate: LocalTLSDelegate(), delegateQueue: nil)
        self.credentials = Keychain.load()

        // Zero-touch pairing: if launched with CEL_HOST/CEL_TOKEN env vars
        // (devicectl `-e`) or -celHost/-celToken launch args (NSUserDefaults
        // argument domain, simctl), pair immediately so the app opens already
        // connected — no QR scan needed.
        let env = ProcessInfo.processInfo.environment
        let d = UserDefaults.standard
        let injHost = env["CEL_HOST"] ?? d.string(forKey: "celHost")
        let injToken = env["CEL_TOKEN"] ?? d.string(forKey: "celToken")
        if let injHost, !injHost.isEmpty, let injToken, !injToken.isEmpty {
            // Injected creds are AUTHORITATIVE — overwrite whatever is stored.
            // This repairs a stale/bad host (e.g. a link-local IPv6 the browser
            // once wrote) on the next launch, not just first-run pairing.
            let portStr = env["CEL_PORT"] ?? ""
            let port = Int(portStr) ?? d.integer(forKey: "celPort")
            let name = env["CEL_NAME"] ?? d.string(forKey: "celName") ?? "ClaudeElite Mac"
            let creds = MacCredentials(host: injHost, port: port == 0 ? 47821 : port,
                                       token: injToken, name: name)
            self.credentials = creds
            Keychain.save(creds)
        } else if let c = self.credentials, (c.host.isEmpty || c.host.contains(":")) {
            // Stored host is unusable (empty or bare IPv6) and we have no
            // injection to repair it — drop it so the UI shows pairing rather
            // than a permanently-broken "Connecting".
            self.credentials = nil
            Keychain.clear()
        }

        // Keep the host IP fresh as the Mac's address changes on the LAN.
        browser.onResolve = { [weak self] dev in
            self?.reconcile(with: dev)
        }

        // Receive the APNs device token from the AppDelegate and push it to the
        // Mac (retried whenever we (re)connect).
        pushToken = PushInbox.deviceToken
        PushInbox.onToken = { [weak self] tok in
            self?.pushToken = tok
            Task { await self?.registerPushIfPossible() }
        }

        // The Mac announces its public (WAN) endpoint via APNs; apply it so we
        // can reach the Mac over cellular and self-heal when its IP rotates.
        PushInbox.onRemoteEndpoint = { [weak self] host, port in
            self?.applyRemoteEndpoint(host: host, port: port)
        }
    }

    private var pushToken: String?
    private var lastRegisteredToken: String?
    /// Consecutive failed health polls — drives the periodic Bonjour re-resolve.
    private var healthFailures = 0
    /// One-shot gate so the external-probe diagnostic only runs once per app launch.
    private var loggedExternalProbe = false
    /// The base URL that last answered a health check — LAN when home, WAN when
    /// away. Requests use this; the health poll re-resolves it each tick.
    private var activeBase: URL?

    // MARK: Live focus (cross-device view sync)
    /// The thread this device currently has open on screen. Used to ignore focus
    /// echoes of our own view and to decide whether an incoming focus is a no-op.
    var currentOpenThreadId: String?
    /// True while the user is actively typing a draft in the open thread — a
    /// Mac-driven focus change shows a "tap to follow" pill instead of yanking
    /// them away (soft follow), so an in-progress message isn't lost.
    var composerBusy = false
    /// A Mac-initiated focus we're holding because the user is mid-draft; drives
    /// the follow pill. Tapping it calls `applyFollow`.
    var pendingFollow: FollowTarget?
    /// When true, this device auto-follows the Mac's focus so both always land on
    /// the same thread. When false (the default) an incoming Mac focus shows a
    /// tap-to-follow pill instead — the phone and Mac can sit on different threads
    /// without the phone getting yanked away. Persisted across launches.
    var linkMode: Bool = UserDefaults.standard.bool(forKey: "macLinkFollowMode") {
        didSet { UserDefaults.standard.set(linkMode, forKey: "macLinkFollowMode") }
    }

    struct FollowTarget: Identifiable, Equatable {
        let thread: ThreadSummary
        var id: String { thread.id }
        static func == (l: FollowTarget, r: FollowTarget) -> Bool { l.thread.id == r.thread.id }
    }

    private var wsTask: URLSessionWebSocketTask?
    private var wsLoop: Task<Void, Never>?

    /// Store a WAN endpoint pushed by the Mac. Triggers an immediate reconnect
    /// attempt if we're currently offline (e.g. the IP changed while away).
    func applyRemoteEndpoint(host: String, port: Int) {
        guard var c = credentials else { return }
        guard c.remoteHost != host || c.remotePort != port else { return }
        c.remoteHost = host
        c.remotePort = port
        credentials = c
        Keychain.save(c)
        NSLog("CEL_DIAG remote endpoint updated -> \(host):\(port)")
        if status != .connected {
            Task { [weak self] in await self?.pollHealthOnce() }
        }
    }

    /// Forward the APNs device token to the Mac so it can push new-message
    /// alerts. Idempotent; safe to call on every reconnect.
    func registerPushIfPossible() async {
        guard isPaired, status == .connected,
              let tok = pushToken, tok != lastRegisteredToken else { return }
        do {
            let body = try JSONSerialization.data(withJSONObject:
                ["token": tok, "sound": NotificationSoundPrefs.wireValue])
            try await send(try makeRequest("/v1/push/register", method: "POST", body: body))
            lastRegisteredToken = tok
            NSLog("CEL_DIAG push token registered with Mac")
        } catch {
            NSLog("CEL_DIAG push register failed: \(error.localizedDescription)")
        }
    }

    /// Push the current notification-sound preference to the Mac so it can set
    /// (or omit) the `sound` on new-reply pushes. Safe to call anytime the user
    /// changes the setting; no-ops until we have a token and a connection.
    func syncNotificationSound() async {
        guard isPaired, status == .connected, let tok = pushToken else { return }
        do {
            let body = try JSONSerialization.data(withJSONObject:
                ["token": tok, "sound": NotificationSoundPrefs.wireValue])
            try await send(try makeRequest("/v1/push/register", method: "POST", body: body))
            NSLog("CEL_DIAG notif sound synced (\(NotificationSoundPrefs.wireValue))")
        } catch {
            NSLog("CEL_DIAG notif sound sync failed: \(error.localizedDescription)")
        }
    }

    // MARK: Pairing lifecycle

    func pair(with creds: MacCredentials) {
        credentials = creds
        Keychain.save(creds)
        startHealthPoll()
    }

    func unpair() {
        healthTask?.cancel()
        healthTask = nil
        credentials = nil
        status = .disconnected
        Keychain.clear()
    }

    func beginSession() {
        guard isPaired else { return }
        PeerBridge.shared.start(serviceName: macName)
        browser.start()
        startHealthPoll()
    }

    /// Called every time the app returns to the foreground. iOS suspends the
    /// health-poll loop (and drops LAN sockets) while backgrounded, so we
    /// re-kick Bonjour discovery and poll immediately rather than waiting out
    /// the next sleep — this is what flips a stale "Disconnected" back to live.
    func onForeground() {
        guard isPaired else { return }
        status = .connecting
        PeerBridge.shared.start(serviceName: macName)
        browser.start()
        Task { [weak self] in await self?.pollHealthOnce() }
        startHealthPoll()
    }

    private func reconcile(with dev: DiscoveredDevice) {
        // The advertised Bonjour name is what the peer-to-peer relay dials —
        // more reliable than the paired display name.
        if credentials != nil { PeerBridge.shared.start(serviceName: dev.name) }
        guard var creds = credentials, dev.resolved, let host = dev.host, !host.isEmpty else { return }
        // Only ever accept a routable IPv4 from Bonjour. Never downgrade a
        // working IPv4 to a link-local IPv6 (that was the "Disconnected" bug).
        guard !host.contains(":"), !host.hasPrefix("fe80") else { return }
        if host == creds.host {
            if let p = dev.port, p != creds.port { creds.port = p; credentials = creds; Keychain.save(creds) }
            return
        }
        NSLog("CEL_DIAG bonjour host change %@ -> %@", creds.host, host)
        creds.host = host
        if let port = dev.port { creds.port = port }
        credentials = creds
        Keychain.save(creds)
        // The old LAN URL is dead — drop it so the next poll doesn't burn its
        // timeout on the stale address before trying the newly-resolved one.
        if let active = activeBase, active.host == nil || active.host != host {
            activeBase = nil
        }
        Task { [weak self] in await self?.pollHealthOnce() }
    }

    // MARK: Health poll

    func startHealthPoll() {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollHealthOnce()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func pollHealthOnce() async {
        guard isPaired, let creds = credentials else { status = .disconnected; return }
        if status == .disconnected { status = .connecting }

        // One-shot diagnostic: in parallel, probe a known-good external HTTPS
        // endpoint. If this works while the LAN probe fails with -1004, iOS has
        // silently denied Local Network permission even though Settings shows it
        // granted. Logs once per app launch.
        if !loggedExternalProbe {
            loggedExternalProbe = true
            Task { [weak self] in await self?.logExternalProbe() }
        }

        // Prefer whatever last worked (avoids flapping), then LAN, then WAN.
        var candidates: [URL] = []
        if let a = activeBase { candidates.append(a) }
        if let lan = creds.baseURL { candidates.append(lan) }
        if let wan = creds.remoteBaseURL { candidates.append(wan) }
        if let p2p = PeerBridge.shared.baseURL { candidates.append(p2p) }
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0.absoluteString).inserted }

        for base in candidates {
            if await healthOK(base: base) {
                let wasConnected = status == .connected
                activeBase = base
                status = .connected
                lastError = nil
                healthFailures = 0
                if !wasConnected { await registerPushIfPossible() }
                ensureFocusSocket()
                // Back on the home LAN: refresh the offline copy of every
                // transcript (incremental — only threads that changed).
                if !wasConnected, base.absoluteString == creds.baseURL?.absoluteString {
                    syncConversationCache()
                }
                return
            }
        }
        teardownFocusSocket()
        status = .disconnected
        lastError = "Mac unreachable (tried \(candidates.count) endpoint\(candidates.count == 1 ? "" : "s"))"
        // Nothing answered. The stored host is very likely stale (the Mac's
        // DHCP lease rotated), and Bonjour caches its resolution for the life
        // of the process — so kick a full re-resolve rather than replaying the
        // dead address forever. Every 5th failure ≈ every 15s at a 3s poll.
        healthFailures += 1
        if healthFailures % 5 == 1 { browser.forceRefresh() }
        let envHas = ProcessInfo.processInfo.environment["CEL_HOST"] ?? "NO_ENV"
        NSLog("CEL_DIAG health FAIL lan=[\(creds.baseURL?.absoluteString ?? "nil")] wan=[\(creds.remoteBaseURL?.absoluteString ?? "nil")] envHost=\(envHas)")
    }

    /// One-shot diagnostic: external internet + the LAN gateway. If external
    /// works but LAN gateway ALSO fails → iOS is silently denying Local Network
    /// permission (toggle lies). If gateway works but Mac doesn't → AP isolation
    /// on the Wi-Fi router. Logs once per launch.
    private func logExternalProbe() async {
        async let ext: ()    = diagProbe(url: "https://captive.apple.com/hotspot-detect.html", label: "external")
        let paired = credentials?.baseURL.map { $0.appendingPathComponent("v1/health").absoluteString } ?? ""
        async let mac: ()    = diagProbe(url: paired, label: "paired mac")
        _ = await (ext, mac)
    }
    private func diagProbe(url: String, label: String) async {
        guard let u = URL(string: url) else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                NSLog("CEL_DIAG probe %@ -> HTTP %d", label, http.statusCode)
            }
        } catch {
            let ns = error as NSError
            NSLog("CEL_DIAG probe %@ -> ERR code=%d %@", label, ns.code, ns.localizedDescription)
        }
    }

    /// Unauthenticated reachability probe against a specific base URL.
    private func healthOK(base: URL) async -> Bool {
        guard let url = URL(string: "/v1/health", relativeTo: base) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse { return (200...299).contains(http.statusCode) }
            return false
        } catch {
            let ns = error as NSError
            NSLog("CEL_DIAG health probe %@ -> ERR domain=%@ code=%d desc=%@",
                  base.absoluteString, ns.domain, ns.code, ns.localizedDescription)
            return false
        }
    }

    // MARK: Requests

    private func makeRequest(_ path: String, method: String = "GET", body: Data? = nil, auth: Bool = true) throws -> URLRequest {
        guard let creds = credentials, let base = activeBase ?? creds.baseURL else { throw MacLinkError.notPaired }
        guard let url = URL(string: path, relativeTo: base) else { throw MacLinkError.badURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if auth {
            req.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return req
    }

    /// Extract path+query from a URL so we can re-attach it to a different base.
    private func pathAndQuery(of url: URL) -> String {
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            return comps.path + (comps.query.map { "?\($0)" } ?? "")
        }
        return url.path
    }

    /// Candidate base URLs to try for a request, in order: whatever last worked,
    /// then LAN, then WAN. Deduplicated.
    private func candidateBases() -> [URL] {
        guard let creds = credentials else { return [] }
        var out: [URL] = []
        if let a = activeBase { out.append(a) }
        if let lan = creds.baseURL { out.append(lan) }
        if let wan = creds.remoteBaseURL { out.append(wan) }
        if let p2p = PeerBridge.shared.baseURL { out.append(p2p) }
        var seen = Set<String>()
        return out.filter { seen.insert($0.absoluteString).inserted }
    }

    /// True for errors that mean the connection didn't reach a healthy server —
    /// safe to retry against a different base. HTTP errors (server answered) are
    /// NOT in here: those get raised to the caller as-is.
    private func isConnectionFailure(_ error: Error) -> Bool {
        let e = error as NSError
        guard e.domain == NSURLErrorDomain else { return false }
        switch e.code {
        case NSURLErrorTimedOut,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorSecureConnectionFailed:
            return true
        default:
            return false
        }
    }

    @discardableResult
    private func send(_ req: URLRequest) async throws -> Data {
        // If we've never confirmed a working base, converge one BEFORE firing
        // the request. Otherwise a stale creds.baseURL (Mac's DHCP lease
        // rotated while the phone slept) makes the first chat load burn a full
        // request timeout before any recovery kicks in. The health poll uses
        // short per-candidate timeouts, so this is cheap when things work.
        if activeBase == nil { await pollHealthOnce() }

        guard let originalURL = req.url else { throw MacLinkError.badURL }
        let path = pathAndQuery(of: originalURL)
        var bases = candidateBases()
        if bases.isEmpty { bases = [originalURL.baseURL ?? originalURL] }

        var sendErr: Error = MacLinkError.notPaired
        for base in bases {
            var attempt = req
            if let rebuilt = URL(string: path, relativeTo: base) {
                attempt.url = rebuilt
            }
            do {
                let (data, resp) = try await session.data(for: attempt)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    // Server answered — real HTTP error; don't try other bases.
                    throw MacLinkError.http(http.statusCode)
                }
                // This base worked. Lock it in so later calls skip the retry.
                if activeBase?.absoluteString != base.absoluteString {
                    activeBase = base
                    status = .connected
                    lastError = nil
                }
                return data
            } catch let MacLinkError.http(code) {
                throw MacLinkError.http(code)
            } catch {
                sendErr = error
                if isConnectionFailure(error) {
                    continue   // try the next candidate base
                }
                throw error
            }
        }

        // Every base failed to connect. Kick a health re-resolve (non-blocking)
        // so the next call isn't blind, and surface the last error.
        Task { [weak self] in await self?.pollHealthOnce() }
        throw sendErr
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw MacLinkError.decode }
    }

    // MARK: Live focus socket

    /// Open the focus WebSocket if one isn't already running. Called each time
    /// the health poll confirms we're connected; the receive loop clears itself
    /// on drop so the next poll re-establishes it.
    private func ensureFocusSocket() {
        guard wsLoop == nil else { return }
        guard let creds = credentials, let base = activeBase ?? creds.baseURL,
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        comps.scheme = (base.scheme == "https") ? "wss" : "ws"
        comps.path = "/v1/ws"
        comps.queryItems = [URLQueryItem(name: "token", value: creds.token)]
        guard let url = comps.url else { return }
        let task = session.webSocketTask(with: url)
        wsTask = task
        task.resume()
        wsLoop = Task { [weak self] in await self?.receiveFocusLoop(task) }
    }

    private func teardownFocusSocket() {
        wsLoop?.cancel()
        wsLoop = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
    }

    private func receiveFocusLoop(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                switch msg {
                case .string(let s): handleWSText(s)
                case .data(let d): if let s = String(data: d, encoding: .utf8) { handleWSText(s) }
                @unknown default: break
                }
            } catch {
                break   // socket dropped; the health poll reconnects
            }
        }
        // Whoever ends the loop clears the handle so ensureFocusSocket() can
        // spin up a fresh one on the next connected poll.
        if wsTask === task { wsTask = nil }
        wsLoop = nil
    }

    private func handleWSText(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["type"] as? String) == "focus",
              let focus = obj["focus"] as? [String: Any] else { return }
        handleIncomingFocus(focus)
    }

    /// The Mac (or another device) changed the shared focus. Mirror it: open the
    /// same thread — unless we're already on it, or the user is mid-draft (then
    /// stage a follow pill instead of interrupting them).
    private func handleIncomingFocus(_ f: [String: Any]) {
        guard let sid = f["sessionId"] as? String, !sid.isEmpty else { return }
        if sid == currentOpenThreadId { return }   // already showing it (covers echoes)
        let projectId = (f["projectId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        Task { [weak self] in
            guard let self else { return }
            let thread = await self.resolveThread(sessionId: sid, projectId: projectId)
            // Re-check: the user may have navigated to it themselves in the gap.
            guard thread.id != self.currentOpenThreadId else { return }
            // Independent by default: an incoming Mac focus stages a tap-to-follow
            // pill so the phone keeps its own thread. Only auto-navigate when the
            // user has explicitly linked the devices — and even then never over an
            // in-progress draft (that still gets the pill).
            if self.linkMode && !self.composerBusy {
                self.applyFollow(thread)
            } else {
                self.pendingFollow = FollowTarget(thread: thread)
            }
        }
    }

    /// Navigate this device to a followed thread and clear any pending pill.
    func applyFollow(_ thread: ThreadSummary) {
        pendingFollow = nil
        currentOpenThreadId = thread.id
        IntentRouter.shared.openSession(thread: thread)
    }

    /// Resolve a session id to a full `ThreadSummary` (for its title/project),
    /// falling back to a minimal stub if the thread list can't be fetched.
    private func resolveThread(sessionId: String, projectId: String?) async -> ThreadSummary {
        if let fresh = try? await fetchThreads(limit: 5000, query: ""),
           let match = fresh.first(where: { $0.id == sessionId }) {
            return match
        }
        return ThreadSummary(id: sessionId, title: nil, workingDir: nil,
                             updatedAt: Date().timeIntervalSince1970, totalCost: 0,
                             projectId: projectId, createdAt: Date().timeIntervalSince1970)
    }

    /// Tell the Mac this device just opened a thread, so the Mac (and any other
    /// companion) follows along. Identical targets are a no-op on the Mac, so
    /// this is safe to call unconditionally on thread open.
    func reportFocus(sessionId: String, projectId: String?) async {
        guard isPaired, status == .connected else { return }
        var payload: [String: Any] = ["sessionId": sessionId, "source": "remote"]
        if let projectId { payload["projectId"] = projectId }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        _ = try? await send(try makeRequest("/v1/focus", method: "POST", body: body))
    }

    /// Decode off the main actor. The transcript poll pulls `full=1` for up to
    /// 500 messages every ~1.4s while streaming; decoding a multi-MB payload on
    /// the MainActor stalls the UI (the thread appears frozen even though polls
    /// keep succeeding). Hop to a background task for the parse.
    nonisolated private func decodeOffMain<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            do { return try JSONDecoder().decode(T.self, from: data) }
            catch { throw MacLinkError.decode }
        }.value
    }

    // MARK: Endpoints

    /// Validate connectivity against a candidate base URL + token (used during pairing). No-throw boolean.
    func validate(host: String, port: Int) async -> Bool {
        guard let base = URL(string: "http://\(host):\(port)"),
              let url = URL(string: "/v1/health", relativeTo: base) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse { return (200...299).contains(http.statusCode) }
            return false
        } catch {
            return false
        }
    }

    func checkHealth() async throws {
        let req = try makeRequest("/v1/health", auth: false)
        try await send(req)
    }

    func fetchThreads(limit: Int = 100, query: String = "") async throws -> [ThreadSummary] {
        let cache = ConversationCache.shared
        var path = "/v1/threads?limit=\(limit)"
        if !query.isEmpty, let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&q=\(enc)"
        }
        do {
            let data = try await send(try makeRequest(path))
            let threads = try decode(ThreadsResponse.self, from: data).threads
            showingCached = false
            if query.isEmpty { await cache.saveThreads(threads, complete: threads.count < limit) }
            return threads
        } catch {
            if case MacLinkError.http = error { throw error }
            let cached = await cache.cachedThreads(query: query, limit: limit)
            if cached.isEmpty { throw error }
            showingCached = true
            return cached
        }
    }

    func fetchMessages(sessionId: String, limit: Int = 400, offset: Int = 0, role: String = "", snippet: Int = 4000, full: Bool = true, until: Double? = nil, since: Double? = nil, cacheWrite: Bool = true) async throws -> MessagesResponse {
        let id = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var path = "/v1/threads/\(id)/messages?limit=\(limit)&offset=\(offset)"
        if full { path += "&full=1" } else { path += "&snippet=\(snippet)" }
        if !role.isEmpty { path += "&role=\(role)" }
        // Backwards-paging cursor: return the newest `limit` events at or before
        // this timestamp, so "load earlier" walks toward the start of the thread
        // without an offset that would skew as new events land at the tail.
        if let until { path += "&until=\(until)" }
        // Forward-paging cursor: only events at or after this timestamp. Live
        // polls use it so a steady-state refresh is a few hundred bytes instead
        // of re-downloading the whole visible window every 1.4s.
        if let since { path += "&since=\(since)" }
        let cache = ConversationCache.shared
        do {
            let data = try await send(try makeRequest(path))
            let resp = try await decodeOffMain(MessagesResponse.self, from: data)
            showingCached = false
            if cacheWrite && full && role.isEmpty { Task { await cache.merge(resp) } }
            return resp
        } catch {
            if case MacLinkError.http = error { throw error }
            guard offset == 0, role.isEmpty,
                  let cached = await cache.window(sessionId, limit: limit, until: until, since: since) else { throw error }
            showingCached = true
            return cached
        }
    }

    // MARK: Offline conversation cache

    /// Pull every thread's full transcript into ConversationCache so History
    /// stays readable off Wi-Fi. Incremental: a thread is only re-fetched when
    /// its `updatedAt` moved, and then only the tail since the last cached
    /// event. Newest threads first, a few in flight at a time.
    func syncConversationCache() {
        guard cacheSyncTask == nil else { return }
        cacheSyncTask = Task { [weak self] in
            await self?.runCacheSync()
            self?.cacheSync = nil
            self?.cacheSyncTask = nil
        }
    }

    private func runCacheSync() async {
        let cache = ConversationCache.shared
        guard let threads = try? await fetchThreads(limit: 100_000), !showingCached else { return }
        if let projects = try? await fetchProjects() { await cache.saveProjects(projects) }
        var pending: [ThreadSummary] = []
        for t in threads where await cache.needsSync(t) { pending.append(t) }
        guard !pending.isEmpty else { return }
        cacheSync = (0, pending.count)
        NSLog("CEL_DIAG cache sync: \(pending.count) of \(threads.count) threads to fetch")
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            func addNext() {
                guard next < pending.count else { return }
                let t = pending[next]; next += 1
                group.addTask { [weak self] in await self?.syncTranscript(t) }
            }
            for _ in 0..<4 { addNext() }
            while await group.next() != nil {
                if let s = cacheSync { cacheSync = (s.done + 1, s.total) }
                if status != .connected { group.cancelAll(); return }
                addNext()
            }
        }
    }

    private func syncTranscript(_ t: ThreadSummary) async {
        let cache = ConversationCache.shared
        let page = 500
        do {
            // Already cached: grab just the tail. If the tail overflows a page,
            // fall through to the full backwards walk.
            if let last = await cache.lastTimestamp(t.id) {
                let r = try await fetchMessages(sessionId: t.id, limit: page, since: last, cacheWrite: false)
                guard !showingCached else { return }
                await cache.merge(r)
                if r.messages.count < page {
                    await cache.markSynced(t.id, updatedAt: t.updatedAt)
                    return
                }
            }
            var until: Double? = nil
            var count = -1
            while !Task.isCancelled {
                let r = try await fetchMessages(sessionId: t.id, limit: page, until: until, cacheWrite: false)
                guard !showingCached else { return }
                let merged = await cache.merge(r)
                // A short page means we reached the start; no growth means a
                // run of identical timestamps at the seam — stop either way.
                if r.messages.count < page || merged == count { break }
                count = merged
                until = r.messages.first?.timestamp
            }
            if !Task.isCancelled { await cache.markSynced(t.id, updatedAt: t.updatedAt) }
        } catch {
            NSLog("CEL_DIAG cache sync failed for \(t.id): \(error.localizedDescription)")
        }
    }

    // MARK: Context Sources — synced email index (mirrors the Mac tab over /v1/emails)

    func fetchEmails(query: String = "", limit: Int = 200) async throws -> EmailsResponse {
        var path = "/v1/emails?limit=\(limit)"
        if !query.isEmpty, let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&q=\(enc)"
        }
        let data = try await send(try makeRequest(path))
        return try decode(EmailsResponse.self, from: data)
    }

    func syncEmails() async throws {
        _ = try await send(try makeRequest("/v1/emails/sync", method: "POST", body: Data("{}".utf8)))
    }

    // MARK: Database viewer (mirrors the Mac Database pane over /v1/db/*)

    func fetchDatabases() async throws -> [DBDatabase] {
        let data = try await send(try makeRequest("/v1/db/databases"))
        return try decode(DBDatabasesResponse.self, from: data).databases
    }

    func fetchDBTables(db: String) async throws -> [DBTable] {
        let enc = db.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? db
        let data = try await send(try makeRequest("/v1/db/tables?db=\(enc)"))
        return try decode(DBTablesResponse.self, from: data).tables
    }

    func fetchDBRows(db: String, table: String, q: String = "", limit: Int = 200, offset: Int = 0) async throws -> DBRowsResponse {
        let edb = db.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? db
        let et = table.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? table
        var path = "/v1/db/rows?db=\(edb)&table=\(et)&limit=\(limit)&offset=\(offset)"
        if !q.isEmpty, let eq = q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&q=\(eq)"
        }
        let data = try await send(try makeRequest(path))
        return try decode(DBRowsResponse.self, from: data)
    }

    /// Fetch the raw bytes of a message attachment (by absolute Mac path) so the
    /// companion can render it as an inline preview. The Mac serves it from the
    /// session's attachment folder, keyed by the file's basename.
    func fetchAttachment(sessionId: String, path: String) async throws -> Data {
        let sid = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let name = (path as NSString).lastPathComponent
        let file = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return try await send(try makeRequest("/v1/threads/\(sid)/attachments/\(file)"))
    }

    /// Send a typed message (optionally with attachments) into an existing
    /// thread. The Mac revives the session, focuses it, and streams the reply.
    @discardableResult
    func sendMessage(sessionId: String, text: String, attachments: [OutgoingAttachment] = [],
                     interrupt: Bool = false) async throws -> SendResult {
        let id = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var payload: [String: Any] = ["text": text]
        if interrupt { payload["interrupt"] = true }
        if !attachments.isEmpty {
            payload["attachments"] = attachments.map {
                ["name": $0.name, "dataBase64": $0.data.base64EncodedString()]
            }
        }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/threads/\(id)/send", method: "POST", body: body))
        return (try? decode(SendResult.self, from: data)) ?? SendResult(ok: true, wasStreaming: false)
    }

    func fetchProjects() async throws -> [ProjectSummary] {
        let cache = ConversationCache.shared
        do {
            let data = try await send(try makeRequest("/v1/projects"))
            let projects = try decode(ProjectsResponse.self, from: data).projects
            await cache.saveProjects(projects)
            return projects
        } catch {
            if case MacLinkError.http = error { throw error }
            let cached = await cache.projects()
            if cached.isEmpty { throw error }
            return cached
        }
    }

    /// Fetch the rendered Finder folder/app icon PNG for a project. Returns the
    /// raw image bytes so the caller can build a UIImage.
    func fetchProjectIcon(id: String) async throws -> Data {
        let pid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await send(try makeRequest("/v1/projects/\(pid)/icon"))
    }

    /// Start a brand-new chat session on the Mac. Pass a project id (uses its
    /// primary directory) or an explicit cwd path. The Mac opens the session,
    /// focuses it on-screen, and makes it the voice-dictation target.
    @discardableResult
    func createSession(cwd: String? = nil, projectId: String? = nil,
                       prompt: String? = nil) async throws -> NewSessionResponse {
        var payload: [String: String] = [:]
        if let cwd, !cwd.isEmpty { payload["cwd"] = cwd }
        if let projectId, !projectId.isEmpty { payload["project_id"] = projectId }
        if let prompt, !prompt.isEmpty { payload["prompt"] = prompt }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/session/new", method: "POST", body: body))
        return try decode(NewSessionResponse.self, from: data)
    }

    func voiceActive() async throws -> VoiceActive {
        let data = try await send(try makeRequest("/v1/voice/active"))
        return try decode(VoiceActive.self, from: data)
    }

    /// Manually choose which Mac thread voice dictation lands in. The Mac
    /// brings that thread on-screen and makes it the active composer, then
    /// returns the resulting active state.
    @discardableResult
    func voiceTarget(sessionId: String) async throws -> VoiceActive {
        let body = try JSONSerialization.data(withJSONObject: ["sessionId": sessionId], options: [])
        let data = try await send(try makeRequest("/v1/voice/target", method: "POST", body: body))
        return try decode(VoiceActive.self, from: data)
    }

    private func voicePost(_ path: String, payload: [String: String] = [:]) async throws {
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        try await send(try makeRequest(path, method: "POST", body: body))
    }

    func voiceBegin() async throws { try await voicePost("/v1/voice/begin") }
    func voicePartial(_ text: String) async throws { try await voicePost("/v1/voice/partial", payload: ["text": text]) }
    func voiceFinal(_ text: String) async throws { try await voicePost("/v1/voice/final", payload: ["text": text]) }
    func voiceCancel() async throws { try await voicePost("/v1/voice/cancel") }

    /// Submit the dictated message on the Mac. If Claude is mid-turn the Mac
    /// queues it (default) so it doesn't interrupt; pass `interrupt: true` to
    /// stop the current turn and send now. Returns how the Mac handled it.
    @discardableResult
    func voiceSend(interrupt: Bool = false) async throws -> SendResult {
        let body = try JSONSerialization.data(withJSONObject: ["interrupt": interrupt], options: [])
        let data = try await send(try makeRequest("/v1/voice/send", method: "POST", body: body))
        return (try? decode(SendResult.self, from: data)) ?? SendResult(ok: true, wasStreaming: nil)
    }
    func voiceInsert(_ text: String) async throws { try await voicePost("/v1/voice/insert", payload: ["text": text]) }

    /// Dispatch a spoken COMMAND to the Mac (distinct from dictation). The Mac
    /// parses the phrase and performs the action (e.g. attach the most recent
    /// screenshot, open the thread with the most recent reply) and returns what
    /// it did so the phone can confirm it.
    @discardableResult
    func voiceCommand(_ text: String) async throws -> VoiceCommandOutcome {
        let body = try JSONSerialization.data(withJSONObject: ["text": text], options: [])
        let data = try await send(try makeRequest("/v1/voice/command", method: "POST", body: body))
        return (try? decode(VoiceCommandOutcome.self, from: data)) ?? VoiceCommandOutcome(ok: true)
    }

    // MARK: Shared composer draft

    /// Read the shared per-thread draft (the same one the Mac composer uses).
    func fetchDraft(sessionId: String) async throws -> DraftPayload {
        let id = sessionId.trimmingCharacters(in: .whitespaces)
        let data = try await send(try makeRequest("/v1/threads/\(id)/draft"))
        return try decode(DraftPayload.self, from: data)
    }

    /// Fetch the bytes of an image attached to the shared draft on the Mac,
    /// addressed by its absolute Mac path. The Mac only serves it when that path
    /// is actually present in the draft, so this can't read arbitrary files.
    func fetchDraftAttachment(sessionId: String, path: String) async throws -> Data {
        let id = sessionId.trimmingCharacters(in: .whitespaces)
        // Encode as a single query value — keep `/` for readability but escape
        // the characters that would break query parsing on the Mac.
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&=?# "))
        let ep = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return try await send(try makeRequest("/v1/threads/\(id)/draft-attachment?path=\(ep)"))
    }

    /// Write the shared per-thread draft. Both devices see the change.
    func putDraft(sessionId: String, text: String) async throws {
        let id = sessionId.trimmingCharacters(in: .whitespaces)
        let body = try JSONSerialization.data(withJSONObject: ["text": text], options: [])
        try await send(try makeRequest("/v1/threads/\(id)/draft", method: "POST", body: body))
    }

    /// Attach an image/file to the SHARED draft on the Mac so it appears in the
    /// Mac composer immediately (not just at send). Returns the draft's full
    /// imagePaths after the add.
    @discardableResult
    func uploadDraftAttachment(sessionId: String, name: String, data: Data) async throws -> [String] {
        let id = sessionId.trimmingCharacters(in: .whitespaces)
        let payload: [String: Any] = ["name": name, "dataBase64": data.base64EncodedString()]
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let resp = try await send(try makeRequest("/v1/threads/\(id)/draft-attachment", method: "POST", body: body))
        return (try? decode(DraftAttachmentResult.self, from: resp))?.imagePaths ?? []
    }

    /// Remove an image from the shared draft. Returns the remaining imagePaths.
    @discardableResult
    func removeDraftAttachment(sessionId: String, path: String) async throws -> [String] {
        let id = sessionId.trimmingCharacters(in: .whitespaces)
        let body = try JSONSerialization.data(withJSONObject: ["path": path], options: [])
        let resp = try await send(try makeRequest("/v1/threads/\(id)/draft-attachment/remove", method: "POST", body: body))
        return (try? decode(DraftAttachmentResult.self, from: resp))?.imagePaths ?? []
    }

    // MARK: Tickets

    /// List tickets. `status` accepts open|closed|all|raw (server default filters
    /// to open); pass kind/priority/query to narrow further.
    func fetchTickets(status: String = "all", kind: String = "", priority: String = "",
                      query: String = "", projectId: String = "", limit: Int = 200) async throws -> [Ticket] {
        var items = ["status=\(status)", "limit=\(limit)"]
        if !kind.isEmpty { items.append("kind=\(kind)") }
        if !priority.isEmpty { items.append("priority=\(priority)") }
        if !projectId.isEmpty { items.append("project_id=\(projectId)") }
        if !query.isEmpty, let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            items.append("q=\(enc)")
        }
        let data = try await send(try makeRequest("/v1/tickets?" + items.joined(separator: "&")))
        return try decode(TicketsResponse.self, from: data).tickets
    }

    /// Fetch a single ticket including its `stats` block.
    func fetchTicket(id: String) async throws -> Ticket {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await send(try makeRequest("/v1/tickets/\(tid)"))
        return try decode(Ticket.self, from: data)
    }

    @discardableResult
    func createTicket(title: String, kind: TicketKind = .task, priority: TicketPriority = .med,
                      description: String = "", projectId: String? = nil, cwd: String? = nil) async throws -> Ticket {
        var payload: [String: Any] = ["title": title, "kind": kind.rawValue, "priority": priority.rawValue]
        if !description.isEmpty { payload["description"] = description }
        if let projectId, !projectId.isEmpty { payload["project_id"] = projectId }
        if let cwd, !cwd.isEmpty { payload["cwd"] = cwd }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/tickets", method: "POST", body: body))
        return try decode(Ticket.self, from: data)
    }

    /// Patch any subset of a ticket's fields.
    @discardableResult
    func patchTicket(id: String, title: String? = nil, description: String? = nil,
                     kind: TicketKind? = nil, priority: TicketPriority? = nil,
                     status: TicketStatus? = nil) async throws -> Ticket {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        var payload: [String: Any] = [:]
        if let title { payload["title"] = title }
        if let description { payload["description"] = description }
        if let kind { payload["kind"] = kind.rawValue }
        if let priority { payload["priority"] = priority.rawValue }
        if let status { payload["status"] = status.rawValue }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/tickets/\(tid)", method: "PATCH", body: body))
        return try decode(Ticket.self, from: data)
    }

    @discardableResult
    func closeTicket(id: String) async throws -> Ticket {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await send(try makeRequest("/v1/tickets/\(tid)/close", method: "POST"))
        return try decode(Ticket.self, from: data)
    }

    @discardableResult
    func reopenTicket(id: String) async throws -> Ticket {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await send(try makeRequest("/v1/tickets/\(tid)/reopen", method: "POST"))
        return try decode(Ticket.self, from: data)
    }

    func deleteTicket(id: String) async throws {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        try await send(try makeRequest("/v1/tickets/\(tid)", method: "DELETE"))
    }

    /// The chat events linked to a ticket, hydrated with text snippets.
    func fetchTicketEvents(id: String) async throws -> [TicketEvent] {
        let tid = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await send(try makeRequest("/v1/tickets/\(tid)/events"))
        return try decode(TicketEventsResponse.self, from: data).events
    }

    // MARK: Analytics

    func fetchAnalyticsSummary(projectId: String = "") async throws -> AnalyticsSummary {
        var path = "/v1/analytics/summary"
        if !projectId.isEmpty { path += "?project_id=\(projectId)" }
        let data = try await send(try makeRequest(path))
        return try decode(AnalyticsSummary.self, from: data)
    }

    func fetchCostLeaderboard(limit: Int = 8, projectId: String = "") async throws -> [CostLeaderTicket] {
        var path = "/v1/analytics/tickets/cost-leaderboard?limit=\(limit)"
        if !projectId.isEmpty { path += "&project_id=\(projectId)" }
        let data = try await send(try makeRequest(path))
        return try decode(CostLeaderboardResponse.self, from: data).tickets
    }

    // MARK: Updates feed

    /// Fetch the changelog feed (new models, Claude Code releases, API notes).
    func fetchUpdates(source: String = "", limit: Int = 100) async throws -> UpdatesResponse {
        var path = "/v1/updates?limit=\(limit)"
        if !source.isEmpty { path += "&source=\(source)" }
        let data = try await send(try makeRequest(path))
        return try decode(UpdatesResponse.self, from: data)
    }

    /// Mark the whole feed read on the Mac (clears the unread badge on both sides).
    func markUpdatesRead() async throws {
        try await send(try makeRequest("/v1/updates/read", method: "POST"))
    }

    // MARK: Full-text search

    /// Cross-session content search. Each hit's `snippet` contains the matched
    /// run wrapped in `[[ ]]` for highlighting.
    func searchMessages(query: String, scope: String = "all", limit: Int = 60) async throws -> [SearchHit] {
        let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        var path = "/v1/search?q=\(enc)&limit=\(limit)"
        if scope != "all" { path += "&scope=\(scope)" }
        do {
            let data = try await send(try makeRequest(path))
            return try decode(SearchResponse.self, from: data).hits
        } catch {
            if case MacLinkError.http = error { throw error }
            return await ConversationCache.shared.search(query, limit: limit)
        }
    }

    // MARK: Session defaults (permission mode + tool allowlist)

    /// Read the Mac's default permission mode + tool allowlist that new sessions
    /// seed from, plus the full tool catalog with each tool's enabled state.
    func fetchDefaults() async throws -> SessionDefaults {
        let data = try await send(try makeRequest("/v1/defaults"))
        return try decode(SessionDefaults.self, from: data)
    }

    /// Patch the session defaults on the Mac and return the updated state. Any
    /// combination of fields may be supplied; the Mac keeps canonical tool order.
    @discardableResult
    private func patchDefaults(_ payload: [String: Any]) async throws -> SessionDefaults {
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/defaults", method: "POST", body: body))
        return try decode(SessionDefaults.self, from: data)
    }

    /// Flip bypass-permissions mode for new sessions (the phone's twin of the
    /// Mac's "run tools without prompting" default).
    @discardableResult
    func setBypassPermissions(_ on: Bool) async throws -> SessionDefaults {
        try await patchDefaults(["bypassPermissions": on])
    }

    /// Enable or disable a single tool for new sessions.
    @discardableResult
    func setTool(_ name: String, enabled: Bool) async throws -> SessionDefaults {
        try await patchDefaults(["tool": name, "enabled": enabled])
    }

    /// Replace the whole allowed-tools list (used by the select-all / clear-all
    /// header toggle).
    @discardableResult
    func setAllowedTools(_ names: [String]) async throws -> SessionDefaults {
        try await patchDefaults(["allowedTools": names])
    }

    // MARK: Models

    /// The model catalog the Mac quick picker shows: Claude models grouped by
    /// family plus the guest-agent registry.
    func fetchModels() async throws -> ModelsResponse {
        let data = try await send(try makeRequest("/v1/models"))
        return try decode(ModelsResponse.self, from: data)
    }

    /// Switch the model driving a thread — the twin of the Mac chat header's
    /// quick model picker. Pass a Claude model id OR a guest key ("provider:id");
    /// picking a Claude model clears any guest override on the Mac. Takes effect
    /// on the thread's next turn.
    @discardableResult
    func setThreadModel(sessionId: String, model: String? = nil, guest: String? = nil) async throws -> ModelSetResult {
        let id = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        var payload: [String: String] = [:]
        if let model, !model.isEmpty { payload["model"] = model }
        if let guest, !guest.isEmpty { payload["guest"] = guest }
        let body = try JSONSerialization.data(withJSONObject: payload, options: [])
        let data = try await send(try makeRequest("/v1/threads/\(id)/model", method: "POST", body: body))
        return try decode(ModelSetResult.self, from: data)
    }

    /// Set the default model new sessions start on (the Mac Settings picker).
    @discardableResult
    func setDefaultModel(_ id: String) async throws -> SessionDefaults {
        try await patchDefaults(["model": id])
    }

    // MARK: Emergency stop

    /// Stop the current turn for a specific thread — the twin of the Mac's stop
    /// button. Returns true if the session was actually mid-turn.
    @discardableResult
    func stopThread(sessionId: String) async throws -> Bool {
        let id = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let data = try await send(try makeRequest("/v1/threads/\(id)/stop", method: "POST"))
        return (try? decode(StopResult.self, from: data))?.stopped ?? true
    }

    /// Stop the current turn of the active voice-target session.
    @discardableResult
    func voiceStop() async throws -> Bool {
        let data = try await send(try makeRequest("/v1/voice/stop", method: "POST"))
        return (try? decode(StopResult.self, from: data))?.stopped ?? true
    }
}

private struct StopResult: Codable {
    let ok: Bool
    let stopped: Bool?
}

/// Accept self-signed / plain LAN connections.
final class LocalTLSDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
