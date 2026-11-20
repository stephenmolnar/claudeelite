import Foundation
import SwiftUI

/// One-shot wrapper for `claude` subcommands (mcp, agents, plugin, doctor, auth).
/// Spawns the CLI, collects stdout, returns it. No streaming — these are quick
/// admin commands, not chat turns.
enum ClaudeCLI {
    struct Result {
        let stdout: String
        let stderr: String
        let exitCode: Int32
    }

    /// Run claude with args and return captured output.
    static func run(_ args: [String], cwd: String = NSHomeDirectory(),
                    timeout: TimeInterval = 30) async throws -> Result {
        try await withCheckedThrowingContinuation { cont in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ClaudeBinary.path)
            proc.arguments = args
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)

            let outPipe = Pipe(); let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            var out = Data(); var err = Data()
            outPipe.fileHandleForReading.readabilityHandler = { h in out.append(h.availableData) }
            errPipe.fileHandleForReading.readabilityHandler = { h in err.append(h.availableData) }

            proc.terminationHandler = { p in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: Result(
                    stdout: String(data: out, encoding: .utf8) ?? "",
                    stderr: String(data: err, encoding: .utf8) ?? "",
                    exitCode: p.terminationStatus
                ))
            }

            do { try proc.run() } catch { cont.resume(throwing: error); return }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    // MARK: - High-level helpers

    static func mcpList() async -> [MCPServer] {
        let r = try? await run(["mcp", "list"], timeout: 15)
        return parseMcpList((r?.stdout ?? "") + (r?.stderr ?? ""))
    }

    static func mcpGet(_ name: String) async -> String {
        (try? await run(["mcp", "get", name]).stdout) ?? ""
    }

    static func mcpRemove(_ name: String) async -> Bool {
        let r = try? await run(["mcp", "remove", name])
        return r?.exitCode == 0
    }

    static func agentsList(workingDir: String) async -> String {
        (try? await run(["agents"], cwd: workingDir).stdout) ?? ""
    }

    static func pluginList() async -> String {
        (try? await run(["plugin", "list"]).stdout) ?? ""
    }

    static func doctor() async -> String {
        let r = try? await run(["doctor"], timeout: 60)
        return ((r?.stdout ?? "") + (r?.stderr ?? ""))
    }

    static func version() async -> String {
        let r = try? await run(["--version"], timeout: 5)
        return r?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

// MARK: - MCP server model + parser

struct MCPServer: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let transport: String   // http / stdio / sse / ??
    let url: String
    var status: Status

    enum Status: String {
        case ok, needsAuth, error, unknown
        var color: Color {
            switch self {
            case .ok: return Theme.success
            case .needsAuth: return Theme.warning
            case .error: return Theme.error
            case .unknown: return Theme.dimText
            }
        }
        var label: String {
            switch self {
            case .ok: return "Connected"
            case .needsAuth: return "Needs auth"
            case .error: return "Error"
            case .unknown: return "Unknown"
            }
        }
    }
}

func parseMcpList(_ output: String) -> [MCPServer] {
    // Format: "<name>: <url> - <status>"
    var out: [MCPServer] = []
    for raw in output.split(separator: "\n") {
        let line = String(raw).trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, line.contains(":"), line.contains(" - ") else { continue }
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard let dash = rest.range(of: " - ") else { continue }
        let url = String(rest[..<dash.lowerBound]).trimmingCharacters(in: .whitespaces)
        let statusRaw = String(rest[dash.upperBound...]).trimmingCharacters(in: .whitespaces).lowercased()
        let status: MCPServer.Status =
            statusRaw.contains("needs") ? .needsAuth :
            statusRaw.contains("ok") || statusRaw.contains("connect") ? .ok :
            statusRaw.contains("error") || statusRaw.contains("fail") ? .error : .unknown
        let transport = url.hasPrefix("http") ? "http" : "stdio"
        out.append(.init(name: name, transport: transport, url: url, status: status))
    }
    return out
}

// MARK: - Shared rate-limit state

@MainActor
@Observable final class RateLimitStore {
    static let shared = RateLimitStore()
    var status: String = ""
    var utilization: Double = 0
    var resetsAt: Date?

    func update(status: String, utilization: Double, resetsAt: Date?) {
        self.status = status
        self.utilization = utilization
        self.resetsAt = resetsAt
    }

    var humanResetIn: String? {
        guard let r = resetsAt else { return nil }
        let secs = r.timeIntervalSinceNow
        if secs <= 0 { return nil }
        let h = Int(secs) / 3600
        let m = (Int(secs) % 3600) / 60
        if h > 24 { return "\(h/24)d \(h%24)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}

// MARK: - Usage analytics store

@MainActor
@Observable final class UsageStore {
    static let shared = UsageStore()

    struct Entry: Identifiable, Codable {
        var id: UUID = UUID()
        let sessionId: UUID
        let timestamp: Date
        let model: String
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let costUsd: Double
        /// Working directory from the CLI jsonl — populated by the historical
        /// importer so we can attribute spend by project. Optional for
        /// backward compatibility with entries written before attribution existed.
        var projectPath: String? = nil
        /// True when `costUsd` came directly from Anthropic's `total_cost_usd`
        /// field in a stream-json `result` event. False when it's a local
        /// list-price estimate applied to token counts by HistoricalImporter —
        /// which is most of your history since regular CLI sessions don't
        /// record cost in the jsonl. Default true keeps backward-compat with
        /// live-captured entries from before this field existed.
        var costIsExact: Bool = true
        /// ChatEvent.id of the turnResult event this billing row corresponds
        /// to. Lets `TicketStore.cost(for:)` go from a linked event → cost
        /// without timestamp-window matching. Only populated for live ClaudeElite
        /// turns; HistoricalImporter has no ChatEvent so it stays nil.
        var eventId: UUID? = nil
    }

    var entries: [Entry] = []

    private var storePath: String {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("usage.json").path
    }

    init() { load() }

    func record(sessionId: UUID, model: String, input: Int, output: Int,
                cacheRead: Int, cacheWrite: Int, costUsd: Double,
                costIsExact: Bool = true,
                eventId: UUID? = nil) {
        entries.append(.init(sessionId: sessionId, timestamp: Date(),
                             model: model, inputTokens: input,
                             outputTokens: output, cacheReadTokens: cacheRead,
                             cacheWriteTokens: cacheWrite, costUsd: costUsd,
                             costIsExact: costIsExact, eventId: eventId))
        save()
    }

    /// Sum cost across the billing entries whose `eventId` is in `ids`.
    /// Used by TicketStore to compute cost-per-ticket without timestamp matching.
    func costByEventIds(_ ids: Set<UUID>) -> (total: Double, byModel: [String: Double], anyEstimated: Bool, turns: Int) {
        guard !ids.isEmpty else { return (0, [:], false, 0) }
        var total: Double = 0
        var byModel: [String: Double] = [:]
        var anyEst = false
        var turns = 0
        for e in entries {
            guard let eid = e.eventId, ids.contains(eid) else { continue }
            total += e.costUsd
            byModel[e.model, default: 0] += e.costUsd
            if !e.costIsExact { anyEst = true }
            turns += 1
        }
        return (total, byModel, anyEst, turns)
    }

    /// Has any of the currently-loaded history got estimated costs in it?
    /// Drives the `~` prefix and tooltips on lifetime totals.
    var hasEstimatedEntries: Bool {
        entries.contains { !$0.costIsExact }
    }

    /// Exact vs estimated slice of lifetime totals so the UI can footnote
    /// which portion of the headline number came from which source.
    var lifetimeBySource: (exact: Double, estimated: Double) {
        entries.reduce(into: (0.0, 0.0)) { acc, e in
            if e.costIsExact { acc.0 += e.costUsd } else { acc.1 += e.costUsd }
        }
    }

    // MARK: - Per-session aggregator

    /// One session's full cost profile, derived from every assistant turn
    /// recorded under its `sessionId`.
    struct SessionCostSummary: Identifiable, Hashable {
        let id: UUID                    // sessionId
        let firstSeen: Date
        let lastSeen: Date
        let projectPath: String?
        let turns: Int                   // assistant messages in this session
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let costUsd: Double              // sum of per-turn costUsd
        let byModel: [String: Int]       // model id → turn count
        let dominantModel: String
        let anyEstimated: Bool           // at least one turn lacks total_cost_usd
        let allExact: Bool

        var durationSeconds: TimeInterval { lastSeen.timeIntervalSince(firstSeen) }
        var avgCostPerTurn: Double { turns > 0 ? costUsd / Double(turns) : 0 }
        var totalTokens: Int {
            inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
        }

        /// How much of the "reading" side came from cache hits vs fresh input.
        /// High ratio = the CLI reused context efficiently across turns.
        var cacheHitRatio: Double {
            let readsAndFreshInput = inputTokens + cacheReadTokens
            guard readsAndFreshInput > 0 else { return 0 }
            return Double(cacheReadTokens) / Double(readsAndFreshInput)
        }

        /// Dollar savings vs the counterfactual where every cache-read token
        /// had been paid at the full input rate. Uses the dominant model's
        /// price table — close enough for a session-level sanity check.
        func cacheSavings() -> Double {
            let p = HistoricalImporter.priceFor(dominantModel)
            let hypothetical = Double(cacheReadTokens) * p.inPerM / 1_000_000
            let actual = Double(cacheReadTokens) * p.cacheReadPerM / 1_000_000
            return max(0, hypothetical - actual)
        }

        /// For display — split the total cost into four buckets matching the
        /// price model, so users can see which component drove the bill.
        func costBreakdown() -> (input: Double, output: Double, cacheR: Double, cacheW: Double) {
            let p = HistoricalImporter.priceFor(dominantModel)
            let inputCost  = Double(inputTokens)      * p.inPerM        / 1_000_000
            let outputCost = Double(outputTokens)     * p.outPerM       / 1_000_000
            let crCost     = Double(cacheReadTokens)  * p.cacheReadPerM / 1_000_000
            let cwCost     = Double(cacheWriteTokens) * p.cacheWritePerM / 1_000_000
            return (inputCost, outputCost, crCost, cwCost)
        }
    }

    /// Every session, aggregated. Expensive to compute over 133K entries, so
    /// callers should cache it; this is O(N) once.
    func sessionSummaries() -> [SessionCostSummary] {
        let grouped = Dictionary(grouping: entries, by: { $0.sessionId })
        return grouped.compactMap { sid, items in
            guard let first = items.map(\.timestamp).min(),
                  let last  = items.map(\.timestamp).max(),
                  let firstItem = items.first else { return nil }
            var byModel: [String: Int] = [:]
            var inp = 0, out = 0, cr = 0, cw = 0
            var cost = 0.0
            var anyEst = false
            var allExact = true
            var project: String? = firstItem.projectPath
            for e in items {
                inp += e.inputTokens
                out += e.outputTokens
                cr  += e.cacheReadTokens
                cw  += e.cacheWriteTokens
                cost += e.costUsd
                byModel[e.model, default: 0] += 1
                if !e.costIsExact { anyEst = true; allExact = false }
                if project == nil { project = e.projectPath }
            }
            let dominant = byModel.max(by: { $0.value < $1.value })?.key ?? firstItem.model
            return SessionCostSummary(
                id: sid, firstSeen: first, lastSeen: last,
                projectPath: project, turns: items.count,
                inputTokens: inp, outputTokens: out,
                cacheReadTokens: cr, cacheWriteTokens: cw,
                costUsd: cost, byModel: byModel, dominantModel: dominant,
                anyEstimated: anyEst, allExact: allExact
            )
        }
        .sorted { $0.costUsd > $1.costUsd }
    }

    /// Per-turn rows for one session, chronological.
    func entriesForSession(_ sid: UUID) -> [Entry] {
        entries.filter { $0.sessionId == sid }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Bulk-import historical entries with caller-supplied timestamps, used by
    /// HistoricalImporter when seeding from the CLI's jsonl session logs.
    /// One disk write for the whole batch.
    func importBatch(_ newEntries: [Entry]) {
        entries.append(contentsOf: newEntries)
        entries.sort { $0.timestamp < $1.timestamp }
        save()
    }

    /// Wipe everything — called during schema migrations so the importer can
    /// re-populate with the new shape.
    func resetAll() {
        entries.removeAll()
        save()
    }

    /// Lifetime totals across every entry.
    var lifetime: (input: Int, output: Int, cacheRead: Int, cacheWrite: Int, cost: Double) {
        entries.reduce(into: (0, 0, 0, 0, 0.0)) { acc, e in
            acc.0 += e.inputTokens; acc.1 += e.outputTokens
            acc.2 += e.cacheReadTokens; acc.3 += e.cacheWriteTokens
            acc.4 += e.costUsd
        }
    }

    func totalCostLast(days: Int) -> Double {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        return entries.filter { $0.timestamp >= cutoff }.reduce(0) { $0 + $1.costUsd }
    }

    func byModel() -> [(String, Double)] {
        Dictionary(grouping: entries, by: { $0.model })
            .map { ($0.key, $0.value.reduce(0) { $0 + $1.costUsd }) }
            .sorted { $0.1 > $1.1 }
    }

    struct ProjectRollup: Identifiable {
        var id: String { path }
        let path: String
        let name: String     // last path component, human-readable
        let cost: Double
        let sessions: Int
        let entries: Int
        let tokens: Int
        let lastActive: Date
    }

    /// Aggregates `entries` by `projectPath`. Pass `windowDays = 0` for all-time.
    func byProject(windowDays: Int = 0) -> [ProjectRollup] {
        let cutoff = windowDays > 0
            ? Date().addingTimeInterval(-Double(windowDays) * 86400)
            : Date.distantPast
        let window = entries.filter { $0.timestamp >= cutoff }
        let grouped = Dictionary(grouping: window, by: { $0.projectPath ?? "" })
        return grouped.compactMap { key, items in
            guard !key.isEmpty else { return nil }
            let cost = items.reduce(0) { $0 + $1.costUsd }
            let tokens = items.reduce(0) { $0 + $1.inputTokens + $1.outputTokens }
            let sessions = Set(items.map(\.sessionId)).count
            let last = items.map(\.timestamp).max() ?? .distantPast
            let name = (key as NSString).lastPathComponent
            return ProjectRollup(path: key, name: name, cost: cost,
                                 sessions: sessions, entries: items.count,
                                 tokens: tokens, lastActive: last)
        }
        .sorted { $0.cost > $1.cost }
    }

    func buckets(hours: Int, binMinutes: Int = 60) -> [(Date, Double)] {
        let cutoff = Date().addingTimeInterval(-Double(hours) * 3600)
        let recent = entries.filter { $0.timestamp >= cutoff }
        var bins: [Date: Double] = [:]
        let binSec = Double(binMinutes * 60)
        for e in recent {
            let bucket = Date(timeIntervalSince1970:
                floor(e.timestamp.timeIntervalSince1970 / binSec) * binSec)
            bins[bucket, default: 0] += e.costUsd
        }
        return bins.sorted { $0.key < $1.key }
    }

    private func load() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: storePath)),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data)
        else { return }
        entries = decoded
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        guard let data = try? enc.encode(entries) else { return }
        try? data.write(to: URL(fileURLWithPath: storePath))
    }
}
