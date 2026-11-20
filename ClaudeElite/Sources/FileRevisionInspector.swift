import SwiftUI
import AppKit

// MARK: - Revision shuttle
//
// One file, every snapshot the agent made of it this session, newest first.
// Arrow through them like a slideshow; each frame is a real whole-file diff
// between that revision's stored before/after blobs. "Restore" writes a blob
// back to disk and records the write as a new revision, so stepping back is
// itself reversible.

struct FileRevisionInspector: View {
    let sessionId: UUID?
    let root: String
    let relPath: String
    let onClose: () -> Void

    @State private var store = FileActivityStore.shared
    @State private var scope: RevisionScope = .session
    @State private var index: Int = 0          // 0 = newest
    @State private var fullFile = false
    @State private var confirming: PendingRestore?
    @State private var toast: String?
    /// Cached "is this revision what's on disk" — recomputed on navigation and
    /// after a restore, never inside `body` (it reads the file).
    @State private var diskMatchesCurrent = false

    enum RevisionScope: String, CaseIterable {
        case session, project
        var label: String { self == .session ? "This session" : "All sessions" }
    }

    private struct PendingRestore: Identifiable {
        let revision: FileRevision
        let target: FileActivityStore.RevertTarget
        var id: String { revision.id + (target == .before ? "-b" : "-a") }
    }

    /// Newest first.
    private var revisions: [FileRevision] {
        switch scope {
        case .session:
            guard let sessionId else { return [] }
            return store.revisions(sessionId: sessionId, relPath: relPath).reversed()
        case .project:
            return store.revisionsForPath(root: root, relPath: relPath).reversed()
        }
    }

    private var current: FileRevision? {
        let r = revisions
        guard !r.isEmpty else { return nil }
        return r[min(index, r.count - 1)]
    }

    private var lang: String { (relPath as NSString).pathExtension.lowercased() }

    private var absPath: String { (root as NSString).appendingPathComponent(relPath) }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Divider().overlay(Theme.divider)
            if revisions.isEmpty {
                noRevisions
            } else {
                shuttleBar
                Divider().overlay(Theme.divider)
                diffBody
                Divider().overlay(Theme.divider)
                footer
            }
        }
        .frame(minWidth: 940, idealWidth: 1040, minHeight: 620, idealHeight: 720)
        .background(Theme.bg)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Theme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.claudeOrange.opacity(0.5), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 60)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(+1); return .handled }
        .onKeyPress(.rightArrow) { step(-1); return .handled }
        .onKeyPress(.home) { withAnimation { index = revisions.count - 1 }; return .handled }
        .onKeyPress(.end) { withAnimation { index = 0 }; return .handled }
        .onAppear { refreshDiskMatch() }
        .onChange(of: index) { _, _ in refreshDiskMatch() }
        .onChange(of: scope) { _, _ in index = 0; refreshDiskMatch() }
        .alert(item: $confirming) { pending in
            Alert(
                title: Text(pending.target == .before ? "Revert this edit?" : "Restore this version?"),
                message: Text(pending.target == .before
                    ? "\(relPath) will be rewritten to its content before revision #\(pending.revision.seq)."
                    : "\(relPath) will be rewritten to its content after revision #\(pending.revision.seq)."),
                primaryButton: .destructive(Text("Write to disk")) { perform(pending) },
                secondaryButton: .cancel()
            )
        }
    }

    // MARK: Title

    private var titleBar: some View {
        HStack(spacing: 8) {
            Image(systemName: FileGlyph.icon(for: TreeNode(relPath: relPath, name: relPath, isDir: false, depth: 0), open: false))
                .font(.system(size: 13))
                .foregroundColor(FileGlyph.tint(for: TreeNode(relPath: relPath, name: relPath, isDir: false, depth: 0)))
            VStack(alignment: .leading, spacing: 1) {
                Text((relPath as NSString).lastPathComponent)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(relPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: absPath)])
            } label: {
                Image(systemName: "folder").font(.system(size: 11)).foregroundColor(Theme.dimText)
            }
            .buttonStyle(.plain).help("Reveal in Finder")

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(Theme.dimText)
            }
            .buttonStyle(.plain).keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    // MARK: Shuttle

    private var shuttleBar: some View {
        let revs = revisions
        let rev = current
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { step(+1) } label: { shuttleIcon("chevron.left") }
                    .buttonStyle(.plain)
                    .disabled(index >= revs.count - 1)
                    .help("Older edit")

                VStack(spacing: 1) {
                    Text("Revision \(revs.count - index) of \(revs.count)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text(rev.map { Self.stamp($0.ts) } ?? "")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .frame(width: 190)

                Button { step(-1) } label: { shuttleIcon("chevron.right") }
                    .buttonStyle(.plain)
                    .disabled(index == 0)
                    .help("Newer edit")

                Button("Newest") { withAnimation { index = 0 } }
                    .font(.system(size: 10))
                    .buttonStyle(.plain)
                    .foregroundColor(index == 0 ? Theme.dimText : Theme.claudeOrange)
                    .disabled(index == 0)

                Spacer()

                if let rev {
                    HStack(spacing: 6) {
                        if rev.afterHash == nil { tag("deleted", Theme.error) }
                        if rev.isExternal { tag("outside edit", Theme.warning) }
                        else if rev.source == "revert" { tag("revert", Theme.warning) }
                        else { tag(rev.tool, Theme.info) }
                        if scope == .project && rev.sessionId != sessionId {
                            tag("other session", Theme.dimText)
                        }
                        Text("+\(rev.added)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.success)
                        Text("−\(rev.removed)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(Theme.error)
                    }
                }

                Picker("", selection: $scope) {
                    ForEach(RevisionScope.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .labelsHidden()
                .frame(width: 170)

                Toggle("Whole file", isOn: $fullFile)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
            }

            // Dot scrubber — oldest on the left, newest on the right.
            HStack(spacing: 4) {
                ForEach(Array(revs.reversed().enumerated()), id: \.element.id) { pos, r in
                    let isCurrent = r.id == rev?.id
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { index = revs.count - 1 - pos }
                    } label: {
                        Capsule()
                            .fill(isCurrent ? Theme.claudeOrange : (r.isExternal ? Theme.warning.opacity(0.6) : Theme.divider))
                            .frame(height: isCurrent ? 6 : 4)
                            .overlay(Capsule().stroke(Theme.claudeOrange.opacity(isCurrent ? 0 : 0.25), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("#\(pos + 1) · \(r.tool) · \(Self.stamp(r.ts)) · +\(r.added)/−\(r.removed)")
                }
            }
            .frame(height: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panelBg.opacity(0.6))
    }

    private func shuttleIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(Theme.text)
            .frame(width: 26, height: 22)
            .background(Theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
    }

    // MARK: Diff

    private var diffBody: some View {
        let result = currentDiff
        return Group {
            if result.isEmpty {
                Text("No textual change recorded for this revision.")
                    .font(Font2.mono12)
                    .foregroundColor(Theme.dimText)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                SelectableDiffView(hunks: result.hunks, ext: lang, showHunkHeaders: !fullFile)
            }
        }
        .background(Theme.surfaceBg)
    }

    private var currentDiff: DiffResult {
        guard let rev = current else { return DiffEngine.diff(old: "", new: "") }
        let before = rev.beforeHash.flatMap { store.blobText($0) } ?? ""
        let after = rev.afterHash.flatMap { store.blobText($0) } ?? ""
        return DiffEngine.diff(old: before, new: after, context: fullFile ? 100_000 : 3)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if current != nil {
                Text(diskMatchesCurrent ? "This version is what's on disk" : "Disk differs from this version")
                    .font(.system(size: 10))
                    .foregroundColor(diskMatchesCurrent ? Theme.success : Theme.dimText)
            }
            Spacer()
            Button {
                let r = currentDiff
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    SelectableDiffView(hunks: r.hunks, ext: lang, showHunkHeaders: !fullFile).plainText(),
                    forType: .string)
                withAnimation { toast = "Diff copied" }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    withAnimation { toast = nil }
                }
            } label: {
                Label("Copy diff", systemImage: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundColor(Theme.dimText)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .help("Copy the whole diff. You can also drag-select any part of it.")

            if let rev = current {
                Button {
                    confirming = PendingRestore(revision: rev, target: .before)
                } label: {
                    Label("Revert this edit", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.warning)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.warning.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .help("Write the content from before revision #\(rev.seq) back to disk")

                Button {
                    confirming = PendingRestore(revision: rev, target: .after)
                } label: {
                    Label("Restore this version", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.claudeOrange)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.claudeOrange.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .disabled(diskMatchesCurrent || rev.afterHash == nil)
                .opacity(diskMatchesCurrent || rev.afterHash == nil ? 0.4 : 1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    /// Landing here means the file was opened from the tree but has no
    /// revisions. "No edits" alone leaves you wondering why it was listed at
    /// all, so show the touches that put it there.
    private var noRevisions: some View {
        let history = sessionId.map { store.touches(sessionId: $0, relPath: relPath) } ?? []
        return VStack(spacing: 12) {
            Image(systemName: history.isEmpty ? "clock.badge.questionmark" : "eye")
                .font(.system(size: 26))
                .foregroundColor(Theme.dimText.opacity(0.6))
            Text(history.isEmpty
                 ? "No recorded activity for this file"
                 : "Read, but never modified")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Theme.text)
            Text(history.isEmpty
                 ? "Nothing in this session touched this file."
                 : "The agent looked at this file \(history.count) time\(history.count == 1 ? "" : "s") but never wrote to it, so there is no before/after to show.")
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            if !history.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(history.reversed().prefix(12)) { t in
                        HStack(spacing: 8) {
                            Image(systemName: t.action.glyph)
                                .font(.system(size: 9))
                                .foregroundColor(Theme.dimText)
                                .frame(width: 12)
                            Text(t.tool)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(Theme.info)
                                .frame(width: 50, alignment: .leading)
                            Text(Self.stamp(t.ts))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                            if !t.detail.isEmpty {
                                Text(t.detail)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(Theme.dimText.opacity(0.8))
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                            if t.status == .error {
                                Text("failed")
                                    .font(.system(size: 9))
                                    .foregroundColor(Theme.error)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 5)
                    }
                }
                .frame(maxWidth: 560)
                .background(Theme.cardBg.opacity(0.5))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 8) {
                if scope == .session {
                    Button("Check all sessions") { scope = .project }
                        .font(.system(size: 11))
                }
                Button("Open in Editor") { NSWorkspace.shared.open(URL(fileURLWithPath: absPath)) }
                    .font(.system(size: 11))
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surfaceBg)
    }

    // MARK: Actions

    private func step(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < revisions.count else { return }
        withAnimation(.easeInOut(duration: 0.15)) { index = next }
    }

    private func refreshDiskMatch() {
        guard let rev = current, let hash = rev.afterHash, let stored = store.blobText(hash) else {
            diskMatchesCurrent = false
            return
        }
        diskMatchesCurrent = FileActivityStore.readText(absPath, limit: 4 * 1024 * 1024) == stored
    }

    private func perform(_ pending: PendingRestore) {
        let ok = store.revert(pending.revision, to: pending.target, attributedTo: sessionId)
        withAnimation { toast = ok ? "Wrote \((relPath as NSString).lastPathComponent) to disk" : "Restore failed" }
        if ok { index = 0 }
        refreshDiskMatch()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            withAnimation { toast = nil }
        }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d · HH:mm:ss"
        return f
    }()

    static func stamp(_ d: Date) -> String { formatter.string(from: d) }
}

// MARK: - Diff row

private struct DiffRowView: View {
    let line: DiffLineItem
    let ext: String

    private static let addedColor = Color(red: 0.36, green: 0.80, blue: 0.42)
    private static let removedColor = Color(red: 0.94, green: 0.42, blue: 0.42)

    private var base: Color {
        switch line.op {
        case .insert: return Self.addedColor
        case .delete: return Self.removedColor
        case .equal:  return Theme.text.opacity(0.65)
        }
    }

    private var bg: Color {
        switch line.op {
        case .insert: return Self.addedColor.opacity(0.10)
        case .delete: return Self.removedColor.opacity(0.10)
        case .equal:  return .clear
        }
    }

    /// The band drawn behind the tokens that actually moved. Only meaningful
    /// on a changed line that found a counterpart to pair with.
    private var wordHighlight: Color? {
        guard line.segments != nil else { return nil }
        switch line.op {
        case .insert: return Self.addedColor.opacity(0.30)
        case .delete: return Self.removedColor.opacity(0.30)
        case .equal:  return nil
        }
    }

    private var sign: String {
        switch line.op {
        case .insert: return "+"
        case .delete: return "\u{2212}"
        case .equal:  return " "
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(line.oldLine.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText.opacity(0.65))
                .frame(width: 44, alignment: .trailing)
            Text(line.newLine.map(String.init) ?? "")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText.opacity(0.65))
                .frame(width: 44, alignment: .trailing)
                .padding(.trailing, 8)
            Text(sign)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(base)
                .frame(width: 14, alignment: .center)
            Text(CodeHighlighter.attributed(line.text, ext: ext, baseColor: base,
                                            segments: line.segments, highlight: wordHighlight))
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 0.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg)
    }
}
