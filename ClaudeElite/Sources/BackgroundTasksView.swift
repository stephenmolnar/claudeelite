import SwiftUI

// MARK: - Background task badge + popover
//
// A per-session indicator: a small badge showing how many background tasks the
// thread has running; click to expand a list of what each one is doing.

struct BackgroundTasksBadge: View {
    let sessionId: String
    @State private var store = BackgroundTaskStore.shared
    @State private var showing = false

    private var running: Int { store.runningCount(for: sessionId) }
    private var total: Int { store.tasks(for: sessionId).count }

    var body: some View {
        // Show whenever the thread has any tracked task (running or recently done).
        if total > 0 {
            Button {
                showing.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: running > 0 ? "hourglass.circle.fill" : "checkmark.circle")
                        .font(.system(size: 10))
                    Text(running > 0 ? "\(running)" : "\(total)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
                .foregroundColor(running > 0 ? Theme.claudeOrange : .secondary)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background((running > 0 ? Theme.claudeOrange : Color.secondary).opacity(0.14))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(running > 0 ? "\(running) background task\(running == 1 ? "" : "s") running — click to view"
                              : "Background tasks (click to view)")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                BackgroundTasksPopover(sessionId: sessionId)
            }
        }
    }
}

struct BackgroundTasksPopover: View {
    let sessionId: String
    @State private var store = BackgroundTaskStore.shared

    private var tasks: [BGTask] { store.tasks(for: sessionId) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Background tasks").font(.system(size: 12, weight: .semibold))
                Spacer()
                if tasks.contains(where: { !$0.isRunning }) {
                    Button("Clear finished") { store.clearFinished(sessionId: sessionId) }
                        .buttonStyle(.plain)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            Divider()

            if tasks.isEmpty {
                Text("No background tasks in this thread.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .padding(12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(tasks) { task in
                            BGTaskRow(task: task)
                            if task.id != tasks.last?.id { Divider().opacity(0.4) }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 340)
    }
}

private struct BGTaskRow: View {
    let task: BGTask

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            statusIcon
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(2)
                if !task.detail.isEmpty {
                    Text(task.detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
                HStack(spacing: 6) {
                    Text(task.kind.uppercased())
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.secondary)
                    Text(relative(task.startedAt))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    if task.isOverdue {
                        Text("OVERDUE")
                            .font(.system(size: 8, weight: .bold)).foregroundColor(.red)
                    }
                    if task.nagCount > 0 {
                        Text("NAG \(task.nagCount)/3")
                            .font(.system(size: 8, weight: .bold)).foregroundColor(Theme.claudeOrange)
                    }
                }
            }
            Spacer(minLength: 0)
            // A live task's X is a KILL, not a "forget". Silently dropping a
            // running process from the tracker is how tasks got abandoned in
            // the first place — the ledger stopped watching while the work
            // carried on.
            if task.state.isTerminal {
                Button { BackgroundTaskStore.shared.remove(id: task.id) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11)).foregroundColor(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Remove from the ledger")
            } else {
                Button {
                    BackgroundTaskWarden.shared.terminate(
                        id: task.id, as: .cancelled, reason: "stopped from the thread popover")
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 11)).foregroundColor(.red.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("Kill this task's process tree")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .contentShape(Rectangle())
        // Click-through to the full-size view in the Tasks pane.
        .onTapGesture {
            NotificationCenter.default.post(name: .openBackgroundTask, object: nil,
                                            userInfo: ["taskId": task.id])
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch task.state {
        case .running:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .queued:
            Image(systemName: "clock")
                .font(.system(size: 11)).foregroundColor(.secondary)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11)).foregroundColor(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11)).foregroundColor(.red)
        case .cancelled:
            Image(systemName: "slash.circle")
                .font(.system(size: 11)).foregroundColor(.secondary)
        case .orphaned:
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 11)).foregroundColor(Theme.claudeOrange)
        case .timedOut:
            Image(systemName: "timer")
                .font(.system(size: 11)).foregroundColor(Theme.claudeOrange)
        case .unknown:
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
    }

    private func relative(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }
}
