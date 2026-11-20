import Foundation
import SwiftUI
import UserNotifications

// MARK: - Feed entry

struct ChangelogEntry: Codable, Identifiable, Hashable {
    enum Source: String, Codable, CaseIterable {
        case model        // a newly released Claude model
        case api          // Claude Platform / API release notes
        case claudeCode   // Claude Code CLI changelog
        case localModel   // a new MLX (local, in-process) model release

        var label: String {
            switch self {
            case .model: return "New Model"
            case .api: return "Claude Platform"
            case .claudeCode: return "Claude Code"
            case .localModel: return "Local Model"
            }
        }
        var icon: String {
            switch self {
            case .model: return "sparkles"
            case .api: return "cpu"
            case .claudeCode: return "terminal"
            case .localModel: return "desktopcomputer"
            }
        }
    }

    var id: String          // stable across polls: source + version/date/modelId
    var source: Source
    var title: String
    var dateText: String    // raw heading ("2.1.185", "June 9, 2026", …)
    var sortKey: Double     // epoch seconds when parseable, else a synthetic rank
    var body: String        // markdown bullets
    var url: String?
    var firstSeen: Date
}

// MARK: - Discovered (auto-added) models

/// Non-isolated cache of models discovered from the live model list that aren't
/// in the curated static catalog. Read synchronously by `ClaudeModel.all` so a
/// freshly released model shows up in every picker without a code change.
struct DiscoveredModel: Codable, Hashable {
    var id: String
    var displayName: String
    var family: String
    var contextWindow: Int
    var is1M: Bool
    var note: String?
}

final class DiscoveredModels {
    static let shared = DiscoveredModels()
    private let lock = NSLock()
    private var cache: [DiscoveredModel] = []

    private var path: String {
        DemoMode.supportRoot
            .appendingPathComponent("discovered_models.json").path
    }

    init() { reload() }

    func reload() {
        lock.lock(); defer { lock.unlock() }
        guard let data = FileManager.default.contents(atPath: path),
              let arr = try? JSONDecoder().decode([DiscoveredModel].self, from: data) else {
            cache = []; return
        }
        cache = arr
    }

    func write(_ models: [DiscoveredModel]) {
        lock.lock(); cache = models; lock.unlock()
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(models) { try? data.write(to: url) }
    }

    var current: [DiscoveredModel] {
        lock.lock(); defer { lock.unlock() }
        return cache
    }
}

// MARK: - Store

@MainActor
@Observable final class ChangelogStore {
    static let shared = ChangelogStore()

    var entries: [ChangelogEntry] = []
    var lastChecked: Date?
    var lastReadAt: Date = .distantPast
    var isRefreshing = false
    var lastError: String?

    /// IDs we've ever observed in the live model list (catalog + sources). Used
    /// to tell a genuinely new release apart from the first-run backfill.
    private var knownModelIDs: Set<String> = []
    private var hasSeeded = false

    /// Model IDs we've already pushed to paired phones. Kept separate from
    /// `knownModelIDs` so a model the out-of-app watcher caught while the app was
    /// closed (its osascript banner never reaches the phone) still gets exactly
    /// one phone push the next time the app runs — instead of being lost to the
    /// one-shot `fresh` diff.
    private var phonePushedModelIDs: Set<String> = []
    private var hasPhonePushSeed = false

    var unreadCount: Int { entries.filter { $0.firstSeen > lastReadAt }.count }
    var newModelCount: Int { entries.filter { $0.source == .model && $0.firstSeen > lastReadAt }.count }

    private var timer: Timer?
    private let pollInterval: TimeInterval = 30 * 60

    // Sources
    private let codeChangelogURL = "https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md"
    private let apiNotesURL = "https://docs.claude.com/en/release-notes/api.md"
    private let modelsOverviewURL = "https://docs.claude.com/en/docs/about-claude/models/overview.md"
    // npm registry doc exposes a `time` map (version -> ISO8601 publish date) — the
    // GitHub CHANGELOG headings are bare version numbers with no dates, so this is
    // where we get the real release date for each Claude Code version.
    private let codeReleasesURL = "https://registry.npmjs.org/@anthropic-ai/claude-code"

    private var statePath: String {
        DemoMode.supportRoot
            .appendingPathComponent("changelog.json").path
    }

    private struct Persisted: Codable {
        var entries: [ChangelogEntry]
        var knownModelIDs: [String]
        var hasSeeded: Bool
        var lastReadAt: Date
        var lastChecked: Date?
        var discovered: [DiscoveredModel]
        // Optional so state written by older builds still decodes.
        var phonePushedModelIDs: [String]? = nil
        var hasPhonePushSeed: Bool? = nil
    }

    init() { load() }

    // MARK: lifecycle

    func start() {
        requestNotificationAuth()
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func markAllRead() {
        lastReadAt = Date()
        save()
    }

    // MARK: refresh

    func refresh() async {
        if isRefreshing { return }
        isRefreshing = true
        defer { isRefreshing = false }

        // Snapshot so we can tell genuinely-new entries (to push to paired
        // phones) apart from the first-run backfill and unchanged re-fetches.
        let priorIDs = Set(entries.map { $0.id })
        let wasSeededBefore = hasSeeded

        async let code = fetchText(codeChangelogURL)
        async let api = fetchText(apiNotesURL)
        async let models = fetchText(modelsOverviewURL)
        async let codeDates = fetchCodeReleaseDates()
        let (codeText, apiText, modelText) = await (code, api, models)
        let releaseDates = await codeDates

        var merged: [ChangelogEntry] = []
        if let codeText { merged += parseCodeChangelog(codeText, dates: releaseDates) }
        if let apiText { merged += parseAPINotes(apiText) }

        // Model release detection (live model list + API key endpoint if present).
        var liveIDs = Set<String>()
        if let modelText { liveIDs.formUnion(extractModelIDs(from: modelText)) }
        if let apiText { liveIDs.formUnion(extractModelIDs(from: apiText)) }
        if let apiKeyIDs = await fetchAuthoritativeModelIDs() { liveIDs.formUnion(apiKeyIDs) }

        let catalogIDs = Set(ClaudeModel.staticCatalog.map { $0.id })
        var newlyReleased: [String] = []

        if !hasSeeded {
            // First ever run — seed silently so we don't alert on every existing model.
            knownModelIDs = catalogIDs.union(liveIDs)
            hasSeeded = true
        } else {
            for id in liveIDs.sorted() where !knownModelIDs.contains(id) && !catalogIDs.contains(id) {
                knownModelIDs.insert(id)
                newlyReleased.append(id)
            }
            // Also absorb ids that match the catalog so they never re-fire.
            knownModelIDs.formUnion(liveIDs)
        }

        // Auto-add genuinely new models to the picker + build alert entries.
        if !newlyReleased.isEmpty {
            var discovered = DiscoveredModels.shared.current
            for id in newlyReleased {
                let dm = makeDiscoveredModel(id: id)
                if !discovered.contains(where: { $0.id == dm.id }) { discovered.append(dm) }
                let entry = ChangelogEntry(
                    id: "model:\(id)",
                    source: .model,
                    title: "New model available: \(dm.displayName)",
                    dateText: shortDateString(Date()),
                    sortKey: Date().timeIntervalSince1970, // sort by real date like other entries
                    body: "`\(id)` is now live and has been added to your model picker.\n\nSelect it in any session's model menu to start testing right away.",
                    url: "https://docs.claude.com/en/docs/about-claude/models/overview",
                    firstSeen: Date()
                )
                merged.append(entry)
            }
            DiscoveredModels.shared.write(discovered)
            for id in newlyReleased {
                let dm = makeDiscoveredModel(id: id)
                postModelNotification(displayName: dm.displayName, id: id)
            }
        }

        // Local (MLX) model releases — same treatment as Claude models: seed
        // silently on first run, then alert only on genuinely new ones.
        let mlx = await MLXModelWatcher.shared.poll(firstRun: !wasSeededBefore)
        merged += mlx.entries
        for leaf in mlx.notify { postLocalModelNotification(leaf) }

        // Merge with existing, preserving firstSeen on entries we've seen before.
        var byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        for var e in merged {
            if let existing = byID[e.id] {
                e.firstSeen = existing.firstSeen
            }
            byID[e.id] = e
        }
        entries = byID.values.sorted { $0.sortKey > $1.sortKey }
        if entries.count > 200 { entries = Array(entries.prefix(200)) }

        lastChecked = Date()
        lastError = nil

        // Phone parity for new models: push each auto-added model to paired
        // phones exactly once — even ones the out-of-app watcher caught while the
        // app was closed. Runs off the persisted `phonePushedModelIDs` set, not
        // the one-shot `fresh` diff below, so a model is never lost if the app
        // wasn't running the moment it landed.
        reconcileModelPhonePushes(canPush: wasSeededBefore)
        save()

        // Push other genuinely-new feed items (Claude Code / API notes) to
        // paired phones — but never on the very first seed (a full backfill), and
        // never `.model` entries (handled by reconcileModelPhonePushes above).
        if wasSeededBefore {
            let fresh = entries.filter { !priorIDs.contains($0.id) && $0.source != .model }
            if !fresh.isEmpty { notifyPhonesOfUpdates(fresh) }
        }
    }

    /// Send one dedicated new-model push per auto-discovered model the phone
    /// hasn't been told about yet. On first run of this mechanism it seeds the
    /// "already pushed" set from the current picker so it doesn't blast every
    /// existing model — but a model still UNREAD on the Updates tab counts as
    /// not-yet-acknowledged and DOES push, so a just-released model the user
    /// hasn't opened yet still reaches the phone.
    private func reconcileModelPhonePushes(canPush: Bool) {
        let discovered = DiscoveredModels.shared.current
        if !hasPhonePushSeed {
            let unreadModelIDs = Set(
                entries.filter { $0.source == .model && $0.firstSeen > lastReadAt }
                       .map { String($0.id.dropFirst("model:".count)) }
            )
            phonePushedModelIDs = Set(discovered.map { $0.id }).subtracting(unreadModelIDs)
            hasPhonePushSeed = true
        }
        guard canPush else { return }
        for m in discovered where !phonePushedModelIDs.contains(m.id) {
            PushNotifier.shared.notifyNewModel(displayName: m.displayName, id: m.id)
            phonePushedModelIDs.insert(m.id)
        }
    }

    /// Send one APNs push summarizing the new Updates-feed items. One entry →
    /// its source + title; several → a "N updates" digest.
    private func notifyPhonesOfUpdates(_ fresh: [ChangelogEntry]) {
        let sorted = fresh.sorted { $0.sortKey > $1.sortKey }
        let title: String
        let body: String
        if sorted.count == 1, let e = sorted.first {
            title = e.source.label
            body = e.title
        } else {
            title = "Claude Elite — \(sorted.count) updates"
            body = sorted.prefix(3).map { $0.title }.joined(separator: " · ")
        }
        PushNotifier.shared.notifyUpdatesAvailable(title: title, body: body)
    }

    // MARK: parsing

    private func parseCodeChangelog(_ text: String, dates: [String: Date]) -> [ChangelogEntry] {
        var out: [ChangelogEntry] = []
        let lines = text.components(separatedBy: "\n")
        var curVersion: String?
        var buf: [String] = []
        func flush() {
            guard let v = curVersion else { return }
            let body = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Show the real npm publish date; fall back to the bare version when a
            // version isn't on the registry yet (e.g. just landed in CHANGELOG).
            let date = dates[v]
            let dateText = date.map { displayDate.string(from: $0) } ?? v
            // Sort by the real publish epoch so Claude Code entries interleave with
            // model/API entries in the "All" feed. versionSortKey (~millions) is on a
            // totally different scale from epoch seconds (~billions), which would sink
            // every code entry below every dated entry — only used when npm has no
            // date yet (a just-landed version), which then floats to the top.
            let sortKey = date?.timeIntervalSince1970 ?? (Date().timeIntervalSince1970 + versionSortKey(v))
            out.append(ChangelogEntry(
                id: "code:\(v)",
                source: .claudeCode,
                title: "Claude Code \(v)",
                dateText: dateText,
                sortKey: sortKey,
                body: body,
                url: "https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md",
                firstSeen: Date()
            ))
            buf = []
        }
        for line in lines {
            if line.hasPrefix("## ") {
                flush()
                curVersion = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if curVersion != nil {
                buf.append(line)
            }
        }
        flush()
        return Array(out.prefix(25))
    }

    private func parseAPINotes(_ text: String) -> [ChangelogEntry] {
        var out: [ChangelogEntry] = []
        let lines = text.components(separatedBy: "\n")
        var curDate: String?
        var buf: [String] = []
        func flush() {
            guard let d = curDate else { return }
            let body = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { buf = []; return }
            out.append(ChangelogEntry(
                id: "api:\(d)",
                source: .api,
                title: d,
                dateText: d,
                sortKey: dateSortKey(d),
                body: body,
                url: "https://docs.claude.com/en/release-notes/api",
                firstSeen: Date()
            ))
            buf = []
        }
        for line in lines {
            if line.hasPrefix("### ") {
                flush()
                curDate = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else if curDate != nil {
                buf.append(line)
            }
        }
        flush()
        return Array(out.prefix(25))
    }

    /// Strict model-ID extraction: family + dashed version, rejects doc-anchor
    /// noise like `claude-opus-47` or `claude-in-amazon-bedrock`.
    private func extractModelIDs(from text: String) -> Set<String> {
        let pattern = #"claude-(?:opus|sonnet|haiku|fable|mythos)-\d+(?:-\d+)?(?:-\d{8})?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var ids = Set<String>()
        re.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            if let m { ids.insert(ns.substring(with: m.range)) }
        }
        return ids
    }

    /// Authoritative list from /v1/models when an API key is stored. Returns nil
    /// when there's no key or the call fails (we then rely on the public docs).
    private func fetchAuthoritativeModelIDs() async -> Set<String>? {
        guard let key = try? Keychain.get(account: "anthropic-api-key", service: Keychain.serviceClaudeElite),
              !key.isEmpty else { return nil }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!)
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.timeoutInterval = 12
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = json["data"] as? [[String: Any]] else { return nil }
        return Set(arr.compactMap { $0["id"] as? String }.filter { $0.hasPrefix("claude-") })
    }

    // MARK: model metadata synthesis

    private func makeDiscoveredModel(id: String) -> DiscoveredModel {
        let family: String
        if id.contains("opus") { family = "opus" }
        else if id.contains("sonnet") { family = "sonnet" }
        else if id.contains("haiku") { family = "haiku" }
        else if id.contains("mythos") { family = "mythos" }
        else if id.contains("fable") { family = "mythos" } // mythos-class display tint
        else { family = "opus" }
        let pretty = prettyName(for: id)
        return DiscoveredModel(
            id: id,
            displayName: pretty,
            family: family,
            contextWindow: 200_000,
            is1M: false,
            note: "Auto-discovered \(shortDateString(Date()))"
        )
    }

    private func prettyName(for id: String) -> String {
        // claude-opus-4-9 -> "Opus 4.9", claude-fable-6 -> "Fable 6"
        var parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
        // drop a trailing date stamp
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        guard !parts.isEmpty else { return id }
        let fam = parts.removeFirst().capitalized
        let version = parts.joined(separator: ".")
        return version.isEmpty ? fam : "\(fam) \(version)"
    }

    // MARK: sort keys

    private func versionSortKey(_ v: String) -> Double {
        // "2.1.185" -> 2*1e6 + 1*1e3 + 185
        let nums = v.split(separator: ".").compactMap { Double($0) }
        var key = 0.0
        for (i, n) in nums.prefix(3).enumerated() {
            key += n * pow(1000.0, Double(2 - i))
        }
        return key
    }

    private let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMMM d, yyyy"
        return f
    }()

    private func dateSortKey(_ s: String) -> Double {
        dateParser.date(from: s)?.timeIntervalSince1970 ?? 0
    }

    private func shortDateString(_ d: Date) -> String {
        dateParser.string(from: d)
    }

    private let displayDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, yyyy"
        return f
    }()

    /// Map of Claude Code version -> publish date, from the npm registry `time`
    /// object. Empty on any failure (the feed then falls back to bare versions).
    private func fetchCodeReleaseDates() async -> [String: Date] {
        guard let text = await fetchText(codeReleasesURL),
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let time = json["time"] as? [String: String] else { return [:] }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        var out: [String: Date] = [:]
        for (version, iso) in time where version != "created" && version != "modified" {
            if let d = withFraction.date(from: iso) ?? plain.date(from: iso) {
                out[version] = d
            }
        }
        return out
    }

    // MARK: networking

    private func fetchText(_ urlStr: String) async -> String? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("ClaudeElite", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            await MainActor.run { self.lastError = error.localizedDescription }
            return nil
        }
    }

    // MARK: notifications

    private func requestNotificationAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func postModelNotification(displayName: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = "🚀 New Claude model: \(displayName)"
        content.body = "\(id) is live and added to your model picker in Claude Elite. Tap to test it."
        content.sound = .default
        let req = UNNotificationRequest(identifier: "model-\(id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// Local-model release alert. Deliberately quieter than the Claude one:
    /// MLXModelWatcher only asks for this on upgrades or very popular releases,
    /// since mlx-community publishes conversions constantly.
    private func postLocalModelNotification(_ leaf: String) {
        let content = UNMutableNotificationContent()
        content.title = "🖥 New local model: \(leaf)"
        content.body = "Runnable in-process via MLX. Open Updates in Claude Elite to add it."
        content.sound = .default
        let req = UNNotificationRequest(identifier: "mlx-\(leaf)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: persistence

    private func load() {
        guard let data = FileManager.default.contents(atPath: statePath),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        entries = p.entries
        knownModelIDs = Set(p.knownModelIDs)
        hasSeeded = p.hasSeeded
        lastReadAt = p.lastReadAt
        lastChecked = p.lastChecked
        phonePushedModelIDs = Set(p.phonePushedModelIDs ?? [])
        hasPhonePushSeed = p.hasPhonePushSeed ?? false
    }

    private func save() {
        let p = Persisted(
            entries: entries,
            knownModelIDs: Array(knownModelIDs),
            hasSeeded: hasSeeded,
            lastReadAt: lastReadAt,
            lastChecked: lastChecked,
            discovered: DiscoveredModels.shared.current,
            phonePushedModelIDs: Array(phonePushedModelIDs),
            hasPhonePushSeed: hasPhonePushSeed
        )
        let url = URL(fileURLWithPath: statePath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(p) { try? data.write(to: url) }
    }
}
