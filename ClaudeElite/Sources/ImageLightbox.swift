import SwiftUI
import AppKit
import Quartz

/// Full-size attachment lightbox. Supports any file type:
///   · images → native NSImage viewer
///   · pdf / text / source files → QuickLook preview via QLPreviewView
///   · everything else → large file icon + metadata
/// Opens as a separate NSWindow. Navigates left/right between the attachments
/// on the same message via arrow buttons or ← / → keys.
@MainActor
final class LightboxController {
    static let shared = LightboxController()
    private var window: NSWindow?

    func show(paths: [String], startIndex: Int = 0) {
        guard !paths.isEmpty else { return }
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1040, height: 720),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        guard let w = window else { return }
        let clamped = max(0, min(startIndex, paths.count - 1))
        let host = NSHostingView(rootView: AttachmentLightbox(paths: paths, startIndex: clamped, onClose: { [weak self] in
            self?.window?.close()
        }))
        w.contentView = host
        w.title = (paths[clamped] as NSString).lastPathComponent
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Back-compat shim for old single-path call sites.
    func show(path: String) { show(paths: [path], startIndex: 0) }
}

struct AttachmentLightbox: View {
    let paths: [String]
    let onClose: () -> Void
    @State private var index: Int

    init(paths: [String], startIndex: Int, onClose: @escaping () -> Void) {
        self.paths = paths
        self.onClose = onClose
        self._index = State(initialValue: startIndex)
    }

    private var path: String { paths[index] }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black.opacity(0.92)
                AttachmentViewer(path: path)
                    .id(path) // force swap when navigating

                // Left / right navigation buttons.
                if paths.count > 1 {
                    HStack {
                        NavButton(system: "chevron.left",
                                  disabled: index == 0,
                                  action: { step(-1) })
                        Spacer()
                        NavButton(system: "chevron.right",
                                  disabled: index == paths.count - 1,
                                  action: { step(+1) })
                    }
                    .padding(.horizontal, 14)

                    // Counter pill at top-center.
                    VStack {
                        Text("\(index + 1) of \(paths.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .padding(.top, 12)
                        Spacer()
                    }
                }

                // Keyboard: Esc closes, ←/→ navigate. Zero-sized buttons
                // carrying only the shortcut.
                HiddenShortcut(keyEquivalent: .escape, action: onClose)
                HiddenShortcut(keyEquivalent: .leftArrow, action: { step(-1) })
                HiddenShortcut(keyEquivalent: .rightArrow, action: { step(+1) })
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            MetadataSidebar(path: path)
                .frame(width: 300)
        }
        .ignoresSafeArea()
    }

    private func step(_ delta: Int) {
        let next = index + delta
        guard next >= 0, next < paths.count else { return }
        index = next
    }
}

private struct NavButton: View {
    let system: String
    let disabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 36, height: 36)
                .background(Color.black.opacity(0.55))
                .clipShape(Circle())
                .shadow(color: .black.opacity(0.4), radius: 2)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.3 : 1)
    }
}

private struct HiddenShortcut: View {
    let keyEquivalent: KeyEquivalent
    let action: () -> Void
    var body: some View {
        Button(action: action) { EmptyView() }
            .keyboardShortcut(keyEquivalent, modifiers: [])
            .frame(width: 0, height: 0)
            .opacity(0)
    }
}

// MARK: - Viewer (type-specific)

private struct AttachmentViewer: View {
    let path: String

    private var ext: String { (path as NSString).pathExtension.lowercased() }
    private var isImage: Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "svg"].contains(ext)
    }
    private var isPreviewable: Bool {
        // QLPreviewView supports a broad range — pdfs, text, markdown, source,
        // rtf, csv, most documents. Anything it can render will look great.
        return true
    }

    var body: some View {
        if isImage, let img = NSImage(contentsOfFile: path) {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(16)
        } else {
            // QuickLook handles PDFs, text, code, markdown, video, audio, etc.
            QuickLookView(path: path)
                .padding(8)
        }
    }
}

private struct QuickLookView: NSViewRepresentable {
    let path: String

    func makeNSView(context: Context) -> QLPreviewView {
        let v = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        v.autostarts = true
        v.previewItem = URL(fileURLWithPath: path) as NSURL
        return v
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        nsView.previewItem = URL(fileURLWithPath: path) as NSURL
    }
}

// MARK: - Sidebar

private struct MetadataSidebar: View {
    let path: String
    private var image: NSImage? {
        guard let ext = (path as NSString).pathExtension.lowercased() as String?,
              ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tiff", "tif", "svg"].contains(ext)
        else { return nil }
        return NSImage(contentsOfFile: path)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text((path as NSString).lastPathComponent)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Divider().overlay(Theme.divider)

                if image != nil {
                    Row(label: "Dimensions", value: dimensionsString)
                    Row(label: "Pixel size", value: pixelSizeString)
                }
                Row(label: "File size", value: fileSizeString)
                Row(label: "Type", value: (path as NSString).pathExtension.uppercased())
                Row(label: "Modified", value: modString)
                Row(label: "Created", value: creationString)

                Divider().overlay(Theme.divider)

                Text("Path")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                Text(path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .textSelection(.enabled)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().overlay(Theme.divider)

                HStack(spacing: 6) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    } label: {
                        Label("Open", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.bordered)
                }
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(path, forType: .string)
                } label: {
                    Label("Copy path", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
            }
            .padding(16)
        }
        .background(Theme.panelBg)
    }

    // Derived strings ---

    private var dimensionsString: String {
        guard let img = image else { return "—" }
        return "\(Int(img.size.width)) × \(Int(img.size.height)) pt"
    }

    private var pixelSizeString: String {
        guard let img = image,
              let rep = img.representations.first as? NSBitmapImageRep else { return "—" }
        return "\(rep.pixelsWide) × \(rep.pixelsHigh) px"
    }

    private var attrs: [FileAttributeKey: Any]? {
        try? FileManager.default.attributesOfItem(atPath: path)
    }

    private var fileSizeString: String {
        guard let size = attrs?[.size] as? Int64 else { return "—" }
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt.string(fromByteCount: size)
    }

    private var modString: String { dateString(attrs?[.modificationDate] as? Date) }
    private var creationString: String { dateString(attrs?[.creationDate] as? Date) }

    private func dateString(_ d: Date?) -> String {
        guard let d = d else { return "—" }
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: d)
    }
}

private struct Row: View {
    let label: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(Theme.dimText)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(Theme.text)
                .textSelection(.enabled)
        }
    }
}
