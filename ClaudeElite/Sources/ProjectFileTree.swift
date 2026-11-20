import Foundation
import SwiftUI

// MARK: - Lazy project tree
//
// A flattened tree rather than nested DisclosureGroups: SwiftUI re-renders the
// whole subtree on every state change with nesting, and this view updates on
// every tool call the agent makes. One flat array of rows, indented by depth,
// keeps the live animation cheap on a repo with thousands of files.

struct TreeNode: Identifiable, Hashable {
    /// Path relative to the project root. "." is the root itself.
    let relPath: String
    let name: String
    let isDir: Bool
    let depth: Int
    /// Recorded activity for a path that has since been deleted. Dropping it
    /// from the list would hide history; showing it as normal would imply the
    /// file is still there.
    var missing: Bool = false

    var id: String { relPath }

    var parent: String {
        let p = (relPath as NSString).deletingLastPathComponent
        return p.isEmpty ? "." : p
    }
}

/// Everything about how one session is *looking* at the tree. Two sessions in
/// the same project are two different investigations — one deep in a
/// subfolder, one at the root — so the view state travels with the session,
/// not with the directory.
struct TreeViewState {
    var expanded: Set<String> = ["."]
    var collapsedInTouched: Set<String> = []
    var touchedOnly = false
    var filterText = ""
    var lastRevealed: String?
}

@MainActor
@Observable final class ProjectFileTree {
    fileprivate(set) var root: String = ""
    private(set) var sessionId: UUID?
    var expanded: Set<String> = ["."]
    /// When true, only directories/files the agent has touched this session are shown.
    var touchedOnly = false
    var filterText = ""
    /// Last path auto-revealed, so repeated touches of one file don't re-run
    /// the expand animation. Per-session: a new session must re-reveal.
    var lastRevealed: String?

    /// Static so the state survives the panel being torn down and rebuilt when
    /// you visit another nav pane and come back.
    private static var savedStates: [UUID: TreeViewState] = [:]
    private static var stateOrder: [UUID] = []
    private static let maxRememberedSessions = 40

    private var childCache: [String: [TreeNode]] = [:]

    /// Directories that are never worth showing in an agent activity view —
    /// build output, vendored deps, VCS internals.
    static let ignoredDirs: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", "DerivedData", "Pods",
        ".venv", "venv", "__pycache__", ".next", ".nuxt", ".cache", ".gradle",
        ".idea", ".vscode", "vendor", ".mypy_cache", ".pytest_cache", ".terraform"
    ]
    private static let ignoredFiles: Set<String> = [".DS_Store", "Package.resolved"]

    /// Points the tree at a session. Saves whatever the outgoing session was
    /// looking at and restores the incoming one's own view — previously the
    /// root was the only key, so switching between two sessions in one project
    /// left the second staring at the first's expanded folders.
    func activate(sessionId newSession: UUID?, root path: String) {
        let normalized = FileActivityStore.normalizedRoot(path)
        let sameSession = newSession == sessionId
        let sameRoot = normalized == root
        guard !sameSession || !sameRoot else { return }

        if let outgoing = sessionId { Self.remember(outgoing, state: currentState()) }

        if !sameRoot {
            root = normalized
            childCache.removeAll()
        }
        sessionId = newSession
        apply(newSession.flatMap { Self.savedStates[$0] } ?? TreeViewState())
    }

    private func currentState() -> TreeViewState {
        TreeViewState(expanded: expanded, collapsedInTouched: collapsedInTouched,
                      touchedOnly: touchedOnly, filterText: filterText,
                      lastRevealed: lastRevealed)
    }

    private func apply(_ state: TreeViewState) {
        expanded = state.expanded
        collapsedInTouched = state.collapsedInTouched
        touchedOnly = state.touchedOnly
        filterText = state.filterText
        lastRevealed = state.lastRevealed
    }

    /// Called on every mutation that should outlive a session switch.
    func checkpoint() {
        guard let sessionId else { return }
        Self.remember(sessionId, state: currentState())
    }

    private static func remember(_ id: UUID, state: TreeViewState) {
        if savedStates[id] == nil { stateOrder.append(id) }
        savedStates[id] = state
        while stateOrder.count > maxRememberedSessions {
            savedStates.removeValue(forKey: stateOrder.removeFirst())
        }
    }

    func invalidate() { childCache.removeAll() }

    func invalidate(dir: String) { childCache.removeValue(forKey: dir) }

    func toggle(_ relPath: String) {
        if expanded.contains(relPath) { expanded.remove(relPath) } else { expanded.insert(relPath) }
        checkpoint()
    }

    /// Expands every ancestor of a path so it becomes visible. Clears the
    /// touched-view collapse set too — the two modes track openness with
    /// opposite polarity, and revealing only one of them meant a folder the
    /// user had collapsed stayed shut while the agent worked inside it.
    @discardableResult
    func reveal(_ relPath: String) -> String {
        var parts = relPath.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        var acc = "."
        expanded.insert(".")
        collapsedInTouched.remove(".")
        for part in parts {
            acc = acc == "." ? part : acc + "/" + part
            expanded.insert(acc)
            collapsedInTouched.remove(acc)
        }
        checkpoint()
        return relPath
    }

    /// Drops cached listings for every directory along a path, so a file the
    /// agent just created shows up without waiting for a manual rescan.
    func invalidateAncestors(of relPath: String) {
        var parts = relPath.split(separator: "/").map(String.init)
        if !parts.isEmpty { parts.removeLast() }
        invalidate(dir: ".")
        var acc = ""
        for part in parts {
            acc = acc.isEmpty ? part : acc + "/" + part
            invalidate(dir: acc)
        }
    }

    // MARK: Listing

    func children(of relDir: String) -> [TreeNode] {
        if let cached = childCache[relDir] { return cached }
        guard !root.isEmpty else { return [] }
        let abs = DemoMode.diskPath(relDir == "." ? root : (root as NSString).appendingPathComponent(relDir))
        let depth = relDir == "." ? 0 : relDir.split(separator: "/").count

        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(atPath: abs)) ?? []
        var nodes: [TreeNode] = []
        for name in entries {
            if name.hasPrefix(".") && name != ".claude" && name != ".github" { continue }
            if Self.ignoredFiles.contains(name) { continue }
            var isDir: ObjCBool = false
            let child = (abs as NSString).appendingPathComponent(name)
            guard fm.fileExists(atPath: child, isDirectory: &isDir) else { continue }
            if isDir.boolValue && Self.ignoredDirs.contains(name) { continue }
            let rel = relDir == "." ? name : relDir + "/" + name
            nodes.append(TreeNode(relPath: rel, name: name, isDir: isDir.boolValue, depth: depth + 1))
        }
        nodes.sort {
            if $0.isDir != $1.isDir { return $0.isDir }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        childCache[relDir] = nodes
        return nodes
    }

    /// The visible rows, in display order.
    func flatten(activity: [String: FileActivitySummary]) -> [TreeNode] {
        guard !root.isEmpty else { return [] }
        if touchedOnly { return touchedTree(activity: activity) }
        var out: [TreeNode] = []
        appendChildren(of: ".", into: &out)
        return out
    }

    private func appendChildren(of dir: String, into out: inout [TreeNode]) {
        for node in children(of: dir) {
            out.append(node)
            if node.isDir && expanded.contains(node.relPath) {
                appendChildren(of: node.relPath, into: &out)
            }
        }
    }

    /// A synthetic tree containing only touched files and their ancestor
    /// directories — the "what happened this session" view.
    /// Touched-only subtree for an arbitrary root. Extra projects a session
    /// reached into are shown this way — browsing a whole unrelated repo in the
    /// sidebar is noise; the handful of files it actually wrote is the point.
    static func touchedNodes(root: String, activity: [String: FileActivitySummary],
                             collapsed: Set<String>) -> [TreeNode] {
        let scratch = ProjectFileTree()
        scratch.root = root
        scratch.collapsedInTouched = collapsed
        return scratch.touchedTree(activity: activity)
    }

    fileprivate func touchedTree(activity: [String: FileActivitySummary]) -> [TreeNode] {
        var dirs: Set<String> = []
        var files: [String] = []
        var missingFiles: Set<String> = []
        for path in activity.keys where path != "." {
            var isDir: ObjCBool = false
            let abs = DemoMode.diskPath((root as NSString).appendingPathComponent(path))
            let existsAsDir = FileManager.default.fileExists(atPath: abs, isDirectory: &isDir) && isDir.boolValue
            if existsAsDir { dirs.insert(path) } else { files.append(path) }
            if !existsAsDir && !FileManager.default.fileExists(atPath: abs) { missingFiles.insert(path) }
            var parts = path.split(separator: "/").map(String.init)
            if !existsAsDir && !parts.isEmpty { parts.removeLast() }
            var acc = ""
            for part in parts {
                acc = acc.isEmpty ? part : acc + "/" + part
                dirs.insert(acc)
            }
        }

        var byParent: [String: [TreeNode]] = [:]
        func parentOf(_ p: String) -> String {
            let d = (p as NSString).deletingLastPathComponent
            return d.isEmpty ? "." : d
        }
        for d in dirs {
            let depth = d.split(separator: "/").count
            byParent[parentOf(d), default: []].append(
                TreeNode(relPath: d, name: (d as NSString).lastPathComponent, isDir: true, depth: depth))
        }
        for f in files {
            let depth = f.split(separator: "/").count
            byParent[parentOf(f), default: []].append(
                TreeNode(relPath: f, name: (f as NSString).lastPathComponent, isDir: false,
                         depth: depth, missing: missingFiles.contains(f)))
        }
        for key in byParent.keys {
            byParent[key]?.sort {
                if $0.isDir != $1.isDir { return $0.isDir }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }

        var out: [TreeNode] = []
        func walk(_ dir: String) {
            for node in byParent[dir] ?? [] {
                out.append(node)
                // In touched-only mode ancestors stay open — collapsing a
                // directory here would usually hide the only thing worth seeing.
                if node.isDir && !collapsedInTouched.contains(node.relPath) { walk(node.relPath) }
            }
        }
        walk(".")
        return out
    }

    /// Explicit collapses inside the touched-only view (inverse of `expanded`).
    var collapsedInTouched: Set<String> = []

    func toggleTouched(_ relPath: String) {
        if collapsedInTouched.contains(relPath) { collapsedInTouched.remove(relPath) }
        else { collapsedInTouched.insert(relPath) }
        checkpoint()
    }

    func isOpen(_ node: TreeNode) -> Bool {
        touchedOnly ? !collapsedInTouched.contains(node.relPath) : expanded.contains(node.relPath)
    }

    // MARK: Search

    /// Fuzzy path search across the whole tree. Subsequence match, ranked so
    /// filename hits beat directory hits — the same instinct as a file opener.
    func search(_ query: String, limit: Int = 150) -> [TreeNode] {
        let needle = query.lowercased()
        guard !needle.isEmpty, !root.isEmpty else { return [] }

        var scored: [(TreeNode, Int)] = []
        var queue = ["."]
        var visited = 0
        // Bounded walk — a monorepo shouldn't stall the sidebar on keystroke.
        while let dir = queue.first, visited < 12_000 {
            queue.removeFirst()
            for node in children(of: dir) {
                visited += 1
                if node.isDir { queue.append(node.relPath); continue }
                guard let score = Self.score(path: node.relPath, name: node.name, needle: needle) else { continue }
                scored.append((node, score))
            }
        }
        return scored.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.relPath.count < $1.0.relPath.count
        }
        .prefix(limit)
        .map { TreeNode(relPath: $0.0.relPath, name: $0.0.relPath, isDir: false, depth: 1) }
    }

    private static func score(path: String, name: String, needle: String) -> Int? {
        let lowerName = name.lowercased(), lowerPath = path.lowercased()
        if lowerName == needle { return 1000 }
        if lowerName.hasPrefix(needle) { return 800 }
        if lowerName.contains(needle) { return 600 }
        if lowerPath.contains(needle) { return 400 }
        return subsequence(lowerPath, needle) ? 200 : nil
    }

    private static func subsequence(_ haystack: String, _ needle: String) -> Bool {
        var it = haystack.makeIterator()
        var next = it.next()
        for ch in needle {
            while let c = next, c != ch { next = it.next() }
            guard next != nil else { return false }
            next = it.next()
        }
        return true
    }

    // MARK: Aggregation

    /// Rolls per-file activity up to directories so a collapsed folder still
    /// shows that something happened inside it.
    static func aggregate(_ activity: [String: FileActivitySummary]) -> [String: FileActivitySummary] {
        var out = activity
        for (path, s) in activity {
            var parts = path.split(separator: "/").map(String.init)
            if !parts.isEmpty { parts.removeLast() }
            var acc = ""
            for part in parts {
                acc = acc.isEmpty ? part : acc + "/" + part
                var cur = out[acc] ?? FileActivitySummary()
                cur.edits += s.edits
                cur.reads += s.reads
                cur.searches += s.searches
                cur.added += s.added
                cur.removed += s.removed
                if s.lastTs > cur.lastTs { cur.lastTs = s.lastTs; cur.lastAction = s.lastAction }
                out[acc] = cur
            }
        }
        return out
    }
}

// MARK: - File type styling

enum FileGlyph {
    static func icon(for node: TreeNode, open: Bool) -> String {
        if node.isDir { return open ? "folder.fill" : "folder" }
        switch (node.name as NSString).pathExtension.lowercased() {
        case "swift": return "swift"
        case "md", "markdown", "txt": return "doc.text"
        case "json", "yaml", "yml", "toml", "plist": return "curlybraces"
        case "sh", "zsh", "bash": return "terminal"
        case "js", "ts", "jsx", "tsx", "mjs", "go", "py", "rs", "c", "h", "m", "cpp": return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "gif", "svg", "icns", "webp": return "photo"
        case "sqlite", "db": return "cylinder.split.1x2"
        default: return "doc"
        }
    }

    static func tint(for node: TreeNode) -> Color {
        if node.isDir { return Theme.claudeOrange.opacity(0.75) }
        switch (node.name as NSString).pathExtension.lowercased() {
        case "swift": return Color(hex: "F05138")
        case "md", "markdown": return Theme.ansiCyan
        case "json", "yaml", "yml", "toml", "plist": return Theme.ansiYellow
        case "sh", "zsh", "bash": return Theme.ansiGreen
        case "js", "mjs", "jsx": return Theme.ansiYellow
        case "ts", "tsx": return Theme.ansiBlue
        case "py": return Theme.ansiBlue
        case "go": return Theme.ansiCyan
        case "rs": return Color(hex: "CE9178")
        case "png", "jpg", "jpeg", "gif", "svg", "icns", "webp": return Theme.ansiMag
        default: return Theme.dimText
        }
    }
}
