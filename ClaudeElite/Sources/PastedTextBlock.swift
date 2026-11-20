import SwiftUI
import AppKit

/// A chunk of plain text pasted into the composer and surfaced as an
/// attachment — like an image, but for logs, stack traces, JSON, and code
/// dumps. Stored as metadata plus the raw content so Claude can render it
/// with full provenance and we can keep paste history neatly separated
/// from the user's own message body.
struct PastedTextBlock: Identifiable, Hashable, Codable {
    var id: UUID = UUID()
    var content: String
    var type: String          // PastedTextType raw
    var projectName: String   // e.g. "CoinRequestElite"
    var viewName: String      // e.g. "Console"
    /// Optional web URL the snippet came from — e.g. the API endpoint the
    /// JSON was fetched from, or the docs page a code sample was copied
    /// from. Surfaced in the rendered prompt so Claude has full provenance.
    var sourceURL: String? = nil
    /// Title of the source page when the clipboard included `public.html`
    /// with a `<title>` tag — extra context for evidence / bug repro.
    var sourceTitle: String? = nil
    /// Originating app when detectable from pasteboard UTIs (e.g. "Chromium
    /// browser", "Apple Notes", "Xcode"). Useful for non-web pastes where
    /// `sourceURL` is nil.
    var sourceApp: String? = nil
    /// Wall-clock time at the moment of paste — effectively "captured at"
    /// for forensic / evidence use. NSPasteboard does not expose the actual
    /// time the user pressed ⌘C, so this is the closest signal we have.
    var createdAt: Date = Date()

    var lineCount: Int {
        content.split(whereSeparator: { $0.isNewline }).count
    }

    var byteCount: Int { content.utf8.count }

    var typedLabel: String {
        switch type {
        case PastedTextType.log.rawValue:        return "Log"
        case PastedTextType.json.rawValue:       return "JSON"
        case PastedTextType.stackTrace.rawValue: return "Stack trace"
        case PastedTextType.code.rawValue:       return "Code"
        case PastedTextType.markdown.rawValue:   return "Markdown"
        default:                                 return "Text"
        }
    }

    var tint: Color {
        switch type {
        case PastedTextType.log.rawValue:        return Color(hex: "E0A84B")
        case PastedTextType.json.rawValue:       return Color(hex: "9B7EDE")
        case PastedTextType.stackTrace.rawValue: return Color(hex: "E26B6B")
        case PastedTextType.code.rawValue:       return Color(hex: "6BA3E0")
        case PastedTextType.markdown.rawValue:   return Color(hex: "4FC3B2")
        default:                                 return Color(hex: "8A8278")
        }
    }

    var symbol: String {
        switch type {
        case PastedTextType.log.rawValue:        return "doc.text.magnifyingglass"
        case PastedTextType.json.rawValue:       return "curlybraces"
        case PastedTextType.stackTrace.rawValue: return "exclamationmark.triangle.fill"
        case PastedTextType.code.rawValue:       return "chevron.left.forwardslash.chevron.right"
        case PastedTextType.markdown.rawValue:   return "doc.richtext"
        default:                                 return "text.alignleft"
        }
    }

    /// Where the snippet came from, formatted for display. Prefers the
    /// in-app project/view origin (snippet copied from another ClaudeElite
    /// view), then the source URL's host (web copy), then the source app
    /// heuristic (Notes, Xcode, Slack, …), then "unknown source".
    var originLabel: String {
        var parts: [String] = []
        if !projectName.isEmpty { parts.append(projectName) }
        if !viewName.isEmpty { parts.append(viewName) }
        if !parts.isEmpty { return parts.joined(separator: "/") }
        if let raw = sourceURL,
           let host = URL(string: raw)?.host, !host.isEmpty {
            return host
        }
        if let app = sourceApp, !app.isEmpty { return app }
        return "unknown source"
    }

    /// Short teaser used on the chip — first line or two, trimmed.
    var preview: String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? trimmed
        return String(firstLine.prefix(60))
    }
}

enum PastedTextType: String, CaseIterable {
    case log
    case json
    case stackTrace = "stack_trace"
    case code
    case markdown
    case plain
}

/// Best-effort closing-bracket balancer for JSON pastes that got truncated
/// mid-stream. Walks the text tracking string state and bracket depth, then
/// appends matching closers. Cheap and safe — if the result still doesn't
/// parse, callers fall through to other classifiers.
enum JSONRepair {
    static func tryClose(_ s: String) -> String? {
        var stack: [Character] = []
        var inString = false
        var escape = false
        for ch in s {
            if escape { escape = false; continue }
            if inString {
                if ch == "\\" { escape = true; continue }
                if ch == "\"" { inString = false }
                continue
            }
            switch ch {
            case "\"": inString = true
            case "{": stack.append("}")
            case "[": stack.append("]")
            case "}", "]":
                if let last = stack.last, last == ch { stack.removeLast() }
            default: break
            }
        }
        guard !stack.isEmpty else { return nil }
        var trimmed = s
        // Strip trailing comma so `,` + `}` doesn't fail.
        while let last = trimmed.last, last == "," || last.isWhitespace {
            trimmed.removeLast()
        }
        return trimmed + String(stack.reversed())
    }
}

// MARK: - Clipboard capture

/// Snapshot of evidence-grade metadata pulled from `NSPasteboard` at paste
/// time. NSPasteboard never tells us when ⌘C was actually pressed, so
/// `capturedAt` is the paste-receipt time — close enough for bug repro.
struct ClipboardCapture {
    var sourceURL: String?
    var sourceTitle: String?
    var sourceApp: String?
    var capturedAt: Date

    static func empty() -> ClipboardCapture {
        ClipboardCapture(sourceURL: nil, sourceTitle: nil, sourceApp: nil, capturedAt: Date())
    }

    static func snapshot(from pb: NSPasteboard = .general) -> ClipboardCapture {
        let now = Date()
        let urlCandidates: [NSPasteboard.PasteboardType] = [
            NSPasteboard.PasteboardType("org.chromium.source-url"),
            NSPasteboard.PasteboardType("public.url"),
        ]
        var url: String? = nil
        for t in urlCandidates {
            guard let raw = pb.string(forType: t) else { continue }
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty,
                  let parsed = URL(string: s),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  parsed.host != nil else { continue }
            url = s
            break
        }

        // Pull <title> out of public.html if the originating app shipped
        // rich content. Only matches plain `<title>…</title>` — avoids a
        // full HTML parser dependency.
        var title: String? = nil
        if let html = pb.string(forType: .html), !html.isEmpty {
            let pattern = #"<title[^>]*>([\s\S]*?)</title>"#
            if let r = html.range(of: pattern, options: .regularExpression) {
                let inner = String(html[r])
                if let openEnd = inner.range(of: ">"),
                   let closeStart = inner.range(of: "</title", options: .caseInsensitive) {
                    let raw = String(inner[openEnd.upperBound..<closeStart.lowerBound])
                    let cleaned = raw
                        .replacingOccurrences(of: "&amp;", with: "&")
                        .replacingOccurrences(of: "&lt;", with: "<")
                        .replacingOccurrences(of: "&gt;", with: ">")
                        .replacingOccurrences(of: "&quot;", with: "\"")
                        .replacingOccurrences(of: "&#39;", with: "'")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { title = cleaned }
                }
            }
        }

        let app = detectSourceApp(from: pb.types ?? [])
        return ClipboardCapture(sourceURL: url, sourceTitle: title, sourceApp: app, capturedAt: now)
    }

    /// Heuristic origin detection from pasteboard UTI prefixes — covers the
    /// common cases where there's no URL but the app left a fingerprint.
    private static func detectSourceApp(from types: [NSPasteboard.PasteboardType]) -> String? {
        let raw = types.map(\.rawValue)
        if raw.contains(where: { $0.hasPrefix("org.chromium.") }) { return "Chromium browser" }
        if raw.contains(where: { $0.hasPrefix("com.apple.notes.") }) { return "Apple Notes" }
        if raw.contains(where: { $0.hasPrefix("com.apple.xcode.") }) { return "Xcode" }
        if raw.contains(where: { $0.hasPrefix("com.apple.iWork.") }) { return "iWork" }
        if raw.contains(where: { $0.hasPrefix("com.microsoft.word") }) { return "Microsoft Word" }
        if raw.contains(where: { $0.hasPrefix("com.microsoft.Excel") }) { return "Microsoft Excel" }
        if raw.contains(where: { $0.hasPrefix("com.tinyspeck.slack") }) { return "Slack" }
        if raw.contains(where: { $0.contains("vscode-editor-data") }) { return "VS Code" }
        if raw.contains(where: { $0.hasPrefix("com.figma.") }) { return "Figma" }
        if raw.contains(where: { $0.hasPrefix("com.linear.") }) { return "Linear" }
        if raw.contains(where: { $0.hasPrefix("com.sublimetext.") || $0.contains("sublime-text") }) { return "Sublime Text" }
        return nil
    }
}

// MARK: - Detector

/// Heuristics to classify a freshly-pasted block. Returns `nil` when the
/// paste is too short to promote to an attachment (falls back to inline
/// insertion — short text should still feel like a normal paste).
enum PastedTextDetector {
    /// Minimum line count below which we leave the paste inline.
    static let minLineThreshold: Int = 4
    static let minCharThreshold: Int = 160

    /// If the paste has a bare http(s) URL on its first or last line, peel
    /// it off and return `(remainingBody, url)`. Lets users paste a snippet
    /// together with the API endpoint it came from in one shot.
    static func extractLeadingOrTrailingURL(_ text: String) -> (String, String?) {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        guard lines.count >= 2 else { return (text, nil) }
        func urlOn(_ line: Substring) -> String? {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty,
                  !s.contains(where: { $0.isWhitespace }),
                  let url = URL(string: s),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else { return nil }
            return s
        }
        if let head = urlOn(lines.first!) {
            let rest = lines.dropFirst()
                .map(String.init)
                .joined(separator: "\n")
                .drop(while: { $0.isWhitespace || $0.isNewline })
            return (String(rest), head)
        }
        if let tail = urlOn(lines.last!) {
            let rest = lines.dropLast()
                .map(String.init)
                .joined(separator: "\n")
            let trimmed = rest.reversed().drop(while: { $0.isWhitespace || $0.isNewline })
            return (String(trimmed.reversed()), tail)
        }
        return (text, nil)
    }

    static func classify(_ text: String) -> PastedTextType? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed.split(whereSeparator: { $0.isNewline }).map(String.init)
        if lines.count < minLineThreshold && trimmed.count < minCharThreshold {
            return nil
        }

        // 1. JSON object / array. Handle three shapes:
        //    a) well-formed: brackets balanced and JSONSerialization accepts.
        //    b) truncated: starts like JSON but the user copied a partial
        //       slice (very common for big API responses) — accept based on
        //       structural density of `":` separators.
        //    c) repaired: try appending the missing close brackets and re-parse.
        let looksJsonStart = trimmed.hasPrefix("{\"") || trimmed.hasPrefix("[{")
            || trimmed.hasPrefix("[\"") || trimmed.hasPrefix("{ \"")
            || trimmed.hasPrefix("[ {")
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            if let data = trimmed.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return .json
            }
        }
        if looksJsonStart {
            // Density check — a truncated JSON object has many `":` pairs.
            let kvSeparators = trimmed.components(separatedBy: "\":").count - 1
            if kvSeparators >= 4 { return .json }
            // Try repairing with balanced close brackets.
            if let repaired = JSONRepair.tryClose(trimmed),
               let data = repaired.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return .json
            }
        }

        // 2. Stack trace: multiple frames like "at Foo.bar (…)" or Swift's
        //    "0  Something    0x0000…" patterns, or common JS/Python markers.
        let stackFrames = lines.filter { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            return s.hasPrefix("at ")
                || s.range(of: #"^\s*\d+\s+[\w\.]+\s+0x[0-9a-fA-F]+"#, options: .regularExpression) != nil
                || s.contains("Traceback (most recent call last)")
                || s.contains("File \"") && s.contains("line ")
        }.count
        if stackFrames >= 2 { return .stackTrace }

        // 3. Log: timestamp-prefixed lines. Accept HH:MM:SS, MM/DD, ISO8601,
        //    RFC5424 (Mar 14 12:34:56), or syslog-like "... : message" frames.
        let tsRegex = #"^\s*(\d{2}:\d{2}:\d{2}|\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}|\[\d{4}-\d{2}-\d{2}|\d{2}/\d{2}/\d{4}|\w{3}\s+\d{1,2}\s+\d{2}:\d{2}:\d{2})"#
        let logLines = lines.filter { line in
            line.range(of: tsRegex, options: .regularExpression) != nil
        }.count
        if logLines >= max(3, lines.count / 3) { return .log }

        // 4. Code — heuristic: many lines and a high density of punctuation
        //    like {}();= or leading indentation typical of source.
        let codeLines = lines.filter { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { return false }
            if line.hasPrefix("    ") || line.hasPrefix("\t") { return true }
            if s.contains("{") || s.contains("}") || s.contains(";")
                || s.contains("=>") || s.contains("->") || s.contains("::") {
                return true
            }
            return false
        }.count
        if codeLines >= max(3, lines.count / 2) { return .code }

        // 5. Markdown — headings, bullets, fences.
        let mdLines = lines.filter { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            return s.hasPrefix("# ") || s.hasPrefix("## ") || s.hasPrefix("### ")
                || s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("```")
                || s.hasPrefix("> ")
        }.count
        if mdLines >= 3 { return .markdown }

        // Long prose paste — still useful as attachment (keeps user message clean).
        if trimmed.count >= 400 { return .plain }
        return nil
    }
}

// MARK: - Composer chips row

struct PastedTextChipsRow: View {
    let sessionId: UUID
    @Bindable var store: ComposerStore = ComposerStore.shared

    var body: some View {
        let draft = store.draft(for: sessionId)
        if !draft.pastedTexts.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(draft.pastedTexts) { block in
                        PastedTextChip(sessionId: sessionId, block: block)
                    }
                }
            }
        }
    }
}

struct PastedTextChip: View {
    let sessionId: UUID
    let block: PastedTextBlock
    @Bindable var store = ComposerStore.shared
    @State private var showingInfo = false

    var body: some View {
        Button(action: { showingInfo = true }) {
            HStack(spacing: 6) {
                Image(systemName: block.symbol)
                    .font(.system(size: 11))
                    .foregroundColor(block.tint)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(block.typedLabel)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(block.tint)
                        Text("·")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                        Text("\(block.lineCount) lines")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                    HStack(spacing: 3) {
                        if !block.projectName.isEmpty {
                            Text(block.projectName)
                                .font(.system(size: 9))
                                .foregroundColor(Theme.dimText)
                            if !block.viewName.isEmpty {
                                Text("·")
                                    .font(.system(size: 9))
                                    .foregroundColor(Theme.dimText)
                                Text(block.viewName)
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundColor(Theme.text)
                            }
                        } else if let raw = block.sourceURL,
                                  let host = URL(string: raw)?.host, !host.isEmpty {
                            Image(systemName: "globe")
                                .font(.system(size: 9))
                                .foregroundColor(Theme.dimText)
                            Text(host)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundColor(Theme.text)
                        }
                    }
                }
                Button(action: {
                    store.mutate(sessionId) { $0.pastedTexts.removeAll { $0.id == block.id } }
                }) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        .foregroundColor(Theme.dimText)
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(block.tint.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(block.tint.opacity(0.35), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain)
        .popover(isPresented: $showingInfo) {
            PastedTextInfoPopover(sessionId: sessionId, block: block,
                                  onDismiss: { showingInfo = false })
        }
    }
}

struct PastedTextInfoPopover: View {
    let sessionId: UUID
    let block: PastedTextBlock
    let onDismiss: () -> Void
    @Bindable var store = ComposerStore.shared

    @State private var kind: PastedTextType
    @State private var project: String
    @State private var viewName: String
    @State private var sourceURL: String

    init(sessionId: UUID, block: PastedTextBlock, onDismiss: @escaping () -> Void) {
        self.sessionId = sessionId
        self.block = block
        self.onDismiss = onDismiss
        _kind = State(initialValue: PastedTextType(rawValue: block.type) ?? .plain)
        _project = State(initialValue: block.projectName)
        _viewName = State(initialValue: block.viewName)
        _sourceURL = State(initialValue: block.sourceURL ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: block.symbol)
                    .font(.system(size: 14))
                    .foregroundColor(block.tint)
                Text("Pasted \(block.typedLabel.lowercased())")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()
                Text("\(block.lineCount) lines · \(formatByteCount(block.byteCount))")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }

            // Evidence row — capture timestamp + page title (when known).
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                    Text("Captured \(formatCapturedAt(block.createdAt))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .textSelection(.enabled)
                }
                if let title = block.sourceTitle, !title.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                        Text(title)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.text)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                }
                if let app = block.sourceApp, !app.isEmpty,
                   block.sourceURL == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "app")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                        Text(app)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.text)
                            .textSelection(.enabled)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Type").font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
                Picker("", selection: $kind) {
                    ForEach(PastedTextType.allCases, id: \.rawValue) { t in
                        Text(label(for: t)).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: kind) { _, new in
                    store.mutate(sessionId) {
                        if let idx = $0.pastedTexts.firstIndex(where: { $0.id == block.id }) {
                            $0.pastedTexts[idx].type = new.rawValue
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Source")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                HStack(spacing: 6) {
                    ProjectPickerChip(projectName: $project, tint: block.tint) { new in
                        store.mutate(sessionId) {
                            if let idx = $0.pastedTexts.firstIndex(where: { $0.id == block.id }) {
                                $0.pastedTexts[idx].projectName = new
                            }
                        }
                    }
                    ViewPickerChip(viewName: $viewName, tint: block.tint) { new in
                        store.mutate(sessionId) {
                            if let idx = $0.pastedTexts.firstIndex(where: { $0.id == block.id }) {
                                $0.pastedTexts[idx].viewName = new
                            }
                        }
                    }
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("URL")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                HStack(spacing: 4) {
                    Image(systemName: "globe")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                    NativeTextField(placeholder: "https://api.example.com/… (optional)",
                                    text: $sourceURL, fontSize: 11)
                        .frame(height: 22)
                        .onChange(of: sourceURL) { _, new in
                            let normalized = new.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.mutate(sessionId) {
                                if let idx = $0.pastedTexts.firstIndex(where: { $0.id == block.id }) {
                                    $0.pastedTexts[idx].sourceURL = normalized.isEmpty ? nil : normalized
                                }
                            }
                        }
                    if !sourceURL.isEmpty {
                        Button(action: { sourceURL = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dimText)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
                .background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }

            Divider().overlay(Theme.divider)

            Text("Preview")
                .font(.system(size: 9, weight: .semibold)).foregroundColor(Theme.dimText)
            ScrollView {
                Text(block.content)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(height: 200)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            HStack {
                Button(role: .destructive, action: {
                    store.mutate(sessionId) { $0.pastedTexts.removeAll { $0.id == block.id } }
                    onDismiss()
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "trash").font(.system(size: 10))
                        Text("Remove").font(.system(size: 10, weight: .semibold))
                    }
                }
                Spacer()
                Button("Done", action: onDismiss)
                    .keyboardShortcut(.return)
            }
        }
        .padding(14)
        .frame(width: 460)
        .background(Theme.panelBg)
    }

    private func label(for t: PastedTextType) -> String {
        switch t {
        case .log: return "Log"
        case .json: return "JSON"
        case .stackTrace: return "Stack"
        case .code: return "Code"
        case .markdown: return "MD"
        case .plain: return "Text"
        }
    }

    private func formatByteCount(_ n: Int) -> String {
        if n >= 1_048_576 { return String(format: "%.1f MB", Double(n) / 1_048_576) }
        if n >= 1_024 { return String(format: "%.1f KB", Double(n) / 1_024) }
        return "\(n) B"
    }

    private func formatCapturedAt(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: d)
    }
}

/// Rendering helper — used inside `ComposerDraft.rendered()` to inject the
/// blocks into the user's outgoing message with full provenance so Claude
/// can treat each paste like an explicit source attachment.
enum PastedTextRendering {
    static func render(_ blocks: [PastedTextBlock]) -> String {
        guard !blocks.isEmpty else { return "" }
        var parts: [String] = []
        let stamp: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return f
        }()
        for b in blocks {
            var bits: [String] = [
                "\(b.typedLabel) snippet from \(b.originLabel)",
                "\(b.lineCount) lines",
            ]
            if let title = b.sourceTitle, !title.isEmpty {
                bits.append("\"\(title)\"")
            }
            bits.append("captured \(stamp.string(from: b.createdAt))")
            if let url = b.sourceURL, !url.isEmpty {
                bits.append(url)
            }
            let header = "[" + bits.joined(separator: " · ") + "]"
            let fence = "```"
            parts.append("\(header)\n\(fence)\n\(b.content)\n\(fence)")
        }
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - Project / View pickers

/// Chip-style project picker. Shows the current project as a removable chip
/// with an X, and opens a search popover (over `ProjectStore.shared.projects`)
/// for swapping it. An empty value renders as a dashed "+ project" affordance.
struct ProjectPickerChip: View {
    @Binding var projectName: String
    var tint: Color
    var onChange: (String) -> Void
    @State private var showingPicker = false
    @State private var search = ""
    @Bindable var projectStore = ProjectStore.shared

    var body: some View {
        HStack(spacing: 0) {
            if projectName.isEmpty {
                Button { search = ""; showingPicker = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 10))
                        Text("project")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .overlay(Capsule().strokeBorder(Theme.dimText.opacity(0.4),
                                                    style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                }.buttonStyle(.plain)
            } else {
                HStack(spacing: 5) {
                    Button { search = ""; showingPicker = true } label: {
                        HStack(spacing: 4) {
                            if let p = projectStore.projects.first(where: { $0.name == projectName }) {
                                Circle().fill(Color(hex: p.colorHex)).frame(width: 6, height: 6)
                            } else {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(tint)
                            }
                            Text(projectName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(Theme.text)
                        }
                    }.buttonStyle(.plain)
                    Button {
                        projectName = ""
                        onChange("")
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(Theme.dimText)
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(tint.opacity(0.15))
                .overlay(Capsule().stroke(tint.opacity(0.4), lineWidth: 1))
                .clipShape(Capsule())
            }
        }
        .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
            picker
        }
    }

    @ViewBuilder
    private var picker: some View {
        let q = search.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty
            ? projectStore.projects
            : projectStore.projects.filter { $0.name.localizedCaseInsensitiveContains(q) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "Search projects…", text: $search, fontSize: 11)
                    .frame(height: 22)
            }
            .padding(.horizontal, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(filtered, id: \.id) { p in
                        Button {
                            projectName = p.name
                            onChange(p.name)
                            showingPicker = false
                        } label: {
                            HStack(spacing: 6) {
                                Circle().fill(Color(hex: p.colorHex)).frame(width: 6, height: 6)
                                Text(p.name)
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.text)
                                Spacer()
                                if projectName == p.name {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(Theme.dimText)
                                }
                            }
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if !q.isEmpty && !filtered.contains(where: { $0.name.caseInsensitiveCompare(q) == .orderedSame }) {
                        Button {
                            projectName = q
                            onChange(q)
                            showingPicker = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundColor(tint)
                                Text("Use \"\(q)\"")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.text)
                                Spacer()
                            }
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(8)
        .frame(width: 240)
        .background(Theme.panelBg)
    }
}

/// Free-form chip for the in-app "view" the snippet came from (Console,
/// Spotify Widget, Inspector tab, etc). Same chip shape as the project
/// picker; the dropdown autocompletes from view names already used in
/// other drafts.
struct ViewPickerChip: View {
    @Binding var viewName: String
    var tint: Color
    var onChange: (String) -> Void
    @State private var showingPicker = false
    @State private var draft = ""
    @Bindable var store = ComposerStore.shared

    /// Recently used view names across all drafts/queues, deduped, freshest first.
    private var recents: [String] {
        var seen = Set<String>()
        var out: [String] = []
        let blocks: [PastedTextBlock] = store.drafts.values.flatMap { $0.pastedTexts }
            + store.queues.values.flatMap { $0 }.flatMap { $0.pastedTexts }
        for b in blocks.sorted(by: { $0.createdAt > $1.createdAt }) {
            let name = b.viewName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !seen.contains(name.lowercased()) else { continue }
            seen.insert(name.lowercased())
            out.append(name)
        }
        return out
    }

    var body: some View {
        HStack(spacing: 0) {
            if viewName.isEmpty {
                Button { draft = ""; showingPicker = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 10))
                        Text("view")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .overlay(Capsule().strokeBorder(Theme.dimText.opacity(0.4),
                                                    style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                }.buttonStyle(.plain)
            } else {
                HStack(spacing: 5) {
                    Button { draft = viewName; showingPicker = true } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 9))
                                .foregroundColor(tint)
                            Text(viewName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(Theme.text)
                        }
                    }.buttonStyle(.plain)
                    Button {
                        viewName = ""
                        onChange("")
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(Theme.dimText)
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(tint.opacity(0.15))
                .overlay(Capsule().stroke(tint.opacity(0.4), lineWidth: 1))
                .clipShape(Capsule())
            }
        }
        .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
            picker
        }
    }

    @ViewBuilder
    private var picker: some View {
        let q = draft.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty
            ? recents
            : recents.filter { $0.localizedCaseInsensitiveContains(q) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "View name (Console, Inspector, …)",
                                text: $draft, onSubmit: {
                                    let v = q
                                    guard !v.isEmpty else { return }
                                    viewName = v
                                    onChange(v)
                                    showingPicker = false
                                }, fontSize: 11)
                    .frame(height: 22)
            }
            .padding(.horizontal, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(filtered, id: \.self) { name in
                        Button {
                            viewName = name
                            onChange(name)
                            showingPicker = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 9))
                                    .foregroundColor(Theme.dimText)
                                Text(name)
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.text)
                                Spacer()
                                if viewName == name {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(Theme.dimText)
                                }
                            }
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if !q.isEmpty && !filtered.contains(where: { $0.caseInsensitiveCompare(q) == .orderedSame }) {
                        Button {
                            viewName = q
                            onChange(q)
                            showingPicker = false
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundColor(tint)
                                Text("Use \"\(q)\"")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.text)
                                Spacer()
                            }
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if filtered.isEmpty && q.isEmpty {
                        Text("No recent views — type a name above and press return.")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                            .padding(.horizontal, 6).padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(8)
        .frame(width: 240)
        .background(Theme.panelBg)
    }
}
