import SwiftUI
import SQLite3

/// Cross-session index of every bookmarked message, with a full-text filter
/// on top. Clicking a row switches to that session.
struct StarredPane: View {
    let onOpen: (_ sessionId: UUID, _ eventId: UUID) -> Void
    @Bindable var bookmarks = BookmarksStore.shared
    @Bindable var store = SessionStore.shared
    @State private var filter: String = ""
    @State private var rows: [StarredRow] = []

    struct StarredRow: Identifiable, Equatable {
        let id: UUID            // event id
        let sessionId: UUID
        let sessionTitle: String
        let kind: ChatEventKind
        let text: String
        let timestamp: Date
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "star.fill")
                    .font(.system(size: 15))
                    .foregroundColor(Color(hex: "FFC857"))
                Text("Starred")
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundColor(Theme.text)
                Spacer()
                Text("\(bookmarks.bookmarkedIds.count)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "filter starred messages",
                                text: $filter, monospaced: true)
                    .frame(height: 22)
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(Theme.dimText).font(.system(size: 11))
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            if filteredRows.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "star")
                        .font(.system(size: 34))
                        .foregroundColor(Theme.dimText.opacity(0.5))
                    Text(bookmarks.bookmarkedIds.isEmpty
                         ? "No starred messages yet. Hover any message and click the ☆."
                         : "No matches for \"\(filter)\"")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dimText)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(filteredRows) { row in
                            StarredRowView(row: row) {
                                onOpen(row.sessionId, row.id)
                            } onUnstar: {
                                bookmarks.toggle(row.id)
                                refreshRows()
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
        .onAppear { refreshRows() }
        .onChange(of: bookmarks.bookmarkedIds) { _, _ in refreshRows() }
    }

    private var filteredRows: [StarredRow] {
        guard !filter.isEmpty else { return rows }
        let q = filter.lowercased()
        return rows.filter {
            $0.text.lowercased().contains(q) || $0.sessionTitle.lowercased().contains(q)
        }
    }

    /// Pull the current bookmark set and resolve each event from SQLite.
    private func refreshRows() {
        let ids = bookmarks.bookmarkedIds
        guard !ids.isEmpty else { rows = []; return }
        var built: [StarredRow] = []
        for row in store.sessions {
            let events = store.loadEvents(for: row.id)
            for e in events where ids.contains(e.id) {
                built.append(StarredRow(
                    id: e.id, sessionId: row.id, sessionTitle: row.title,
                    kind: e.kind, text: e.text, timestamp: e.timestamp
                ))
            }
        }
        built.sort { $0.timestamp > $1.timestamp }
        rows = built
    }
}

private struct StarredRowView: View {
    let row: StarredPane.StarredRow
    let onOpen: () -> Void
    let onUnstar: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: row.kind == .userMessage ? "person.circle.fill" : "sparkle")
                    .font(.system(size: 13))
                    .foregroundColor(row.kind == .userMessage ? Color(hex: "4A90E2") : Theme.claudeOrange)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(row.sessionTitle)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.text)
                            .lineLimit(1)
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dimText)
                        Text(dateString(row.timestamp))
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                        Spacer()
                        Button(action: onUnstar) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11))
                                .foregroundColor(Color(hex: "FFC857"))
                        }
                        .buttonStyle(.plain)
                        .help("Unstar")
                    }
                    Text(row.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(4)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText.opacity(0.5))
                    .padding(.top, 4)
            }
            .padding(10)
            .background(Theme.cardBg)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func dateString(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MMM d · h:mma"
        return f.string(from: d).lowercased()
    }
}
