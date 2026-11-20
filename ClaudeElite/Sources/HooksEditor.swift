import SwiftUI
import AppKit

/// Every Claude Code hook event that settings.json accepts. This is the
/// canonical list — showing all of them lets a user build a full automation
/// surface from the UI.
enum HookEvent: String, CaseIterable, Identifiable {
    case SessionStart, SessionEnd, UserPromptSubmit, Stop, SubagentStop
    case PreToolUse, PostToolUse
    case Notification, PreCompact, PostCompact
    case Error
    var id: String { rawValue }
    var description: String {
        switch self {
        case .SessionStart: return "Fires once when a session begins"
        case .SessionEnd: return "Fires once when a session ends"
        case .UserPromptSubmit: return "Fires on each user prompt submit — can block/modify"
        case .Stop: return "Fires when the assistant finishes a turn"
        case .SubagentStop: return "Fires when a subagent finishes"
        case .PreToolUse: return "Fires before each tool call — can deny"
        case .PostToolUse: return "Fires after each tool call — has access to result"
        case .Notification: return "Fires for system notifications (rate limits, errors, …)"
        case .PreCompact: return "Fires before automatic compaction"
        case .PostCompact: return "Fires after automatic compaction"
        case .Error: return "Fires when the CLI encounters an error"
        }
    }
    var icon: String {
        switch self {
        case .SessionStart: return "bolt.horizontal"
        case .SessionEnd: return "bolt.slash"
        case .UserPromptSubmit: return "paperplane"
        case .Stop: return "stop.circle"
        case .SubagentStop: return "person.2"
        case .PreToolUse: return "arrow.up.right.circle"
        case .PostToolUse: return "arrow.down.right.circle"
        case .Notification: return "bell"
        case .PreCompact: return "arrow.down.left.and.arrow.up.right.circle"
        case .PostCompact: return "arrow.up.right.and.arrow.down.left.circle"
        case .Error: return "exclamationmark.triangle"
        }
    }
}

/// Matcher+command combo for a single hook entry.
struct HookEntry: Identifiable, Equatable {
    let id = UUID()
    var matcher: String      // regex for tool name (PreToolUse/PostToolUse) — otherwise ""
    var command: String      // bash command / script path
}

@MainActor
@Observable final class HooksStore {
    static let shared = HooksStore()

    var entries: [HookEvent: [HookEntry]] = [:]

    private let path: String = {
        DemoMode.claudeHome("settings.json")
    }()

    init() { load() }

    func load() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { entries = [:]; return }
        var result: [HookEvent: [HookEntry]] = [:]
        if let hooks = obj["hooks"] as? [String: Any] {
            for ev in HookEvent.allCases {
                if let arr = hooks[ev.rawValue] as? [[String: Any]] {
                    result[ev] = arr.compactMap { h in
                        let matcher = h["matcher"] as? String ?? ""
                        // Each can have a `hooks` array of { type, command }
                        if let nested = h["hooks"] as? [[String: Any]],
                           let first = nested.first,
                           let cmd = first["command"] as? String {
                            return HookEntry(matcher: matcher, command: cmd)
                        }
                        if let cmd = h["command"] as? String {
                            return HookEntry(matcher: matcher, command: cmd)
                        }
                        return nil
                    }
                }
            }
        }
        entries = result
    }

    func save() {
        var hooksDict: [String: [[String: Any]]] = [:]
        for (ev, arr) in entries where !arr.isEmpty {
            hooksDict[ev.rawValue] = arr.map { entry in
                var h: [String: Any] = [:]
                if !entry.matcher.isEmpty { h["matcher"] = entry.matcher }
                h["hooks"] = [["type": "command", "command": entry.command]]
                return h
            }
        }
        var top: [String: Any] =
            (try? JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: path)))) as? [String: Any] ?? [:]
        top["hooks"] = hooksDict
        let data = try? JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted])
        try? data?.write(to: URL(fileURLWithPath: path))
    }

    func add(to ev: HookEvent) {
        entries[ev, default: []].append(HookEntry(matcher: "", command: "echo hello"))
    }
    func remove(_ ev: HookEvent, _ id: UUID) {
        entries[ev]?.removeAll { $0.id == id }
    }
}

struct HooksPanel: View {
    @Bindable var store = HooksStore.shared
    @State private var expandedEvents: Set<HookEvent> = []
    @State private var testingHook: UUID?
    @State private var testOutput: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "link").foregroundColor(Theme.claudeOrange)
                Text("Hooks").font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                Text("~/.claude/settings.json").font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                Button { store.load() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }.buttonStyle(.plain)
                Button {
                    store.save()
                } label: {
                    Text("Save").padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.claudeOrange)
                        .foregroundColor(.white)
                        .font(.system(size: 10, weight: .semibold))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(HookEvent.allCases) { ev in
                        HookEventCard(
                            event: ev,
                            entries: Binding(
                                get: { store.entries[ev] ?? [] },
                                set: { store.entries[ev] = $0 }
                            ),
                            expanded: expandedEvents.contains(ev),
                            onToggle: {
                                if expandedEvents.contains(ev) { expandedEvents.remove(ev) }
                                else { expandedEvents.insert(ev) }
                            },
                            onAdd: { store.add(to: ev) },
                            onTest: { id, command in
                                testingHook = id
                                Task { await runTest(command: command) }
                            }
                        )
                    }
                }.padding(6)
            }

            if !testOutput.isEmpty {
                Divider().overlay(Theme.divider)
                ScrollView {
                    Text(testOutput).font(Font2.mono11)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .background(Theme.surfaceBg)
            }
        }
        .background(Theme.bg)
    }

    private func runTest(command: String) async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        let out = Pipe(); let err = Pipe()
        p.standardOutput = out; p.standardError = err
        do {
            try p.run()
            p.waitUntilExit()
            let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            testOutput = "$ \(command)\n\(o)\(e.isEmpty ? "" : "\n[stderr]\n\(e)")\n[exit \(p.terminationStatus)]"
        } catch {
            testOutput = "failed to run: \(error)"
        }
    }
}

struct HookEventCard: View {
    let event: HookEvent
    @Binding var entries: [HookEntry]
    let expanded: Bool
    let onToggle: () -> Void
    let onAdd: () -> Void
    let onTest: (UUID, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: event.icon).foregroundColor(Theme.claudeOrange).frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(event.rawValue)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.text)
                            if !entries.isEmpty {
                                Text("\(entries.count)")
                                    .font(.system(size: 9, weight: .bold))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Theme.claudeOrange.opacity(0.3))
                                    .foregroundColor(Theme.claudeOrange)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                        Text(event.description).font(.system(size: 9)).foregroundColor(Theme.dimText)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9)).foregroundColor(Theme.dimText)
                }
                .padding(8)
            }.buttonStyle(.plain)
            .background(Theme.surfaceBg)

            if expanded {
                Divider().overlay(Theme.divider)
                VStack(spacing: 4) {
                    ForEach($entries) { $entry in
                        HStack(spacing: 4) {
                            if event == .PreToolUse || event == .PostToolUse {
                                NativeTextField(placeholder: "matcher regex (e.g. Bash.*)",
                                                text: $entry.matcher, monospaced: true)
                                    .frame(width: 120, height: 22)
                                    .padding(.horizontal, 4)
                                    .background(Theme.cardBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                            NativeTextField(placeholder: "shell command",
                                            text: $entry.command, monospaced: true)
                                .frame(height: 22).padding(.horizontal, 4)
                                .background(Theme.cardBg)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                            Button { onTest(entry.id, entry.command) } label: {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 11)).foregroundColor(Theme.info)
                            }.buttonStyle(.plain).help("Test run")
                            Button {
                                entries.removeAll { $0.id == entry.id }
                            } label: {
                                Image(systemName: "minus.circle").foregroundColor(Theme.error)
                            }.buttonStyle(.plain)
                        }
                    }
                    Button(action: onAdd) {
                        HStack(spacing: 3) {
                            Image(systemName: "plus.circle")
                            Text("Add hook")
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                    }.buttonStyle(.plain)
                }
                .padding(8)
                .background(Theme.bg)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
