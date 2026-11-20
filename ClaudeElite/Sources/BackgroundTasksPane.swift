import SwiftUI
import AppKit

// MARK: - Background tasks pane
//
// The full-window view of every background task across every session, sorted so
// the things that owe you an answer are always on top. Clicking a task chip in
// a thread deep-links here (Notification.Name.openBackgroundTask) with that task
// selected, which is the whole reason this pane exists: a 340pt popover has
// nowhere to put a command, a log tail, and an audit trail.

struct BackgroundTasksPane: View {
    @State private var store = BackgroundTaskStore.shared
    @State private var warden = BackgroundTaskWarden.shared
    @State private var selection: String?
    @State private var filter: Filter = .all
    @State private var now = Date()

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", attention = "Needs attention", live = "Live", done = "Finished"
        var id: String { rawValue }
    }

    var body: some View {
        HSplitView {
            listColumn
                .frame(minWidth: 320, idealWidth: 380, maxWidth: 520)
            detailColumn
                .frame(minWidth: 420, maxWidth: .infinity)
        }
        .background(Theme.bg)
        .onReceive(ticker) { now = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .openBackgroundTask)) { note in
            if let id = note.userInfo?["taskId"] as? String {
                selection = id
                filter = .all
            }
        }
        .onAppear { if selection == nil { selection = ranked.first?.id } }
    }

    // MARK: Ranking
    //
    // Worst-first, always. Overdue beats wedged beats running beats finished,
    // and within a bucket the oldest is the most likely to be forgotten.
    private var ranked: [BGTask] {
        func rank(_ t: BGTask) -> Int {
            if t.isOverdue { return 0 }
            if t.isWedged(idleAfter: 900) { return 1 }
            if !t.state.isTerminal { return 2 }
            switch t.state {
            case .failed, .timedOut: return 3
            case .orphaned: return 4
            default: return 5
            }
        }
        return store.tasks
            .filter(matches)
            .sorted { a, b in
                let (ra, rb) = (rank(a), rank(b))
                if ra != rb { return ra < rb }
                return a.startedAt < b.startedAt
            }
    }

    private func matches(_ t: BGTask) -> Bool {
        switch filter {
        case .all: return true
        case .attention: return t.isOverdue || t.isWedged(idleAfter: 900)
            || t.state == .failed || t.state == .orphaned || t.state == .timedOut || t.state == .unknown
        case .live: return !t.state.isTerminal
        case .done: return t.state.isTerminal
        }
    }

    // MARK: List

    private var listColumn: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            if !warden.invariantViolations.isEmpty { invariantBanner }
            if ranked.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.seal").font(.system(size: 26)).foregroundColor(.green.opacity(0.7))
                    Text("Nothing outstanding.").font(.system(size: 12)).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(ranked) { task in
                            BGPaneRow(task: task, now: now, selected: selection == task.id)
                                .contentShape(Rectangle())
                                .onTapGesture { selection = task.id }
                            Divider().opacity(0.35)
                        }
                    }
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.needle").foregroundColor(Theme.claudeOrange)
                Text("Background tasks").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    BackgroundTaskWarden.shared.tick()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .help("Reconcile every task against the live OS process now")
                pushPrefsMenu
            }
            HStack(spacing: 10) {
                stat("\(store.liveTasks.count)", "live", store.liveTasks.isEmpty ? .secondary : Theme.claudeOrange)
                stat("\(store.overdueTasks.count)", "overdue", store.overdueTasks.isEmpty ? .secondary : .red)
                stat("\(store.tasks.filter { $0.state == .orphaned || $0.state == .unknown }.count)",
                     "unproven", .secondary)
            }
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private func stat(_ value: String, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Text(value).font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundColor(color)
            Text(label).font(.system(size: 10)).foregroundColor(.secondary)
        }
    }

    private var pushPrefsMenu: some View {
        Menu {
            Toggle("Push on start", isOn: pref("bgPush.started", true))
            Toggle("Push on success", isOn: pref("bgPush.succeeded", true))
            Toggle("Push on failure", isOn: pref("bgPush.failed", true))
            Toggle("Push when overdue", isOn: pref("bgPush.overdue", true))
            Toggle("Push when killed", isOn: pref("bgPush.killed", true))
        } label: {
            Image(systemName: "bell.badge").font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Which background-task events push to your phone")
    }

    private func pref(_ key: String, _ def: Bool) -> Binding<Bool> {
        Binding(
            get: { UserDefaults.standard.object(forKey: key) as? Bool ?? def },
            set: { UserDefaults.standard.set($0, forKey: key) })
    }

    private var invariantBanner: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("Warden invariant violated", systemImage: "exclamationmark.octagon.fill")
                .font(.system(size: 11, weight: .semibold)).foregroundColor(.red)
            ForEach(warden.invariantViolations, id: \.self) { v in
                Text(v).font(.system(size: 10)).foregroundColor(.secondary)
            }
            Text("An overdue task went un-escalated — the follow-up path itself is broken.")
                .font(.system(size: 9)).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.red.opacity(0.12))
    }

    // MARK: Detail

    @ViewBuilder private var detailColumn: some View {
        if let id = selection, let task = store.task(id: id) {
            BGTaskDetail(task: task, now: now)
                .id(id)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "sidebar.right").font(.system(size: 24)).foregroundColor(.secondary.opacity(0.5))
                Text("Select a task").font(.system(size: 12)).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Row

private struct BGPaneRow: View {
    let task: BGTask
    let now: Date
    let selected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            BGStateIcon(state: task.state, overdue: task.isOverdue)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                Text(task.detail.isEmpty ? "—" : task.detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    Tag(task.kind.uppercased(), .secondary)
                    Tag(BackgroundTaskWarden.relative(task.startedAt), .secondary)
                    if task.isOverdue { Tag("OVERDUE", .red) }
                    else if task.isWedged(idleAfter: 900) { Tag("NO OUTPUT", Theme.claudeOrange) }
                    if task.nagCount > 0 { Tag("NAG \(task.nagCount)/3", Theme.claudeOrange) }
                    if task.ackedAt != nil { Tag("ACKED", .green) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(selected ? Theme.claudeOrange.opacity(0.13) : Color.clear)
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Theme.claudeOrange).frame(width: 2) }
        }
    }
}

private struct Tag: View {
    let text: String
    let color: Color
    init(_ text: String, _ color: Color) { self.text = text; self.color = color }
    var body: some View {
        Text(text)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(color.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

struct BGStateIcon: View {
    let state: TaskState
    var overdue: Bool = false

    var body: some View {
        switch state {
        case .running:
            if overdue {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.system(size: 11)).foregroundColor(.red)
            } else {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
        case .queued:    icon("clock", .secondary)
        case .succeeded: icon("checkmark.circle.fill", .green)
        case .failed:    icon("exclamationmark.triangle.fill", .red)
        case .cancelled: icon("slash.circle", .secondary)
        case .orphaned:  icon("questionmark.circle.fill", Theme.claudeOrange)
        case .timedOut:  icon("timer", Theme.claudeOrange)
        case .unknown:   icon("questionmark.circle", .secondary)
        }
    }

    private func icon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).font(.system(size: 11)).foregroundColor(color)
    }
}

// MARK: - Detail

private struct BGTaskDetail: View {
    let task: BGTask
    let now: Date
    @State private var events: [BGTaskEvent] = []
    @State private var tail: String = ""
    @State private var ackNote: String = ""

    private var warden: BackgroundTaskWarden { BackgroundTaskWarden.shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                titleBlock
                actions
                Divider().overlay(Theme.divider)
                factsGrid
                if !task.detail.isEmpty { section("Command", mono: task.detail) }
                if !tail.isEmpty { section("Output tail", mono: tail) }
                timeline
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear(perform: refresh)
        .onChange(of: now) { _, _ in refresh() }
    }

    private func refresh() {
        events = BackgroundTaskStore.shared.events(for: task.id, limit: 60)
        tail = warden.outputTail(task, bytes: 6000)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                BGStateIcon(state: task.state, overdue: task.isOverdue)
                Text(task.title).font(.system(size: 16, weight: .semibold))
            }
            HStack(spacing: 6) {
                Tag(task.state.display.uppercased(), stateColor)
                Tag(task.kind.uppercased(), .secondary)
                if task.isOverdue { Tag("OVERDUE", .red) }
                if task.nagCount > 0 { Tag("ESCALATED \(task.nagCount)/3", Theme.claudeOrange) }
                if let a = task.ackedAt { Tag("ACKED \(BackgroundTaskWarden.relative(a)) AGO", .green) }
            }
            if let note = task.ackNote, task.ackedAt != nil {
                Text("“\(note)”").font(.system(size: 11)).italic().foregroundColor(.secondary)
            }
        }
    }

    private var stateColor: Color {
        switch task.state {
        case .succeeded: return .green
        case .failed, .timedOut: return .red
        case .running: return task.isOverdue ? .red : Theme.claudeOrange
        case .orphaned, .unknown: return Theme.claudeOrange
        default: return .secondary
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if !task.state.isTerminal {
                Button {
                    warden.terminate(id: task.id, as: .cancelled, reason: "stopped from the Background pane")
                } label: { Label("Kill", systemImage: "stop.circle") }
                Button {
                    BackgroundTaskStore.shared.finish(id: task.id, status: "done",
                                                      actor: "user", note: "marked done in the UI")
                } label: { Label("Mark done", systemImage: "checkmark.circle") }
            }
            Button {
                NotificationCenter.default.post(
                    name: .selectSession, object: nil,
                    userInfo: ["sessionId": UUID(uuidString: task.sessionId) as Any])
            } label: { Label("Open thread", systemImage: "bubble.left.and.bubble.right") }
                .disabled(UUID(uuidString: task.sessionId) == nil)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(task.detail, forType: .string)
            } label: { Label("Copy command", systemImage: "doc.on.doc") }
            Spacer()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var factsGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                            GridItem(.flexible(), alignment: .leading)], spacing: 8) {
            fact("Task id", task.id)
            fact("Session", task.sessionId)
            fact("Started", "\(BackgroundTaskWarden.relative(task.startedAt)) ago")
            fact("Deadline", deadlineText)
            fact("Process", task.pid.map { pid in
                let live = BGProbe.alive(pid: pid, startToken: task.pidStarted)
                return "pid \(pid) — \(live ? "alive" : "gone")"
            } ?? "none adopted")
            fact("Exit code", task.exitCode.map(String.init) ?? "unobserved")
            fact("Harness id", task.harnessId ?? "—")
            fact("Output", task.outputBytes > 0 ? "\(task.outputBytes) bytes" : "none captured")
            fact("Last progress", task.lastProgressAt.map { "\(BackgroundTaskWarden.relative($0)) ago" } ?? "never")
            fact("Telemetry", telemetryText)
        }
    }

    private var deadlineText: String {
        guard let d = task.deadline else { return "none" }
        if task.state.isTerminal { return "was \(BackgroundTaskWarden.relative(d))" }
        return Date() > d ? "⚠︎ \(BackgroundTaskWarden.relative(d)) overdue"
                          : "in \(BackgroundTaskWarden.relative(d))"
    }

    private var telemetryText: String {
        guard let pid = task.pid, let u = BGProbe.usage(pid) else { return "—" }
        return String(format: "%.1fs cpu · %.0f MB", u.cpu, Double(u.rss) / 1_048_576)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased()).font(.system(size: 8, weight: .bold)).foregroundColor(.secondary)
            Text(value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .lineLimit(2)
        }
    }

    private func section(_ title: String, mono body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.system(size: 8, weight: .bold)).foregroundColor(.secondary)
            Text(body)
                .font(.system(size: 10, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("AUDIT TRAIL").font(.system(size: 8, weight: .bold)).foregroundColor(.secondary)
            if events.isEmpty {
                Text("No recorded transitions.").font(.system(size: 10)).foregroundColor(.secondary)
            }
            ForEach(events) { e in
                HStack(alignment: .top, spacing: 6) {
                    Text(BackgroundTaskWarden.relative(e.at))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary).frame(width: 42, alignment: .trailing)
                    Tag(e.actor.uppercased(), actorColor(e.actor))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(transitionText(e)).font(.system(size: 10, weight: .medium))
                        if !e.message.isEmpty {
                            Text(e.message).font(.system(size: 10)).foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func transitionText(_ e: BGTaskEvent) -> String {
        if let to = e.toState {
            return e.fromState.map { "\($0) → \(to)" } ?? "→ \(to)"
        }
        return e.kind
    }

    private func actorColor(_ actor: String) -> Color {
        switch actor {
        case "warden": return Theme.claudeOrange
        case "kernel": return .green
        case "user":   return .blue
        default:       return .secondary
        }
    }
}
