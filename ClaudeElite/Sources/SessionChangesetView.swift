import SwiftUI
import AppKit

// MARK: - Session changeset
//
// The sidebar answers "what is happening right now"; this answers "what did
// this session actually do to my code". Every revision grouped into the turn
// that produced it, newest first, with one button to rewind a whole turn —
// because an agent turn that edits five files is a single unit of work, and
// undoing one file of it leaves the tree half-reverted.

struct SessionChangesetView: View {
    let sessionId: UUID?
    let root: String
    let onClose: () -> Void

    @State private var store = FileActivityStore.shared
    @State private var expanded: Set<String> = []
    @State private var confirmingTurn: TurnChangeset?
    @State private var toast: String?

    private var turns: [TurnChangeset] {
        guard let sessionId else { return [] }
        return store.turns(sessionId: sessionId)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            if turns.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(turns.enumerated()), id: \.element.id) { offset, turn in
                            TurnCard(
                                turn: turn,
                                number: turns.count - offset,
                                root: root,
                                expanded: $expanded,
                                onRevert: { confirmingTurn = turn }
                            )
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 900, idealWidth: 1020, minHeight: 600, idealHeight: 720)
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
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .alert(item: $confirmingTurn) { turn in
            Alert(
                title: Text("Revert this entire turn?"),
                message: Text("\(turn.files.count) file\(turn.files.count == 1 ? "" : "s") will be rewritten to their state before this turn ran."),
                primaryButton: .destructive(Text("Revert \(turn.files.count) file\(turn.files.count == 1 ? "" : "s")")) {
                    let n = store.revertTurn(turn)
                    withAnimation { toast = "Reverted \(n) file\(n == 1 ? "" : "s")" }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        withAnimation { toast = nil }
                    }
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var header: some View {
        let all = turns.flatMap { $0.revisions }
        let files = Set(all.map { $0.relPath }).count
        return HStack(spacing: 10) {
            Image(systemName: "square.stack.3d.down.right.fill")
                .font(.system(size: 13))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Session Changes")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                Text("\(turns.count) turn\(turns.count == 1 ? "" : "s") · \(files) file\(files == 1 ? "" : "s") · \(all.count) edit\(all.count == 1 ? "" : "s")")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
            Text("+\(all.reduce(0) { $0 + $1.added })")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.success)
            Text("−\(all.reduce(0) { $0 + $1.removed })")
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.error)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(Theme.dimText)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .padding(.leading, 6)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 26))
                .foregroundColor(Theme.dimText.opacity(0.6))
            Text("No code changes in this session yet")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.text)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surfaceBg)
    }
}

// MARK: - One turn

private struct TurnCard: View {
    let turn: TurnChangeset
    let number: Int
    let root: String
    @Binding var expanded: Set<String>
    let onRevert: () -> Void

    /// Turns carry a real turn id; external edits and reverts are synthesized
    /// into single-revision groups and get labelled for what they are.
    private var isSynthetic: Bool { turn.turnId.hasPrefix("solo-") }

    private var title: String {
        guard isSynthetic, let r = turn.revisions.first else { return "Turn \(number)" }
        return r.isExternal ? "Edited outside ClaudeElite" : "Manual revert"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isSynthetic ? "person.crop.circle.badge.exclamationmark" : "arrow.triangle.branch")
                    .font(.system(size: 11))
                    .foregroundColor(isSynthetic ? Theme.warning : Theme.claudeOrange)
                Text(title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(FileRevisionInspector.stamp(turn.ts))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Spacer()
                Text("\(turn.files.count) file\(turn.files.count == 1 ? "" : "s")")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                Text("+\(turn.added)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.success)
                Text("−\(turn.removed)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.error)
                Button(action: onRevert) {
                    Label("Revert turn", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.warning)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.warning.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .help("Rewind every file this turn touched to its state before the turn")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            ForEach(turn.revisions) { rev in
                RevisionRow(revision: rev, root: root, expanded: $expanded)
            }
        }
        .background(Theme.cardBg.opacity(0.4))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

private struct RevisionRow: View {
    let revision: FileRevision
    let root: String
    @Binding var expanded: Set<String>

    @State private var store = FileActivityStore.shared
    @State private var hovering = false

    private var isOpen: Bool { expanded.contains(revision.id) }
    private var ext: String { (revision.relPath as NSString).pathExtension }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isOpen { expanded.remove(revision.id) } else { expanded.insert(revision.id) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(Theme.dimText)
                        .frame(width: 9)
                    Image(systemName: FileGlyph.icon(for: node, open: false))
                        .font(.system(size: 10))
                        .foregroundColor(FileGlyph.tint(for: node))
                    Text((revision.relPath as NSString).lastPathComponent)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text((revision.relPath as NSString).deletingLastPathComponent)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText.opacity(0.8))
                        .lineLimit(1).truncationMode(.head)
                    // A turn can span projects; without this the bare relative
                    // path gives no clue which repo the file is in.
                    if revision.root != root {
                        Text((revision.root as NSString).lastPathComponent)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Theme.ansiCyan)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.ansiCyan.opacity(0.15))
                            .clipShape(Capsule())
                            .help(revision.root)
                    }
                    Spacer(minLength: 6)
                    if !revision.note.isEmpty {
                        Text(revision.note)
                            .font(.system(size: 9))
                            .foregroundColor(Theme.warning)
                    }
                    Text("+\(revision.added)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.success)
                    Text("−\(revision.removed)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.error)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovering ? Theme.cardBg : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }

            if isOpen {
                let before = revision.beforeHash.flatMap { store.blobText($0) } ?? ""
                let after = revision.afterHash.flatMap { store.blobText($0) } ?? ""
                let result = DiffEngine.diff(old: before, new: after, context: 2)
                SelectableDiffView(hunks: Array(result.hunks.prefix(6)), ext: ext)
                    .frame(height: min(320, CGFloat(result.hunks.prefix(6).reduce(0) { $0 + $1.lines.count + 1 }) * 15 + 20))
                    .background(Theme.surfaceBg)
                if result.hunks.count > 6 {
                    Text("\(result.hunks.count - 6) more hunk\(result.hunks.count - 6 == 1 ? "" : "s") — open the file for the full diff")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                        .padding(8)
                }
            }
        }
    }

    private var node: TreeNode {
        TreeNode(relPath: revision.relPath, name: (revision.relPath as NSString).lastPathComponent,
                 isDir: false, depth: 0)
    }
}
