import Foundation
import SwiftUI

// MARK: - User correction overrides

/// Personal spoken→canonical corrections the user has accepted from the
/// Improvements tab. Read by `DictationCorrector` (applied before the mined
/// casing map) so an approved fix takes effect on the very next dictation.
/// Stored next to the other app state in Application Support/ClaudeElite.
enum DictationOverrides {
    struct Pair: Codable, Equatable { var spoken: String; var canonical: String }

    static var fileURL: URL {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("dictation_overrides.json")
    }

    static func loadPairs() -> [Pair] {
        guard let d = try? Data(contentsOf: fileURL),
              let p = try? JSONDecoder().decode([Pair].self, from: d) else { return [] }
        return p
    }

    /// Tuple form consumed by `DictationCorrector.buildIndex`.
    static func load() -> [(String, String)] {
        loadPairs().map { ($0.spoken.lowercased(), $0.canonical) }
    }

    private static func save(_ pairs: [Pair]) {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(pairs) { try? d.write(to: fileURL) }
    }

    /// Add (or update) a correction. Keyed case-insensitively on the spoken form.
    @discardableResult
    static func add(spoken: String, canonical: String) -> Bool {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !c.isEmpty else { return false }
        var pairs = loadPairs()
        if let i = pairs.firstIndex(where: { $0.spoken.caseInsensitiveCompare(s) == .orderedSame }) {
            pairs[i].canonical = c
        } else {
            pairs.append(Pair(spoken: s, canonical: c))
        }
        save(pairs)
        return true
    }

    static func remove(spoken: String) {
        var pairs = loadPairs()
        pairs.removeAll { $0.spoken.caseInsensitiveCompare(spoken) == .orderedSame }
        save(pairs)
    }

    /// The canonical currently stored for a spoken phrase, if any. Captured before
    /// `add` so an accepted fix can record exactly what it replaced.
    static func priorCanonical(for spoken: String) -> String? {
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        return loadPairs().first { $0.spoken.caseInsensitiveCompare(s) == .orderedSame }?.canonical
    }
}

// MARK: - Review models

/// One thing the review agent flagged in a day of dictation — a likely
/// misrecognition, a vocabulary gap, a truncation, etc. — plus its proposed fix.
struct DictationActionItem: Identifiable, Codable, Equatable {
    enum Category: String, Codable, CaseIterable {
        case misrecognition, vocabGap, punctuation, truncation, duplication, other
        var label: String {
            switch self {
            case .misrecognition: return "Misheard"
            case .vocabGap:       return "Vocab gap"
            case .punctuation:    return "Punctuation"
            case .truncation:     return "Cut off"
            case .duplication:    return "Duplicated"
            case .other:          return "Note"
            }
        }
        var icon: String {
            switch self {
            case .misrecognition: return "ear.trianglebadge.exclamationmark"
            case .vocabGap:       return "character.book.closed"
            case .punctuation:    return "text.badge.checkmark"
            case .truncation:     return "scissors"
            case .duplication:    return "doc.on.doc"
            case .other:          return "sparkles"
            }
        }
    }
    enum Severity: String, Codable { case low, medium, high }
    enum Status: String, Codable { case open, accepted, dismissed }

    var id = UUID()
    var createdAt = Date()
    var dictationId: String?
    var category: Category
    var severity: Severity
    var excerpt: String
    var issue: String
    var suggestion: String
    /// For directly-applicable casing/spelling fixes: the phrase as heard and the
    /// exact form to restore. When both are present, accepting the item writes a
    /// live correction into `DictationOverrides`.
    var spokenForm: String?
    var correctedForm: String?
    var status: Status = .open
    /// The exact decision that was reached when this item was resolved — written
    /// on accept/dismiss so the record shows precisely what was changed and when.
    var resolution: Resolution?

    /// What was actually decided and done for this item. Persisted alongside the
    /// item so the resolved history is a faithful audit trail, not just a status.
    struct Resolution: Codable, Equatable {
        enum Kind: String, Codable { case applied, acknowledged, dismissed }
        var kind: Kind
        var decidedAt: Date
        /// One-line human description of the exact change (before→after included).
        var detail: String
        /// For `applied` items: the live correction that was written.
        var spoken: String?
        var canonical: String?
        /// If the applied correction overwrote an earlier override, what it replaced.
        var replacedCanonical: String?
    }

    var isApplicable: Bool {
        guard let s = spokenForm, let c = correctedForm else { return false }
        return !s.trimmingCharacters(in: .whitespaces).isEmpty
            && !c.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Exactly what will happen when this item is accepted — surfaced verbatim in
    /// the UI so accepting is never a mystery.
    var plannedEffect: String {
        if isApplicable, let s = spokenForm, let c = correctedForm {
            return "Adds a live correction to the recognizer: “\(s)” → “\(c)”. It takes effect on your very next dictation and is saved to dictation_overrides.json (reversible by reopening this item)."
        }
        return "Records your decision to the timeline and files this note under Resolved. No automatic change is made to the recognizer — this one needs a manual edit if you want it applied."
    }
}

/// A single entry in the running timeline of everything the review learned and
/// every change it made — discoveries and decisions alike. This is the durable
/// record you can scroll back through to see how the corrector improved.
struct DictationReviewEvent: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case reviewRan, flagged, applied, acknowledged, dismissed, reopened, cleared
        var label: String {
            switch self {
            case .reviewRan:    return "Review ran"
            case .flagged:      return "Flagged"
            case .applied:      return "Correction applied"
            case .acknowledged: return "Accepted"
            case .dismissed:    return "Dismissed"
            case .reopened:     return "Reopened"
            case .cleared:      return "Cleared resolved"
            }
        }
        var icon: String {
            switch self {
            case .reviewRan:    return "clock.arrow.circlepath"
            case .flagged:      return "flag.fill"
            case .applied:      return "checkmark.seal.fill"
            case .acknowledged: return "checkmark"
            case .dismissed:    return "xmark"
            case .reopened:     return "arrow.uturn.backward"
            case .cleared:      return "trash"
            }
        }
    }
    var id = UUID()
    var at = Date()
    var kind: Kind
    var itemId: UUID?
    var category: String?
    var severity: String?
    /// One-line human summary shown as the timeline row title.
    var summary: String
    /// The exact change / before→after, shown as the row's secondary line.
    var detail: String?
    var dayStart: Date?
}

/// A single run of the daily review — bookkeeping so we don't re-review a day and
/// can show "last reviewed …" in the UI.
struct DictationReview: Identifiable, Codable, Equatable {
    var id = UUID()
    var ranAt = Date()
    var dayStart: Date
    var dictationCount: Int
    var flagged: Int
    var summary: String
    var truncated: Bool = false
}

// MARK: - Review store + scheduler

/// Runs an intelligent daily pass over everything dictated that day: a headless
/// Opus agent reads each transcript the way a human would, flags the ones that
/// look misrecognized or wrong, and proposes fixes surfaced as action items in
/// the Improvements tab. Accepting a casing/spelling fix feeds it straight back
/// into the live corrector.
@MainActor
@Observable final class DictationReviewStore {
    static let shared = DictationReviewStore()

    private(set) var items: [DictationActionItem] = []
    private(set) var reviews: [DictationReview] = []
    private(set) var events: [DictationReviewEvent] = []
    var isRunning = false
    var lastError: String?
    var lastRunDayLabel: String = ""

    /// Auto-run the review once a day at `hourOfDay` (local). Persisted in defaults.
    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "dictationReviewEnabled") }
    }
    var hourOfDay: Int {
        didSet { UserDefaults.standard.set(hourOfDay, forKey: "dictationReviewHour") }
    }

    private var tickTimer: Timer?
    private let maxPerReview = 150
    private let maxEvents = 3000

    private var storeURL: URL {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("dictation_review.json")
    }

    private struct Persisted: Codable {
        var items: [DictationActionItem]
        var reviews: [DictationReview]
        var events: [DictationReviewEvent]?
    }

    init() {
        let def = UserDefaults.standard
        enabled = def.object(forKey: "dictationReviewEnabled") == nil ? true : def.bool(forKey: "dictationReviewEnabled")
        hourOfDay = def.object(forKey: "dictationReviewHour") == nil ? 21 : def.integer(forKey: "dictationReviewHour")
        load()
        start()
    }

    func start() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        tick()
    }

    private func tick() {
        guard enabled, !isRunning else { return }
        let cal = Calendar.current
        let now = Date()
        guard cal.component(.hour, from: now) >= hourOfDay else { return }
        let today = cal.startOfDay(for: now)
        guard !hasReview(forDayStart: today) else { return }
        Task { await runReview(day: today) }
    }

    // MARK: Derived

    var openItems: [DictationActionItem] {
        items.filter { $0.status == .open }
            .sorted { severityRank($0.severity) > severityRank($1.severity) }
    }
    var resolvedItems: [DictationActionItem] {
        items.filter { $0.status != .open }.sorted { $0.createdAt > $1.createdAt }
    }
    var latestReview: DictationReview? { reviews.max { $0.ranAt < $1.ranAt } }

    /// Newest-first timeline for display.
    var timeline: [DictationReviewEvent] { events.sorted { $0.at > $1.at } }

    /// How many live corrections the review has taught the recognizer.
    var correctionsLearnedCount: Int {
        items.filter { $0.status == .accepted && $0.resolution?.kind == .applied }.count
    }
    /// Total items the review has resolved (applied, acknowledged, or dismissed).
    var resolvedCount: Int { items.filter { $0.status != .open }.count }
    /// Total items ever flagged across all reviews.
    var flaggedCount: Int { items.count }

    func hasReview(forDayStart day: Date) -> Bool {
        reviews.contains { Calendar.current.isDate($0.dayStart, inSameDayAs: day) }
    }

    private func severityRank(_ s: DictationActionItem.Severity) -> Int {
        switch s { case .high: return 3; case .medium: return 2; case .low: return 1 }
    }

    // MARK: Actions

    func accept(_ item: DictationActionItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let now = Date()
        if item.isApplicable, let s = item.spokenForm, let c = item.correctedForm {
            let prior = DictationOverrides.priorCanonical(for: s)
            DictationOverrides.add(spoken: s, canonical: c)
            DictationCorrector.reloadUserOverrides()
            let detail = prior == nil
                ? "“\(s)” → “\(c)”"
                : "“\(s)” → “\(c)” (was “\(prior!)”)"
            items[i].resolution = .init(kind: .applied, decidedAt: now,
                                        detail: detail, spoken: s, canonical: c,
                                        replacedCanonical: prior)
            items[i].status = .accepted
            log(.applied, for: items[i],
                summary: "Applied correction “\(s)” → “\(c)”",
                detail: prior == nil ? "New live correction added to the recognizer."
                                     : "Replaced earlier correction “\(prior!)”.")
        } else {
            items[i].resolution = .init(kind: .acknowledged, decidedAt: now,
                                        detail: "Accepted; no automatic recognizer change.",
                                        spoken: nil, canonical: nil, replacedCanonical: nil)
            items[i].status = .accepted
            log(.acknowledged, for: items[i],
                summary: "Accepted: \(shortTitle(item))",
                detail: item.suggestion.isEmpty ? nil : "Suggested: \(item.suggestion)")
        }
        save()
    }

    func dismiss(_ item: DictationActionItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].resolution = .init(kind: .dismissed, decidedAt: Date(),
                                    detail: "Dismissed — not a real error / no change wanted.",
                                    spoken: nil, canonical: nil, replacedCanonical: nil)
        items[i].status = .dismissed
        log(.dismissed, for: items[i], summary: "Dismissed: \(shortTitle(item))", detail: nil)
        save()
    }

    func reopen(_ item: DictationActionItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let hadApplied = item.status == .accepted && item.resolution?.kind == .applied
        if item.isApplicable, hadApplied, let s = item.spokenForm {
            DictationOverrides.remove(spoken: s)
            DictationCorrector.reloadUserOverrides()
        }
        items[i].resolution = nil
        items[i].status = .open
        log(.reopened, for: items[i],
            summary: "Reopened: \(shortTitle(item))",
            detail: hadApplied ? "Live correction “\(item.spokenForm ?? "")” removed from the recognizer." : nil)
        save()
    }

    func clearResolved() {
        let n = items.filter { $0.status != .open }.count
        items.removeAll { $0.status != .open }
        if n > 0 {
            log(.cleared, for: nil, summary: "Cleared \(n) resolved item\(n == 1 ? "" : "s")",
                detail: "Removed from the list. Timeline history is kept.")
        }
        save()
    }

    // MARK: Telemetry

    private func shortTitle(_ item: DictationActionItem) -> String {
        let base = item.excerpt.isEmpty ? item.issue : item.excerpt
        let flat = base.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 80 ? String(flat.prefix(80)) + "…" : flat
    }

    private func log(_ kind: DictationReviewEvent.Kind, for item: DictationActionItem?,
                     summary: String, detail: String?, dayStart: Date? = nil) {
        events.append(DictationReviewEvent(
            kind: kind, itemId: item?.id,
            category: item?.category.label, severity: item?.severity.rawValue,
            summary: summary, detail: detail, dayStart: dayStart))
        if events.count > maxEvents { events.removeFirst(events.count - maxEvents) }
    }

    // MARK: The review run

    func runReviewToday() { Task { await runReview(day: Calendar.current.startOfDay(for: Date())) } }
    func runReviewYesterday() {
        let y = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date()))!
        Task { await runReview(day: y) }
    }

    func runReview(day: Date) async {
        guard !isRunning else { return }
        isRunning = true
        lastError = nil
        defer { isRunning = false }

        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start)!
        lastRunDayLabel = Self.dayFormatter.string(from: start)

        let all = DictationStore.shared.rows(from: start, to: end)
            .filter { !$0.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let truncated = all.count > maxPerReview
        let batch = Array(all.prefix(maxPerReview))

        guard !batch.isEmpty else {
            record(DictationReview(dayStart: start, dictationCount: 0, flagged: 0,
                                   summary: "No dictation recorded on this day."), items: [])
            return
        }

        let prompt = Self.buildPrompt(batch, dayLabel: lastRunDayLabel)
        do {
            let result = try await ClaudeCLI.run(
                ["-p", prompt, "--model", "opus", "--output-format", "text"],
                cwd: NSHomeDirectory(), timeout: 300)
            let text = result.stdout.isEmpty ? result.stderr : result.stdout
            guard let parsed = Self.parse(text, batch: batch) else {
                lastError = "Couldn't parse the review agent's reply."
                return
            }
            record(DictationReview(dayStart: start, dictationCount: batch.count,
                                   flagged: parsed.items.count, summary: parsed.summary,
                                   truncated: truncated),
                   items: parsed.items)
        } catch {
            lastError = "Review agent failed: \(error.localizedDescription)"
        }
    }

    private func record(_ review: DictationReview, items newItems: [DictationActionItem]) {
        // Replace any prior review + its open items for the same day (a manual
        // re-run supersedes the earlier pass; accepted/dismissed items are kept).
        reviews.removeAll { Calendar.current.isDate($0.dayStart, inSameDayAs: review.dayStart) }
        reviews.append(review)
        items.append(contentsOf: newItems)

        let dayLabel = Self.dayFormatter.string(from: review.dayStart)
        log(.reviewRan, for: nil,
            summary: "Reviewed \(review.dictationCount) dictation\(review.dictationCount == 1 ? "" : "s") from \(dayLabel)",
            detail: newItems.isEmpty ? "Nothing flagged — transcripts look clean."
                                     : "\(newItems.count) item\(newItems.count == 1 ? "" : "s") flagged\(review.truncated ? " (capped at \(maxPerReview))" : "").",
            dayStart: review.dayStart)
        for it in newItems {
            log(.flagged, for: it,
                summary: "Flagged (\(it.category.label), \(it.severity.rawValue)): \(shortTitle(it))",
                detail: it.isApplicable ? "Proposed correction “\(it.spokenForm ?? "")” → “\(it.correctedForm ?? "")”."
                                        : (it.suggestion.isEmpty ? nil : "Suggestion: \(it.suggestion)"),
                dayStart: review.dayStart)
        }
        save()
    }

    // MARK: Prompt + parsing

    static func buildPrompt(_ rows: [DictationStore.Row], dayLabel: String) -> String {
        let tf = DateFormatter(); tf.dateFormat = "HH:mm"
        var lines: [String] = []
        for (i, r) in rows.enumerated() {
            let secs = String(format: "%.1fs", r.durationMs / 1000)
            let flags = [r.canceled ? "canceled" : nil, r.wasSent ? "sent" : nil,
                         r.dupSuppressed > 0 ? "dupSuppressed=\(r.dupSuppressed)" : nil]
                .compactMap { $0 }.joined(separator: ",")
            let text = r.finalText.replacingOccurrences(of: "\n", with: " ")
            lines.append("[\(i)] \(tf.string(from: r.startedAt)) (\(secs), \(r.source)\(flags.isEmpty ? "" : ", \(flags)")): \(text)")
        }
        let transcripts = lines.joined(separator: "\n")

        return """
        [ClaudeElite: Daily Dictation Review]

        You are reviewing one developer's voice-dictation transcripts from \(dayLabel).
        Each numbered line is one dictation, already passed through a deterministic
        casing corrector for known code identifiers. Read them the way a careful human
        would and flag ONLY the ones that look genuinely wrong — likely speech-to-text
        misrecognitions, a project/tech term the recognizer clearly didn't know, a
        sentence that was cut off, an obviously duplicated span, or garbled words that
        don't fit the surrounding context. Do NOT flag informal phrasing, filler
        words, or anything that merely reads casually — only real recognition errors.

        For each flagged dictation, propose the concrete fix. When the fix is a
        specific word/phrase that was misheard AND you know the exact intended
        spelling/casing (e.g. a tool, app, or code identifier), fill in
        "spoken_form" (the phrase exactly as it was transcribed, lowercased) and
        "corrected_form" (the exact intended text) so it can be applied to the
        corrector automatically. Leave those null when the fix isn't a clean
        word-for-word substitution.

        Transcripts:
        \(transcripts)

        Reply with a one-line summary of the day's dictation quality, then a fenced
        block exactly like this (raw JSON only, no trailing commentary):

        ```dictation-review-json
        {
          "summary": "<one sentence>",
          "items": [
            {
              "index": <the [N] of the dictation>,
              "category": "<misrecognition|vocab_gap|punctuation|truncation|duplication|other>",
              "severity": "<low|medium|high>",
              "excerpt": "<the exact suspect span from the transcript>",
              "issue": "<what looks wrong and why>",
              "suggestion": "<the corrected text or concrete action>",
              "spoken_form": "<phrase as transcribed, lowercased, or null>",
              "corrected_form": "<exact intended text, or null>"
            }
          ]
        }
        ```

        If nothing looks wrong, return an empty "items" array.
        """
    }

    struct Parsed { var summary: String; var items: [DictationActionItem] }

    static func parse(_ reply: String, batch: [DictationStore.Row]) -> Parsed? {
        let fences = ["```dictation-review-json", "```json", "```"]
        var json: String?
        for fence in fences {
            guard let start = reply.range(of: fence) else { continue }
            let tail = reply[start.upperBound...]
            guard let end = tail.range(of: "```") else { continue }
            json = String(tail[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        guard var raw = json, !raw.isEmpty else { return nil }
        if raw.hasPrefix("json\n") { raw.removeFirst("json\n".count) }
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawItems = obj["items"] as? [[String: Any]] ?? []
        var out: [DictationActionItem] = []
        for it in rawItems {
            let catRaw = (it["category"] as? String ?? "other")
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: " ", with: "").lowercased()
            let category: DictationActionItem.Category = {
                switch catRaw {
                case "misrecognition", "misheard": return .misrecognition
                case "vocabgap", "vocab": return .vocabGap
                case "punctuation": return .punctuation
                case "truncation", "cutoff": return .truncation
                case "duplication", "duplicate": return .duplication
                default: return .other
                }
            }()
            let sevRaw = (it["severity"] as? String ?? "medium").lowercased()
            let severity = DictationActionItem.Severity(rawValue: sevRaw) ?? .medium
            let excerpt = (it["excerpt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let issue = (it["issue"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suggestion = (it["suggestion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !issue.isEmpty || !suggestion.isEmpty else { continue }

            var dictId: String?
            if let idx = (it["index"] as? Int) ?? (it["index"] as? NSNumber)?.intValue,
               idx >= 0, idx < batch.count {
                dictId = batch[idx].id
            }
            func nonEmpty(_ s: Any?) -> String? {
                guard let v = s as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty,
                      v.lowercased() != "null" else { return nil }
                return v
            }
            out.append(DictationActionItem(
                dictationId: dictId, category: category, severity: severity,
                excerpt: excerpt, issue: issue, suggestion: suggestion,
                spokenForm: nonEmpty(it["spoken_form"])?.lowercased(),
                correctedForm: nonEmpty(it["corrected_form"])))
        }
        return Parsed(summary: summary, items: out)
    }

    // MARK: Persistence

    private func load() {
        guard let d = try? Data(contentsOf: storeURL),
              let p = try? JSONDecoder().decode(Persisted.self, from: d) else { return }
        items = p.items
        reviews = p.reviews
        events = p.events ?? []
    }

    private func save() {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(Persisted(items: items, reviews: reviews, events: events)) {
            try? d.write(to: storeURL)
        }
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEEE, MMM d"; return f
    }()
}
