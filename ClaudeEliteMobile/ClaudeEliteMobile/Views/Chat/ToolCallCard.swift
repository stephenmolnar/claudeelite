import SwiftUI
import Foundation

// MARK: - ToolCallCard
//
// A collapsible card that renders a single "toolUse" chat message — a visual
// twin of the macOS app's tool cards. Each tool gets its own icon, one-line
// summary, and a rich expanded detail view (diffs, code blocks, todo lists…).

struct ToolCallCard: View {
    let message: ChatMessage

    @State private var expanded = false

    private var toolName: String { message.toolName ?? "Tool" }
    private var parsed: [String: Any]? { ToolInput.parse(message.toolInput) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if expanded {
                Divider()
                    .overlay(Theme.toolCardBorder)
                detail
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.toolCard)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Theme.toolCardBorder, lineWidth: 1)
        )
    }

    // MARK: Header

    private var header: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                expanded.toggle()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon(for: toolName))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.accent)
                    .frame(width: 18)

                Text(toolName)
                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                    .foregroundColor(Theme.accent)
                    .fixedSize()

                Text(summary)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if message.isError == true {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.danger)
                }

                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.textMuted)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        switch toolName {
        case "Edit":
            editDetail
        case "MultiEdit":
            multiEditDetail
        case "Write", "NotebookEdit":
            writeDetail
        case "Bash":
            bashDetail
        case "TodoWrite":
            todoDetail
        default:
            fallbackDetail
        }
    }

    @ViewBuilder
    private var editDetail: some View {
        if let p = parsed {
            let path = ToolInput.string(p["file_path"])
            VStack(alignment: .leading, spacing: 6) {
                if let path { filePathCaption(path) }
                DiffView(
                    oldText: ToolInput.string(p["old_string"]) ?? "",
                    newText: ToolInput.string(p["new_string"]) ?? "",
                    language: ext(from: path)
                )
            }
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var multiEditDetail: some View {
        if let p = parsed {
            let path = ToolInput.string(p["file_path"])
            let edits = (p["edits"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
            VStack(alignment: .leading, spacing: 8) {
                if let path { filePathCaption(path) }
                if edits.isEmpty {
                    Text("no edits")
                        .font(.caption)
                        .foregroundColor(Theme.textMuted)
                } else {
                    ForEach(Array(edits.enumerated()), id: \.offset) { _, e in
                        DiffView(
                            oldText: ToolInput.string(e["old_string"]) ?? "",
                            newText: ToolInput.string(e["new_string"]) ?? "",
                            language: ext(from: path)
                        )
                    }
                }
            }
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var writeDetail: some View {
        if let p = parsed {
            let path = ToolInput.string(p["file_path"]) ?? ToolInput.string(p["notebook_path"])
            let content = ToolInput.string(p["content"])
                ?? ToolInput.string(p["new_source"])
                ?? ToolInput.string(p["new_string"])
                ?? ""
            VStack(alignment: .leading, spacing: 6) {
                if let path { filePathCaption(path) }
                DiffView(oldText: "", newText: content, language: ext(from: path))
            }
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var bashDetail: some View {
        if let p = parsed {
            let command = ToolInput.string(p["command"]) ?? ""
            let desc = ToolInput.string(p["description"])
            VStack(alignment: .leading, spacing: 6) {
                if let desc, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundColor(Theme.textMuted)
                }
                CodeBlock(code: command, language: "bash")
            }
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var todoDetail: some View {
        if let p = parsed,
           let todos = (p["todos"] as? [Any])?.compactMap({ $0 as? [String: Any] }),
           !todos.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(todos.enumerated()), id: \.offset) { _, t in
                    let status = ToolInput.string(t["status"]) ?? "pending"
                    let content = ToolInput.string(t["content"])
                        ?? ToolInput.string(t["activeForm"])
                        ?? ""
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: todoGlyph(status).0)
                            .font(.system(size: 12))
                            .foregroundColor(todoGlyph(status).1)
                            .frame(width: 16)
                        Text(content)
                            .font(.system(.footnote, design: .default))
                            .foregroundColor(Theme.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var fallbackDetail: some View {
        if let pretty = ToolInput.prettyJSON(message.toolInput) {
            CodeBlock(code: pretty, language: "json")
        } else {
            rawFallback
        }
    }

    @ViewBuilder
    private var rawFallback: some View {
        let raw = message.text.isEmpty ? "no input" : message.text
        CodeBlock(code: raw, language: nil)
    }

    private func filePathCaption(_ path: String) -> some View {
        Text(path)
            .font(.system(.caption2, design: .monospaced))
            .foregroundColor(Theme.textMuted)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func todoGlyph(_ status: String) -> (String, Color) {
        switch status {
        case "completed":   return ("checkmark.circle.fill", Theme.ok)
        case "in_progress": return ("circle.dotted", Theme.warn)
        default:            return ("circle", Theme.textMuted)
        }
    }

    // MARK: Summary

    private var summary: String {
        guard let p = parsed else {
            if let raw = message.toolInput, !raw.isEmpty {
                return String(raw.prefix(80))
            }
            return ""
        }
        switch toolName {
        case "Bash":
            let cmd = ToolInput.string(p["command"]) ?? ""
            return cmd.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? cmd
        case "Read", "Write", "Edit", "MultiEdit", "NotebookEdit":
            let path = ToolInput.string(p["file_path"])
                ?? ToolInput.string(p["notebook_path"])
                ?? ""
            return shortenPath(path)
        case "Grep", "Glob":
            return ToolInput.string(p["pattern"]) ?? ""
        case "WebFetch", "WebSearch":
            return ToolInput.string(p["url"]) ?? ToolInput.string(p["query"]) ?? ""
        case "TodoWrite":
            let count = (p["todos"] as? [Any])?.count ?? 0
            return "\(count) todo\(count == 1 ? "" : "s")"
        case "Task", "Agent":
            return ToolInput.string(p["description"])
                ?? ToolInput.string(p["subagent_type"])
                ?? ""
        default:
            if let raw = message.toolInput, !raw.isEmpty {
                return String(raw.prefix(80))
            }
            return ""
        }
    }

    // MARK: Path & language helpers

    private func shortenPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 2 else { return path }
        return "…/" + parts.suffix(2).joined(separator: "/")
    }

    private func ext(from path: String?) -> String? {
        guard let path, let dot = path.lastIndex(of: ".") else { return nil }
        let raw = String(path[path.index(after: dot)...]).lowercased()
        guard !raw.isEmpty, !raw.contains("/") else { return nil }
        let map: [String: String] = [
            "swift": "swift", "js": "javascript", "jsx": "javascript",
            "ts": "typescript", "tsx": "typescript", "py": "python",
            "go": "go", "rs": "rust", "json": "json", "sh": "bash",
            "bash": "bash", "rb": "ruby", "java": "java", "c": "c",
            "h": "c", "cpp": "cpp", "cc": "cpp", "cs": "csharp",
            "html": "html", "css": "css", "md": "markdown", "yml": "yaml",
            "yaml": "yaml", "toml": "toml", "sql": "sql", "kt": "kotlin",
            "php": "php"
        ]
        return map[raw] ?? raw
    }

    private func icon(for tool: String) -> String {
        switch tool {
        case "Read":                     return "doc.text"
        case "Write":                    return "square.and.pencil"
        case "Edit", "MultiEdit":        return "pencil"
        case "Bash":                     return "terminal"
        case "Grep":                     return "magnifyingglass"
        case "Glob":                     return "doc.on.doc"
        case "WebFetch":                 return "globe"
        case "WebSearch":                return "safari"
        case "Task", "Agent":            return "person.2"
        case "TodoWrite":                return "checklist"
        case "NotebookEdit":             return "book"
        case "Skill":                    return "sparkles"
        default:                         return "wrench.and.screwdriver"
        }
    }
}

// MARK: - JSON parsing layer

private enum ToolInput {

    /// Parse a (possibly nil / truncated) JSON string into a dictionary.
    /// Never throws; returns nil on any failure.
    static func parse(_ raw: String?) -> [String: Any]? {
        guard let obj = parseAny(raw) else { return nil }
        return obj as? [String: Any]
    }

    static func parseAny(_ raw: String?) -> Any? {
        guard var s = raw else { return nil }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        if let data = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return obj
        }

        // Possibly truncated (trailing "…"): try to repair by trimming to the
        // last balanced closing brace/bracket.
        if let repaired = repairTruncated(s),
           let data = repaired.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return obj
        }
        return nil
    }

    /// Attempt to close an object/array that got cut off by truncation.
    private static func repairTruncated(_ input: String) -> String? {
        var s = input
        while let last = s.last, last == "…" || last == "\u{2026}" || last == "," || last == " " || last == "\n" {
            s.removeLast()
        }
        guard let first = s.first, first == "{" || first == "[" else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var lastBalancedIndex: String.Index? = nil
        var stack: [Character] = []

        var idx = s.startIndex
        while idx < s.endIndex {
            let c = s[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
            } else {
                switch c {
                case "\"":
                    inString = true
                case "{", "[":
                    stack.append(c)
                    depth += 1
                case "}", "]":
                    if depth > 0 {
                        stack.removeLast()
                        depth -= 1
                        if depth == 0 { lastBalancedIndex = idx }
                    }
                default:
                    break
                }
            }
            idx = s.index(after: idx)
        }

        if let bal = lastBalancedIndex {
            return String(s[s.startIndex...bal])
        }

        // Not balanced — synthesize closers for the open frames.
        var out = s
        if inString { out.append("\"") }
        // Drop a dangling trailing key/colon/comma before closing.
        while let last = out.last, last == "," || last == ":" || last == " " || last == "\n" {
            out.removeLast()
        }
        for opener in stack.reversed() {
            out.append(opener == "{" ? "}" : "]")
        }
        return out
    }

    /// Coerce a JSON value to a String (handles String, Number, Bool).
    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String:
            return s
        case let b as Bool:
            return b ? "true" : "false"
        case let n as NSNumber:
            return n.stringValue
        default:
            return nil
        }
    }

    /// Pretty-print the raw tool input JSON, or nil if unparseable.
    static func prettyJSON(_ raw: String?) -> String? {
        guard let obj = parseAny(raw) else { return nil }
        guard JSONSerialization.isValidJSONObject(obj) else {
            return string(obj)
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: obj,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
