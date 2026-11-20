import SwiftUI

/// Create or edit a ticket. In create mode it POSTs a new ticket (optionally
/// scoped to a project); in edit mode it PATCHes title/description/kind/priority.
struct TicketComposerView: View {
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    let editing: Ticket?
    let onCreated: (Ticket?) -> Void

    @State private var title = ""
    @State private var description = ""
    @State private var kind: TicketKind = .task
    @State private var priority: TicketPriority = .med
    @State private var projectId: String = ""
    @State private var projects: [ProjectSummary] = []
    @State private var busy = false
    @State private var errorText: String?

    init(editing: Ticket? = nil, onCreated: @escaping (Ticket?) -> Void) {
        self.editing = editing
        self.onCreated = onCreated
    }

    private var isEditing: Bool { editing != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                Form {
                    Section {
                        TextField("Title", text: $title, axis: .vertical)
                            .foregroundStyle(Theme.textPrimary)
                        TextField("Description (optional)", text: $description, axis: .vertical)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(3...8)
                    }
                    .listRowBackground(Theme.surface)

                    Section {
                        Picker("Kind", selection: $kind) {
                            ForEach(TicketKind.allCases, id: \.self) { k in
                                Label(k.label, systemImage: k.symbol).tag(k)
                            }
                        }
                        Picker("Priority", selection: $priority) {
                            ForEach(TicketPriority.allCases, id: \.self) { p in
                                Text(p.label).tag(p)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)

                    if !isEditing && !projects.isEmpty {
                        Section("Project") {
                            ProjectPickerField(projects: projects, projectId: $projectId)
                        }
                        .listRowBackground(Theme.surface)
                    }

                    if let errorText {
                        Section {
                            Text(errorText).font(.caption).foregroundStyle(Theme.danger)
                        }.listRowBackground(Theme.surface)
                    }
                }
                .scrollContentBackground(.hidden)
                .tint(Theme.accent)
            }
            .navigationTitle(isEditing ? "Edit Ticket" : "New Ticket")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.tint(Theme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Create") { Task { await save() } }
                        .tint(Theme.accent)
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            }
        }
        .task { await setup() }
    }

    private func setup() async {
        if let t = editing {
            title = t.title
            description = t.description ?? ""
            kind = t.kindEnum
            priority = t.priorityEnum
        } else {
            projects = (try? await link.fetchProjects()) ?? []
        }
    }

    private func save() async {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            let result: Ticket
            if let t = editing {
                result = try await link.patchTicket(id: t.id, title: trimmed,
                                                    description: description, kind: kind, priority: priority)
            } else {
                result = try await link.createTicket(title: trimmed, kind: kind, priority: priority,
                                                     description: description,
                                                     projectId: projectId.isEmpty ? nil : projectId)
            }
            onCreated(result)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
