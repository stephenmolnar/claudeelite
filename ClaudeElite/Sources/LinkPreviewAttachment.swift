import SwiftUI
import AppKit

/// iMessage-style rich link preview for a URL pasted into the composer.
/// Persisted with the draft so the preview survives app restarts and
/// session switches. Image bytes are cached on disk under the same
/// attachments dir as dropped files.
struct LinkPreviewAttachment: Identifiable, Hashable, Codable {
    var id: UUID = UUID()
    var url: String
    var title: String?
    var siteName: String?
    var summary: String?
    /// Local file path of the cached hero image (Open Graph image), if any.
    var imagePath: String?
    /// Local file path of the cached favicon, if any.
    var faviconPath: String?
    /// Loading | loaded | failed. Persisted so a re-launched draft can show
    /// a "tap to retry" chip if the original fetch failed.
    var status: String = LinkPreviewStatus.loading.rawValue
    var createdAt: Date = Date()

    var host: String {
        URL(string: url)?.host ?? url
    }

    var displayTitle: String {
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        return host
    }
}

enum LinkPreviewStatus: String {
    case loading
    case loaded
    case failed
}

// MARK: - URL detection

enum LinkPasteDetector {
    /// Returns the trimmed URL if the entire pasted string is a single
    /// http(s) URL. Anything more complex (multiple URLs, URL+text, etc.)
    /// returns nil and falls through to normal paste handling.
    static func detectSingleURL(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Metadata fetcher

/// Fetches Open Graph / oEmbed-ish metadata for a URL: title, site name,
/// description, hero image, favicon. Lives outside of any view so the
/// fetch survives a quick navigation away from the chat session.
enum LinkPreviewFetcher {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            "Accept": "text/html,application/xhtml+xml"
        ]
        return URLSession(configuration: cfg)
    }()

    /// Kick off a fetch. Calls back on the main thread with the populated
    /// attachment (status = loaded or failed). The id is preserved so the
    /// caller can patch the existing draft entry in place.
    static func fetch(id: UUID, urlString: String, completion: @escaping (LinkPreviewAttachment) -> Void) {
        guard let url = URL(string: urlString) else {
            DispatchQueue.main.async {
                var a = LinkPreviewAttachment(id: id, url: urlString)
                a.status = LinkPreviewStatus.failed.rawValue
                completion(a)
            }
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let task = session.dataTask(with: req) { data, _, _ in
            var attachment = LinkPreviewAttachment(id: id, url: urlString)
            guard let data = data,
                  let html = String(data: data, encoding: .utf8)
                          ?? String(data: data, encoding: .isoLatin1) else {
                attachment.status = LinkPreviewStatus.failed.rawValue
                DispatchQueue.main.async { completion(attachment) }
                return
            }
            let meta = LinkPreviewParser.parse(html: html, baseURL: url)
            attachment.title = meta.title
            attachment.siteName = meta.siteName
            attachment.summary = meta.description

            let group = DispatchGroup()
            if let imageURL = meta.imageURL {
                group.enter()
                downloadImage(from: imageURL) { localPath in
                    attachment.imagePath = localPath
                    group.leave()
                }
            }
            if let favURL = meta.faviconURL {
                group.enter()
                downloadImage(from: favURL) { localPath in
                    attachment.faviconPath = localPath
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                attachment.status = LinkPreviewStatus.loaded.rawValue
                completion(attachment)
            }
        }
        task.resume()
    }

    private static func downloadImage(from url: URL, completion: @escaping (String?) -> Void) {
        let task = session.dataTask(with: url) { data, _, _ in
            guard let data = data, !data.isEmpty,
                  let img = NSImage(data: data), img.isValid else {
                completion(nil); return
            }
            let ext = (url.pathExtension.isEmpty ? "img" : url.pathExtension).lowercased()
            let dest = ComposerImageDrop.attachmentsDir
                .appendingPathComponent("linkpreview_\(UUID().uuidString.prefix(8)).\(ext)")
            do {
                try data.write(to: dest, options: .atomic)
                completion(dest.path)
            } catch {
                completion(nil)
            }
        }
        task.resume()
    }
}

struct LinkPreviewMeta {
    var title: String?
    var siteName: String?
    var description: String?
    var imageURL: URL?
    var faviconURL: URL?
}

/// HTML metadata parser — pulls Open Graph / Twitter Card / standard tags.
/// Regex-based on purpose: WebKit-backed parsers would block on the main
/// thread and pull in JS evaluation. We only need a handful of `<meta>`
/// values from the document head.
enum LinkPreviewParser {
    static func parse(html: String, baseURL: URL) -> LinkPreviewMeta {
        var meta = LinkPreviewMeta()
        let head = String(html.prefix(64_000))

        meta.title = ogValue(in: head, property: "og:title")
                   ?? metaName(in: head, name: "twitter:title")
                   ?? titleTag(in: head)
        meta.siteName = ogValue(in: head, property: "og:site_name")
                     ?? metaName(in: head, name: "application-name")
        meta.description = ogValue(in: head, property: "og:description")
                        ?? metaName(in: head, name: "twitter:description")
                        ?? metaName(in: head, name: "description")

        if let img = ogValue(in: head, property: "og:image")
                  ?? metaName(in: head, name: "twitter:image") {
            meta.imageURL = URL(string: img, relativeTo: baseURL)?.absoluteURL
        }
        meta.faviconURL = faviconURL(in: head, baseURL: baseURL)
                       ?? URL(string: "/favicon.ico", relativeTo: baseURL)?.absoluteURL
        return meta
    }

    private static func ogValue(in html: String, property: String) -> String? {
        let pattern = #"<meta[^>]+property\s*=\s*[\"\']"# + NSRegularExpression.escapedPattern(for: property)
            + #"[\"\'][^>]*content\s*=\s*[\"\']([^\"\']+)[\"\']"#
        if let v = firstMatch(html, pattern: pattern) { return decodeEntities(v) }
        // Try reversed attribute order (content first).
        let alt = #"<meta[^>]+content\s*=\s*[\"\']([^\"\']+)[\"\'][^>]*property\s*=\s*[\"\']"#
            + NSRegularExpression.escapedPattern(for: property) + #"[\"\']"#
        return firstMatch(html, pattern: alt).map(decodeEntities)
    }

    private static func metaName(in html: String, name: String) -> String? {
        let pattern = #"<meta[^>]+name\s*=\s*[\"\']"# + NSRegularExpression.escapedPattern(for: name)
            + #"[\"\'][^>]*content\s*=\s*[\"\']([^\"\']+)[\"\']"#
        if let v = firstMatch(html, pattern: pattern) { return decodeEntities(v) }
        let alt = #"<meta[^>]+content\s*=\s*[\"\']([^\"\']+)[\"\'][^>]*name\s*=\s*[\"\']"#
            + NSRegularExpression.escapedPattern(for: name) + #"[\"\']"#
        return firstMatch(html, pattern: alt).map(decodeEntities)
    }

    private static func titleTag(in html: String) -> String? {
        firstMatch(html, pattern: #"<title[^>]*>([^<]+)</title>"#).map(decodeEntities)
    }

    private static func faviconURL(in html: String, baseURL: URL) -> URL? {
        // Look for any <link rel="icon" ..."> variant.
        let pattern = #"<link[^>]+rel\s*=\s*[\"\'][^\"\']*icon[^\"\']*[\"\'][^>]*href\s*=\s*[\"\']([^\"\']+)[\"\']"#
        if let href = firstMatch(html, pattern: pattern) {
            return URL(string: href, relativeTo: baseURL)?.absoluteURL
        }
        let alt = #"<link[^>]+href\s*=\s*[\"\']([^\"\']+)[\"\'][^>]*rel\s*=\s*[\"\'][^\"\']*icon"#
        if let href = firstMatch(html, pattern: alt) {
            return URL(string: href, relativeTo: baseURL)?.absoluteURL
        }
        return nil
    }

    private static func firstMatch(_ text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = re.firstMatch(in: text, options: [], range: range), m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        let map: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"),
            ("&hellip;", "…"), ("&rsquo;", "’"), ("&lsquo;", "‘"),
            ("&rdquo;", "”"), ("&ldquo;", "“")
        ]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        // Numeric entities &#1234; — quick best-effort pass.
        if out.contains("&#") {
            let pattern = #"&#(\d+);"#
            if let re = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                let matches = re.matches(in: out, range: range).reversed()
                for m in matches {
                    if let r = Range(m.range(at: 1), in: out),
                       let scalar = UInt32(out[r]),
                       let unicode = Unicode.Scalar(scalar),
                       let full = Range(m.range, in: out) {
                        out.replaceSubrange(full, with: String(Character(unicode)))
                    }
                }
            }
        }
        return out
    }
}

// MARK: - Composer chips row

struct LinkPreviewChipsRow: View {
    let sessionId: UUID
    @Bindable var store: ComposerStore = ComposerStore.shared

    var body: some View {
        let previews = store.draft(for: sessionId).linkPreviews
        if !previews.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(previews) { preview in
                        LinkPreviewChip(sessionId: sessionId, preview: preview)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }
}

struct LinkPreviewChip: View {
    let sessionId: UUID
    let preview: LinkPreviewAttachment
    @Bindable var store = ComposerStore.shared

    var body: some View {
        HStack(spacing: 0) {
            // Hero image / loader on the left.
            heroBlock
                .frame(width: 64, height: 64)
                .clipped()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let fav = preview.faviconPath, let img = NSImage(contentsOfFile: fav) {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 11, height: 11)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                    }
                    Text(preview.siteName ?? preview.host)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(preview.displayTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                if let s = preview.summary, !s.isEmpty {
                    Text(s)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if preview.status == LinkPreviewStatus.failed.rawValue {
                    Text("preview unavailable")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.error)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(width: 220, alignment: .leading)

            Button(action: remove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.dimText)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 6)
            .help("Remove link preview")
        }
        .background(Theme.surfaceBg)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .help(preview.url)
        .onTapGesture(count: 2) {
            if let u = URL(string: preview.url) { NSWorkspace.shared.open(u) }
        }
    }

    @ViewBuilder
    private var heroBlock: some View {
        if let path = preview.imagePath, let img = NSImage(contentsOfFile: path) {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if preview.status == LinkPreviewStatus.loading.rawValue {
            ZStack {
                Theme.panelBg
                ProgressView().controlSize(.small)
            }
        } else {
            ZStack {
                LinearGradient(
                    colors: [Theme.claudeOrange.opacity(0.25), Theme.claudeOrangeDeep.opacity(0.35)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Image(systemName: "link")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
    }

    private func remove() {
        store.mutate(sessionId) { $0.linkPreviews.removeAll { $0.id == preview.id } }
    }
}

// MARK: - Outgoing message rendering

enum LinkPreviewRendering {
    /// Renders pasted-link attachments as labeled URL lines so claude sees
    /// the URL plus a short title hint without re-quoting the full preview.
    static func render(_ items: [LinkPreviewAttachment]) -> String {
        guard !items.isEmpty else { return "" }
        return items.map { item in
            if let title = item.title, !title.isEmpty {
                return "[link] \(title) — \(item.url)"
            }
            return "[link] \(item.url)"
        }.joined(separator: "\n")
    }
}

// MARK: - Sent-message link preview cache + bubble views

/// Detect `[link] <url>` / `[link] <title> — <url>` lines emitted by
/// `LinkPreviewRendering.render`. Used by the user bubble parser to lift
/// link references out of the rendered message text and show rich previews.
enum LinkPreviewLineParser {
    struct Line: Hashable { let title: String?; let url: String }

    static func parse(_ rawLine: String) -> Line? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("[link] ") else { return nil }
        let body = String(line.dropFirst("[link] ".count))
            .trimmingCharacters(in: .whitespaces)
        if let range = body.range(of: " — ") {
            let title = String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let url = String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard isHTTPURL(url) else { return nil }
            return Line(title: title.isEmpty ? nil : title, url: url)
        }
        guard isHTTPURL(body) else { return nil }
        return Line(title: nil, url: body)
    }

    private static func isHTTPURL(_ s: String) -> Bool {
        guard let u = URL(string: s),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              u.host != nil else { return false }
        return true
    }
}

/// Per-URL preview cache for sent messages. The composer ships only the
/// URL + optional title across the wire, so this cache rehydrates the rich
/// metadata (title / site / hero image / favicon) lazily on first display.
@Observable
@MainActor
final class BubbleLinkPreviewCache {
    static let shared = BubbleLinkPreviewCache()
    /// Latest known preview per URL. Reads return loading-state stubs
    /// while the fetch is in flight, then update in place.
    var byUrl: [String: LinkPreviewAttachment] = [:]
    private var inFlight: Set<String> = []

    func attachment(for url: String, hintTitle: String? = nil) -> LinkPreviewAttachment {
        if let existing = byUrl[url] {
            return existing
        }
        var stub = LinkPreviewAttachment(url: url)
        if let t = hintTitle, !t.isEmpty { stub.title = t }
        byUrl[url] = stub
        ensureFetch(url: url, fallbackTitle: hintTitle)
        return stub
    }

    private func ensureFetch(url: String, fallbackTitle: String?) {
        guard !inFlight.contains(url) else { return }
        inFlight.insert(url)
        let id = byUrl[url]?.id ?? UUID()
        LinkPreviewFetcher.fetch(id: id, urlString: url) { [weak self] fetched in
            guard let self else { return }
            var merged = fetched
            if (merged.title == nil || merged.title?.isEmpty == true),
               let t = fallbackTitle, !t.isEmpty {
                merged.title = t
            }
            self.byUrl[url] = merged
            self.inFlight.remove(url)
        }
    }
}

/// Rich link preview card rendered inside a sent user bubble. Mirrors
/// LinkPreviewChip but read-only (no remove button) and pulls metadata
/// from BubbleLinkPreviewCache, fetched lazily on first display.
struct BubbleLinkPreviewCard: View {
    let url: String
    let hintTitle: String?
    @Bindable private var cache = BubbleLinkPreviewCache.shared

    var body: some View {
        let preview = cache.attachment(for: url, hintTitle: hintTitle)
        HStack(spacing: 0) {
            heroBlock(preview: preview)
                .frame(width: 64, height: 64)
                .clipped()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let fav = preview.faviconPath, let img = NSImage(contentsOfFile: fav) {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 11, height: 11)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    } else {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                    }
                    Text(preview.siteName ?? preview.host)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(preview.displayTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                if let s = preview.summary, !s.isEmpty {
                    Text(s)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(width: 220, alignment: .leading)
        }
        .background(Theme.surfaceBg)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .help(preview.url)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            if let u = URL(string: preview.url) { NSWorkspace.shared.open(u) }
        }
    }

    @ViewBuilder
    private func heroBlock(preview: LinkPreviewAttachment) -> some View {
        if let path = preview.imagePath, let img = NSImage(contentsOfFile: path) {
            Image(nsImage: img)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else if preview.status == LinkPreviewStatus.loading.rawValue {
            ZStack {
                Theme.panelBg
                ProgressView().controlSize(.small)
            }
        } else {
            ZStack {
                LinearGradient(
                    colors: [Theme.claudeOrange.opacity(0.25), Theme.claudeOrangeDeep.opacity(0.35)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                Image(systemName: "link")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
    }
}

/// Vertical stack of link preview cards rendered above a sent user bubble,
/// matching how attached images are surfaced via BubbleImageRow.
struct BubbleLinkPreviewRow: View {
    let lines: [LinkPreviewLineParser.Line]
    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                BubbleLinkPreviewCard(url: line.url, hintTitle: line.title)
            }
        }
        .frame(maxWidth: 520, alignment: .trailing)
    }
}
