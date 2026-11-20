import SwiftUI

struct RootView: View {
    @Environment(MacLink.self) private var link

    var body: some View {
        Group {
            if link.isPaired {
                MainTabView()
            } else {
                PairingView()
            }
        }
        .animation(.easeInOut, value: link.isPaired)
        .onAppear {
            if link.isPaired { link.beginSession() }
        }
    }
}

struct MainTabView: View {
    @Environment(MacLink.self) private var link
    @State private var tab = 0
    @State private var updatesUnread = 0
    @State private var historyNew = 0
    /// Newest thread-activity timestamp the user has already seen on the
    /// History tab. Persisted so the badge survives relaunches instead of
    /// re-flagging the entire backlog every cold start.
    @AppStorage("cel.history.lastSeen") private var historyLastSeen: Double = 0

    var body: some View {
        TabView(selection: $tab) {
            VoiceView()
                .tag(0)
                .tabItem { Label("Voice", systemImage: "mic.fill") }
            NewSessionView(onStarted: { tab = 0 })
                .tag(1)
                .tabItem { Label("New", systemImage: "plus.circle.fill") }
            HistoryView()
                .tag(2)
                .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right.fill") }
                .badge(historyNew)
            MoreView(unread: updatesUnread)
                .tag(3)
                .tabItem { Label("More", systemImage: "square.grid.2x2.fill") }
                .badge(updatesUnread)
            SettingsView()
                .tag(4)
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
        }
        .tint(Theme.accent)
        .overlay(alignment: .top) {
            if let follow = link.pendingFollow {
                FollowPill(title: follow.thread.displayTitle,
                           onFollow: { link.applyFollow(follow.thread) },
                           onDismiss: { link.pendingFollow = nil })
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: link.pendingFollow)
        .onAppear {
            link.beginSession()
            // Cold launch from an App Intent: consume any pending tab the
            // intent set before this view subscribed to the notification.
            if let t = IntentRouter.shared.consumeTab() { tab = t }
            openPendingThreadIfAny()
        }
        .task { await pollBadges() }
        .onChange(of: tab) { _, newTab in
            // Opening History clears its "new" badge and re-baselines the
            // seen watermark to now.
            if newTab == 2 { markHistorySeen() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .celOpenUpdates)) { _ in
            tab = 3   // MoreView listens for the same notice and opens Updates.
        }
        .onReceive(NotificationCenter.default.publisher(for: .celUpdatesRead)) { _ in
            updatesUnread = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: .celOpenThread)) { _ in
            // A session started + sent from the Voice tab wants its transcript
            // shown. Switch to History; HistoryView pushes the thread itself.
            tab = 2
        }
        .onReceive(NotificationCenter.default.publisher(for: .celIntentNavigate)) { _ in
            // An App Intent (Start/Open Session, Open App) asked the UI to move.
            if let t = IntentRouter.shared.consumeTab() { tab = t }
            openPendingThreadIfAny()
        }
    }

    /// If an intent left a session to open, hand it to HistoryView so it pushes
    /// the transcript. HistoryView's `.onReceive(.celOpenThread)` is registered
    /// as soon as MainTabView's body is evaluated (all TabView children are
    /// built eagerly), so the post lands whether we got here cold or warm.
    private func openPendingThreadIfAny() {
        guard let thread = IntentRouter.shared.consumeThread() else { return }
        NotificationCenter.default.post(name: .celOpenThread, object: nil,
                                        userInfo: ["thread": thread])
    }

    /// Keep the More-tab (Updates) and History-tab badges in sync with the Mac.
    private func pollBadges() async {
        while !Task.isCancelled {
            if link.status == .connected {
                // Updates: server-computed unread count across all update
                // types (new models, Claude Code, API news).
                if let resp = try? await link.fetchUpdates(limit: 1) {
                    updatesUnread = resp.unreadCount ?? 0
                }
                // History: threads that have new activity since the user last
                // opened the History tab. Threads carry no unread flag, so we
                // watermark against the newest updatedAt we've already shown.
                if let threads = try? await link.fetchThreads(limit: 200, query: "") {
                    if historyLastSeen == 0 {
                        // First run: baseline to newest so we don't badge the
                        // whole existing history.
                        historyLastSeen = threads.compactMap(\.updatedAt).max()
                            ?? Date().timeIntervalSince1970
                        historyNew = 0
                    } else if tab != 2 {
                        historyNew = threads.filter { ($0.updatedAt ?? 0) > historyLastSeen }.count
                    }
                }
            }
            try? await Task.sleep(for: .seconds(45))
        }
    }

    private func markHistorySeen() {
        historyLastSeen = Date().timeIntervalSince1970
        historyNew = 0
    }
}

extension Notification.Name {
    /// Posted by the AppDelegate when the user taps an "update" push.
    static let celOpenUpdates = Notification.Name("cel.openUpdates")
    /// Posted by UpdatesView once it marks the feed read, to clear the badge.
    static let celUpdatesRead = Notification.Name("cel.updatesRead")
    /// Posted when the Mac's model catalog may have changed (a new-model push
    /// arrived, or the app came to the foreground) so open model pickers refetch
    /// `/v1/models` and surface a freshly-released model without a relaunch.
    static let celModelsChanged = Notification.Name("cel.modelsChanged")
    /// Posted by VoiceView after sending into a freshly-started session; carries
    /// the `ThreadSummary` to open under `userInfo["thread"]`. MainTabView jumps
    /// to History and HistoryView pushes the thread's transcript.
    static let celOpenThread = Notification.Name("cel.openThread")
}

/// Shown when the Mac moves to another thread while you're mid-draft here —
/// soft follow, so an in-progress message isn't yanked away. Tap to jump.
struct FollowPill: View {
    let title: String
    let onFollow: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mac moved to").font(.caption2).foregroundStyle(Theme.textMuted)
                Text(title).font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onFollow) {
                Text("Follow").font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body).foregroundStyle(Theme.textMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.surfaceRaised, lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onFollow)
    }
}

struct StatusDot: View {
    let status: ConnectionStatus
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .shadow(color: color.opacity(0.7), radius: 4)
    }
    private var color: Color {
        switch status {
        case .connected: return Theme.ok
        case .connecting: return Theme.warn
        case .disconnected: return Theme.danger
        }
    }
}

extension ConnectionStatus {
    var label: String {
        switch self {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Disconnected"
        }
    }
}
