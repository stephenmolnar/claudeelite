import SwiftUI

/// A Form row that shows the currently-selected project (folder icon + name, or
/// "None") and, when tapped, presents a searchable list of projects with their
/// Finder folder icons — the same icon+search pattern used across History, Voice,
/// and New Session, instead of a bare dropdown of names.
struct ProjectPickerField: View {
    let projects: [ProjectSummary]
    @Binding var projectId: String

    @State private var showingPicker = false

    private var selected: ProjectSummary? {
        projects.first { $0.id == projectId }
    }

    var body: some View {
        Button { showingPicker = true } label: {
            HStack(spacing: 12) {
                if let selected {
                    ProjectIconView(projectId: selected.id, colorHex: selected.colorHex,
                                    name: selected.name, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selected.name)
                            .font(.body)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if let path = selected.primaryPath {
                            Text(shortPath(path))
                                .font(.caption2)
                                .foregroundStyle(Theme.textMuted)
                                .lineLimit(1)
                        }
                    }
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.textMuted)
                        .frame(width: 28, height: 28)
                    Text("None")
                        .font(.body)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption)
                    .foregroundStyle(Theme.textMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showingPicker) {
            ProjectPickerSheet(projects: projects, projectId: $projectId)
        }
    }

    private func shortPath(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }
}

/// Searchable project chooser sheet — a small search bar over rows that each show
/// the project's folder icon, name, and path, plus a "None" option to clear the
/// selection. Mirrors ProjectRow / the grouped-history headers.
struct ProjectPickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let projects: [ProjectSummary]
    @Binding var projectId: String

    @State private var query = ""

    private var filtered: [ProjectSummary] {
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
                List {
                    Section {
                        Button { select("") } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Theme.textMuted)
                                    .frame(width: 28, height: 28)
                                Text("None")
                                    .font(.body)
                                    .foregroundStyle(Theme.textSecondary)
                                Spacer()
                                if projectId.isEmpty {
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.surface)
                    }

                    Section {
                        if filtered.isEmpty {
                            Text("No projects match “\(query)”.")
                                .font(.callout)
                                .foregroundStyle(Theme.textSecondary)
                                .listRowBackground(Theme.surface)
                        } else {
                            ForEach(filtered) { project in
                                Button { select(project.id) } label: {
                                    row(project)
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(Theme.surface)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .searchable(text: $query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search projects")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(Theme.accent)
                }
            }
        }
    }

    private func row(_ project: ProjectSummary) -> some View {
        HStack(spacing: 12) {
            ProjectIconView(projectId: project.id, colorHex: project.colorHex,
                            name: project.name, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.name)
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if let path = project.primaryPath {
                    Text(shortPath(path))
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if project.id == projectId {
                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
            }
        }
        .padding(.vertical, 4)
    }

    private func select(_ id: String) {
        projectId = id
        dismiss()
    }

    private func shortPath(_ s: String) -> String {
        let parts = s.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : s
    }
}
