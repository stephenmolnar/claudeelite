import SwiftUI

/// Start a brand-new Claude session on the Mac, bound to a project folder,
/// straight from the phone. Pick a known project or type a folder path, add an
/// optional first message, and the Mac opens the session focused + ready for
/// voice — so we jump the user to the Voice tab on success.
struct NewSessionView: View {
    @Environment(MacLink.self) private var link

    /// Called after a session is created so the parent can switch to the Voice tab.
    var onStarted: () -> Void = {}

    private enum Field: Hashable { case prompt, path }

    @State private var projects: [ProjectSummary] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var prompt = ""
    @State private var customPath = ""
    @State private var starting = false
    @State private var statusMessage: String?
    @State private var query = ""
    @FocusState private var focusedField: Field?

    /// Projects narrowed by the search field (name or path, case-insensitive).
    private var filteredProjects: [ProjectSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return projects }
        return projects.filter { p in
            p.name.localizedCaseInsensitiveContains(q)
                || (p.primaryPath?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                content
                if starting { startingOverlay }
            }
            .navigationTitle("New Session")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search projects")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 6) {
                        StatusDot(status: link.status)
                        Text(link.status.label).font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                        .fontWeight(.semibold)
                }
            }
        }
        .task { await loadProjects() }
    }

    @ViewBuilder
    private var content: some View {
        List {
            Section {
                TextField("Optional first message to Claude…",
                          text: $prompt, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($focusedField, equals: .prompt)
                    .submitLabel(.done)
                    .foregroundStyle(Theme.textPrimary)
                    .listRowBackground(Theme.surface)
            } header: {
                Text("First message").foregroundStyle(Theme.textSecondary)
            } footer: {
                Text("Left blank, the session just opens empty and ready.")
                    .foregroundStyle(Theme.textMuted)
            }

            Section {
                if loading && projects.isEmpty {
                    HStack { Spacer(); ProgressView().tint(Theme.accent); Spacer() }
                        .listRowBackground(Theme.surface)
                } else if projects.isEmpty {
                    Text(errorText ?? "No projects yet — use a folder path below.")
                        .font(.callout)
                        .foregroundStyle(Theme.textSecondary)
                        .listRowBackground(Theme.surface)
                } else if filteredProjects.isEmpty {
                    Text("No projects match “\(query)”.")
                        .font(.callout)
                        .foregroundStyle(Theme.textSecondary)
                        .listRowBackground(Theme.surface)
                } else {
                    ForEach(filteredProjects) { project in
                        Button { start(projectId: project.id, cwd: nil, label: project.name) } label: {
                            ProjectRow(project: project)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canStart)
                        .listRowBackground(Theme.surface)
                    }
                }
            } header: {
                Text("Start in a project").foregroundStyle(Theme.textSecondary)
            }

            Section {
                TextField("/Users/you/dev/my-project", text: $customPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .path)
                    .submitLabel(.done)
                    .foregroundStyle(Theme.textPrimary)
                    .listRowBackground(Theme.surface)
                Button {
                    let p = customPath.trimmingCharacters(in: .whitespaces)
                    start(projectId: nil, cwd: p, label: shortDir(p))
                } label: {
                    Label("Start in this folder", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canStart || customPath.trimmingCharacters(in: .whitespaces).isEmpty)
                .listRowBackground(Color.clear)
            } header: {
                Text("Or a folder path").foregroundStyle(Theme.textSecondary)
            } footer: {
                if let statusMessage {
                    Text(statusMessage).foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await loadProjects() }
    }

    private var startingOverlay: some View {
        ZStack {
            Color.black.opacity(0.4).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView().tint(Theme.accent)
                Text("Starting session…").font(.callout).foregroundStyle(Theme.textPrimary)
            }
            .padding(24)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var canStart: Bool { link.status == .connected && !starting }

    private func start(projectId: String?, cwd: String?, label: String) {
        guard canStart else { return }
        starting = true
        statusMessage = nil
        let firstMessage = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { starting = false }
            do {
                _ = try await link.createSession(
                    cwd: cwd, projectId: projectId,
                    prompt: firstMessage.isEmpty ? nil : firstMessage)
                prompt = ""
                statusMessage = "Started “\(label)” on the Mac."
                onStarted()
            } catch {
                statusMessage = "Couldn't start session: \(error.localizedDescription)"
            }
        }
    }

    private func loadProjects() async {
        loading = true
        defer { loading = false }
        do {
            // Order projects by most-recent session activity (like History):
            // map each project to its newest thread's updatedAt, sort desc.
            // Projects with no sessions yet fall to the bottom, alphabetically.
            async let projectsResult = link.fetchProjects()
            async let threadsResult = try? link.fetchThreads(limit: 500)
            let fetched = try await projectsResult
            let threads = await threadsResult ?? []
            var recency: [String: Double] = [:]
            for t in threads {
                guard let pid = t.projectId, let u = t.updatedAt else { continue }
                if u > (recency[pid] ?? 0) { recency[pid] = u }
            }
            projects = fetched.sorted {
                switch (recency[$0.id], recency[$1.id]) {
                case let (a?, b?): return a > b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil):
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            }
            errorText = nil
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func shortDir(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.last.map(String.init) ?? s
    }
}

struct ProjectRow: View {
    @Environment(MacLink.self) private var link
    let project: ProjectSummary
    @State private var icon: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            projectIcon
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let path = project.primaryPath {
                    Text(shortDir(path))
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: "plus.circle.fill")
                .foregroundStyle(Theme.accent)
        }
        .padding(.vertical, 4)
        .task(id: project.id) { await loadIcon() }
    }

    @ViewBuilder
    private var projectIcon: some View {
        if let icon {
            Image(uiImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
        } else {
            RoundedRectangle(cornerRadius: 7)
                .fill(color.opacity(0.25))
                .frame(width: 32, height: 32)
                .overlay(Circle().fill(color).frame(width: 12, height: 12))
        }
    }

    private func loadIcon() async {
        guard icon == nil else { return }
        if let data = try? await link.fetchProjectIcon(id: project.id),
           let img = UIImage(data: data) {
            icon = img
        }
    }

    private var color: Color {
        guard let hex = project.colorHex else { return Theme.accent }
        return Color(hex: hex) ?? Theme.accent
    }

    private func shortDir(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }
}

extension Color {
    /// Parse a "#RRGGBB" / "RRGGBB" hex string.
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}
