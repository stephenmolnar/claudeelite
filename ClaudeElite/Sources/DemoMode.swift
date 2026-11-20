import Foundation
import AppKit

/// Demo Mode — a screenshot-safe alternate universe for the whole app.
///
/// The design goal is that demo mode cannot damage real data, and the way we
/// get that is not by guarding writes (too many write paths, one miss is a
/// corruption bug) but by *relocating the roots*. When demo mode is active,
/// every store persists into a sibling container:
///
///     ~/Library/Application Support/ClaudeElite/        <- real
///     ~/Library/Application Support/ClaudeElite-Demo/   <- demo
///
/// and the panes that browse the Claude home directory read a seeded copy
/// instead of `~/.claude`. The real sqlite files are never opened, so no
/// write path — present or future — can reach them while demo mode is on.
///
/// `isActive` is frozen at process launch. Stores open sqlite handles during
/// `init`, and swapping a path out from under a live handle is exactly where
/// data-loss bugs live, so the Settings toggle records a *preference* and
/// relaunches the app to apply it.
enum DemoMode {

    static let defaultsKey = "demoModeEnabled"

    /// Whether this *process* is running in demo mode. Frozen at first access
    /// (before any store opens a database) and never changes for the lifetime
    /// of the process — see the type doc for why.
    static let isActive: Bool = UserDefaults.standard.bool(forKey: defaultsKey)

    /// The user's preference, which may differ from `isActive` until relaunch.
    static var preference: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// True when the toggle has been flipped but the app hasn't relaunched.
    static var needsRelaunch: Bool { preference != isActive }

    // MARK: - Roots

    /// Container every ClaudeElite store persists into. Real or demo,
    /// decided once per process.
    static var supportRoot: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let root = base.appendingPathComponent(isActive ? "ClaudeElite-Demo" : "ClaudeElite",
                                               isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// The real container, regardless of mode. Only for the few things that
    /// must stay put across a mode switch (the demo seed marker itself).
    static var realSupportRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite", isDirectory: true)
    }

    /// Claude home for the panes that *browse* it — skills, agents, hooks,
    /// memory, plugins, statusline, keybindings. In demo mode this is a
    /// seeded fake tree so screenshots don't show the user's real setup.
    ///
    /// Deliberately NOT used by the paths that actually invoke the CLI
    /// (`ClaudeCLI`, `SlashRunner`), which keep the real `~/.claude` so the
    /// app still works while demo mode is on.
    static var claudeHome: String {
        guard isActive else { return NSString(string: "~/.claude").expandingTildeInPath }
        let url = supportRoot.appendingPathComponent("claude-home", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    /// Convenience for `claudeHome + "/" + sub`.
    static func claudeHome(_ sub: String) -> String {
        (claudeHome as NSString).appendingPathComponent(sub)
    }

    /// The real Claude home, for execution paths that must not be redirected.
    static var realClaudeHome: String { NSString(string: "~/.claude").expandingTildeInPath }

    /// Home directory as shown in UI chrome. The real one is the operator's
    /// actual username, which is a leak in a client-facing screenshot.
    static var displayHome: String {
        isActive ? "/Users/avery" : NSHomeDirectory()
    }

    /// Maps a real on-disk path to what the UI should show. In demo mode the
    /// seeded trees live under the operator's real home, so the demo container
    /// and home prefixes are rewritten onto the fictional home.
    static func displayPath(_ path: String) -> String {
        guard isActive else { return path }
        let rewrites: [(String, String)] = [
            (claudeHome, displayHome + "/.claude"),
            (supportRoot.path, displayHome + "/Library/Application Support/ClaudeElite"),
            (NSHomeDirectory(), displayHome)
        ]
        for (from, to) in rewrites where path == from || path.hasPrefix(from + "/") {
            return to + path.dropFirst(from.count)
        }
        return path
    }

    /// Demo project paths (`/Users/avery/...`) can't exist on this Mac, so
    /// their mock source trees live inside the demo container. Display keeps
    /// the fictional path; anything that reads the disk goes through this.
    static func diskPath(_ path: String) -> String {
        guard isActive, path.hasPrefix(displayHome + "/") else { return path }
        return supportRoot.appendingPathComponent("mock-fs").path + path
    }

    // MARK: - Seeding

    private static var seedMarker: URL {
        supportRoot.appendingPathComponent(".seeded-v1")
    }

    static var isSeeded: Bool {
        FileManager.default.fileExists(atPath: seedMarker.path)
    }

    static func markSeeded() {
        try? Data().write(to: seedMarker)
    }

    /// Wipes the demo container so the next launch reseeds from scratch.
    /// Only ever touches `ClaudeElite-Demo` — asserted, not assumed.
    static func resetDemoData() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite-Demo", isDirectory: true)
        guard base.lastPathComponent == "ClaudeElite-Demo" else { return }
        try? fm.removeItem(at: base)
    }

    // MARK: - Fictional live data

    /// The MCP pane refreshes from `claude mcp list` on appear, so its
    /// contents can't be seeded to disk like everything else — it has to be
    /// substituted at read time.
    @MainActor
    static var demoMCPServers: [MCPServer] {
        [
            MCPServer(name: "contentful", transport: "http",
                      url: "https://mcp.contentful.internal/meridian", status: .ok),
            MCPServer(name: "figma", transport: "http",
                      url: "https://mcp.figma.internal/vale-ds", status: .ok),
            MCPServer(name: "snowflake", transport: "stdio",
                      url: "npx -y @meridianvale/snowflake-mcp", status: .ok),
            MCPServer(name: "slack", transport: "http",
                      url: "https://mcp.slack.internal/meridianvale", status: .needsAuth),
            MCPServer(name: "brand-assets", transport: "stdio",
                      url: "node ./tools/dam-mcp/server.js", status: .ok),
            MCPServer(name: "ga4-reporting", transport: "sse",
                      url: "https://mcp.analytics.internal/ga4", status: .unknown)
        ]
    }

    // MARK: - Relaunch

    /// Relaunch the app so the frozen `isActive` picks up the new preference.
    static func relaunch() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
