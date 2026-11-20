import Foundation

/// Watches the continuous conversation-backup stream, mirrors it to the SECOND
/// Expansion drive for true redundancy, fires a rate-limited "backups healthy"
/// push so the user knows the flow is alive (without spamming — backups happen
/// every turn), and exposes health for the Scrub tab / status surfaces.
///
/// Context: per-conversation `chat-*.txt` files are written to
/// /Volumes/Expansion/backups/claude-chats by the Claude Code Stop hook on
/// every turn. That stream previously went to ONE drive only; this watcher
/// keeps "/Volumes/Expansion 1/backups/claude-chats" in sync so a single drive
/// failure can't lose transcripts.
@MainActor
@Observable
final class BackupWatcher {
    static let shared = BackupWatcher()

    private let primary = URL(fileURLWithPath: "/Volumes/Expansion/backups/claude-chats")
    private let mirror  = URL(fileURLWithPath: "/Volumes/Expansion 1/backups/claude-chats")

    private(set) var lastBackupAt: Date?
    private(set) var backupsToday: Int = 0
    private(set) var mirrorHealthy: Bool = false
    private(set) var primaryReachable: Bool = false
    private(set) var lastError: String?

    private var timer: Timer?
    private var lastSeen: Date = .distantPast
    private var lastPush: Date = .distantPast
    private let minPushInterval: TimeInterval = 3600  // at most one push/hour

    private var stateURL: URL {
        let base = DemoMode.supportRoot
        return base.appendingPathComponent("backup-watcher.json")
    }

    private struct State: Codable { var lastSeen: Date; var lastPush: Date; var backupsToday: Int }

    private init() { load() }

    func start() {
        // Backup health reflects the real machine; in demo mode the Scrub
        // tab shows seeded values instead of the user's actual backup paths.
        guard !DemoMode.isActive else { return }
        tick()
        let t = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Force an immediate scan (used by the Scrub tab's "check backups" action).
    func refresh() { tick() }

    private func tick() {
        let fm = FileManager.default
        // Roll the daily counter over at midnight.
        if let last = lastBackupAt, !Calendar.current.isDateInToday(last) { backupsToday = 0 }

        guard let items = try? fm.contentsOfDirectory(
                at: primary,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]) else {
            primaryReachable = false
            lastError = "primary backup drive not mounted (\(primary.path))"
            return
        }
        primaryReachable = true
        lastError = nil

        var newest = lastSeen
        var fresh: [URL] = []
        for u in items where u.pathExtension == "txt" {
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if m > lastSeen { fresh.append(u) }
            if m > newest { newest = m }
        }

        // Mirror fresh files to the second drive for redundancy.
        let mirrorReady = fm.fileExists(atPath: mirror.deletingLastPathComponent().path)
        if mirrorReady {
            try? fm.createDirectory(at: mirror, withIntermediateDirectories: true)
            for u in fresh {
                let dst = mirror.appendingPathComponent(u.lastPathComponent)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: u, to: dst)
                }
            }
            mirrorHealthy = true
        } else {
            mirrorHealthy = false
        }

        guard !fresh.isEmpty else { return }
        lastBackupAt = newest
        backupsToday += fresh.count
        lastSeen = newest

        let now = Date()
        if now.timeIntervalSince(lastPush) >= minPushInterval {
            let newestName = fresh.max { $0.lastPathComponent < $1.lastPathComponent }?
                .lastPathComponent ?? ""
            PushNotifier.shared.notifyBackupSucceeded(count: fresh.count, newestFile: newestName)
            lastPush = now
        }
        save()
    }

    private func load() {
        guard let d = try? Data(contentsOf: stateURL),
              let s = try? JSONDecoder().decode(State.self, from: d) else { return }
        lastSeen = s.lastSeen
        lastPush = s.lastPush
        backupsToday = s.backupsToday
        lastBackupAt = s.lastSeen == .distantPast ? nil : s.lastSeen
    }

    private func save() {
        let s = State(lastSeen: lastSeen, lastPush: lastPush, backupsToday: backupsToday)
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: stateURL) }
    }
}
