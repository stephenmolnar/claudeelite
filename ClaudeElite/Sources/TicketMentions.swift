import SwiftUI
import AppKit

// MARK: - Detection

/// A typed-but-not-yet-resolved ticket reference at the end of the composer
/// text — e.g. the user has typed "BUG-c4" and is mid-token. Drives the
/// inline mention picker that pops above the composer.
struct TicketMentionMatch: Equatable {
    /// Ticket kind whose prefix the user typed (BUG → .bug, FEAT → .feature, …).
    let kind: TicketStore.Kind
    /// Characters typed after the dash (may be empty when they've just typed
    /// the dash). Used to filter the picker list.
    let query: String
    /// Range in the source string for the entire matched token, including
    /// "BUG-" and the trailing chars. Replaced wholesale when the user picks.
    let tokenRange: Range<String.Index>
}

enum TicketMentionDetector {
    /// Return a match if the very end of `text` looks like a typed ticket
    /// mention. Anchored at the cursor (we treat the end of the string as
    /// the cursor — good enough for the common case where the user is typing
    /// at the tail).
    static func detect(in text: String) -> TicketMentionMatch? {
        guard !text.isEmpty else { return nil }
        // Walk backward over identifier-like chars (letters / digits / "-" / "_").
        var idx = text.endIndex
        var distance = 0
        while idx > text.startIndex && distance < 32 {
            let prev = text.index(before: idx)
            let c = text[prev]
            let ok = c.isLetter || c.isNumber || c == "-" || c == "_"
            if !ok { break }
            idx = prev
            distance += 1
        }
        // Reject if the char immediately before the run is itself a letter or
        // digit — guards against matching "fooBUG-x" mid-word.
        if idx > text.startIndex {
            let prev = text.index(before: idx)
            let c = text[prev]
            if c.isLetter || c.isNumber { return nil }
        }
        let token = String(text[idx..<text.endIndex])
        // Need at least "K-" — a kind prefix followed by the dash.
        guard let dashOffset = token.firstIndex(of: "-") else { return nil }
        let prefix = String(token[..<dashOffset]).uppercased()
        let query = String(token[token.index(after: dashOffset)...])
        guard let kind = kind(forPrefix: prefix) else { return nil }
        // Only ASCII alnum allowed in the query; reject anything weirder.
        if query.contains(where: { !($0.isLetter || $0.isNumber) }) { return nil }
        return TicketMentionMatch(kind: kind, query: query, tokenRange: idx..<text.endIndex)
    }

    private static func kind(forPrefix prefix: String) -> TicketStore.Kind? {
        TicketStore.Kind.allCases.first(where: { $0.prefix == prefix })
    }
}

// MARK: - Picker dropdown

/// The mention autocomplete popover that floats above the composer when the
/// user is typing a `KIND-…` reference. Filters by the kind's project tickets,
/// matches the partial query against shortId/title/description.
struct TicketMentionDropdown: View {
    let match: TicketMentionMatch
    let projectId: UUID?
    let onPick: (TicketStore.Ticket) -> Void
    @Bindable var tickets = TicketStore.shared

    private var matches: [TicketStore.Ticket] {
        let pool: [TicketStore.Ticket]
        if let pid = projectId {
            pool = tickets.tickets(in: pid).filter { $0.kind == match.kind }
        } else {
            pool = tickets.tickets.filter { $0.kind == match.kind }
        }
        let q = match.query.lowercased()
        let filtered: [TicketStore.Ticket]
        if q.isEmpty {
            filtered = pool
        } else {
            filtered = pool.filter {
                $0.shortId.lowercased().contains(q)
                || $0.title.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
            }
        }
        // Open / in-progress first, newest first within each bucket.
        return filtered.sorted { a, b in
            let aOpen = a.status == .open || a.status == .inProgress
            let bOpen = b.status == .open || b.status == .inProgress
            if aOpen != bOpen { return aOpen }
            return a.updatedAt > b.updatedAt
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: match.kind.symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(match.kind.tint)
                Text("\(match.kind.label) reference")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.text)
                Text(match.query.isEmpty ? "\(match.kind.prefix)-…"
                                         : "\(match.kind.prefix)-\(match.query)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Spacer()
                Text("↩ to insert")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.cardBg)

            Divider().overlay(Theme.divider)

            if matches.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "ticket")
                        .font(.system(size: 11)).foregroundColor(Theme.dimText)
                    Text(projectId == nil
                         ? "no project attached to this session"
                         : (match.query.isEmpty
                            ? "no \(match.kind.label.lowercased()) tickets in this project yet"
                            : "no matches"))
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                }
                .padding(.horizontal, 10).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches.prefix(8)) { t in
                            Button(action: { onPick(t) }) {
                                TicketPickerRow(ticket: t, isSelected: false)
                            }
                            .buttonStyle(.plain)
                            Divider().overlay(Theme.divider.opacity(0.4))
                        }
                    }
                }
                .frame(maxHeight: matches.count > 4 ? 220 : CGFloat(matches.count) * 56)
            }
        }
        .background(Theme.terminalBg)
        .overlay(
            Rectangle().stroke(Theme.divider, lineWidth: 1)
        )
    }
}

// MARK: - Inline chip styling

/// Adds chip-like styling and a click target to ticket-shortId mentions found
/// in a chat-message attributed string. Mentions get bolded, tinted by kind,
/// painted with a subtle background, and wired up as clickable links so a
/// tap can reattach the ticket to the current composer.
enum TicketMentionStyler {
    /// Custom URL scheme used to encode "click on a ticket mention". The host
    /// is the ticket's short id; the receiving view turns it back into a
    /// ticket id and posts an attach notification.
    static let scheme = "claudeelite-ticket"

    /// Match any KIND-XXXX token where KIND is one of the registered ticket
    /// prefixes. The id portion is loose — letters/digits, 3-12 long — so we
    /// catch hand-typed references even if the live shortId pool moves on.
    static let pattern: NSRegularExpression = {
        let prefixes = TicketStore.Kind.allCases.map { $0.prefix }.joined(separator: "|")
        // Word boundaries on each side so "fooBUG-x" / "BUG-xbar" don't match.
        let raw = "(?<![A-Za-z0-9])(\(prefixes))-([A-Za-z0-9]{3,12})(?![A-Za-z0-9])"
        return try! NSRegularExpression(pattern: raw, options: [])
    }()

    /// Walks `attr` looking for ticket-mention patterns and rewrites their
    /// runs with chip styling + a click target. Resolves each match against
    /// the live TicketStore so unknown ids stay plain text.
    @MainActor
    static func apply(to attr: NSMutableAttributedString) {
        let plain = attr.string as NSString
        let full = NSRange(location: 0, length: plain.length)
        let matches = pattern.matches(in: attr.string, options: [], range: full)
        guard !matches.isEmpty else { return }
        // Iterate in reverse so range mutations on later matches don't shift
        // earlier ones (we're not actually changing length here, but keep the
        // pattern in case future styling inserts attachments).
        for m in matches.reversed() {
            let token = plain.substring(with: m.range)
            guard let ticket = TicketStore.shared.tickets.first(where: { $0.shortId == token }) else { continue }
            let kind = ticket.kind
            let tint = NSColor(kind.tint)
            let baseFont = (attr.attribute(.font, at: m.range.location, effectiveRange: nil) as? NSFont)
                ?? NSFont.systemFont(ofSize: 13)
            let bold = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
            let url = URL(string: "\(scheme)://\(ticket.id.uuidString)")!
            attr.addAttributes([
                .foregroundColor: tint,
                .font: bold,
                .backgroundColor: tint.withAlphaComponent(0.18),
                .link: url,
                .toolTip: "\(kind.label) \(ticket.shortId): \(ticket.title)\nClick to attach to your draft.",
                .underlineStyle: 0,
            ], range: m.range)
        }
    }
}

extension Notification.Name {
    /// Posted when the user clicks an inline ticket-mention chip. Payload:
    /// ["ticketId": UUID]. ChatView translates this into a sticky-attach on
    /// the active session.
    static let attachTicketToDraft = Notification.Name("ClaudeElite.attachTicketToDraft")
}
