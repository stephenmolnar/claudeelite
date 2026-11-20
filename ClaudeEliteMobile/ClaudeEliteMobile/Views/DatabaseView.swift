import SwiftUI

/// Companion twin of the Mac Database pane: browse every table across every
/// SQLite database the Mac keeps, with a searchable, paginated row view. Pure
/// client over /v1/db/* — no data lives on the phone. Hosted embedded from the
/// More menu (uses the parent NavigationStack) or standalone.
struct DatabaseView: View {
    @Environment(MacLink.self) private var link
    var embedded = false

    @State private var databases: [DBDatabase] = []
    @State private var selectedDB: String = ""
    @State private var tables: [DBTable] = []
    @State private var selectedTable: String = ""
    @State private var result = DBRowsResponse(columns: [], rows: [], total: 0)
    @State private var search: String = ""
    @State private var page: Int = 0
    @State private var loading = false
    @State private var error: String?
    private let pageSize = 100

    var body: some View {
        Group {
            if embedded { inner } else { NavigationStack { inner } }
        }
    }

    private var inner: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                pickers
                Divider().overlay(Theme.surfaceRaised)
                content
            }
        }
        .navigationTitle("Database")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search this table")
        .onSubmit(of: .search) { page = 0; Task { await loadRows() } }
        .onChange(of: search) { _, v in if v.isEmpty { page = 0; Task { await loadRows() } } }
        .task { await loadDatabases() }
    }

    private var pickers: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(databases) { db in
                    Button { Task { await selectDB(db.name) } } label: {
                        Label("\(db.name)  ·  \(byteLabel(db.bytes))", systemImage: "externaldrive")
                    }
                }
            } label: {
                pill(icon: "cylinder.split.1x2.fill", text: selectedDB.isEmpty ? "Database" : selectedDB)
            }

            Menu {
                ForEach(tables) { t in
                    Button { Task { await selectTable(t.name) } } label: {
                        Text("\(t.name)  (\(t.rowCount))")
                    }
                }
            } label: {
                pill(icon: "tablecells", text: selectedTable.isEmpty ? "Table" : selectedTable)
            }
            .disabled(tables.isEmpty)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func pill(icon: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption)
            Text(text).font(.caption.weight(.semibold)).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 9))
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.surface, in: Capsule())
    }

    @ViewBuilder private var content: some View {
        if loading {
            Spacer(); ProgressView().tint(Theme.accent); Spacer()
        } else if let error {
            Spacer()
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.textMuted)
                Text(error).font(.caption).foregroundStyle(Theme.textMuted).multilineTextAlignment(.center)
            }.padding()
            Spacer()
        } else if selectedTable.isEmpty {
            Spacer(); Text("Pick a table").foregroundStyle(Theme.textMuted); Spacer()
        } else if result.rows.isEmpty {
            Spacer(); Text("No rows").foregroundStyle(Theme.textMuted); Spacer()
        } else {
            List {
                Section {
                    ForEach(Array(result.rows.enumerated()), id: \.offset) { _, row in
                        RowCard(columns: result.columns, values: row)
                            .listRowBackground(Theme.surface)
                            .listRowSeparatorTint(Theme.surfaceRaised)
                    }
                } footer: {
                    pager
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
        }
    }

    private var pager: some View {
        HStack {
            Button { if page > 0 { page -= 1; Task { await loadRows() } } } label: {
                Image(systemName: "chevron.left")
            }.disabled(page == 0)
            Spacer()
            let shown = min(result.total, (page + 1) * pageSize)
            Text("\(result.total == 0 ? 0 : page * pageSize + 1)–\(shown) of \(result.total)")
                .font(.caption2).foregroundStyle(Theme.textMuted)
            Spacer()
            Button { if (page + 1) * pageSize < result.total { page += 1; Task { await loadRows() } } } label: {
                Image(systemName: "chevron.right")
            }.disabled((page + 1) * pageSize >= result.total)
        }
        .tint(Theme.accent)
        .padding(.vertical, 6)
    }

    // MARK: load

    private func loadDatabases() async {
        loading = true; error = nil
        do {
            databases = try await link.fetchDatabases()
            let pick = databases.first(where: { $0.name == "sessions.sqlite" }) ?? databases.first
            if let pick { await selectDB(pick.name) }
        } catch { self.error = friendly(error) }
        loading = false
    }

    private func selectDB(_ name: String) async {
        selectedDB = name
        selectedTable = ""
        result = DBRowsResponse(columns: [], rows: [], total: 0)
        do { tables = try await link.fetchDBTables(db: name) }
        catch { self.error = friendly(error) }
    }

    private func selectTable(_ name: String) async {
        selectedTable = name
        search = ""
        page = 0
        await loadRows()
    }

    private func loadRows() async {
        guard !selectedDB.isEmpty, !selectedTable.isEmpty else { return }
        loading = true; error = nil
        do {
            result = try await link.fetchDBRows(db: selectedDB, table: selectedTable,
                                                q: search, limit: pageSize, offset: page * pageSize)
        } catch { self.error = friendly(error) }
        loading = false
    }

    private func byteLabel(_ b: Int) -> String {
        if b > 1_048_576 { return String(format: "%.1f MB", Double(b) / 1_048_576) }
        if b > 1024 { return "\(b / 1024) KB" }
        return "\(b) B"
    }

    private func friendly(_ e: Error) -> String {
        (e as? MacLinkError)?.localizedDescription ?? e.localizedDescription
    }
}

/// One database row rendered as a stack of column → value lines. A leading
/// "title" line surfaces the most useful text column so rows are scannable.
private struct RowCard: View {
    let columns: [String]
    let values: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(columns.enumerated()), id: \.offset) { i, col in
                let val = i < values.count ? values[i] : ""
                if !val.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(col)
                            .font(.caption2.weight(.semibold).monospaced())
                            .foregroundStyle(Theme.accent)
                            .frame(width: 110, alignment: .leading)
                        Text(val)
                            .font(.caption2.monospaced())
                            .foregroundStyle(Theme.textPrimary)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
