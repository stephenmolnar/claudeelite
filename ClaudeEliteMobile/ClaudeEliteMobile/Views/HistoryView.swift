import SwiftUI

struct HistoryView: View {
    @Environment(MacLink.self) private var link
    @State private var threads: [ThreadSummary] = []
    @State private var projects: [ProjectSummary] = []
    @State private var query = ""
    @State private var loading = false
    @State private var errorText: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var grouped = true
    @State private var collapsed: Set<String> = []
    @State private var searchHits: [SearchHit] = []
    @State private var path: [ThreadSummary] = []
    @State private var starting = false
    @State private var didAutoCollapse = false

    /// Fetch enough threads to cover every project, not just the busiest few.
    /// The grouped sidebar derives its project buckets from the fetched threads,
    /// so a tight limit (the old 200) collapsed dozens of projects out of the
    /// sidebar even though their threads still turned up in search. Sized well
    /// above the current session count with room to grow; the server clamps.
    private let threadFetchLimit = 5000

    /// A project bucket of threads, mirroring the Mac sidebar's grouped list.
    private struct HistoryGroup: Identifiable {
        let id: String
        let name: String
        let colorHex: String?
        let subtitle: String?
        let threads: [ThreadSummary]
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.bg.ignoresSafeArea()
                content
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if link.showingCached { OfflineCacheBanner() }
            }
            .navigationTitle("Chat")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { grouped.toggle() }
                    } label: {
                        Image(systemName: grouped ? "rectangle.3.group.fill" : "list.bullet")
                    }
                    .tint(Theme.accent)
                    .help(grouped ? "Grouped by project" : "Flat list")
                }
            }
            .navigationDestination(for: ThreadSummary.self) { thread in
                ThreadDetailView(thread: thread)
            }
        }
        .searchable(text: $query, prompt: "Search threads")
        .onChange(of: query) { _, _ in scheduleSearch() }
        .task { await load() }
        .task { await pollLive() }
        .refreshable { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .celOpenThread)) { note in
            guard let thread = note.userInfo?["thread"] as? ThreadSummary else { return }
            // Reset to a single-item stack so we land directly on this thread's
            // transcript rather than deep in whatever was already pushed.
            query = ""
            path = [thread]
        }
    }

    @ViewBuilder
    private var content: some View {
        if !query.isEmpty {
            searchContent
        } else if loading && threads.isEmpty {
            ProgressView().tint(Theme.accent)
        } else if let errorText, threads.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark").font(.largeTitle).foregroundStyle(Theme.warn)
                Text(errorText).font(.callout).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Button("Retry") { Task { await load() } }.buttonStyle(SecondaryButtonStyle())
            }
        } else if threads.isEmpty {
            Text("No threads found.").foregroundStyle(Theme.textSecondary)
        } else if grouped {
            groupedList
        } else {
            flatList
        }
    }

    /// Content-search results — each row previews the matched message text with
    /// the query highlighted (server FTS `[[ ]]` markers).
    @ViewBuilder
    private var searchContent: some View {
        if loading && searchHits.isEmpty {
            ProgressView().tint(Theme.accent)
        } else if searchHits.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "text.magnifyingglass").font(.largeTitle).foregroundStyle(Theme.textMuted)
                Text("No matches for “\(query)”.").foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else {
            List {
                Section {
                    ForEach(searchHits) { hit in
                        NavigationLink(value: hit.asThread) {
                            SearchResultRow(hit: hit)
                        }
                        .listRowBackground(Theme.surface)
                        .listRowSeparatorTint(Theme.surfaceRaised)
                    }
                } header: {
                    Text("\(searchHits.count) match\(searchHits.count == 1 ? "" : "es")")
                        .font(.caption2).foregroundStyle(Theme.textMuted).textCase(nil)
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
        }
    }

    private var flatList: some View {
        List {
            ForEach(sortThreads(threads)) { thread in
                NavigationLink(value: thread) {
                    ThreadRow(thread: thread)
                }
                .listRowBackground(Theme.surface)
                .listRowSeparatorTint(Theme.surfaceRaised)
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.plain)
    }

    private var groupedList: some View {
        List {
            ForEach(orderedGroups()) { group in
                Section {
                    if !collapsed.contains(group.id) {
                        ForEach(group.threads) { thread in
                            NavigationLink(value: thread) {
                                ThreadRow(thread: thread)
                            }
                            .listRowBackground(Theme.surface)
                            .listRowSeparatorTint(Theme.surfaceRaised)
                        }
                    }
                } header: {
                    groupHeader(group)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.plain)
    }

    private func groupHeader(_ group: HistoryGroup) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                if collapsed.contains(group.id) { collapsed.remove(group.id) }
                else { collapsed.insert(group.id) }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: collapsed.contains(group.id) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.textMuted)
                    .frame(width: 10)
                ProjectIconView(projectId: group.id, colorHex: group.colorHex,
                                name: group.name, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if let subtitle = group.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Theme.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text("\(group.threads.count)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(accent(group.colorHex))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(accent(group.colorHex).opacity(0.15), in: Capsule())
                // Quick-start a new thread in this project.
                Button {
                    Task { await startSession(in: group) }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(accent(group.colorHex))
                }
                .buttonStyle(.plain)
                .disabled(starting)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .contextMenu {
            Button {
                Task { await startSession(in: group) }
            } label: {
                Label("Start new session in \(group.name)", systemImage: "plus.bubble")
            }
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 12))
        .listRowBackground(Theme.bg)
    }

    private func accent(_ hex: String?) -> Color {
        guard let hex else { return Theme.accent }
        return Color(hex: hex) ?? Theme.accent
    }

    /// Order threads active-first: streaming agents float to the top (so the
    /// list visibly shuffles as work happens), then unsent drafts, then by most
    /// recent activity. Mirrors the Mac sidebar's live ordering.
    private func sortThreads(_ list: [ThreadSummary]) -> [ThreadSummary] {
        list.sorted { a, b in
            if a.isStreaming != b.isStreaming { return a.isStreaming }
            if a.hasActiveDraft != b.hasActiveDraft { return a.hasActiveDraft }
            return a.activityAt > b.activityAt
        }
    }

    /// Bucket threads by project, sort groups so ones with live/active threads
    /// come first (then by recency), and sort threads within each group.
    private func orderedGroups() -> [HistoryGroup] {
        var byId: [String: [ThreadSummary]] = [:]
        for t in threads {
            byId[t.projectId ?? "__ungrouped__", default: []].append(t)
        }
        var groups: [HistoryGroup] = []
        for (pid, list) in byId {
            let sorted = sortThreads(list)
            let project = projects.first { $0.id == pid }
            let name = project?.name ?? (pid == "__ungrouped__" ? "Ungrouped" : shortDirName(sorted.first?.workingDir))
            let subtitle = project?.primaryPath.map(shortPath)
                ?? sorted.first?.workingDir.map(shortPath)
            groups.append(HistoryGroup(id: pid, name: name, colorHex: project?.colorHex,
                                       subtitle: subtitle, threads: sorted))
        }
        return groups.sorted { lhs, rhs in
            let lActive = lhs.threads.contains { $0.isStreaming }
            let rActive = rhs.threads.contains { $0.isStreaming }
            if lActive != rActive { return lActive }
            // Key off the group's most-recent thread by activity, not
            // `threads.first` — that's the streaming/draft-floated thread and
            // its activityAt can be stale, burying an otherwise-recent project.
            let lRecent = lhs.threads.map(\.activityAt).max() ?? 0
            let rRecent = rhs.threads.map(\.activityAt).max() ?? 0
            return lRecent > rRecent
        }
    }

    private func shortPath(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }

    private func shortDirName(_ s: String?) -> String {
        guard let s, !s.isEmpty else { return "Ungrouped" }
        return s.split(separator: "/").last.map(String.init) ?? "Ungrouped"
    }

    /// With dozens of projects now surfacing in the sidebar, start collapsed
    /// past the most-recent handful so the list opens navigable rather than as
    /// one giant wall of threads. Runs once, and never fights a manual toggle.
    private func autoCollapseIfCrowded() {
        guard !didAutoCollapse else { return }
        didAutoCollapse = true
        let groups = orderedGroups()
        guard groups.count > 12 else { return }
        collapsed = Set(groups.dropFirst(6).map(\.id))
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            if !query.isEmpty {
                // Content search across all sessions (matched snippets).
                searchHits = try await link.searchMessages(query: query)
            } else {
                searchHits = []
                async let threadsResult = link.fetchThreads(limit: threadFetchLimit, query: "")
                async let projectsResult = try? link.fetchProjects()
                threads = try await threadsResult
                projects = await projectsResult ?? projects
                autoCollapseIfCrowded()
            }
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Refresh threads periodically so streaming/draft state (and therefore the
    /// status dots + active-first ordering) stay live as agents work. Polls
    /// faster while something is streaming, slower when everything's idle.
    private func pollLive() async {
        while !Task.isCancelled {
            let anyActive = threads.contains { $0.isStreaming }
            try? await Task.sleep(for: .seconds(anyActive ? 4 : 12))
            guard !Task.isCancelled else { return }
            guard query.isEmpty, link.status == .connected else { continue }
            if let fresh = try? await link.fetchThreads(limit: threadFetchLimit, query: "") {
                withAnimation(.easeInOut(duration: 0.25)) { threads = fresh }
            }
        }
    }

    /// Start a brand-new session in a project group and open its transcript so
    /// the user can immediately type or dictate. Uses the project's primary
    /// directory (or the group's working dir for ungrouped sessions).
    private func startSession(in group: HistoryGroup) async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        let projectId = group.id == "__ungrouped__" ? nil : group.id
        let cwd = projectId == nil ? group.threads.first?.workingDir : nil
        do {
            let resp = try await link.createSession(cwd: cwd, projectId: projectId)
            let new = ThreadSummary(id: resp.sessionId, title: nil,
                                    workingDir: resp.workingDir,
                                    updatedAt: Date().timeIntervalSince1970,
                                    totalCost: 0,
                                    projectId: projectId,
                                    createdAt: Date().timeIntervalSince1970)
            // Refresh the list FIRST, then push. Mutating `threads`/`projects`
            // after setting `path` races the NavigationStack push and silently
            // drops it — which is why the view never redirected into the new
            // thread. Setting `path` last (like the celOpenThread handler) makes
            // the push stick.
            query = ""
            await load()
            path = [new]
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// One full-text search result: the thread title, the matched message snippet
/// with the query highlighted, and a kind/tool + time footer.
struct SearchResultRow: View {
    let hit: SearchHit
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(hit.displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            HighlightedSnippet(raw: hit.snippet)
            HStack(spacing: 8) {
                Label(kindLabel, systemImage: kindIcon)
                    .font(.caption2).foregroundStyle(Theme.textMuted)
                if let tn = hit.toolName, !tn.isEmpty {
                    Text(tn).font(.caption2.monospaced()).foregroundStyle(Theme.accent)
                }
                Spacer(minLength: 0)
                if let d = hit.date {
                    Text(d.relativeShort()).font(.caption2).foregroundStyle(Theme.textMuted)
                }
            }
        }
        .padding(.vertical, 4)
    }
    private var kindLabel: String {
        switch hit.kind {
        case "userMessage": return "You"
        case "assistantText": return "Claude"
        case "assistantThinking": return "Thinking"
        case "toolUse": return "Tool"
        case "toolResult": return "Result"
        case "guestText": return "Agent"
        default: return "Message"
        }
    }
    private var kindIcon: String {
        switch hit.kind {
        case "userMessage": return "person.fill"
        case "assistantText": return "sparkles"
        case "assistantThinking": return "brain"
        case "toolUse": return "wrench.fill"
        case "toolResult": return "arrow.down.right.circle"
        default: return "bubble.left"
        }
    }
}

/// Renders a snippet containing `[[matched]]` markers, drawing the matched runs
/// in the accent color so the search term stands out in the preview.
struct HighlightedSnippet: View {
    let raw: String
    var body: some View {
        Text(attributed)
            .font(.caption)
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
    }
    private var attributed: AttributedString {
        var result = AttributedString()
        var rest = Substring(raw)
        while let open = rest.range(of: "[[") {
            result += AttributedString(String(rest[..<open.lowerBound]))
            let afterOpen = rest[open.upperBound...]
            if let close = afterOpen.range(of: "]]") {
                var match = AttributedString(String(afterOpen[..<close.lowerBound]))
                match.foregroundColor = Theme.accent
                match.inlinePresentationIntent = .stronglyEmphasized
                result += match
                rest = afterOpen[close.upperBound...]
            } else {
                result += AttributedString(String(afterOpen))
                return result
            }
        }
        result += AttributedString(String(rest))
        return result
    }
}

struct ThreadRow: View {
    let thread: ThreadSummary
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            // Status dot — mirrors the Mac sidebar: red on API error, orange
            // while streaming, dim when idle.
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
                .shadow(color: dotGlow, radius: 3)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(thread.displayTitle)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    if thread.hasActiveDraft {
                        Image(systemName: "pencil")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    if thread.hasError, let code = thread.errorCode {
                        Text(code)
                            .font(.caption2.weight(.bold).monospaced())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Theme.danger, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                if let dir = thread.workingDir, !dir.isEmpty {
                    Label(shortDir(dir), systemImage: "folder")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    if let d = thread.createdDate {
                        timeStamp("play.circle", d)
                    }
                    if thread.createdDate != nil && thread.lastReplyDate != nil {
                        Text("·").font(.caption2).foregroundStyle(Theme.textMuted.opacity(0.5))
                    }
                    if let r = thread.lastReplyDate {
                        timeStamp("arrowshape.turn.up.left", r)
                    }
                    if let cost = thread.totalCost, cost > 0 {
                        Spacer(minLength: 0)
                        Text(String(format: "$%.3f", cost)).font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
    private func timeStamp(_ icon: String, _ date: Date) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8))
            Text(date.relativeShort())
        }
        .font(.caption2)
        .foregroundStyle(Theme.textMuted)
    }
    private var dotColor: Color {
        if thread.hasError { return Theme.danger }
        return thread.isStreaming ? Theme.accent : Theme.textMuted.opacity(0.4)
    }
    private var dotGlow: Color {
        if thread.hasError { return Theme.danger }
        return thread.isStreaming ? Theme.accent : .clear
    }
    private func shortDir(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }
}

