import SwiftUI
import AppKit

// MARK: - Live project tree sidebar
//
// Sits under the session sidebar in the left column. Shows the project's file
// hierarchy and animates it as the agent works: the file being read/grepped/
// edited right now lights up, its ancestors glow along the path, and every
// file carries a running count of the edits made to it this session. Clicking
// a file opens the revision shuttle.

struct FileActivitySidebar: View {
    let session: ClaudeSession?

    @State private var tree = ProjectFileTree()
    @State private var store = FileActivityStore.shared
    @State private var sheet: SidebarSheet?
    @State private var hovered: String?
    @AppStorage("snapshotRetentionDays") private var retentionDays = 45
    @AppStorage("snapshotCapMB") private var capMB = 512

    enum SidebarSheet: Identifiable {
        case diff(String)
        /// A file in one of the session's other projects.
        case diffIn(String, String)
        case changeset
        var id: String {
            switch self {
            case .diff(let p): return "diff:" + p
            case .diffIn(let r, let p): return "diff:" + r + "|" + p
            case .changeset: return "changeset"
            }
        }
    }

    private var sessionId: UUID? { session?.id }
    private var root: String {
        guard let session else { return "" }
        return SourceResolver.sourceDir(for: session.workingDir) ?? session.workingDir
    }

    private var activity: [String: FileActivitySummary] {
        guard let sessionId else { return [:] }
        return ProjectFileTree.aggregate(store.summary(sessionId: sessionId, root: root))
    }

    /// Projects this session reached into beyond the one it was opened in.
    private var extraRoots: [String] {
        guard let sessionId, !root.isEmpty else { return [] }
        return Array(store.roots(sessionId: sessionId, primary: root).dropFirst())
    }

    private var live: FileTouch? {
        guard let sessionId else { return nil }
        guard let f = store.focus[sessionId] else { return nil }
        // Only "live" while its tool call is still in flight.
        guard let tid = f.toolUseId, store.liveTouches[tid] != nil else { return nil }
        return f
    }

    /// The in-flight touch, but only if it belongs to the given project —
    /// a session can be working in two at once.
    private func liveIn(_ projectRoot: String) -> FileTouch? {
        guard let f = live, f.root == projectRoot else { return nil }
        return f
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            if let live { LiveActivityBanner(touch: live) }
            if root.isEmpty {
                emptyState("No project directory", "Open a session in a folder to see its tree.")
            } else {
                treeList
            }
        }
        .background(Theme.panelBg)
        .onAppear { syncSession() }
        .onChange(of: sessionId) { _, _ in syncSession() }
        .onChange(of: root) { _, _ in syncSession() }
        .onChange(of: store.revision) { _, _ in followAgent() }
        .sheet(item: $sheet) { which in
            switch which {
            case .diff(let path):
                FileRevisionInspector(sessionId: sessionId, root: root, relPath: path,
                                      onClose: { sheet = nil })
            case .diffIn(let otherRoot, let path):
                FileRevisionInspector(sessionId: sessionId, root: otherRoot, relPath: path,
                                      onClose: { sheet = nil })
            case .changeset:
                SessionChangesetView(sessionId: sessionId, root: root,
                                     onClose: { sheet = nil })
            }
        }
    }

    // MARK: Header

    private var header: some View {
        let totals: (touched: Int, files: Int, edits: Int, added: Int, removed: Int) =
            sessionId.map { store.totals(sessionId: $0) }
            ?? (touched: 0, files: 0, edits: 0, added: 0, removed: 0)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.claudeOrange)
                Text((root as NSString).lastPathComponent.isEmpty ? "Project" : (root as NSString).lastPathComponent)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    tree.invalidate()
                    if let sessionId { store.prime(sessionId: sessionId) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                }
                .buttonStyle(.plain)
                .help("Rescan directory")

                Button { sheet = .changeset } label: {
                    Image(systemName: "square.stack.3d.down.right")
                        .font(.system(size: 10))
                        .foregroundColor(totals.edits > 0 ? Theme.claudeOrange : Theme.dimText)
                }
                .buttonStyle(.plain)
                .help("Session changes — every turn, grouped, with revert")

                storageMenu
                    // Leave room for the panel's own collapse chevron.
                    .padding(.trailing, 22)
            }

            HStack(spacing: 8) {
                statChip("\(totals.touched) touched", "eye", Theme.dimText)
                statChip("\(totals.files) edited", "pencil",
                         totals.files > 0 ? Theme.claudeOrange : Theme.dimText)
                if totals.added > 0 {
                    Text("+\(totals.added)")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.success)
                }
                if totals.removed > 0 {
                    Text("−\(totals.removed)")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.error)
                }
                Spacer(minLength: 0)
            }

            if let sessionId, let ticks = store.recent[sessionId], ticks.count > 1 {
                ActivityStrip(touches: ticks)
            }

            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText)
                TextField("Filter files", text: Binding(
                    get: { tree.filterText },
                    set: { tree.filterText = $0; tree.checkpoint() }))
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.text)
                if !tree.filterText.isEmpty {
                    Button { tree.filterText = ""; tree.checkpoint() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(Theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            if tree.filterText.isEmpty {
                Picker("", selection: Binding(get: { tree.touchedOnly },
                                              set: { tree.touchedOnly = $0; tree.checkpoint() })) {
                    Text("All").tag(false)
                    Text("Touched").tag(true)
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .labelsHidden()
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var storageMenu: some View {
        Menu {
            Text(Self.bytes(store.storageBytes) + " of snapshots stored")
            Divider()
            Picker("Keep for", selection: $retentionDays) {
                Text("7 days").tag(7)
                Text("30 days").tag(30)
                Text("45 days").tag(45)
                Text("90 days").tag(90)
                Text("Forever").tag(0)
            }
            Picker("Size cap", selection: $capMB) {
                Text("128 MB").tag(128)
                Text("512 MB").tag(512)
                Text("2 GB").tag(2048)
            }
            Divider()
            Button("Prune now") { store.pruneStorage() }
        } label: {
            Image(systemName: "internaldrive")
                .font(.system(size: 10))
                .foregroundColor(Theme.dimText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Snapshot storage")
        .onAppear { if store.storageBytes == 0 { _ = store.measureStorage() } }
    }

    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: n)
    }

    private func statChip(_ value: String, _ icon: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8))
            Text(value).font(.system(size: 10, weight: .semibold, design: .monospaced))
        }
        .foregroundColor(color)
    }

    // MARK: Tree

    private var treeList: some View {
        let act = activity
        let searching = !tree.filterText.trimmingCharacters(in: .whitespaces).isEmpty
        let nodes = searching
            ? tree.search(tree.filterText.trimmingCharacters(in: .whitespaces))
            : tree.flatten(activity: act)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if nodes.isEmpty {
                        if searching {
                            emptyState("No matches", "Nothing in this project matches “\(tree.filterText)”.")
                        } else {
                            emptyState(tree.touchedOnly ? "Nothing touched yet" : "Empty directory",
                                       tree.touchedOnly ? "Files the agent reads or edits will appear here."
                                                        : "")
                        }
                    }
                    ForEach(nodes) { node in
                        FileTreeRow(
                            node: node,
                            open: tree.isOpen(node),
                            summary: act[node.relPath],
                            isLive: liveIn(root) != nil && (liveIn(root)?.relPath == node.relPath
                                || (liveIn(root).map { $0.relPath.hasPrefix(node.relPath + "/") } ?? false)),
                            isLiveExact: liveIn(root)?.relPath == node.relPath,
                            liveAction: liveIn(root)?.action,
                            hovered: hovered == node.relPath,
                            onTap: { tap(node) }
                        )
                        .id(node.relPath)
                        .onHover { hovered = $0 ? node.relPath : (hovered == node.relPath ? nil : hovered) }
                        .contextMenu { menu(for: node) }
                    }

                    if !searching {
                        ForEach(extraRoots, id: \.self) { extra in
                            ExtraProjectSection(
                                root: extra,
                                sessionId: sessionId,
                                live: liveIn(extra),
                                onOpen: { sheet = .diffIn(extra, $0) }
                            )
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: store.focus[sessionId ?? UUID()]?.id) { _, _ in
                guard !searching, let sid = sessionId,
                      let p = store.focus[sid]?.relPath else { return }
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(p, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func menu(for node: TreeNode) -> some View {
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting(
                [URL(fileURLWithPath: (root as NSString).appendingPathComponent(node.relPath))])
        }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString((root as NSString).appendingPathComponent(node.relPath), forType: .string)
        }
        if !node.isDir {
            Button("Open in Editor") {
                NSWorkspace.shared.open(URL(fileURLWithPath: (root as NSString).appendingPathComponent(node.relPath)))
            }
            Divider()
            Button("View Diffs") { sheet = .diff(node.relPath) }
        }
    }

    private func emptyState(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundColor(Theme.dimText)
            if !subtitle.isEmpty {
                Text(subtitle).font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.vertical, 24)
    }

    // MARK: Actions

    private func tap(_ node: TreeNode) {
        if node.isDir {
            withAnimation(.easeInOut(duration: 0.15)) {
                if tree.touchedOnly { tree.toggleTouched(node.relPath) } else { tree.toggle(node.relPath) }
            }
        } else {
            sheet = .diff(node.relPath)
        }
    }

    /// Re-points the tree whenever the selected session changes — not just the
    /// directory. Two sessions can share a project, and each keeps its own
    /// expanded folders, filter, and follow position.
    private func syncSession() {
        guard !root.isEmpty else { return }
        tree.activate(sessionId: sessionId, root: root)
        store.watch(root: root)
        if let sessionId { store.prime(sessionId: sessionId) }
    }

    /// Keeps the tree pointed at whatever the agent is doing: expands the path
    /// to the live file, and rescans the parent when a file appears.
    /// Keeps the tree pointed at whatever the agent is doing. Driven by the
    /// latest touch rather than only in-flight ones: a fast tool call finishes
    /// before the animation lands, and the folder it worked in should stay open
    /// afterwards rather than snapping shut.
    private func followAgent() {
        guard tree.filterText.isEmpty, let sessionId, sessionId == tree.sessionId,
              let touch = store.focus[sessionId] else { return }
        guard touch.relPath != tree.lastRevealed else { return }
        tree.lastRevealed = touch.relPath

        let parent = (touch.relPath as NSString).deletingLastPathComponent
        let parentKey = parent.isEmpty ? "." : parent
        if !tree.children(of: parentKey).contains(where: { $0.relPath == touch.relPath }) {
            tree.invalidateAncestors(of: touch.relPath)
        }
        withAnimation(.easeInOut(duration: 0.2)) { _ = tree.reveal(touch.relPath) }
    }
}

// MARK: - Row

struct FileTreeRow: View {
    let node: TreeNode
    let open: Bool
    let summary: FileActivitySummary?
    let isLive: Bool
    let isLiveExact: Bool
    let liveAction: FileAction?
    let hovered: Bool
    let onTap: () -> Void

    @State private var pulse = false

    private var edits: Int { summary?.edits ?? 0 }
    private var wasTouched: Bool { (summary?.reads ?? 0) + (summary?.searches ?? 0) + edits > 0 }

    /// Fades from 1 → 0 over the 45 seconds after the last touch, so recent
    /// work stays visually warm without a timer redrawing the whole tree.
    private var recency: Double {
        guard let ts = summary?.lastTs, ts > .distantPast else { return 0 }
        let age = Date().timeIntervalSince(ts)
        return max(0, min(1, 1 - age / 45))
    }

    var body: some View {
        HStack(spacing: 4) {
            // Indent guides
            ForEach(0..<max(0, node.depth - 1), id: \.self) { _ in
                Rectangle().fill(Theme.divider.opacity(0.4)).frame(width: 1).padding(.leading, 6)
                    .frame(width: 11)
            }

            Image(systemName: node.isDir ? (open ? "chevron.down" : "chevron.right") : "circle")
                .font(.system(size: 7, weight: .bold))
                .foregroundColor(node.isDir ? Theme.dimText : .clear)
                .frame(width: 9)

            Image(systemName: FileGlyph.icon(for: node, open: open))
                .font(.system(size: 10))
                .foregroundColor(FileGlyph.tint(for: node))
                .frame(width: 13)

            Text(node.name)
                .font(.system(size: 11, weight: edits > 0 ? .semibold : .regular))
                .foregroundColor(node.missing ? Theme.dimText.opacity(0.6)
                                 : (wasTouched ? Theme.text : Theme.dimText))
                .strikethrough(node.missing, color: Theme.error.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(node.missing ? "No longer on disk" : node.relPath)

            Spacer(minLength: 2)

            if isLiveExact, let liveAction {
                LivePip(action: liveAction)
            } else if edits > 0 {
                HStack(spacing: 3) {
                    if let s = summary, s.added > 0 || s.removed > 0 {
                        DeltaBar(added: s.added, removed: s.removed)
                    }
                    Text("\(edits)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Theme.claudeOrange.opacity(0.16))
                        .clipShape(Capsule())
                }
            } else if wasTouched && !node.isDir {
                Image(systemName: (summary?.lastAction ?? .read).glyph)
                    .font(.system(size: 8))
                    .foregroundColor(Theme.dimText.opacity(0.6))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .overlay(alignment: .leading) {
            if isLive {
                Rectangle()
                    .fill(Theme.claudeOrange)
                    .frame(width: 2)
                    .opacity(pulse ? 1 : 0.35)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onAppear {
            guard isLive else { return }
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
        }
        .onChange(of: isLive) { _, now in
            if now {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
            } else {
                withAnimation(.easeOut(duration: 0.3)) { pulse = false }
            }
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        ZStack {
            if hovered { Theme.cardBg }
            if isLiveExact {
                LinearGradient(colors: [Theme.claudeOrange.opacity(0.30),
                                        Theme.claudeOrange.opacity(0.10)],
                               startPoint: .leading, endPoint: .trailing)
                    .opacity(pulse ? 1 : 0.55)
            } else if isLive {
                Theme.claudeOrange.opacity(0.08)
            } else if recency > 0 {
                Theme.claudeOrange.opacity(0.12 * recency)
            }
        }
    }
}

/// The animated status pip on the row the agent is inside right now.
private struct LivePip: View {
    let action: FileAction
    @State private var spin = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: action.glyph)
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(Theme.claudeOrange)
            Circle()
                .fill(Theme.claudeOrange)
                .frame(width: 5, height: 5)
                .scaleEffect(spin ? 1.35 : 0.75)
                .opacity(spin ? 1 : 0.45)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { spin = true }
        }
    }
}

/// Proportional green/red bar for a file's net line change.
private struct DeltaBar: View {
    let added: Int
    let removed: Int

    var body: some View {
        let total = max(1, added + removed)
        HStack(spacing: 1) {
            Capsule().fill(Theme.success)
                .frame(width: max(2, 18 * CGFloat(added) / CGFloat(total)), height: 4)
            Capsule().fill(Theme.error)
                .frame(width: max(2, 18 * CGFloat(removed) / CGFloat(total)), height: 4)
        }
        .help("+\(added) / −\(removed) lines")
    }
}

/// Ticker of the last N tool touches — a glanceable pulse of session activity.
private struct ActivityStrip: View {
    let touches: [FileTouch]

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(touches.suffix(34)) { t in
                Capsule()
                    .fill(color(for: t.action))
                    .frame(width: 3, height: t.action.isMutation ? 10 : 5)
                    .opacity(t.status == .error ? 0.4 : 1)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 10, alignment: .bottom)
    }

    private func color(for a: FileAction) -> Color {
        switch a {
        case .edit, .create: return Theme.claudeOrange
        case .revert: return Theme.warning
        case .delete: return Theme.error
        case .search: return Theme.ansiCyan
        case .run: return Theme.ansiGreen
        case .read: return Theme.dimText
        }
    }
}

/// The "Claude is here" strip under the header — narrates the current action.
private struct LiveActivityBanner: View {
    let touch: FileTouch
    @State private var sweep = false

    private var verb: String {
        switch touch.action {
        case .read: return "Reading"
        case .search: return "Searching"
        case .edit: return "Editing"
        case .create: return "Creating"
        case .delete: return "Deleting"
        case .run: return "Running in"
        case .revert: return "Reverting"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: touch.action.glyph)
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(verb) \((touch.relPath as NSString).lastPathComponent)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !touch.detail.isEmpty {
                    Text(touch.detail)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack(alignment: .leading) {
                Theme.claudeOrange.opacity(0.10)
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, Theme.claudeOrange.opacity(0.22), .clear],
                                   startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.45)
                        .offset(x: sweep ? geo.size.width : -geo.size.width * 0.45)
                }
            }
        )
        .clipped()
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
        .onAppear {
            withAnimation(.linear(duration: 1.4).repeatForever(autoreverses: false)) { sweep = true }
        }
    }
}

// MARK: - Other projects this session reached into

/// A session opened in one directory frequently edits a sibling project — a
/// Swift app session that also rewrites the Go service behind it. Those files
/// used to be dropped on the floor because they fell outside the session's
/// root. They now get their own section, showing only what was actually
/// touched: browsing an entire unrelated repo here would be noise.
private struct ExtraProjectSection: View {
    let root: String
    let sessionId: UUID?
    let live: FileTouch?
    let onOpen: (String) -> Void

    @State private var store = FileActivityStore.shared
    @State private var collapsed = false
    @State private var hovered: String?

    private var activity: [String: FileActivitySummary] {
        guard let sessionId else { return [:] }
        return ProjectFileTree.aggregate(store.summary(sessionId: sessionId, root: root))
    }

    var body: some View {
        let act = activity
        let nodes = collapsed ? [] : ProjectFileTree.touchedNodes(root: root, activity: act, collapsed: [])
        let edited = act.values.filter { $0.edits > 0 }.count

        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { collapsed.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(Theme.dimText)
                        .frame(width: 9)
                    Image(systemName: "shippingbox")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.ansiCyan)
                    Text((root as NSString).lastPathComponent)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if edited > 0 {
                        Text("\(edited)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.claudeOrange)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Theme.claudeOrange.opacity(0.16))
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.cardBg.opacity(0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(root)

            ForEach(nodes) { node in
                FileTreeRow(
                    node: node,
                    open: true,
                    summary: act[node.relPath],
                    isLive: live?.relPath == node.relPath
                        || (live.map { $0.relPath.hasPrefix(node.relPath + "/") } ?? false),
                    isLiveExact: live?.relPath == node.relPath,
                    liveAction: live?.action,
                    hovered: hovered == node.relPath,
                    onTap: { if !node.isDir { onOpen(node.relPath) } }
                )
                .onHover { hovered = $0 ? node.relPath : (hovered == node.relPath ? nil : hovered) }
                .contextMenu {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(
                            [URL(fileURLWithPath: (root as NSString).appendingPathComponent(node.relPath))])
                    }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(
                            (root as NSString).appendingPathComponent(node.relPath), forType: .string)
                    }
                }
            }
        }
        .padding(.top, 6)
    }
}
