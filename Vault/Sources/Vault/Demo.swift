import Foundation
import VaultCore

/// `Vault --demo [tab]` runs on invented secrets held in memory. The keychain, the
/// daemon and the real audit log are never touched, and it is the only mode whose
/// window can be captured. `tab` is 0-5.
enum Demo {
    static let on = CommandLine.arguments.contains("--demo")
    static let defaults = on ? UserDefaults(suiteName: "vault.demo")! : .standard

    static var tab: Int {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--demo"), i + 1 < a.count else { return 0 }
        return Int(a[i + 1]) ?? 0
    }

    // key, display name, issuer, description, age in days
    private static let secrets: [(String, String, String, String, Int)] = [
        ("githubToken", "GitHub token", "github", "Reads repo metadata and release notes.", 12),
        ("mapsApiKey", "Maps API key", "google", "Geocoding and tiles for the travel app.", 41),
        ("discordBotToken", "Discord bot token", "discord", "Posts build results to the team server.", 118),
        ("telegramBotToken", "Telegram bot token", "telegram", "Sends personal alerts.", 27),
        ("figmaToken", "Figma token", "figma", "Exports icons during builds.", 63),
        ("databasePassword", "Database password", "mongodb", "Staging database, read and write.", 5),
        ("youtubeApiKey", "YouTube Data API key", "youtube", "Channel statistics.", 0),
    ]

    static let catalog: [SecretEntry] = secrets.map {
        SecretEntry(id: $0.0, key: $0.0, displayName: $0.1, issuer: $0.2, issuerURL: nil, kind: .apiKey, description: $0.3)
    }

    static let apps: [AppDependencyScanner.AppRef] = [
        ("BuildBot", ["githubToken", "discordBotToken", "figmaToken"]), ("Dashboard", ["githubToken", "databasePassword", "youtubeApiKey"]),
        ("Notifier", ["telegramBotToken", "discordBotToken"]), ("Travel", ["mapsApiKey", "databasePassword"]),
    ].map { .init(name: $0.0, path: URL(fileURLWithPath: "/"), referencedKeys: Set($0.1)) }

    static var pending: [ScanWire.PendingItem] {
        let json = """
        {"items":[{"stage_id":"demo","app":"com.example.travel","suggested_key":"weatherApiKey","value":"demo-weather-value",
        "kind":"apiKey","issuer":"weather","note":"Forecasts on the trip page.","source":"Travel, Settings","created_at":0}]}
        """
        return (try? JSONDecoder().decode(ScanWire.PendingListResponse.self, from: Data(json.utf8)).items) ?? []
    }

    /// Call before anything reads a secret or the audit log.
    @MainActor static func prepare() {
        guard on else { return }
        defaults.removePersistentDomain(forName: "vault.demo")
        KeychainStore.demo = Dictionary(uniqueKeysWithValues: secrets.filter { $0.4 > 0 }.map { ($0.0, "demo-value-for-\($0.0)") })
        let now = Date()
        let rotated = Dictionary(uniqueKeysWithValues: secrets.filter { $0.4 > 0 }.map { ($0.0, now.addingTimeInterval(-86400 * Double($0.4))) })
        defaults.set(try? JSONEncoder().encode(rotated), forKey: "vault.rotatedAt")
        let health = Dictionary(uniqueKeysWithValues: secrets.filter { $0.4 > 0 }.map {
            ($0.0, SecretHealth(lastCheckedAt: now.addingTimeInterval(-1800), lastResult: .ok, lastDetail: "accepted", consecutiveFailures: 0))
        })
        defaults.set(try? JSONEncoder().encode(health), forKey: "vault.health")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VaultDemo-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let feed: [(String, String, String, String)] = [
            ("read", "githubToken", "com.example.buildbot", ""), ("read", "discordBotToken", "com.example.buildbot", ""),
            ("enroll", "", "com.example.buildbot", "scope=3"), ("read", "databasePassword", "com.example.dashboard", ""),
            ("reject-scope", "databasePassword", "com.example.notifier", "out of scope"), ("read", "telegramBotToken", "com.example.notifier", ""),
            ("enroll", "", "com.example.notifier", "scope=2"), ("validate", "mapsApiKey", "Vault", "ok: accepted"),
            ("read", "mapsApiKey", "com.example.travel", ""), ("stage", "weatherApiKey", "com.example.travel", "waiting for approval"),
            ("enroll", "", "com.example.travel", "scope=2"), ("rotate", "databasePassword", "Vault", ""),
            ("copy", "figmaToken", "Vault", ""), ("read", "figmaToken", "com.example.buildbot", ""), ("server-started", "", "Vault", "daemon=true"),
        ]
        var lines: [String] = []
        for i in 0..<90 {
            let f = feed[i % feed.count]
            let o: [String: Any] = ["id": UUID().uuidString, "timestamp": now.timeIntervalSinceReferenceDate - 40 - pow(Double(i), 1.9) * 21,
                                    "action": f.0, "app": f.2, "note": f.3, "deviceUser": "alex", "hostname": "Alex's MacBook Pro", "extra": ["account": f.1]]
            if let d = try? JSONSerialization.data(withJSONObject: o) { lines.append(String(decoding: d, as: UTF8.self)) }
        }
        try? (lines.reversed().joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("audit.jsonl"), atomically: true, encoding: .utf8)
        AuditLog.demoDirectory = dir
    }
}
