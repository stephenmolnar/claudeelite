import SwiftUI
import Foundation

/// Persists a `SessionConfig` that every new `ClaudeSession` seeds from.
/// Stored at ~/Library/Application Support/ClaudeElite/session-defaults.json.
@Observable
final class SessionDefaultsStore {
    static let shared = SessionDefaultsStore()

    var defaults: SessionConfig {
        didSet { save() }
    }

    private var path: String {
        DemoMode.supportRoot
            .appendingPathComponent("session-defaults.json").path
    }

    init() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: Self.pathStatic)),
           let cfg = try? JSONDecoder().decode(SessionConfig.self, from: data) {
            self.defaults = cfg
        } else {
            var seed = SessionConfig()
            seed.dangerouslySkipPermissions = true
            seed.permissionMode = "bypassPermissions"
            seed.allowedTools = ClaudeTool.allCases.map(\.rawValue)
            self.defaults = seed
            // Persist the seed so the file exists on first launch.
            _ = try? FileManager.default.createDirectory(
                atPath: (Self.pathStatic as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(seed) {
                try? data.write(to: URL(fileURLWithPath: Self.pathStatic))
            }
        }
    }

    private static var pathStatic: String {
        DemoMode.supportRoot
            .appendingPathComponent("session-defaults.json").path
    }

    func save() {
        _ = try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(defaults) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Replace defaults with a fresh "all tools allowed + bypass" config.
    func resetToAllowAll() {
        var cfg = SessionConfig()
        cfg.dangerouslySkipPermissions = true
        cfg.permissionMode = "bypassPermissions"
        cfg.allowedTools = ClaudeTool.allCases.map(\.rawValue)
        cfg.disallowedTools = []
        defaults = cfg
    }
}
