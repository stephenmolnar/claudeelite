import SwiftUI

/// iMessage-style attachment previews for a sent message. Photos collect into a
/// tuned mosaic (single hero, 2-up, 1+2, 2×2, and 2×2 with a "+N" overflow tile),
/// non-image files render as tappable chips, and tapping any photo opens a
/// full-screen, swipeable gallery with a metadata panel that mirrors the macOS
/// lightbox sidebar (filename, when attached, dimensions, size, type).
struct MessageAttachmentsView: View {
    let sessionId: String
    let attachments: [MessageAttachment]
    var date: Date? = nil

    @State private var gallery: GalleryTarget?

    private var images: [MessageAttachment] { attachments.filter { $0.isImage } }
    private var files: [MessageAttachment] { attachments.filter { !$0.isImage } }

    // Overall bubble width the mosaic fills, sized to sit nicely on the right.
    private let width: CGFloat = 244
    private let gap: CGFloat = 3

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !images.isEmpty { collage }
            ForEach(files) { file in fileChip(file) }
        }
        .fullScreenCover(item: $gallery) { target in
            AttachmentGallery(sessionId: sessionId, attachments: images,
                              startIndex: target.index, date: date)
        }
    }

    // MARK: Collage

    @ViewBuilder
    private var collage: some View {
        switch images.count {
        case 1:
            tile(images[0], w: width, h: nil, mode: .fit)
                .frame(maxWidth: width, maxHeight: 300)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.surfaceRaised, lineWidth: 1))
        case 2:
            let s = (width - gap) / 2
            HStack(spacing: gap) { square(images[0], s); square(images[1], s) }
                .clip18()
        case 3:
            let s = (width - gap) / 2
            // Hero on the left spanning full height, two stacked on the right.
            HStack(spacing: gap) {
                square(images[0], s, height: s * 2 + gap)
                VStack(spacing: gap) { square(images[1], s); square(images[2], s) }
            }
            .clip18()
        default:
            // 4+: 2×2 grid; the 4th tile carries a "+N" overflow badge.
            let s = (width - gap) / 2
            let overflow = images.count - 4
            VStack(spacing: gap) {
                HStack(spacing: gap) { square(images[0], s); square(images[1], s) }
                HStack(spacing: gap) {
                    square(images[2], s)
                    ZStack {
                        square(images[3], s, index: 3)
                        if overflow > 0 {
                            RoundedRectangle(cornerRadius: 0).fill(.black.opacity(0.5))
                                .frame(width: s, height: s)
                            Text("+\(overflow)")
                                .font(.title2.weight(.bold)).foregroundStyle(.white)
                        }
                    }
                    .frame(width: s, height: s)
                    .contentShape(Rectangle())
                    .onTapGesture { open(3) }
                }
            }
            .clip18()
        }
    }

    private func square(_ att: MessageAttachment, _ side: CGFloat, height: CGFloat? = nil, index: Int? = nil) -> some View {
        let idx = index ?? images.firstIndex(of: att) ?? 0
        return tile(att, w: side, h: height ?? side, mode: .fill)
            .frame(width: side, height: height ?? side)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture { open(idx) }
    }

    private func tile(_ att: MessageAttachment, w: CGFloat, h: CGFloat?, mode: ContentMode) -> some View {
        AttachmentImage(sessionId: sessionId, attachment: att, contentMode: mode)
    }

    private func open(_ index: Int) { gallery = GalleryTarget(index: index) }

    // MARK: File chip

    private func fileChip(_ file: MessageAttachment) -> some View {
        HStack(spacing: 10) {
            Image(systemName: iconName(for: file))
                .font(.title3).foregroundStyle(Theme.accent)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.filename)
                    .font(.caption.weight(.medium)).foregroundStyle(Theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Text((file.path as NSString).pathExtension.uppercased())
                    .font(.caption2).foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 14))
        .frame(maxWidth: 244, alignment: .leading)
    }

    private func iconName(for file: MessageAttachment) -> String {
        switch (file.path as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext.fill"
        case "zip", "gz", "tar": return "doc.zipper"
        case "txt", "md", "log": return "doc.text.fill"
        case "json", "js", "swift", "py", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }
}

/// Identifies which photo the gallery should open on.
private struct GalleryTarget: Identifiable {
    let index: Int
    var id: Int { index }
}

private extension View {
    /// Clip a mosaic to the shared rounded-rect with a hairline border.
    func clip18() -> some View {
        self
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.surfaceRaised, lineWidth: 1))
    }
}

// MARK: - Thumbnail loader

/// A cached, async-loading image for one attachment. Shows a placeholder while
/// the bytes are fetched from the Mac over the LAN link.
struct AttachmentImage: View {
    @Environment(MacLink.self) private var link
    let sessionId: String
    let attachment: MessageAttachment
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(Theme.surfaceRaised)
                    .overlay {
                        if failed {
                            Image(systemName: "photo.badge.exclamationmark").foregroundStyle(Theme.textMuted)
                        } else {
                            ProgressView().tint(Theme.accent)
                        }
                    }
            }
        }
        .task(id: attachment.path) { await load() }
    }

    private func load() async {
        if let cached = AttachmentImageCache.shared.image(for: attachment.path) {
            image = cached; return
        }
        do {
            let data = try await link.fetchAttachment(sessionId: sessionId, path: attachment.path)
            if let ui = UIImage(data: data) {
                AttachmentImageCache.shared.store(ui, bytes: data.count, for: attachment.path)
                image = ui
            } else { failed = true }
        } catch {
            failed = true
        }
    }
}

/// Process-wide in-memory cache so re-scrolling the transcript (or opening the
/// gallery) doesn't re-fetch photos from the Mac. Also remembers each file's
/// byte size so the gallery can show it without a second request.
final class AttachmentImageCache {
    static let shared = AttachmentImageCache()
    private let cache = NSCache<NSString, UIImage>()
    private var byteSizes: [String: Int] = [:]
    private init() { cache.totalCostLimit = 96 * 1024 * 1024 }

    func image(for path: String) -> UIImage? { cache.object(forKey: path as NSString) }
    func bytes(for path: String) -> Int? { byteSizes[path] }

    func store(_ image: UIImage, bytes: Int, for path: String) {
        let cost = Int(image.size.width * image.size.height * 4)
        cache.setObject(image, forKey: path as NSString, cost: cost)
        byteSizes[path] = bytes
    }
}

// MARK: - Swipeable full-screen gallery

/// Full-screen, swipeable photo gallery. Paginate between every image on the
/// message; a metadata panel (filename, when attached, dimensions, size, type)
/// mirrors the macOS lightbox. Tap the photo to hide/show the chrome.
struct AttachmentGallery: View {
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    let attachments: [MessageAttachment]
    let date: Date?

    @State private var index: Int
    @State private var meta: [String: ImageMeta] = [:]
    @State private var chrome = true

    init(sessionId: String, attachments: [MessageAttachment], startIndex: Int, date: Date?) {
        self.sessionId = sessionId
        self.attachments = attachments
        self.date = date
        self._index = State(initialValue: max(0, min(startIndex, attachments.count - 1)))
    }

    private var current: MessageAttachment? {
        guard attachments.indices.contains(index) else { return nil }
        return attachments[index]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(attachments.enumerated()), id: \.element.id) { i, att in
                    ZoomableImage(sessionId: sessionId, attachment: att) { m in
                        meta[att.path] = m
                    }
                    .tag(i)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if chrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if let current { metadataPanel(current) }
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden()
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36).background(.black.opacity(0.4), in: Circle())
            }
            Spacer()
            if attachments.count > 1 {
                Text("\(index + 1) of \(attachments.count)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.4), in: Capsule())
            }
            Spacer()
            Color.clear.frame(width: 36, height: 36)   // balance the close button
        }
        .padding(.horizontal, 14).padding(.top, 8)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
    }

    private func metadataPanel(_ att: MessageAttachment) -> some View {
        let m = meta[att.path]
        return VStack(alignment: .leading, spacing: 10) {
            Text(att.filename)
                .font(.callout.weight(.semibold)).foregroundStyle(.white)
                .lineLimit(2).truncationMode(.middle)

            HStack(spacing: 18) {
                if let date {
                    metaItem("Attached", date.formatted(date: .abbreviated, time: .shortened))
                }
                if let m { metaItem("Dimensions", "\(m.pixelWidth) × \(m.pixelHeight)") }
            }
            HStack(spacing: 18) {
                if let m { metaItem("Size", ByteCountFormatter.string(fromByteCount: Int64(m.bytes), countStyle: .file)) }
                metaItem("Type", (att.path as NSString).pathExtension.uppercased())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).padding(.bottom, 24)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
    }

    private func metaItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.footnote.monospacedDigit()).foregroundStyle(.white)
        }
    }
}

/// Metadata derived on-device from a downloaded image.
struct ImageMeta {
    let bytes: Int
    let pixelWidth: Int
    let pixelHeight: Int
}

/// One gallery page: loads the full image, reports its metadata upward, and
/// supports pinch / double-tap zoom.
private struct ZoomableImage: View {
    @Environment(MacLink.self) private var link
    let sessionId: String
    let attachment: MessageAttachment
    var onMeta: (ImageMeta) -> Void

    @State private var image: UIImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { v in scale = max(1, min(5, lastScale * v)) }
                                .onEnded { _ in lastScale = scale }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                scale = scale > 1 ? 1 : 2.5
                                lastScale = scale
                            }
                        }
                } else if failed {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle).foregroundStyle(.white.opacity(0.6))
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .task(id: attachment.path) { await load() }
    }

    private func load() async {
        if let cached = AttachmentImageCache.shared.image(for: attachment.path) {
            image = cached
            reportMeta(cached, bytes: AttachmentImageCache.shared.bytes(for: attachment.path))
            return
        }
        do {
            let data = try await link.fetchAttachment(sessionId: sessionId, path: attachment.path)
            if let ui = UIImage(data: data) {
                AttachmentImageCache.shared.store(ui, bytes: data.count, for: attachment.path)
                image = ui
                reportMeta(ui, bytes: data.count)
            } else { failed = true }
        } catch {
            failed = true
        }
    }

    private func reportMeta(_ ui: UIImage, bytes: Int?) {
        let w = Int(ui.size.width * ui.scale)
        let h = Int(ui.size.height * ui.scale)
        onMeta(ImageMeta(bytes: bytes ?? 0, pixelWidth: w, pixelHeight: h))
    }
}
