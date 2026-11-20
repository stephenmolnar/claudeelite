import SwiftUI
import Foundation

// Ported from the macOS ClaudeElite `QuickReplies.swift`. The parsers are pure
// Foundation (copied verbatim); only the chip UI is re-themed for iOS. The
// Haiku fallback is intentionally omitted on the phone.

/// One suggested reply. `label` is the chip caption; `text` is what gets sent.
struct QuickReply: Identifiable, Hashable {
    let id = UUID()
    let label: String
    let text: String
}

/// One clickable item parsed out of a bulleted / numbered list.
struct PickableItem: Identifiable, Hashable {
    let id = UUID()
    let label: String
    let body: String
}

/// One approval candidate from a "✅ / ❌ each" style message.
struct DecisionSection: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let body: String
}

/// Optional extras attached to the chip bar for a specific assistant message.
struct QuickReplyExtras {
    var pickableItems: [PickableItem] = []
    var verb: String = "Do"
    var decisions: [DecisionSection] = []
    var hasDoAll: Bool { !pickableItems.isEmpty }
    var hasDecisions: Bool { !decisions.isEmpty }
}

/// Detects when an assistant message is offering an action or asking a
/// question and turns it into 1–3 tappable reply suggestions.
enum QuickReplies {
    static func extractReplies(from assistantText: String) -> [QuickReply] {
        let cleaned = stripCodeBlocks(assistantText)
        let tail = lastSentences(of: cleaned, count: 4)
        for pattern in patterns {
            if let r = pattern.match(tail) { return applyOrSplit(r) }
        }
        return []
    }

    // MARK: - Fast-path patterns

    private struct Pattern {
        let regex: String
        let build: (String) -> [QuickReply]

        func match(_ text: String) -> [QuickReply]? {
            guard let re = try? NSRegularExpression(pattern: regex, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let m = re.firstMatch(in: text, range: range) else { return nil }
            let captured: String
            if m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) {
                captured = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                captured = ""
            }
            return build(captured)
        }
    }

    private static let patterns: [Pattern] = [
        Pattern(regex: #"(?:\bis\s+(?:it|this|that)|\bare\s+(?:these|they|you)|\bdo\s+you\s+(?:want|need|prefer)|\bwould\s+you\s+(?:like|want|prefer))\s+([^?.!\n]+,\s*[^?.!\n]+)\?\s*$"#) { captured in
            let items = splitInlineOffers(captured)
            guard items.count >= 2 else { return [] }
            return items.compactMap { raw -> QuickReply? in
                var item = tidy(raw)
                for art in ["a ", "an ", "the "] {
                    if item.lowercased().hasPrefix(art) {
                        item = String(item.dropFirst(art.count))
                        break
                    }
                }
                guard !item.isEmpty, item.count <= 60 else { return nil }
                return QuickReply(label: chipLabel(item), text: item)
            }
        },
        Pattern(regex: #"want\s+(?:me|you)\s+to\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No, skip that for now"),
            ]
        },
        Pattern(regex: #"do\s+you\s+want\s+(?:me\s+to\s+)?([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No, skip that for now"),
            ]
        },
        Pattern(regex: #"should\s+(?:I|we)\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        Pattern(regex: #"want\s+to\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        Pattern(regex: #"shall\s+(?:I|we)\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        Pattern(regex: #"ready\s+(?:for\s+me\s+to\s+|to\s+)([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "Not yet", text: "Not yet"),
            ]
        },
        Pattern(regex: #"(?:just\s+)?say\s+the\s+word"#) { _ in
            [
                QuickReply(label: "Go ahead", text: "Yes, go ahead"),
                QuickReply(label: "Not yet", text: "Not yet"),
            ]
        },
        Pattern(regex: #"(?:just\s+)?(?:say|type|reply\s+with|respond\s+with)\s+["“']([^"”']{1,80})["”']"#) { action in
            let phrase = tidy(action)
            guard !phrase.isEmpty else { return [] }
            return [QuickReply(label: chipLabel("\u{201C}\(phrase)\u{201D}"), text: phrase)]
        },
        Pattern(regex: #"if\s+you(?:'d)?\s+(?:want|like)\s+([^.!?\n]{2,160}?)[,\s]+(?:say\s+the\s+word|let\s+me\s+know)"#) { captured in
            let items = splitInlineOffers(captured)
            guard !items.isEmpty else { return [] }
            return items.map { item in
                let text = "Yes, build \(item)"
                return QuickReply(label: chipLabel("Build \(item)"), text: text)
            }
        },
        Pattern(regex: #"if\s+you(?:'d)?\s+(?:want|like)(?:\s+[^,.!?\n]{1,80})?[,.]?\s+I(?:'ll|\s+can|\s+will|\s+could)\s+([^.!?\n]{2,80})"#) { action in
            let trimmed = tidy(action)
            guard !trimmed.isEmpty else { return [] }
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No thanks", text: "No, skip that for now"),
            ]
        },
        Pattern(regex: #"(?:^|\n)\s*I(?:'ll|\s+can|\s+could)\s+([^.!?\n]{2,80})\.\s*$"#) { action in
            let trimmed = tidy(action)
            guard !trimmed.isEmpty else { return [] }
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No thanks", text: "No, skip that for now"),
            ]
        },
        Pattern(regex: #"let\s+me\s+know\s+(?:if|when)\s+([^.!?]+)[.?!]"#) { action in
            let trimmed = tidy(action)
            return [QuickReply(label: chipLabel("Yes — \(trimmed)"), text: "Yes — \(trimmed)")]
        },
        Pattern(regex: #"\bcontinue\??\s*$"#) { _ in
            [QuickReply(label: "Continue", text: "Continue")]
        },
        Pattern(regex: #"\bproceed\??\s*$"#) { _ in
            [QuickReply(label: "Proceed", text: "Yes, proceed")]
        },
        Pattern(regex: #"\?\s*$"#) { _ in
            [
                QuickReply(label: "Yes", text: "Yes"),
                QuickReply(label: "No", text: "No"),
            ]
        },
    ]

    // MARK: - Helpers

    private static func tidy(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = t.last, ".,;:".contains(last) { t.removeLast() }
        return t
    }

    private static func chipLabel(_ s: String) -> String {
        let max = 34
        if s.count <= max { return s }
        return String(s.prefix(max - 1)) + "…"
    }

    private static func applyOrSplit(_ replies: [QuickReply]) -> [QuickReply] {
        var out: [QuickReply] = []
        for r in replies {
            if let alts = splitOrAlternatives(r.text) {
                for raw in alts {
                    let cleaned = tidy(raw).capitalizedFirst
                    guard !cleaned.isEmpty else { continue }
                    out.append(QuickReply(label: chipLabel(cleaned), text: cleaned))
                }
            } else {
                out.append(r)
            }
        }
        return out
    }

    private static func splitOrAlternatives(_ text: String) -> [String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return nil }
        if let r = trimmed.range(of: ", or ", options: .caseInsensitive) {
            let a = String(trimmed[..<r.lowerBound])
            let b = String(trimmed[r.upperBound...])
            return cleanOrPair(a, b)
        }
        if let r = trimmed.range(of: " or ", options: .caseInsensitive) {
            let a = String(trimmed[..<r.lowerBound])
            let b = String(trimmed[r.upperBound...])
            let aWords = a.split(whereSeparator: { $0.isWhitespace }).count
            let bWords = b.split(whereSeparator: { $0.isWhitespace }).count
            guard aWords >= 3, bWords >= 3 else { return nil }
            return cleanOrPair(a, b)
        }
        return nil
    }

    private static func cleanOrPair(_ a: String, _ b: String) -> [String]? {
        let left = tidy(a)
        let right = tidy(b)
        guard !left.isEmpty, !right.isEmpty else { return nil }
        return [left, right]
    }

    private static func splitInlineOffers(_ text: String) -> [String] {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ",;:".contains(last) { s.removeLast() }
        let sep = "\u{0001}"
        let normalized = s
            .replacingOccurrences(of: ", and ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: ", or ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: " and ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: " or ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: ", ", with: sep)
        return normalized
            .components(separatedBy: sep)
            .map { tidy($0) }
            .filter { !$0.isEmpty }
    }

    private static func stripCodeBlocks(_ s: String) -> String {
        let re = try? NSRegularExpression(pattern: "```[\\s\\S]*?```", options: [])
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re?.stringByReplacingMatches(in: s, range: range, withTemplate: " ") ?? s
    }

    // MARK: - Approval-grid detection

    static func extractDecisionGrid(from assistantText: String) -> QuickReplyExtras? {
        let cleaned = stripCodeBlocks(assistantText)
        let lower = cleaned.lowercased()
        let approveHint: [String] = [
            "\u{2705}", "\u{274c}",
            "approve or reject", "approve/reject", "approve each",
            "reject each", "yes/no each", "✓/✗ each", "please ✅", "please ❌",
        ]
        guard approveHint.contains(where: { lower.contains($0.lowercased()) }) else { return nil }
        let sections = splitHRSections(cleaned)
        guard sections.count >= 2 else { return nil }
        var decisions: [DecisionSection] = []
        for section in sections {
            guard let title = sectionTitle(section) else { continue }
            decisions.append(DecisionSection(title: title, body: section))
        }
        guard decisions.count >= 2 else { return nil }
        return QuickReplyExtras(decisions: decisions)
    }

    private static func splitHRSections(_ text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(?m)^\s*-{3,}\s*$"#, options: []) else { return [] }
        var parts: [String] = []
        var lastEnd = text.startIndex
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        re.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m = m, let r = Range(m.range, in: text) else { return }
            let chunk = String(text[lastEnd..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { parts.append(chunk) }
            lastEnd = r.upperBound
        }
        let tail = String(text[lastEnd..<text.endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func sectionTitle(_ section: String) -> String? {
        let lines = section.components(separatedBy: "\n")
        for raw in lines.prefix(6) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.range(of: #"^(Issue|Question|Item|Step|Fix|Task|Part)\s+[^\s—:–\-]+[—:–\-]?\s*"#,
                          options: .regularExpression) != nil {
                return chipLabel(line.replacingOccurrences(of: "**", with: ""))
            }
            if line.hasPrefix("### ") { return chipLabel(String(line.dropFirst(4))) }
            if line.hasPrefix("## ") { return chipLabel(String(line.dropFirst(3))) }
            if line.hasPrefix("# ") { return chipLabel(String(line.dropFirst(2))) }
            if let re = try? NSRegularExpression(pattern: #"^\*\*([^*]{3,100})\*\*"#),
               let m = re.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
               m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: line) {
                return chipLabel(String(line[r]))
            }
        }
        if let first = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let clause = String(first.prefix(80)).replacingOccurrences(of: "**", with: "")
            return chipLabel(clause)
        }
        return nil
    }

    // MARK: - Pickable-list detection

    static func extractPickableList(from assistantText: String) -> QuickReplyExtras? {
        let cleaned = stripCodeBlocks(assistantText)
        let items = parseListItems(cleaned)
        guard items.count >= 3 else { return nil }
        let lower = cleaned.lowercased()
        let solicit: [String] = [
            "let me know which", "let me know if", "let me know when",
            "which to build", "which one", "which ones", "which should i",
            "which should we", "which do you want", "what to build next",
            "what next", "what should i", "what should we",
            "say the word", "pick which", "say which", "tell me which",
            "any of these", "any of those", "any of them",
            "grab you", "catch your eye", "catches your eye",
            "interest you", "sound good", "sound interesting",
            "appeal to you", "speak to you", "stand out",
            "different direction", "another direction",
        ]
        guard solicit.contains(where: { lower.contains($0) }) else { return nil }
        let verb = inferVerb(from: lower)
        return QuickReplyExtras(pickableItems: items, verb: verb)
    }

    private static func inferVerb(from lower: String) -> String {
        for v in ["build", "ship", "wire up", "add", "implement", "fix", "scaffold", "try", "do"] {
            if lower.contains(v) { return v.capitalizedFirst }
        }
        return "Do"
    }

    private static func parseListItems(_ text: String) -> [PickableItem] {
        let lines = text.components(separatedBy: "\n")
        var items: [PickableItem] = []
        for raw in lines {
            let t = raw.drop(while: { $0 == " " || $0 == "\t" })
            var body: String?
            if t.hasPrefix("- ") { body = String(t.dropFirst(2)) }
            else if t.hasPrefix("* ") { body = String(t.dropFirst(2)) }
            else if let re = try? NSRegularExpression(pattern: #"^\d+\.\s+(.+)$"#),
                    let m = re.firstMatch(in: String(t), range: NSRange(location: 0, length: t.utf16.count)),
                    m.numberOfRanges > 1,
                    let r = Range(m.range(at: 1), in: String(t)) {
                body = String(String(t)[r])
            }
            guard var bullet = body?.trimmingCharacters(in: .whitespaces), !bullet.isEmpty else { continue }
            if bullet.allSatisfy({ "-—–·…".contains($0) }) { continue }
            let label = conciseLabel(bullet)
            bullet = bullet.replacingOccurrences(of: "**", with: "")
            items.append(PickableItem(label: label, body: bullet))
        }
        return items
    }

    private static func conciseLabel(_ body: String) -> String {
        if let re = try? NSRegularExpression(pattern: #"^\*\*([^*]{1,60})\*\*"#),
           let m = re.firstMatch(in: body, range: NSRange(location: 0, length: body.utf16.count)),
           m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: body) {
            return chipLabel(String(body[r]))
        }
        let terminators: [Character] = ["—", "–", ":", ".", "(", "-"]
        var end = body.endIndex
        for ch in terminators {
            if let idx = body.firstIndex(of: ch), idx < end { end = idx }
        }
        var head = String(body[..<end]).trimmingCharacters(in: .whitespaces)
        if head.isEmpty {
            let words = body.split(whereSeparator: { $0.isWhitespace }).prefix(6)
            head = words.joined(separator: " ")
        }
        head = head.replacingOccurrences(of: "**", with: "")
        return chipLabel(head)
    }

    private static func lastSentences(of s: String, count n: Int) -> String {
        let parts = s.split(whereSeparator: { ".!?\n".contains($0) })
        guard !parts.isEmpty else { return s }
        let pick = parts.suffix(n).joined(separator: ". ")
        if let last = s.last, ".!?".contains(last) {
            return pick + String(last)
        }
        return pick
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Combined quick-reply UI

/// Renders whichever quick-reply affordance applies to an assistant message:
/// a decision (✅/❌) grid, a pickable multi-select list, or a plain reply-chip
/// bar. Returns nothing (collapses) when the message isn't actionable.
struct QuickReplyStack: View {
    let assistantText: String
    let onSend: (String) -> Void

    var body: some View {
        if let grid = QuickReplies.extractDecisionGrid(from: assistantText), grid.hasDecisions {
            DecisionGridBar(decisions: grid.decisions, onSend: onSend)
        } else if let pick = QuickReplies.extractPickableList(from: assistantText), pick.hasDoAll {
            PickableListBar(extras: pick, onSend: onSend)
        } else {
            let replies = QuickReplies.extractReplies(from: assistantText)
            if !replies.isEmpty {
                QuickReplyBar(replies: replies) { onSend($0.text) }
            }
        }
    }
}

struct QuickReplyBar: View {
    let replies: [QuickReply]
    let onPick: (QuickReply) -> Void

    var body: some View {
        ChipFlow(spacing: 6, lineSpacing: 4) {
            ForEach(replies) { r in
                Button { onPick(r) } label: {
                    Text(r.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.accent)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Theme.accent.opacity(0.10))
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Theme.accent.opacity(0.5), lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct PickableListBar: View {
    let extras: QuickReplyExtras
    let onSend: (String) -> Void

    @State private var picked: Set<UUID> = []

    private var selectedItems: [PickableItem] { extras.pickableItems.filter { picked.contains($0.id) } }
    private var selectedMessage: String {
        "\(extras.verb) the following:\n\n" + selectedItems.map { "- \($0.body)" }.joined(separator: "\n")
    }
    private var allMessage: String {
        "\(extras.verb) all of these:\n\n" + extras.pickableItems.map { "- \($0.body)" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SolidActionChip(label: "\(extras.verb) all", systemImage: "checkmark.circle.fill") { onSend(allMessage) }
                if !picked.isEmpty {
                    SolidActionChip(label: "\(extras.verb) \(picked.count)", systemImage: "paperplane.fill") {
                        let msg = selectedMessage; picked.removeAll(); onSend(msg)
                    }
                    Button { picked.removeAll() } label: {
                        Text("clear").font(.system(size: 11, weight: .medium))
                            .foregroundColor(Theme.textMuted).padding(.horizontal, 6).padding(.vertical, 4)
                    }.buttonStyle(.plain)
                }
                Spacer()
            }
            ChipFlow(spacing: 5, lineSpacing: 4) {
                ForEach(extras.pickableItems) { item in
                    let on = picked.contains(item.id)
                    Button {
                        if on { picked.remove(item.id) } else { picked.insert(item.id) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11, weight: .semibold))
                            Text(item.label).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.tail)
                        }
                        .foregroundColor(on ? Theme.accent : Theme.textPrimary.opacity(0.85))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(on ? Theme.accent.opacity(0.12) : Theme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .stroke(on ? Theme.accent.opacity(0.55) : Theme.surfaceRaised, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct DecisionGridBar: View {
    let decisions: [DecisionSection]
    let onSend: (String) -> Void

    enum Choice { case approve, reject }
    @State private var choices: [UUID: Choice] = [:]

    private var anyChoice: Bool { !choices.isEmpty }
    private var composedMessage: String {
        var lines: [String] = ["Decisions:"]
        for d in decisions {
            switch choices[d.id] {
            case .approve: lines.append("- ✅ \(d.title)")
            case .reject:  lines.append("- ❌ \(d.title)")
            case nil: break
            }
        }
        return lines.joined(separator: "\n")
    }
    private var approveAllMessage: String {
        "Approve all:\n" + decisions.map { "- ✅ \($0.title)" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SolidActionChip(label: "✅ Approve all", systemImage: "checkmark.circle.fill") { onSend(approveAllMessage) }
                if anyChoice {
                    SolidActionChip(label: "Send", systemImage: "paperplane.fill") {
                        let msg = composedMessage; choices.removeAll(); onSend(msg)
                    }
                    Button { choices.removeAll() } label: {
                        Text("clear").font(.system(size: 11)).foregroundColor(Theme.textMuted)
                            .padding(.horizontal, 6).padding(.vertical, 4)
                    }.buttonStyle(.plain)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(decisions) { d in
                    DecisionRow(title: d.title, choice: choices[d.id],
                                onApprove: { choices[d.id] = choices[d.id] == .approve ? nil : .approve },
                                onReject: { choices[d.id] = choices[d.id] == .reject ? nil : .reject })
                }
            }
        }
    }
}

private struct DecisionRow: View {
    let title: String
    let choice: DecisionGridBar.Choice?
    let onApprove: () -> Void
    let onReject: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12)).foregroundColor(Theme.textPrimary)
                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onApprove) {
                Text("✅").font(.system(size: 13)).padding(.horizontal, 7).padding(.vertical, 4)
                    .background(choice == .approve ? Theme.ok.opacity(0.22) : Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(choice == .approve ? Theme.ok.opacity(0.7) : Theme.surfaceRaised, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain)
            Button(action: onReject) {
                Text("❌").font(.system(size: 13)).padding(.horizontal, 7).padding(.vertical, 4)
                    .background(choice == .reject ? Theme.danger.opacity(0.22) : Color.clear)
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(choice == .reject ? Theme.danger.opacity(0.7) : Theme.surfaceRaised, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain)
        }
        .padding(.vertical, 1)
    }
}

private struct SolidActionChip: View {
    let label: String
    let systemImage: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage).font(.system(size: 11, weight: .bold))
                Text(label).font(.system(size: 12, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(LinearGradient(colors: [Theme.accent, Theme.accentBright], startPoint: .top, endPoint: .bottom))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}

/// Flow layout so chips wrap to a new line instead of clipping.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, contentWidth: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > maxWidth && x > 0 {
                contentWidth = max(contentWidth, x - spacing); x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            x += s.width + spacing; lineHeight = max(lineHeight, s.height)
        }
        contentWidth = max(contentWidth, x - spacing)
        return CGSize(width: contentWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = bounds.minX, y: CGFloat = bounds.minY, lineHeight: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.minX + maxWidth && x > bounds.minX {
                x = bounds.minX; y += lineHeight + lineSpacing; lineHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; lineHeight = max(lineHeight, s.height)
        }
    }
}
