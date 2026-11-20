import SwiftUI
import UniformTypeIdentifiers

/// Block that renders above the composer input: shows the pinned "reply-to"
/// quote (if any) and the stack of snippet chips, both removable.
struct ComposerAttachmentsView: View {
    let sessionId: UUID
    @Bindable var store: ComposerStore = ComposerStore.shared

    var body: some View {
        let draft = store.draft(for: sessionId)
        let hasAttachments = draft.quoted != nil
            || !draft.snippets.isEmpty
            || !draft.imagePaths.isEmpty
            || !draft.pastedTexts.isEmpty
            || !draft.linkPreviews.isEmpty
        if hasAttachments {
            VStack(alignment: .leading, spacing: 6) {
                if let q = draft.quoted {
                    QuotePreview(quote: q, onDismiss: {
                        store.mutate(sessionId) { $0.quoted = nil }
                    })
                }
                if !draft.imagePaths.isEmpty {
                    ImageThumbnailsRow(sessionId: sessionId)
                }
                if !draft.linkPreviews.isEmpty {
                    LinkPreviewChipsRow(sessionId: sessionId)
                }
                if !draft.pastedTexts.isEmpty {
                    PastedTextChipsRow(sessionId: sessionId)
                }
                if !draft.snippets.isEmpty {
                    SnippetChipsRow(sessionId: sessionId)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
        }
    }
}

/// iMessage-style thumbnails for images dropped into the composer. Square
/// tiles, × to remove, drag to reorder. On send, the underlying `@path`
/// references ride along in ComposerDraft.rendered().
struct ImageThumbnailsRow: View {
    let sessionId: UUID
    @Bindable var store: ComposerStore = ComposerStore.shared
    @State private var draggingIndex: Int?

    var body: some View {
        let paths = store.draft(for: sessionId).imagePaths
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(paths.enumerated()), id: \.offset) { idx, path in
                    ImageThumbnail(path: path, allPaths: paths, index: idx) {
                        store.mutate(sessionId) { $0.imagePaths.remove(at: idx) }
                    }
                    .opacity(draggingIndex == idx ? 0.4 : 1)
                    .onDrag {
                        draggingIndex = idx
                        // Use a sentinel prefix so our reorder drop delegate
                        // distinguishes an internal drag from a fresh file
                        // drop (file URL).
                        return NSItemProvider(object: "__reorder:\(idx)" as NSString)
                    }
                    .onDrop(of: [.text], delegate: ImageReorderDropDelegate(
                        targetIndex: idx,
                        sessionId: sessionId,
                        store: store,
                        draggingIndex: $draggingIndex
                    ))
                }
            }
            .padding(.vertical, 2)
        }
        // Fresh external file drops on the row itself — attach as new files.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            ComposerImageDrop.handleDrop(providers: providers,
                                         sessionId: sessionId,
                                         store: store)
        }
    }
}

struct ImageThumbnail: View {
    let path: String
    var allPaths: [String] = []
    var index: Int = 0
    let onRemove: () -> Void

    private var isImage: Bool { ComposerImageDrop.isImagePath(path) }
    private var fileExt: String { (path as NSString).pathExtension.uppercased() }
    private var filename: String { (path as NSString).lastPathComponent }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if isImage, let image = NSImage(contentsOfFile: path) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 60, height: 60)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Theme.surfaceBg)
                        .frame(width: 60, height: 60)
                        .overlay(
                            VStack(spacing: 2) {
                                Image(systemName: iconForExt(fileExt.lowercased()))
                                    .font(.system(size: 18))
                                    .foregroundColor(Theme.claudeOrange)
                                Text(fileExt.isEmpty ? "FILE" : fileExt)
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .foregroundColor(Theme.dimText)
                                    .lineLimit(1)
                            }
                        )
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                }
            }
            .overlay(alignment: .bottomTrailing) { originBadge }
            .onTapGesture {
                let paths = allPaths.isEmpty ? [path] : allPaths
                LightboxController.shared.show(paths: paths, startIndex: min(index, paths.count - 1))
            }
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .background(Color.black.opacity(0.6))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
            .padding(.trailing, 4)
            .help("Remove")
        }
        .help(filename)
    }

    /// Small circular badge marking which device this attachment came from —
    /// an iPhone glyph for images uploaded from the paired phone, a Mac glyph
    /// for ones attached locally.
    private var originBadge: some View {
        Image(systemName: ComposerImageDrop.attachedFromPhone(path) ? "iphone" : "desktopcomputer")
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(.white)
            .padding(3)
            .background(Theme.claudeOrange, in: Circle())
            .padding(3)
    }

    private func iconForExt(_ ext: String) -> String {
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "txt", "md", "markdown", "log", "json", "yaml", "yml", "toml": return "doc.text.fill"
        case "swift", "js", "ts", "py", "rb", "go", "rs", "java", "c", "cpp", "h", "m", "mm", "sh":
            return "chevron.left.forwardslash.chevron.right"
        case "mp4", "mov", "m4v", "avi", "mkv", "webm": return "film.fill"
        case "mp3", "wav", "aac", "m4a", "flac", "ogg": return "waveform"
        case "zip", "tar", "gz", "bz2", "7z": return "archivebox.fill"
        case "xls", "xlsx", "csv": return "tablecells.fill"
        case "doc", "docx": return "doc.fill"
        default: return "doc"
        }
    }
}

struct ImageReorderDropDelegate: DropDelegate {
    let targetIndex: Int
    let sessionId: UUID
    let store: ComposerStore
    @Binding var draggingIndex: Int?

    func performDrop(info: DropInfo) -> Bool {
        draggingIndex = nil
        return true
    }

    func dropEntered(info: DropInfo) {
        guard let src = draggingIndex, src != targetIndex else { return }
        var draft = store.draft(for: sessionId)
        guard src < draft.imagePaths.count, targetIndex < draft.imagePaths.count else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            let item = draft.imagePaths.remove(at: src)
            draft.imagePaths.insert(item, at: targetIndex)
            store.set(draft, for: sessionId)
            draggingIndex = targetIndex
        }
    }
}

/// Image-file extensions — used to decide whether a thumbnail should show
/// the file's contents (image preview) or a generic file icon.
private let imageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "svg"
]

enum ComposerImageDrop {
    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    /// True when an attachment was uploaded from the paired iPhone rather than
    /// attached locally on the Mac. Remote uploads land in a per-session
    /// subfolder named by the session UUID (see TicketAPIServer.saveRemoteAttachments);
    /// Mac-local attachments sit flat in `attachments/`. So a UUID parent dir
    /// ⇒ from the iPhone. Lets a thumbnail badge show where it came from.
    static func attachedFromPhone(_ path: String) -> Bool {
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return UUID(uuidString: parent) != nil
    }

    /// Drop attachments live at this path to keep them inside ClaudeElite's
    /// own container. Storing/reading from here avoids the macOS "access
    /// data from other apps" TCC prompt that fires when files from
    /// /var/folders/.../TemporaryItems or other apps' containers are read
    /// outside the brief drag-drop grant window.
    static var attachmentsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ClaudeElite/attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Copy a dropped file into our own container and return the local path.
    /// Called while the drag-drop access is still granted by the system, so
    /// the initial read succeeds without prompting.
    static func stage(url source: URL) -> String {
        let name = source.lastPathComponent
        let unique = "\(UUID().uuidString.prefix(8))_\(name)"
        let dest = attachmentsDir.appendingPathComponent(unique)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: source, to: dest)
            return dest.path
        } catch {
            // Copy failed — fall back to the source path, accepting the risk
            // of a later TCC prompt. This keeps the feature working even if
            // something weird happens (read-only disk, etc).
            return source.path
        }
    }

    /// Accepts providers carrying `public.file-url`. ANY file type is
    /// staged into our own container and appended as an attachment.
    static func handleDrop(providers: [NSItemProvider], sessionId: UUID, store: ComposerStore) -> Bool {
        var didAccept = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier("public.file-url") {
            didAccept = true
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                }
                guard let u = url, u.isFileURL else { return }
                let localPath = stage(url: u)
                DispatchQueue.main.async {
                    store.mutate(sessionId) { $0.imagePaths.append(localPath) }
                }
            }
        }
        return didAccept
    }
}

struct QuotePreview: View {
    let quote: QuotedMessage
    let onDismiss: () -> Void

    /// Hard caps that keep the preview compact without dead space. Anything
    /// over `previewLineLimit` lines tail-truncates in the preview with an
    /// "…" ellipsis; the full text still reaches claude at send time.
    private let previewLineLimit = 10
    private let previewCharLimit = 1200

    private var displayText: String {
        var s = quote.text
        if s.count > previewCharLimit {
            let head = String(s.prefix(previewCharLimit))
            let rest = s.count - previewCharLimit
            s = head + "\n… (\(rest) more chars in sent message)"
        }
        return s
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.claudeOrange)
                Text("Replying to")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.claudeOrange)
                Text(quote.sourceSessionTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("·")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText.opacity(0.7))
                Text(timeString(quote.sourceTimestamp))
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                if quote.isSelection {
                    Text("selection")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Theme.claudeOrange.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(Theme.dimText)
                }
                .buttonStyle(.plain)
                .help("Clear quote")
            }
            Text(displayText)
                .font(.system(size: 12))
                .foregroundColor(Theme.text.opacity(0.9))
                .textSelection(.enabled)
                .lineLimit(previewLineLimit)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .padding(.trailing, 10)
        .padding(.leading, 13)
        .background(Theme.claudeOrange.opacity(0.08))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Theme.claudeOrange)
                .frame(width: 3)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.claudeOrange.opacity(0.35), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Horizontal row of snippet chips. Drag to reorder, click × to remove.
struct SnippetChipsRow: View {
    let sessionId: UUID
    @Bindable var store: ComposerStore = ComposerStore.shared
    @State private var draggingId: UUID?

    var body: some View {
        let snippets = store.draft(for: sessionId).snippets
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(snippets) { snippet in
                    SnippetChip(
                        snippet: snippet,
                        onRemove: { remove(snippet.id) }
                    )
                    .opacity(draggingId == snippet.id ? 0.4 : 1)
                    .onDrag {
                        draggingId = snippet.id
                        return NSItemProvider(object: snippet.id.uuidString as NSString)
                    }
                    .onDrop(of: [.text], delegate: SnippetReorderDropDelegate(
                        target: snippet,
                        sessionId: sessionId,
                        store: store,
                        draggingId: $draggingId
                    ))
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func remove(_ id: UUID) {
        store.mutate(sessionId) { $0.snippets.removeAll { $0.id == id } }
    }
}

struct SnippetChip: View {
    let snippet: ComposerSnippet
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "paperclip")
                .font(.system(size: 9))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text(firstLine(snippet.text))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
                Text("\(snippet.sourceSessionTitle) · \(timeString(snippet.sourceTimestamp))")
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 220, alignment: .leading)
            }
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(Theme.dimText)
            }
            .buttonStyle(.plain)
            .help("Remove snippet")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.surfaceBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .help(snippet.text)
    }
}

struct SnippetReorderDropDelegate: DropDelegate {
    let target: ComposerSnippet
    let sessionId: UUID
    let store: ComposerStore
    @Binding var draggingId: UUID?

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }

    func dropEntered(info: DropInfo) {
        guard let src = draggingId, src != target.id else { return }
        var draft = store.draft(for: sessionId)
        guard let from = draft.snippets.firstIndex(where: { $0.id == src }),
              let to = draft.snippets.firstIndex(where: { $0.id == target.id }),
              from != to else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            let item = draft.snippets.remove(at: from)
            draft.snippets.insert(item, at: to)
            store.set(draft, for: sessionId)
        }
    }
}

// MARK: - Queued drafts

struct QueuedDraftsView: View {
    let sessionId: UUID
    let onEdit: (UUID) -> Void
    @Bindable var store: ComposerStore = ComposerStore.shared
    @State private var draggingId: UUID?

    var body: some View {
        let queue = store.queues[sessionId] ?? []
        if !queue.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "tray.full.fill")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.claudeOrange)
                    Text("\(queue.count) queued")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                    Text("· click to edit · drag to reorder · auto-sends when claude finishes")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                    Spacer()
                }
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(queue.enumerated()), id: \.element.id) { idx, draft in
                        QueuedDraftRow(
                            idx: idx,
                            draft: draft,
                            onEdit: { onEdit(draft.id) },
                            onRemove: { store.removeQueued(at: idx, for: sessionId) }
                        )
                        .opacity(draggingId == draft.id ? 0.35 : 1)
                        .onDrag {
                            draggingId = draft.id
                            return NSItemProvider(object: draft.id.uuidString as NSString)
                        }
                        .onDrop(of: [.text], delegate: QueueReorderDropDelegate(
                            targetId: draft.id,
                            sessionId: sessionId,
                            store: store,
                            draggingId: $draggingId
                        ))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Theme.claudeOrange.opacity(0.05))
        }
    }
}

private struct QueuedDraftRow: View {
    let idx: Int
    let draft: ComposerDraft
    let onEdit: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onEdit) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText.opacity(0.7))
                Text("\(idx + 1).")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Text(firstLine(draft.rendered()))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if hovering {
                    Image(systemName: "pencil")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.claudeOrange)
                }
                Spacer()
                if let ts = draft.queuedAt {
                    Text(relativeTime(ts))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .help(fullTimestamp(ts))
                }
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                        .padding(.horizontal, 4)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(hovering ? Theme.claudeOrange.opacity(0.10) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Click to edit this queued message")
    }

    private func relativeTime(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 5   { return "just now" }
        if s < 60  { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        let h = s / 3600
        if h < 24 { return "\(h)h ago" }
        return "\(h / 24)d ago"
    }

    private func fullTimestamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .medium
        return f.string(from: d)
    }
}

private struct QueueReorderDropDelegate: DropDelegate {
    let targetId: UUID
    let sessionId: UUID
    let store: ComposerStore
    @Binding var draggingId: UUID?

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }

    func dropEntered(info: DropInfo) {
        guard let src = draggingId, src != targetId else { return }
        guard let queue = store.queues[sessionId],
              let destIdx = queue.firstIndex(where: { $0.id == targetId }) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            store.moveQueued(src, to: destIdx, for: sessionId)
        }
    }
}

// MARK: - Helpers

fileprivate func firstLine(_ text: String) -> String {
    text.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? text
}

fileprivate func timeString(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MMM d h:mma"
    return f.string(from: d).lowercased()
}
