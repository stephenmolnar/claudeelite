import Foundation

/// Scans the monorepo apps/ directory to discover which app references which secret.
/// Powers the Apps tab — shows a matrix of (app, secret).
struct AppDependencyScanner {
    struct AppRef: Identifiable {
        var id: String { name }
        let name: String
        let path: URL
        let referencedKeys: Set<String>
    }

    /// Best-effort guess at where the monorepo lives. We climb from the running
    /// binary's path until we find a sibling apps/ directory.
    static func monorepoApps() -> URL? {
        // The apps directory this Vault was built in
        // (Vault/Sources/Vault/AppDependencyScanner.swift → <apps root>).
        let canonical = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: canonical.path) { return canonical }
        return nil
    }

    static func scan() -> [AppRef] {
        if Demo.on { return Demo.apps }
        guard let root = monorepoApps() else { return [] }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        let known = Set(SecretCatalog.all.map(\.key))
        var out: [AppRef] = []
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            if entry.lastPathComponent == "Vault" { continue }
            var refs: Set<String> = []
            if let it = fm.enumerator(at: entry, includingPropertiesForKeys: nil) {
                for case let url as URL in it {
                    if url.pathExtension != "swift" { continue }
                    if url.path.contains("/.build/") { continue }
                    if url.path.contains("/backups/") { continue }
                    guard let txt = try? String(contentsOf: url, encoding: .utf8) else { continue }
                    for k in known where txt.contains("Secrets.\(k)") {
                        refs.insert(k)
                    }
                }
            }
            if !refs.isEmpty {
                out.append(AppRef(name: entry.lastPathComponent, path: entry, referencedKeys: refs))
            }
        }
        return out.sorted { $0.name < $1.name }
    }
}
