import Foundation

// MARK: - Source resolver
//
// A session's workingDir is often an installed app bundle (/Applications/X.app),
// which contains only compiled output — no editable source. This resolves the
// bundle to its real SOURCE directory so every agent (Claude + guests) can be
// told where to actually read/edit code.
//
// Two same-named app trees exist on this machine (see ~/.claude/hooks/
// cross_monorepo_guard.py), so resolving by app NAME alone is unsafe. The
// authoritative signal is a stamp written into the bundle at deploy time
// (Contents/Resources/.source_path). A name-search fallback covers apps that
// predate the stamp, restricted to the public tree we can safely reference.

enum SourceResolver {
    private static var cache: [String: String?] = [:]
    private static let lock = NSLock()

    static func sourceDir(for workingDir: String) -> String? {
        lock.lock()
        if let cached = cache[workingDir] { lock.unlock(); return cached }
        lock.unlock()
        let result = compute(workingDir)
        lock.lock(); cache[workingDir] = result; lock.unlock()
        return result
    }

    static func hasSourceMarkers(_ dir: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir + "/Package.swift") { return true }
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return false }
        if items.contains(where: { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }) { return true }
        if items.contains("Sources") || items.contains(".git") { return true }
        return false
    }

    /// Returns the source dir when it differs from workingDir (i.e. workingDir
    /// is a bundle whose source lives elsewhere). Returns nil when workingDir is
    /// itself source, or the source can't be resolved.
    private static func compute(_ workingDir: String) -> String? {
        let fm = FileManager.default
        guard workingDir.hasSuffix(".app") else { return nil }   // already source / plain dir

        // 1. Authoritative deploy-time stamp.
        let stamp = workingDir + "/Contents/Resources/.source_path"
        if let raw = try? String(contentsOfFile: stamp, encoding: .utf8) {
            let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if !p.isEmpty, fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue { return p }
        }

        // 2. Fallback: name-search the app tree ClaudeElite itself was built
        //    from (sibling of its own stamped source dir). Bundles under any
        //    prefix in UserDefaults `sourceResolver.excludedAppPrefixes` rely
        //    on the stamp only.
        let excluded = UserDefaults.standard.stringArray(forKey: "sourceResolver.excludedAppPrefixes") ?? []
        if excluded.contains(where: { workingDir.hasPrefix($0) }) { return nil }
        let app = ((workingDir as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let ownStamp = Bundle.main.resourceURL?.appendingPathComponent(".source_path"),
              let ownSource = try? String(contentsOf: ownStamp, encoding: .utf8) else { return nil }
        let appsRoot = (ownSource.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).deletingLastPathComponent
        if let hit = search(root: appsRoot, name: app), hasSourceMarkers(hit) { return hit }
        return nil
    }

    private static func search(root: String, name: String, maxDepth: Int = 4) -> String? {
        let fm = FileManager.default
        var stack: [(String, Int)] = [(root, 0)]
        while let (dir, depth) = stack.popLast() {
            guard depth <= maxDepth,
                  let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where !item.hasPrefix(".") {
                let full = dir + "/" + item
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else { continue }
                if item == name { return full }
                if item != "Sources" && item != ".build" && item != "build" {
                    stack.append((full, depth + 1))
                }
            }
        }
        return nil
    }
}
