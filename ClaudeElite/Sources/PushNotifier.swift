import Foundation
import CryptoKit

/// Sends APNs push notifications to paired iPhones (ClaudeEliteMobile) when
/// Claude finishes a reply. Uses token-based auth (an APNs .p8 auth key) so no
/// per-app push certificate is needed. Debug/dev iOS builds get SANDBOX device
/// tokens, so the default host is the sandbox gateway.
@MainActor
final class PushNotifier {
    static let shared = PushNotifier()

    // MARK: Config (persisted in UserDefaults; sensible defaults for this team)
    private let teamID = "W2R9K924TP"
    private let topic  = "com.stephen.claudeelitemobile"   // apns-topic = app bundle id

    private var keyID: String {
        UserDefaults.standard.string(forKey: "push.apns.keyID") ?? "X9LGM568TR"
    }
    /// Path to the APNs auth key (.p8). Defaults to the one in ~/Downloads;
    /// override with `push.apns.keyPath`.
    private var keyPath: String {
        UserDefaults.standard.string(forKey: "push.apns.keyPath")
            ?? "\(NSHomeDirectory())/Downloads/AuthKey_X9LGM568TR.p8"
    }
    /// Sandbox for dev-signed builds; set `push.apns.production=true` for TestFlight/App Store builds.
    private var host: String {
        UserDefaults.standard.bool(forKey: "push.apns.production")
            ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }
    var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: "push.enabled") as? Bool) ?? true
    }

    // MARK: Token registry
    private var tokens: Set<String> = []
    /// Per-device notification-sound preference the phone syncs up. Value is the
    /// APNs `sound` to use ("default" or a bundled filename), or "off"/absent to
    /// send no sound. Off is the default: a device that never opted in stays silent.
    private var soundPrefs: [String: String] = [:]
    private var supportDir: URL {
        let u = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private var tokensURL: URL { supportDir.appendingPathComponent("push-tokens.json") }
    private var soundPrefsURL: URL { supportDir.appendingPathComponent("push-sound-prefs.json") }

    private var cachedJWT: (token: String, issuedAt: Date)?
    private let session = URLSession(configuration: .ephemeral)

    /// Last APNs HTTP status per (masked) token, for the /v1/push/status probe.
    private(set) var lastStatuses: [String: Int] = [:]
    private(set) var lastSentAt: Date?
    private(set) var lastKeyError: String?

    private init() { loadTokens(); loadSoundPrefs() }

    // MARK: Registration

    /// Register (or refresh) a device token. `sound` is the phone's notification-
    /// sound preference: "default"/a bundled filename to play it, or "off" to stay
    /// silent. nil leaves any existing preference untouched.
    func register(token: String, sound: String? = nil) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard t.count >= 32, t.allSatisfy({ $0.isHexDigit }) else { return }
        var changed = tokens.insert(t).inserted
        if let sound {
            let s = sound.trimmingCharacters(in: .whitespacesAndNewlines)
            if soundPrefs[t] != s { soundPrefs[t] = s; changed = true }
        }
        if changed { saveTokens(); saveSoundPrefs() }
        NSLog("[PushNotifier] registered device token …\(t.suffix(8)) sound=\(soundPrefs[t] ?? "off") (\(tokens.count) total)")
    }

    func unregister(token: String) {
        let t = token.lowercased()
        var changed = tokens.remove(t) != nil
        if soundPrefs.removeValue(forKey: t) != nil { changed = true }
        if changed { saveTokens(); saveSoundPrefs() }
    }

    /// Inject the per-device sound into a payload's `aps`, or leave it silent when
    /// the device hasn't opted in.
    private func applySound(_ base: [String: Any], token: String) -> [String: Any] {
        guard let s = soundPrefs[token], !s.isEmpty, s.lowercased() != "off" else { return base }
        var p = base
        var aps = p["aps"] as? [String: Any] ?? [:]
        aps["sound"] = s
        p["aps"] = aps
        return p
    }

    var tokenCount: Int { tokens.count }

    private func loadTokens() {
        guard let data = try? Data(contentsOf: tokensURL),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return }
        tokens = Set(arr)
    }
    private func saveTokens() {
        try? JSONEncoder().encode(Array(tokens)).write(to: tokensURL, options: .atomic)
    }
    private func loadSoundPrefs() {
        guard let data = try? Data(contentsOf: soundPrefsURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        soundPrefs = map
    }
    private func saveSoundPrefs() {
        try? JSONEncoder().encode(soundPrefs).write(to: soundPrefsURL, options: .atomic)
    }

    // MARK: Public send API

    /// Notify all paired phones that Claude replied in a thread. `cwd` is the
    /// session's working directory; it's mapped to a project so the phone can
    /// show that project's Finder icon in the banner (via the NSE).
    func notifyAssistantReply(sessionTitle: String, snippet: String, sessionId: UUID, cwd: String) {
        guard isEnabled, !tokens.isEmpty else { return }
        let title = sessionTitle.isEmpty ? "Claude Elite" : sessionTitle
        var body = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.count > 240 { body = String(body.prefix(240)) + "…" }
        if body.isEmpty { body = "Claude finished replying." }
        // mutable-content wakes the Notification Service Extension so it can
        // download imageUrl and attach the project icon before the banner shows.
        // No `sound` here — it's injected per-device (or omitted) via applySound,
        // so a reply stays silent unless the phone opted in under Settings.
        var payload: [String: Any] = [
            "aps": ["alert": ["title": title, "body": body],
                    "badge": 1, "mutable-content": 1],
            "sessionId": sessionId.uuidString,
            "type": "assistantReply"
        ]
        if let imageUrl = projectIconURL(forCwd: cwd) {
            payload["imageUrl"] = imageUrl
        }
        let base = withRemoteEndpoint(payload)
        send(collapseId: sessionId.uuidString) { self.applySound(base, token: $0) }
    }

    /// Stamp the current public (WAN) endpoint onto any push. Because APNs
    /// reaches the phone via Apple's servers — NOT through the Mac's home IP —
    /// every delivered push refreshes the phone's stored remote address, so a
    /// stale IP self-heals on the next notification of any kind.
    private func withRemoteEndpoint(_ payload: [String: Any]) -> [String: Any] {
        guard let ep = RemoteAccessManager.shared.remoteEndpoint else { return payload }
        var p = payload
        p["remoteHost"] = ep.host
        p["remotePort"] = ep.port
        return p
    }

    /// Silent (content-available) push telling paired phones the Mac's public
    /// endpoint changed. No banner — the phone updates its stored host in the
    /// background. Fired by RemoteAccessManager when the NAT-PMP endpoint moves.
    func notifyHostChanged(host: String, port: Int) {
        guard isEnabled, !tokens.isEmpty else { return }
        let payload: [String: Any] = [
            "aps": ["content-available": 1],
            "type": "hostUpdate",
            "remoteHost": host, "remotePort": port
        ]
        send(collapseId: "hostUpdate", pushType: "background", priority: "5") { _ in payload }
    }

    /// LAN URL the iOS NSE can GET to render the session's project icon in the
    /// push banner. nil off-LAN or when the project/icon is unknown — the phone
    /// then falls back to the app icon.
    private func projectIconURL(forCwd cwd: String) -> String? {
        guard let pid = ProjectStore.shared.projectForCwd(cwd)?.id,
              let ip = TicketAPIServer.primaryLANIPv4() else { return nil }
        let server = TicketAPIServer.shared
        guard server.port != 0, !server.token.isEmpty else { return nil }
        return "http://\(ip):\(server.port)/v1/projects/\(pid.uuidString)/icon?token=\(server.token)"
    }

    /// Notify all paired phones that new items landed in the Updates feed
    /// (new Claude model, Claude Code release, or API note). Tapped, the phone
    /// deep-links to its Updates tab via the `type: "update"` marker.
    func notifyUpdatesAvailable(title: String, body: String) {
        guard isEnabled, !tokens.isEmpty else { return }
        var b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.count > 240 { b = String(b.prefix(240)) + "…" }
        if b.isEmpty { b = "New updates are available." }
        // Sound is per-device (or omitted) just like reply pushes.
        let payload: [String: Any] = [
            "aps": ["alert": ["title": title, "body": b], "badge": 1],
            "type": "update"
        ]
        let base = withRemoteEndpoint(payload)
        send(collapseId: "updates") { self.applySound(base, token: $0) }
    }

    /// Notify all paired phones that a brand-new Claude model was auto-added to
    /// the picker and is ready to use — the phone twin of the Mac's local
    /// "🚀 New Claude model" banner. `type: "update"` so a tap deep-links to the
    /// Updates tab; `newModelId` lets the phone refresh its model catalog. Unique
    /// collapse-id per model so two releases don't collapse into one banner.
    func notifyNewModel(displayName: String, id: String) {
        guard isEnabled, !tokens.isEmpty else { return }
        let payload: [String: Any] = [
            "aps": ["alert": ["title": "🚀 New Claude model: \(displayName)",
                              "body": "\(id) is live and added to your model picker. Tap to try it."],
                    "badge": 1],
            "type": "update",
            "newModelId": id
        ]
        let base = withRemoteEndpoint(payload)
        send(collapseId: "model-\(id)") { self.applySound(base, token: $0) }
    }

    /// Rate-limited "your conversations are being backed up" confirmation.
    /// Backups happen every turn (Stop hook) + every 5 min (ChatAdmin daemon),
    /// so BackupWatcher coalesces these to at most one push/hour — this method
    /// just sends what it's given.
    func notifyBackupSucceeded(count: Int, newestFile: String) {
        guard isEnabled, !tokens.isEmpty else { return }
        let body = count == 1
            ? "1 new conversation backed up to Expansion."
            : "\(count) conversations backed up to Expansion (both drives)."
        let payload: [String: Any] = [
            "aps": ["alert": ["title": "Backups healthy ✓", "body": body], "badge": 1],
            "type": "backup"
        ]
        let base = withRemoteEndpoint(payload)
        send(collapseId: "backup") { self.applySound(base, token: $0) }
    }

    /// Background-task lifecycle push. `type: "bgTask"` plus `bgTaskId` lets the
    /// phone deep-link straight to that task; the collapse id is per task+event
    /// so a start and a failure never collapse into one banner, but three
    /// escalations of the same task do.
    ///
    /// `sound` is forced on for the transitions you actually need to wake up
    /// for (a failure, a timeout kill) — everything else stays subject to the
    /// per-device sound preference like a normal reply push.
    func notifyBackgroundTask(event: String, emoji: String, title: String, body: String,
                              task: BGTask, sound: Bool = false) {
        guard isEnabled, !tokens.isEmpty else { return }
        var b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.count > 240 { b = String(b.prefix(240)) + "…" }
        var aps: [String: Any] = ["alert": ["title": "\(emoji) \(title)", "body": b], "badge": 1]
        if sound { aps["sound"] = "default" }
        let payload: [String: Any] = [
            "aps": aps,
            "type": "bgTask",
            "bgEvent": event,
            "bgTaskId": task.id,
            "bgTaskKind": task.kind,
            "bgTaskState": task.state.rawValue,
            "sessionId": task.sessionId
        ]
        let base = withRemoteEndpoint(payload)
        // Forced-sound pushes bypass applySound so a failure is never silent.
        if sound {
            send(collapseId: "bg-\(task.id)-\(event)") { _ in base }
        } else {
            send(collapseId: "bg-\(task.id)-\(event)") { self.applySound(base, token: $0) }
        }
    }

    /// Send an arbitrary alert to all phones (used by /v1/push/test). Returns
    /// per-token APNs status via completion for diagnostics.
    func sendTest(title: String, body: String, completion: @escaping ([String: Int]) -> Void) {
        // The diagnostic test always plays a sound regardless of per-device prefs.
        let payload: [String: Any] = [
            "aps": ["alert": ["title": title, "body": body], "sound": "default"],
            "type": "test"
        ]
        let base = withRemoteEndpoint(payload)
        send(collapseId: "test", report: completion) { _ in base }
    }

    // MARK: APNs transport

    /// Demo mode must never reach a real device — seeding alone would fire a
    /// burst of "task started" / "task FAILED" pushes.
    private func send(collapseId: String,
                      pushType: String = "alert", priority: String = "10",
                      report: (([String: Int]) -> Void)? = nil,
                      payloadForToken: (String) -> [String: Any]) {
        guard !DemoMode.isActive else { report?([:]); return }
        let jwt: String
        do {
            jwt = try providerToken()
            lastKeyError = nil
        } catch {
            lastKeyError = "\(error)"
            NSLog("[PushNotifier] JWT build failed key=\(keyPath): \(error)")
            report?([:]); return
        }
        // Serialize each device's payload here (on the main actor, where soundPrefs
        // lives), then hand plain (token, bytes) pairs to the detached sender.
        let items: [(token: String, body: Data)] = tokens.compactMap { dt in
            guard let data = try? JSONSerialization.data(withJSONObject: payloadForToken(dt)) else { return nil }
            return (dt, data)
        }
        guard !items.isEmpty else { report?([:]); return }
        let apnsHost = host
        let topicVal = topic
        let keyIssue = keyID
        let pushTypeVal = pushType
        let priorityVal = priority
        Task.detached { [session, self] in
            var statuses: [String: Int] = [:]
            for (dt, bodyData) in items {
                guard let url = URL(string: "https://\(apnsHost)/3/device/\(dt)") else { continue }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.httpBody = bodyData
                req.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
                req.setValue(topicVal, forHTTPHeaderField: "apns-topic")
                req.setValue(pushTypeVal, forHTTPHeaderField: "apns-push-type")
                req.setValue(priorityVal, forHTTPHeaderField: "apns-priority")
                req.setValue(collapseId, forHTTPHeaderField: "apns-collapse-id")
                do {
                    let (data, resp) = try await session.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                    statuses[dt] = code
                    if code != 200 {
                        let reason = String(data: data, encoding: .utf8) ?? ""
                        NSLog("[PushNotifier] APNs \(code) for …\(dt.suffix(8)) key=\(keyIssue): \(reason)")
                    } else {
                        NSLog("[PushNotifier] APNs 200 delivered to …\(dt.suffix(8))")
                    }
                } catch {
                    statuses[dt] = -1
                    NSLog("[PushNotifier] APNs error for …\(dt.suffix(8)): \(error)")
                }
            }
            let snapshot = statuses
            await MainActor.run {
                self.lastStatuses = Dictionary(uniqueKeysWithValues:
                    snapshot.map { ("…" + $0.key.suffix(8), $0.value) })
                self.lastSentAt = Date()
                report?(snapshot)
            }
        }
    }

    func statusReport() -> [String: Any] {
        ["tokens": tokenCount,
         "lastSentAt": lastSentAt?.timeIntervalSince1970 ?? 0,
         "lastStatuses": lastStatuses,
         "lastKeyError": lastKeyError ?? "",
         "keyPathExists": FileManager.default.fileExists(atPath: keyPath),
         "host": host, "keyID": keyID]
    }

    /// ES256 provider JWT for APNs, cached ~50 min (Apple requires 20–60 min freshness).
    private func providerToken() throws -> String {
        if let c = cachedJWT, Date().timeIntervalSince(c.issuedAt) < 50 * 60 { return c.token }
        let key = try loadKey()
        let header = ["alg": "ES256", "kid": keyID]
        let claims: [String: Any] = ["iss": teamID, "iat": Int(Date().timeIntervalSince1970)]
        let h = try base64url(JSONSerialization.data(withJSONObject: header))
        let c = try base64url(JSONSerialization.data(withJSONObject: claims))
        let signingInput = "\(h).\(c)"
        let sig = try key.signature(for: Data(signingInput.utf8))
        let token = "\(signingInput).\(base64url(sig.rawRepresentation))"
        cachedJWT = (token, Date())
        return token
    }

    /// Load the APNs .p8 (PKCS#8 PEM). CryptoKit's pemRepresentation parser
    /// rejects some Apple .p8 files ("invalidPEMDocument"), so strip the armor
    /// ourselves and hand it the PKCS#8 DER, which it accepts reliably.
    private var cachedKeyURL: URL { supportDir.appendingPathComponent("apns-key.p8") }

    private func loadKey() throws -> P256.Signing.PrivateKey {
        // Prefer the cleaned copy in app-support; fall back to the configured path.
        let sourcePath = FileManager.default.fileExists(atPath: cachedKeyURL.path)
            ? cachedKeyURL.path : keyPath
        let raw = try String(contentsOfFile: sourcePath, encoding: .utf8)
        // Some .p8 files have stray text appended after the key — extract ONLY
        // the PEM block between the markers.
        guard let begin = raw.range(of: "-----BEGIN PRIVATE KEY-----"),
              let end = raw.range(of: "-----END PRIVATE KEY-----"),
              begin.upperBound <= end.lowerBound else {
            throw NSError(domain: "PushNotifier", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "no PKCS#8 PEM block in key file"])
        }
        let b64 = raw[begin.upperBound..<end.lowerBound]
            .split(whereSeparator: \.isNewline).joined()
        guard let der = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            throw NSError(domain: "PushNotifier", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "key base64 decode failed"])
        }
        let key = try P256.Signing.PrivateKey(derRepresentation: der)
        // Durability: write the cleaned single-block PEM to app-support so push
        // keeps working even if the original (e.g. ~/Downloads) is moved/edited.
        if sourcePath != cachedKeyURL.path {
            let clean = "-----BEGIN PRIVATE KEY-----\n\(b64)\n-----END PRIVATE KEY-----\n"
            try? clean.write(to: cachedKeyURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cachedKeyURL.path)
        }
        return key
    }

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
