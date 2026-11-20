import Foundation
import AppKit
import IOKit

/// Builds the "Pasted from Claude Elite" telemetry header that rides along
/// with every project share. Two presentations:
///   - `manifestJSON()` — machine-readable, embedded as MANIFEST.json
///   - `humanHeader()`  — markdown prose, embedded as README-FOR-AGENT.md
///                       and used as the prompt prefix for the receiving assistant.
enum ProjectShareTelemetry {

    // MARK: - Public payload

    struct Payload {
        var shareId: String
        var sentAt: Date
        var device: Device
        var user: User
        var app: AppVersion
        var project: ProjectInfo
        var bundle: BundleStats
        var prefs: PrefsSummary
    }

    struct Device {
        var hostname: String          // "Stephens-Mac-Studio.local"
        var friendlyName: String      // "Stephen's Mac Studio"
        var rawModel: String          // "Mac14,13"
        var friendlyModel: String     // "Mac Studio (M2 Ultra, 2023)"
        var osVersion: String         // "26.0.1"
        var osMarketing: String       // "macOS Tahoe"
        var chip: String              // "Apple M2 Ultra"
        var coreCount: Int
        var memoryGB: Int
        var timezone: String          // "America/New_York"
        var utcOffset: String         // "UTC-04:00"
        var localeId: String
    }

    struct User {
        var loginName: String
        var fullName: String
        var email: String?
    }

    struct AppVersion {
        var appName: String
        var appVersion: String
        var appBuild: String
        var claudeCodeVersion: String?
    }

    struct ProjectInfo {
        var name: String
        var projectId: String
        var primaryDirectory: String
        var allDirectories: [String]
        var gitBranch: String?
        var gitCommit: String?
        var gitDirty: Bool
        var gitRemote: String?
    }

    struct BundleStats {
        var scope: String              // "entire project" | "folder: Sources" | "file: Foo.swift"
        var rootPath: String
        var fileCount: Int
        var totalBytes: Int
        var skippedCount: Int
        var truncatedCount: Int
        var redactedCount: Int
        var languageBreakdown: [(label: String, percent: Int)]
        var tokenEstimate: Int
        var sha256: String
    }

    struct PrefsSummary {
        var verbosity: Verbosity
        var redactPaths: Bool
        var includeEmail: Bool
        var includeGitRemote: Bool
        var includeDeviceName: Bool
    }

    enum Verbosity: String {
        case full, minimal, off
    }

    // MARK: - Capture

    /// Snapshot the static parts (everything except bundle stats) so the
    /// bundler can fill in the rest after it finishes walking the tree.
    static func capture(
        project: ProjectStore.Project,
        primaryDir: String,
        allDirs: [String],
        prefs: PrefsSummary
    ) -> Payload {
        let dev = captureDevice()
        let user = captureUser(includeEmail: prefs.includeEmail)
        let app = captureApp()
        let proj = captureProject(project: project,
                                  primary: primaryDir,
                                  all: allDirs,
                                  includeRemote: prefs.includeGitRemote)
        return Payload(
            shareId: makeShareId(),
            sentAt: Date(),
            device: dev,
            user: user,
            app: app,
            project: proj,
            bundle: BundleStats(
                scope: "entire project",
                rootPath: primaryDir,
                fileCount: 0, totalBytes: 0,
                skippedCount: 0, truncatedCount: 0, redactedCount: 0,
                languageBreakdown: [],
                tokenEstimate: 0,
                sha256: ""
            ),
            prefs: prefs
        )
    }

    // MARK: - Rendering

    static func manifestJSON(_ p: Payload) -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let null = NSNull()
        var device: [String: Any] = [
            "hostname": p.prefs.includeDeviceName ? p.device.hostname : "<redacted>",
            "friendly_name": p.prefs.includeDeviceName ? p.device.friendlyName : "<redacted>",
            "raw_model": p.device.rawModel,
            "friendly_model": p.device.friendlyModel,
            "os_version": p.device.osVersion,
            "os_marketing": p.device.osMarketing,
            "chip": p.device.chip,
            "core_count": p.device.coreCount,
            "memory_gb": p.device.memoryGB,
            "timezone": p.device.timezone,
            "utc_offset": p.device.utcOffset,
            "locale": p.device.localeId
        ]
        var user: [String: Any] = [
            "login": p.user.loginName,
            "full_name": p.user.fullName
        ]
        user["email"] = p.user.email.map { $0 as Any } ?? (null as Any)
        var app: [String: Any] = [
            "name": p.app.appName,
            "version": p.app.appVersion,
            "build": p.app.appBuild
        ]
        app["claude_code_version"] = p.app.claudeCodeVersion.map { $0 as Any } ?? (null as Any)
        var project: [String: Any] = [
            "name": p.project.name,
            "id": p.project.projectId,
            "primary_directory": redactPath(p.project.primaryDirectory, on: p.prefs.redactPaths),
            "all_directories": p.project.allDirectories.map {
                redactPath($0, on: p.prefs.redactPaths)
            },
            "git_dirty": p.project.gitDirty
        ]
        project["git_branch"] = p.project.gitBranch.map { $0 as Any } ?? (null as Any)
        project["git_commit"] = p.project.gitCommit.map { $0 as Any } ?? (null as Any)
        project["git_remote"] = p.project.gitRemote.map { $0 as Any } ?? (null as Any)
        _ = device  // silence unused var warning if any
        let dict: [String: Any] = [
            "schema": "claude-elite-share/v1",
            "share_id": p.shareId,
            "sent_at_iso": iso.string(from: p.sentAt),
            "sent_at_local": localTimestamp(p.sentAt, tz: p.device.timezone),
            "device": device,
            "user": user,
            "app": app,
            "project": project,
            "bundle": [
                "scope": p.bundle.scope,
                "root": redactPath(p.bundle.rootPath, on: p.prefs.redactPaths),
                "file_count": p.bundle.fileCount,
                "total_bytes": p.bundle.totalBytes,
                "skipped_count": p.bundle.skippedCount,
                "truncated_count": p.bundle.truncatedCount,
                "redacted_count": p.bundle.redactedCount,
                "language_breakdown": p.bundle.languageBreakdown.map { ["lang": $0.label, "pct": $0.percent] },
                "token_estimate": p.bundle.tokenEstimate,
                "sha256": p.bundle.sha256
            ],
            "preferences": [
                "verbosity": p.prefs.verbosity.rawValue,
                "redact_paths": p.prefs.redactPaths,
                "include_email": p.prefs.includeEmail,
                "include_git_remote": p.prefs.includeGitRemote,
                "include_device_name": p.prefs.includeDeviceName
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: dict,
                                            options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    /// Human-prose header. Suitable as the README at the bundle root AND as
    /// the prompt prefix copied alongside the zip.
    static func humanHeader(_ p: Payload, includePromptInstructions: Bool = false) -> String {
        switch p.prefs.verbosity {
        case .off:
            return minimalHeader(p, instructions: includePromptInstructions)
        case .minimal:
            return minimalHeader(p, instructions: includePromptInstructions)
        case .full:
            return fullHeader(p, instructions: includePromptInstructions)
        }
    }

    private static func fullHeader(_ p: Payload, instructions: Bool) -> String {
        var lines: [String] = []
        let device = p.prefs.includeDeviceName
            ? p.device.friendlyName
            : "a Mac"
        lines.append("---")
        lines.append("**📦 Pasted from Claude Elite — \(device)**")
        lines.append("")
        lines.append("This bundle was sent from **\(p.app.appName) v\(p.app.appVersion)** (build \(p.app.appBuild)) running on")
        lines.append("**\(p.device.friendlyModel)** — \(p.device.osMarketing) \(p.device.osVersion), \(p.device.memoryGB) GB RAM, \(p.device.chip) (\(p.device.coreCount) cores) —")
        lines.append("at **\(localTimestamp(p.sentAt, tz: p.device.timezone))** (\(p.device.timezone), \(p.device.utcOffset)).")
        lines.append("")
        lines.append("Raw model: `\(p.device.rawModel)` · OS build: `\(p.device.osVersion)` · Locale: `\(p.device.localeId)`")
        lines.append("")
        let senderEmail = p.user.email ?? "(email withheld)"
        lines.append("**Sender:** \(p.user.fullName) (\(senderEmail))")
        lines.append("**Project:** \(p.project.name) · \(p.bundle.fileCount) files · \(formatBytes(p.bundle.totalBytes)) · ~\(formatTokens(p.bundle.tokenEstimate)) token estimate")
        if !p.bundle.languageBreakdown.isEmpty {
            let langs = p.bundle.languageBreakdown.prefix(5)
                .map { "\($0.label) \($0.percent)%" }
                .joined(separator: ", ")
            lines.append("**Languages:** \(langs)")
        }
        if let branch = p.project.gitBranch, let commit = p.project.gitCommit {
            let dirty = p.project.gitDirty ? " (dirty)" : " (clean)"
            var gitLine = "**Git:** `\(branch)` @ `\(commit.prefix(8))`\(dirty)"
            if let remote = p.project.gitRemote {
                gitLine += " · origin: \(remote)"
            }
            lines.append(gitLine)
        }
        lines.append("**Bundle SHA-256:** `\(p.bundle.sha256.prefix(16))…` · **Share ID:** `\(p.shareId)`")
        if p.bundle.skippedCount > 0 || p.bundle.truncatedCount > 0 || p.bundle.redactedCount > 0 {
            lines.append("**Filters applied:** \(p.bundle.skippedCount) skipped, \(p.bundle.truncatedCount) truncated, \(p.bundle.redactedCount) redacted")
        }
        lines.append("")
        lines.append("**Scope:** \(p.bundle.scope)")
        lines.append("**Root path:** `\(redactPath(p.bundle.rootPath, on: p.prefs.redactPaths))`")
        lines.append("")
        lines.append("---")
        if instructions {
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func minimalHeader(_ p: Payload, instructions: Bool) -> String {
        var lines: [String] = []
        lines.append("---")
        lines.append("**📦 Pasted from Claude Elite**")
        lines.append("")
        lines.append("Sent at **\(localTimestamp(p.sentAt, tz: p.device.timezone))**.")
        lines.append("Project: **\(p.project.name)** · \(p.bundle.fileCount) files · \(formatBytes(p.bundle.totalBytes))")
        if let branch = p.project.gitBranch, let commit = p.project.gitCommit {
            let dirty = p.project.gitDirty ? " (dirty)" : ""
            lines.append("Git: `\(branch)` @ `\(commit.prefix(8))`\(dirty)")
        }
        lines.append("Share ID: `\(p.shareId)`")
        lines.append("")
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    // MARK: - Device

    private static func captureDevice() -> Device {
        let host = Host.current()
        let hostname = host.localizedName
            ?? host.name
            ?? ProcessInfo.processInfo.hostName
        let rawModel = sysctlString("hw.model") ?? "Unknown"
        let friendlyModel = mapToFriendlyModel(rawModel)
        let chip = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let cores = ProcessInfo.processInfo.processorCount
        let memBytes = ProcessInfo.processInfo.physicalMemory
        let memGB = Int((Double(memBytes) / 1_073_741_824.0).rounded())
        let osv = ProcessInfo.processInfo.operatingSystemVersionString
            .replacingOccurrences(of: "Version ", with: "")
            .components(separatedBy: " ").first ?? ""
        let osMarketing = mapToOSMarketing(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        let tz = TimeZone.current.identifier
        let secs = TimeZone.current.secondsFromGMT()
        let sign = secs >= 0 ? "+" : "-"
        let absSecs = abs(secs)
        let offset = String(format: "UTC%@%02d:%02d", sign, absSecs / 3600, (absSecs % 3600) / 60)
        let friendlyHost = friendlyHostname(hostname)
        return Device(
            hostname: hostname,
            friendlyName: friendlyHost,
            rawModel: rawModel,
            friendlyModel: friendlyModel,
            osVersion: osv,
            osMarketing: osMarketing,
            chip: chip,
            coreCount: cores,
            memoryGB: memGB,
            timezone: tz,
            utcOffset: offset,
            localeId: Locale.current.identifier
        )
    }

    private static func friendlyHostname(_ raw: String) -> String {
        // "Stephens-Mac-Studio" → "Stephen's Mac Studio"
        let stripped = raw
            .replacingOccurrences(of: ".local", with: "")
            .replacingOccurrences(of: "-", with: " ")
        // Best-effort apostrophe restoration on names ending in "s" before "Mac"
        if let r = stripped.range(of: #"^(\w+?)s\s+Mac\b"#, options: .regularExpression) {
            let name = String(stripped[r]).replacingOccurrences(
                of: #"^(\w+?)s\s+"#, with: "$1's ", options: .regularExpression)
            return name + stripped[r.upperBound...]
        }
        return stripped
    }

    private static func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        if sysctlbyname(name, nil, &size, nil, 0) != 0 { return nil }
        var buf = [CChar](repeating: 0, count: size)
        if sysctlbyname(name, &buf, &size, nil, 0) != 0 { return nil }
        return String(cString: buf)
    }

    /// Hardcoded table for Apple Silicon Macs. Falls back to raw if unknown.
    private static func mapToFriendlyModel(_ raw: String) -> String {
        switch raw {
        // Mac Studio
        case "Mac13,1": return "Mac Studio (M1 Max, 2022)"
        case "Mac13,2": return "Mac Studio (M1 Ultra, 2022)"
        case "Mac14,13": return "Mac Studio (M2 Max, 2023)"
        case "Mac14,14": return "Mac Studio (M2 Ultra, 2023)"
        case "Mac15,14": return "Mac Studio (M3 Ultra, 2025)"
        case "Mac16,9": return "Mac Studio (M4 Max, 2025)"
        // Mac mini
        case "Macmini9,1": return "Mac mini (M1, 2020)"
        case "Mac14,3":   return "Mac mini (M2, 2023)"
        case "Mac14,12":  return "Mac mini (M2 Pro, 2023)"
        case "Mac16,10":  return "Mac mini (M4, 2024)"
        case "Mac16,11":  return "Mac mini (M4 Pro, 2024)"
        // MacBook Air
        case "MacBookAir10,1": return "MacBook Air (M1, 2020)"
        case "Mac14,2":  return "MacBook Air (M2, 2022)"
        case "Mac14,15": return "MacBook Air 15\" (M2, 2023)"
        case "Mac15,12": return "MacBook Air 13\" (M3, 2024)"
        case "Mac15,13": return "MacBook Air 15\" (M3, 2024)"
        case "Mac16,12": return "MacBook Air 13\" (M4, 2025)"
        case "Mac16,13": return "MacBook Air 15\" (M4, 2025)"
        // MacBook Pro
        case "MacBookPro17,1": return "MacBook Pro 13\" (M1, 2020)"
        case "MacBookPro18,3", "MacBookPro18,4": return "MacBook Pro 14\" (M1 Pro/Max, 2021)"
        case "MacBookPro18,1", "MacBookPro18,2": return "MacBook Pro 16\" (M1 Pro/Max, 2021)"
        case "Mac14,7":  return "MacBook Pro 13\" (M2, 2022)"
        case "Mac14,5", "Mac14,9":  return "MacBook Pro 14\" (M2 Pro/Max, 2023)"
        case "Mac14,6", "Mac14,10": return "MacBook Pro 16\" (M2 Pro/Max, 2023)"
        case "Mac15,3", "Mac15,6", "Mac15,8", "Mac15,10": return "MacBook Pro 14\" (M3 family, 2023)"
        case "Mac15,7", "Mac15,9", "Mac15,11": return "MacBook Pro 16\" (M3 family, 2023)"
        case "Mac16,1", "Mac16,6", "Mac16,8": return "MacBook Pro 14\" (M4 family, 2024)"
        case "Mac16,5", "Mac16,7": return "MacBook Pro 16\" (M4 family, 2024)"
        // iMac
        case "iMac21,1", "iMac21,2": return "iMac 24\" (M1, 2021)"
        case "Mac15,4", "Mac15,5":   return "iMac 24\" (M3, 2023)"
        case "Mac16,2", "Mac16,3":   return "iMac 24\" (M4, 2024)"
        // Mac Pro
        case "Mac14,8":  return "Mac Pro (M2 Ultra, 2023)"
        default: return raw
        }
    }

    private static func mapToOSMarketing(_ major: Int) -> String {
        switch major {
        case 11: return "macOS Big Sur"
        case 12: return "macOS Monterey"
        case 13: return "macOS Ventura"
        case 14: return "macOS Sonoma"
        case 15: return "macOS Sequoia"
        case 16: return "macOS (16)"
        case 25: return "macOS Tahoe"
        case 26: return "macOS (26)"
        default: return "macOS \(major)"
        }
    }

    // MARK: - User

    private static func captureUser(includeEmail: Bool) -> User {
        let login = NSUserName()
        let full = NSFullUserName()
        let email: String? = includeEmail ? readUserEmail() : nil
        return User(loginName: login, fullName: full, email: email)
    }

    private static func readUserEmail() -> String? {
        // Best-effort: git global config, then macOS AddressBook "me" card.
        if let g = runShell(["/usr/bin/git", "config", "--global", "user.email"]),
           !g.isEmpty {
            return g
        }
        return nil
    }

    // MARK: - App

    private static func captureApp() -> AppVersion {
        let info = Bundle.main.infoDictionary ?? [:]
        let name = (info["CFBundleName"] as? String) ?? "ClaudeElite"
        let version = (info["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (info["CFBundleVersion"] as? String) ?? "?"
        let cc = runShell(["/usr/bin/env", "claude", "--version"])
        return AppVersion(appName: name, appVersion: version, appBuild: build,
                          claudeCodeVersion: cc?.isEmpty == false ? cc : nil)
    }

    // MARK: - Project + git

    private static func captureProject(project: ProjectStore.Project,
                                       primary: String,
                                       all: [String],
                                       includeRemote: Bool) -> ProjectInfo {
        let branch = runGit(["rev-parse", "--abbrev-ref", "HEAD"], cwd: primary)
        let commit = runGit(["rev-parse", "HEAD"], cwd: primary)
        let dirtyOut = runGit(["status", "--porcelain"], cwd: primary) ?? ""
        let dirty = !dirtyOut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var remote = includeRemote ? runGit(["remote", "get-url", "origin"], cwd: primary) : nil
        remote = remote.flatMap(redactRemoteCreds(_:))
        return ProjectInfo(
            name: project.name,
            projectId: project.id.uuidString,
            primaryDirectory: primary,
            allDirectories: all,
            gitBranch: branch?.isEmpty == true ? nil : branch,
            gitCommit: commit?.isEmpty == true ? nil : commit,
            gitDirty: dirty,
            gitRemote: remote?.isEmpty == true ? nil : remote
        )
    }

    private static func redactRemoteCreds(_ remote: String) -> String {
        // https://user:pass@host/... → https://host/...
        if let r = remote.range(of: #"://[^/]*@"#, options: .regularExpression) {
            return remote.replacingCharacters(in: r, with: "://")
        }
        return remote
    }

    // MARK: - Helpers

    private static func makeShareId() -> String {
        // ULID-ish: timestamp-prefixed, sortable, short.
        let ts = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
        let rand = String(UInt64.random(in: 0...UInt64.max), radix: 36).prefix(8)
        return "share_\(ts)_\(rand)"
    }

    private static func localTimestamp(_ d: Date, tz: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        f.timeZone = TimeZone(identifier: tz) ?? .current
        return f.string(from: d)
    }

    private static func redactPath(_ path: String, on: Bool) -> String {
        guard on else { return path }
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private static func formatBytes(_ n: Int) -> String {
        let bcf = ByteCountFormatter()
        bcf.allowedUnits = [.useKB, .useMB, .useGB]
        bcf.countStyle = .file
        return bcf.string(fromByteCount: Int64(n))
    }

    private static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000     { return "\(n / 1000)k" }
        return "\(n)"
    }

    private static func runShell(_ argv: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runGit(_ args: [String], cwd: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-C", cwd] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
