import SwiftUI

/// The "More" tab — a collapsible accordion menu that gathers the additional
/// destinations (Tickets, Updates) behind one bottom-bar icon, so the core tabs
/// (Voice, New, History, Settings) stay uncluttered. Each row pushes the full
/// feature, hosted embedded so there's no nested NavigationStack.
struct MoreView: View {
    @Environment(MacLink.self) private var link
    /// Unread Updates count, surfaced as a badge on the Updates row.
    var unread: Int = 0

    @State private var path: [MoreDestination] = []
    @State private var toolsExpanded = true

    enum MoreDestination: Hashable { case tickets, updates, database, vocabulary, contextSources }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Theme.bg.ignoresSafeArea()
                List {
                    Section {
                        DisclosureGroup(isExpanded: $toolsExpanded) {
                            NavigationLink(value: MoreDestination.tickets) {
                                MoreRow(icon: "ticket.fill", tint: Theme.accent,
                                        title: "Tickets",
                                        subtitle: "Browse, create & close tickets · insights")
                            }
                            .listRowBackground(Theme.surface)

                            NavigationLink(value: MoreDestination.updates) {
                                MoreRow(icon: "sparkles", tint: Theme.accentBright,
                                        title: "Updates",
                                        subtitle: "New models, Claude Code & API news",
                                        badge: unread)
                            }
                            .listRowBackground(Theme.surface)

                            NavigationLink(value: MoreDestination.database) {
                                MoreRow(icon: "cylinder.split.1x2.fill", tint: Theme.accent,
                                        title: "Database",
                                        subtitle: "Browse every table · dictation history · search")
                            }
                            .listRowBackground(Theme.surface)

                            NavigationLink(value: MoreDestination.vocabulary) {
                                MoreRow(icon: "waveform.and.mic", tint: Theme.accentBright,
                                        title: "Voice Vocabulary",
                                        subtitle: "What dictation learned from your code · try the corrector")
                            }
                            .listRowBackground(Theme.surface)

                            NavigationLink(value: MoreDestination.contextSources) {
                                MoreRow(icon: "envelope.badge.person.crop", tint: Theme.accent,
                                        title: "Context Sources",
                                        subtitle: "Recent email across your inboxes · what the agent can search")
                            }
                            .listRowBackground(Theme.surface)
                        } label: {
                            Label("Features", systemImage: "square.grid.2x2.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                        }
                        .tint(Theme.accent)
                        .listRowBackground(Theme.surface)
                    } footer: {
                        Text("More tools live here so the main tabs stay focused.")
                            .font(.caption2).foregroundStyle(Theme.textMuted)
                    }
                }
                .scrollContentBackground(.hidden)
                .listStyle(.insetGrouped)
            }
            .navigationTitle("More")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .navigationDestination(for: MoreDestination.self) { dest in
                switch dest {
                case .tickets: TicketsView(embedded: true)
                case .updates: UpdatesView(embedded: true)
                case .database: DatabaseView(embedded: true)
                case .vocabulary: VocabularyView(embedded: true)
                case .contextSources: ContextSourcesView(embedded: true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .celOpenUpdates)) { _ in
            // A tapped "update" push jumps straight to the Updates screen.
            withAnimation { toolsExpanded = true }
            path = [.updates]
        }
    }
}

/// Context Sources on iOS — browse the same synced email index the Mac agent
/// searches. Read-only mirror of the Mac's Context Sources tab over /v1/emails.
struct ContextSourcesView: View {
    @Environment(MacLink.self) private var link
    var embedded: Bool = false

    @State private var emails: [EmailItem] = []
    @State private var accounts: [String] = []
    @State private var query = ""
    @State private var syncing = false
    @State private var lastSync: Double = 0
    @State private var loading = false
    @State private var loadError: String?
    @State private var selected: EmailItem?

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            content
        }
        .navigationTitle("Context Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .searchable(text: $query, prompt: "Search mail")
        .onChange(of: query) { _, _ in Task { await load() } }
        .task { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await sync() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(syncing)
                .tint(Theme.accent)
            }
        }
        .navigationDestination(item: $selected) { EmailDetailView(email: $0) }
    }

    @ViewBuilder private var content: some View {
        if loading && emails.isEmpty {
            ProgressView().tint(Theme.accent)
        } else if let loadError, emails.isEmpty {
            emptyState(icon: "wifi.exclamationmark", title: loadError)
        } else if emails.isEmpty {
            emptyState(icon: "tray",
                       title: syncing ? "Fetching mail…" : "No emails synced yet.",
                       hint: "Add a mailbox to Vault on the Mac (category ‘mail’).")
        } else {
            List {
                Section {
                    HStack {
                        Text("\(accounts.count) account\(accounts.count == 1 ? "" : "s") · \(emails.count) emails")
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if syncing {
                            Text("Syncing…").font(.caption).foregroundStyle(Theme.textMuted)
                        } else if lastSync > 0 {
                            Text(relative(lastSync)).font(.caption).foregroundStyle(Theme.textMuted)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
                Section {
                    ForEach(emails) { e in
                        Button { selected = e } label: { EmailRow(email: e) }
                            .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.insetGrouped)
        }
    }

    private func emptyState(icon: String, title: String, hint: String? = nil) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(Theme.textMuted)
            Text(title).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
            if let hint {
                Text(hint).font(.caption2).foregroundStyle(Theme.textMuted).multilineTextAlignment(.center)
            }
        }
        .padding()
    }

    private func load() async {
        loading = true; defer { loading = false }
        do {
            let r = try await link.fetchEmails(query: query)
            emails = r.emails; accounts = r.accounts; syncing = r.syncing; lastSync = r.lastSync
            loadError = nil
        } catch {
            loadError = "Couldn't reach the Mac: \(error.localizedDescription)"
        }
    }

    private func sync() async {
        syncing = true
        do { try await link.syncEmails() }
        catch { loadError = "Sync failed: \(error.localizedDescription)"; syncing = false; return }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await load()
    }

    private func relative(_ ts: Double) -> String {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short
        return "Updated " + f.localizedString(for: Date(timeIntervalSince1970: ts), relativeTo: Date())
    }
}

private struct EmailRow: View {
    let email: EmailItem
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(email.subject.isEmpty ? "(no subject)" : email.subject)
                .font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
            Text(email.from).font(.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
            HStack {
                Text(email.account).font(.caption2).foregroundStyle(Theme.textMuted).lineLimit(1)
                Spacer()
                Text(email.dateValue, style: .date).font(.caption2).foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct EmailDetailView: View {
    let email: EmailItem
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(email.subject.isEmpty ? "(no subject)" : email.subject)
                        .font(.title3.weight(.bold)).foregroundStyle(Theme.textPrimary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("From: \(email.from)").font(.callout).foregroundStyle(Theme.textPrimary)
                        Text("Account: \(email.account)").font(.caption).foregroundStyle(Theme.textSecondary)
                        Text(email.dateValue.formatted()).font(.caption).foregroundStyle(Theme.textMuted)
                    }
                    Divider().overlay(Theme.textMuted.opacity(0.3))
                    Text(email.body.isEmpty ? "(no text body)" : email.body)
                        .font(.body).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
        }
        .navigationTitle("Email")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

private struct MoreRow: View {
    let icon: String
    let tint: Color
    let title: String
    let subtitle: String
    var badge: Int = 0

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Text(subtitle).font(.caption2).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if badge > 0 {
                Text("\(badge)")
                    .font(.caption2.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Theme.accent, in: Capsule())
            }
        }
        .padding(.vertical, 3)
    }
}
