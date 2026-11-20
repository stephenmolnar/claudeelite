import Foundation
import SwiftUI
import AppKit

/// State machine + persistence for project shares.
///
/// Holds the in-memory zip of a "pending" share, drives the share panel
/// UI, and persists per-share manifests to ~/Library/Application Support/
/// ClaudeElite/shares/ for the History tab.
@MainActor
@Observable
final class ProjectShareStore {
    static let shared = ProjectShareStore()

    enum Phase: Equatable {
        case idle
        case bundling(progress: Double, label: String)
        case ready
        case awaitingComposer
        case attaching
        case prompted
        case sent(at: Date)
        case failed(reason: String)
    }

    // MARK: - Public state

    var phase: Phase = .idle
    var pendingZip: Data?
    var pendingManifest: ProjectShareTelemetry.Payload?
    var pendingPrompt: String = ""
    var pendingProvider: String = "file"
    var pendingScope: ProjectShareBundler.BundleScope?
    var lastError: String?

    /// Past shares (manifest only — zip kept only when prefs.keepBundles).
    struct ShareRecord: Identifiable, Equatable {
        let id: String       // share_id
        var sentAt: Date
        var projectName: String
        var fileCount: Int
        var totalBytes: Int
        var sha256: String
        var manifestPath: String
        var bundlePath: String?
    }
    var history: [ShareRecord] = []

    // MARK: - Prefs (delegated to UserDefaults so they survive restart)

    private let d = UserDefaults.standard
    private let kVerbosity      = "share.telemetryVerbosity"
    private let kRedactPaths    = "share.redactPaths"
    private let kIncludeEmail   = "share.includeEmail"
    private let kIncludeRemote  = "share.includeGitRemote"
    private let kIncludeDevice  = "share.includeDeviceName"
    private let kKeepBundles    = "share.keepBundles"
    private let kBundleTTLDays  = "share.bundleTTLDays"
    private let kSecretsPolicy  = "share.secretsPolicy"
    private let kPerFileMB      = "share.perFileMaxMB"
    private let kTotalMB        = "share.totalMaxMB"
    private let kDefaultPreset  = "share.defaultPreset"
    private let kCustomPresets  = "share.customPresets"

    var verbosity: ProjectShareTelemetry.Verbosity {
        get { ProjectShareTelemetry.Verbosity(rawValue: d.string(forKey: kVerbosity) ?? "full") ?? .full }
        set { d.set(newValue.rawValue, forKey: kVerbosity) }
    }
    var redactPaths: Bool {
        get { d.object(forKey: kRedactPaths) as? Bool ?? false }
        set { d.set(newValue, forKey: kRedactPaths) }
    }
    var includeEmail: Bool {
        get { d.object(forKey: kIncludeEmail) as? Bool ?? true }
        set { d.set(newValue, forKey: kIncludeEmail) }
    }
    var includeGitRemote: Bool {
        get { d.object(forKey: kIncludeRemote) as? Bool ?? true }
        set { d.set(newValue, forKey: kIncludeRemote) }
    }
    var includeDeviceName: Bool {
        get { d.object(forKey: kIncludeDevice) as? Bool ?? true }
        set { d.set(newValue, forKey: kIncludeDevice) }
    }
    var keepBundles: Bool {
        get { d.bool(forKey: kKeepBundles) }
        set { d.set(newValue, forKey: kKeepBundles) }
    }
    var bundleTTLDays: Int {
        get { d.object(forKey: kBundleTTLDays) as? Int ?? 7 }
        set { d.set(newValue, forKey: kBundleTTLDays) }
    }
    var secretsPolicy: ProjectShareBundler.SecretsPolicy {
        get { ProjectShareBundler.SecretsPolicy(rawValue: d.string(forKey: kSecretsPolicy) ?? "redact") ?? .redact }
        set { d.set(newValue.rawValue, forKey: kSecretsPolicy) }
    }
    var perFileMaxMB: Int {
        get { d.object(forKey: kPerFileMB) as? Int ?? 1 }
        set { d.set(newValue, forKey: kPerFileMB) }
    }
    var totalMaxMB: Int {
        get { d.object(forKey: kTotalMB) as? Int ?? 25 }
        set { d.set(newValue, forKey: kTotalMB) }
    }
    var defaultPreset: String {
        get { d.string(forKey: kDefaultPreset) ?? "analyze" }
        set { d.set(newValue, forKey: kDefaultPreset) }
    }
    var customPresets: [String: String] {
        get { (d.dictionary(forKey: kCustomPresets) as? [String: String]) ?? [:] }
        set { d.set(newValue, forKey: kCustomPresets) }
    }

    // MARK: - Lifecycle

    private init() {
        loadHistory()
        pruneExpiredBundles()
    }

    // MARK: - Built-in prompt presets

    static let presets: [(id: String, name: String, body: String)] = [
        ("analyze", "Analyze", """
Hi! The attached zip was sent to you from Claude Elite. It contains a code project from Stephen — the MANIFEST.json at the root has machine-readable metadata, and README-FOR-AGENT.md has the same context in prose.

Please:
1. Skim the structure first — list what you see.
2. Then analyze the code: architecture, design choices, any smells, anything that looks unfinished or risky.
3. Flag anything that surprised you, and ask Stephen clarifying questions before suggesting changes.

Be terse, skip preamble, no “great question!” fluff.
"""),
        ("security-review", "Security review", """
Attached is a code bundle from Claude Elite. Treat this as an authorized security review.

For each file, scan for: injection vectors, auth/session handling flaws, secret leaks, unsafe deserialization, SSRF, broken access control, and ToS-area risks. Group findings by severity. Cite file paths and line ranges. Skip generic advice — only flag what's actually present.
"""),
        ("explain", "Explain to a junior", """
Attached is a code project. Walk a junior engineer through it like you're onboarding them: what it does, the major components, how they fit together, and the 3-5 things they should grok first. Use the file tree as your outline. Skip the trivial files.
"""),
        ("find-bug", "Find the bug", """
Attached is a code project. Stephen is hunting a bug. Read the README-FOR-AGENT.md for context, then form 3 hypotheses about where the bug likely is, ranked by probability. For each, name the specific file/lines and how you'd verify. Don't propose fixes until he confirms the hypothesis.
""")
    ]

    func presetBody(id: String) -> String {
        if let custom = customPresets[id], !custom.isEmpty { return custom }
        return Self.presets.first { $0.id == id }?.body ?? Self.presets[0].body
    }

    // MARK: - Compose payload

    func currentPrefs() -> ProjectShareTelemetry.PrefsSummary {
        ProjectShareTelemetry.PrefsSummary(
            verbosity: verbosity,
            redactPaths: redactPaths,
            includeEmail: includeEmail,
            includeGitRemote: includeGitRemote,
            includeDeviceName: includeDeviceName
        )
    }

    // MARK: - Build

    /// Kicks off bundling on a background queue. Returns immediately.
    /// Phase transitions: .bundling → .ready (or .failed).
    func startBundling(scope: ProjectShareBundler.BundleScope,
                       project: ProjectStore.Project,
                       primaryDir: String,
                       allDirs: [String],
                       presetId: String,
                       customPromptOverride: String?) {
        self.lastError = nil
        self.pendingZip = nil
        self.pendingManifest = nil
        self.pendingScope = scope
        self.phase = .bundling(progress: 0.0, label: "Starting…")

        let prompt = customPromptOverride ?? presetBody(id: presetId)
        self.pendingPrompt = prompt
        let prefs = currentPrefs()
        let initialManifest = ProjectShareTelemetry.capture(
            project: project, primaryDir: primaryDir,
            allDirs: allDirs, prefs: prefs
        )

        var s = scope
        s.secretsPolicy = secretsPolicy
        s.perFileMaxBytes = max(perFileMaxMB, 1) * 1_048_576
        s.totalMaxBytes   = max(totalMaxMB, 1) * 1_048_576

        // Snapshot the manifest renderers on the main actor so the
        // detached task doesn't need to hop back for them.
        let renderManifest: (ProjectShareTelemetry.Payload) -> Data = { p in
            ProjectShareTelemetry.manifestJSON(p)
        }
        let renderHeader: (ProjectShareTelemetry.Payload) -> String = { p in
            ProjectShareTelemetry.humanHeader(p, includePromptInstructions: true)
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try ProjectShareBundler.build(
                    scope: s,
                    telemetry: initialManifest,
                    renderManifest: renderManifest,
                    renderHumanHeader: renderHeader,
                    promptCaption: prompt,
                    progress: { pct, label in
                        Task { @MainActor in
                            self?.phase = .bundling(progress: pct, label: label)
                        }
                    }
                )
                await MainActor.run {
                    self?.pendingZip = result.zipData
                    self?.pendingManifest = result.manifest
                    self?.phase = .ready
                }
            } catch {
                await MainActor.run {
                    self?.lastError = error.localizedDescription
                    self?.phase = .failed(reason: error.localizedDescription)
                }
            }
        }
    }

    func cancel() {
        pendingZip = nil
        pendingManifest = nil
        pendingScope = nil
        pendingPrompt = ""
        phase = .idle
    }

    // MARK: - Persistence

    private var sharesDir: URL {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
            .appendingPathComponent("shares", isDirectory: true)
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support
    }

    func recordSent(provider: String) {
        guard let manifest = pendingManifest, let zip = pendingZip else { return }
        let dir = sharesDir.appendingPathComponent(manifest.shareId, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifestData = ProjectShareTelemetry.manifestJSON(manifest)
        try? manifestData.write(to: dir.appendingPathComponent("manifest.json"))
        try? pendingPrompt.write(to: dir.appendingPathComponent("prompt.txt"),
                                 atomically: true, encoding: .utf8)
        var bundlePath: String?
        if keepBundles {
            let zp = dir.appendingPathComponent("bundle.zip")
            try? zip.write(to: zp)
            bundlePath = zp.path
        }
        let rec = ShareRecord(
            id: manifest.shareId,
            sentAt: manifest.sentAt,
            projectName: manifest.project.name,
            fileCount: manifest.bundle.fileCount,
            totalBytes: manifest.bundle.totalBytes,
            sha256: manifest.bundle.sha256,
            manifestPath: dir.appendingPathComponent("manifest.json").path,
            bundlePath: bundlePath
        )
        history.insert(rec, at: 0)
        phase = .sent(at: Date())

        // Audit + replicate the share event.
        CopyAuditStore.shared.recordShare(
            shareId: manifest.shareId,
            sentAt: manifest.sentAt,
            projectName: manifest.project.name,
            projectId: manifest.project.projectId,
            scope: manifest.bundle.scope,
            fileCount: manifest.bundle.fileCount,
            totalBytes: manifest.bundle.totalBytes,
            tokenEstimate: manifest.bundle.tokenEstimate,
            languageBreakdown: manifest.bundle.languageBreakdown,
            bundleSHA256: manifest.bundle.sha256,
            redactionCount: manifest.bundle.redactedCount,
            provider: provider
        )
    }

    private func loadHistory() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: sharesDir,
                                                        includingPropertiesForKeys: nil) else {
            return
        }
        var loaded: [ShareRecord] = []
        for dir in entries where dir.hasDirectoryPath {
            let mp = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: mp),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let id = (obj["share_id"] as? String) ?? dir.lastPathComponent
            let sentISO = obj["sent_at_iso"] as? String ?? ""
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let sentAt = f.date(from: sentISO) ?? Date.distantPast
            let proj = (obj["project"] as? [String: Any])?["name"] as? String ?? "?"
            let bun = obj["bundle"] as? [String: Any] ?? [:]
            let fc = bun["file_count"] as? Int ?? 0
            let tb = bun["total_bytes"] as? Int ?? 0
            let sha = bun["sha256"] as? String ?? ""
            let zp = dir.appendingPathComponent("bundle.zip")
            let bundlePath: String? = fm.fileExists(atPath: zp.path) ? zp.path : nil
            loaded.append(ShareRecord(
                id: id, sentAt: sentAt, projectName: proj,
                fileCount: fc, totalBytes: tb, sha256: sha,
                manifestPath: mp.path, bundlePath: bundlePath
            ))
        }
        loaded.sort { $0.sentAt > $1.sentAt }
        self.history = loaded
    }

    private func pruneExpiredBundles() {
        guard keepBundles else {
            // If retention turned off, sweep all kept bundles right now.
            for r in history where r.bundlePath != nil {
                if let p = r.bundlePath { try? FileManager.default.removeItem(atPath: p) }
            }
            return
        }
        let cutoff = Date().addingTimeInterval(-Double(bundleTTLDays) * 86400)
        for r in history where (r.bundlePath != nil && r.sentAt < cutoff) {
            if let p = r.bundlePath { try? FileManager.default.removeItem(atPath: p) }
        }
    }
}
