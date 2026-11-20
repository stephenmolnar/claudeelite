import SwiftUI
import AppKit

// MARK: - Markdown export

enum SessionMarkdown {
    /// Render a session's chat log as a clean markdown document.
    @MainActor
    static func render(session: ClaudeSession, title: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        var out = "# \(title)\n\n"
        out += "_Exported \(f.string(from: Date())) · \(session.events.count) events_\n\n"

        for e in session.events {
            let ts = f.string(from: e.timestamp)
            switch e.kind {
            case .userMessage:
                out += "\n## 🧑 User · \(ts)\n\n"
                out += e.text.replacingOccurrences(of: "\n", with: "\n") + "\n"
            case .assistantText:
                out += "\n## 🤖 Claude · \(ts)\n\n"
                out += e.text + "\n"
            case .assistantThinking:
                out += "\n> _thinking · \(ts)_\n>\n"
                for line in e.text.split(separator: "\n") { out += "> \(line)\n" }
            case .toolUse:
                out += "\n### 🛠 \(e.toolName ?? "tool") · \(ts)\n"
                let input = e.toolInput ?? ""
                if let data = input.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let path = obj["file_path"] as? String { out += "**file:** `\(path)`\n\n" }
                    if let cmd = obj["command"] as? String { out += "```bash\n\(cmd)\n```\n" }
                    if let old = obj["old_string"] as? String, let new = obj["new_string"] as? String {
                        out += "```diff\n"
                        for line in old.split(separator: "\n", omittingEmptySubsequences: false) { out += "- \(line)\n" }
                        for line in new.split(separator: "\n", omittingEmptySubsequences: false) { out += "+ \(line)\n" }
                        out += "```\n"
                    } else if let content = obj["content"] as? String {
                        out += "```\n\(content)\n```\n"
                    }
                } else {
                    out += "```json\n\(input)\n```\n"
                }
            case .toolResult:
                let trimmed = e.text.count > 2000 ? String(e.text.prefix(2000)) + "\n…\n" : e.text
                out += "\n<details><summary>\(e.isError ? "⚠️ error" : "↳ result")</summary>\n\n```\n\(trimmed)\n```\n\n</details>\n"
            case .systemInit:
                out += "\n> 🟢 \(e.text) · \(ts)\n"
            case .rateLimit:
                out += "\n> 🟡 \(e.text) · \(ts)\n"
            case .turnResult:
                out += "\n_turn cost: \(e.text)_\n"
            case .error:
                out += "\n> ❌ \(e.text)\n"
            case .guestText:
                let label = GuestModelCatalog.model(forKey: e.model ?? "")?.displayName
                    ?? "Guest agent"
                out += "\n## 🎤 \(label) (guest) · \(ts)\n\n"
                out += e.text + "\n"
            }
        }
        return out
    }

    /// Copy the rendered markdown to the pasteboard.
    @MainActor
    static func copy(_ session: ClaudeSession, title: String) {
        let md = render(session: session, title: title)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(md, forType: .string)
    }
}

// MARK: - File-change timeline

struct FileChange: Identifiable {
    let id: UUID
    let path: String
    let toolName: String
    let timestamp: Date
    let eventId: UUID
}

enum FileTimeline {
    /// Scan a session for every Edit/Write/MultiEdit/NotebookEdit tool call
    /// and extract a flat list of {path, when, eventId} entries.
    static func scan(_ events: [ChatEvent]) -> [FileChange] {
        var out: [FileChange] = []
        for e in events where e.kind == .toolUse {
            guard let name = e.toolName,
                  ["Edit","Write","MultiEdit","NotebookEdit"].contains(name),
                  let input = e.toolInput,
                  let data = input.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let p = obj["file_path"] as? String {
                out.append(FileChange(id: UUID(), path: p, toolName: name,
                                      timestamp: e.timestamp, eventId: e.id))
            } else if let p = obj["notebook_path"] as? String {
                out.append(FileChange(id: UUID(), path: p, toolName: name,
                                      timestamp: e.timestamp, eventId: e.id))
            }
        }
        return out
    }
}

struct FileTimelinePopover: View {
    @Bindable var session: ClaudeSession
    let onJump: (UUID) -> Void

    private var grouped: [(path: String, changes: [FileChange])] {
        let all = FileTimeline.scan(session.events)
        let dict = Dictionary(grouping: all) { $0.path }
        return dict
            .map { (path: $0.key, changes: $0.value.sorted { $0.timestamp > $1.timestamp }) }
            .sorted { $0.changes.first!.timestamp > $1.changes.first!.timestamp }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.below.ecg")
                    .foregroundColor(Theme.claudeOrange)
                Text("File changes this session")
                    .font(.system(size: 12, weight: .bold))
                Spacer()
                Text("\(grouped.count) files")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 12).padding(.top, 10)

            Divider().overlay(Theme.divider)

            if grouped.isEmpty {
                Text("No files touched yet.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(grouped, id: \.path) { group in
                            FileGroupRow(group: group, onJump: onJump)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 340)
            }
        }
        .frame(width: 420)
        .background(Theme.panelBg)
    }
}

private struct FileGroupRow: View {
    let group: (path: String, changes: [FileChange])
    let onJump: (UUID) -> Void
    @State private var expanded = false

    private var filename: String { (group.path as NSString).lastPathComponent }
    private var folder: String { (group.path as NSString).deletingLastPathComponent }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { withAnimation { expanded.toggle() } }) {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9))
                        .foregroundColor(Theme.dimText)
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.claudeOrange)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(filename)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(Theme.text)
                            .lineLimit(1).truncationMode(.middle)
                        Text(folder)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Text("×\(group.changes.count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 6).padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(group.changes) { change in
                    Button {
                        onJump(change.eventId)
                    } label: {
                        HStack(spacing: 6) {
                            Text("→")
                                .font(.system(size: 9))
                                .foregroundColor(Theme.dimText.opacity(0.7))
                            Text(change.toolName)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.claudeOrange)
                            Text(shortStamp(change.timestamp))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(Theme.dimText)
                            Spacer()
                        }
                        .padding(.horizontal, 22).padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .help("Jump to this tool call")
                }
            }
        }
    }

    private func shortStamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: d)
    }
}

// MARK: - Jump to bookmark (⌘J popover)

struct JumpToBookmarkPopover: View {
    @Bindable var session: ClaudeSession
    @Bindable var bookmarks = BookmarksStore.shared
    let onJump: (UUID) -> Void

    private var bookmarked: [ChatEvent] {
        session.events.filter { bookmarks.isBookmarked($0.id) }
            .sorted { $0.timestamp > $1.timestamp }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill")
                    .foregroundColor(Color(hex: "FFC857"))
                Text("Starred in this session")
                    .font(.system(size: 12, weight: .bold))
                Spacer()
                Text("⌘J · esc to close")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 12).padding(.top, 10)

            Divider().overlay(Theme.divider)

            if bookmarked.isEmpty {
                Text("No stars yet. Hover any message and pick ⭐ from the shelf.")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(bookmarked) { ev in
                            Button {
                                onJump(ev.id)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: ev.kind == .userMessage ? "person.circle.fill" : "sparkle")
                                        .font(.system(size: 13))
                                        .foregroundColor(ev.kind == .userMessage ? Color(hex: "4A90E2") : Theme.claudeOrange)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(shortStamp(ev.timestamp))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundColor(Theme.dimText)
                                        Text(ev.text)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(Theme.text)
                                            .lineLimit(3)
                                            .truncationMode(.tail)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(Theme.cardBg)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 440)
        .background(Theme.panelBg)
    }

    private func shortStamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d · h:mm a"
        return f.string(from: d)
    }
}
