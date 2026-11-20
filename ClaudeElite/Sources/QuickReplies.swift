import SwiftUI
import Foundation

/// One suggested reply. `label` is the short chip caption; `text` is what
/// gets composed into the input when clicked.
struct QuickReply: Identifiable, Hashable {
    let id = UUID()
    let label: String
    let text: String
}

/// One clickable item parsed out of a bulleted / numbered list in an
/// assistant message. Powers the multi-select "pick items to build" UI.
struct PickableItem: Identifiable, Hashable {
    let id = UUID()
    /// Short chip label (bold prefix, or first ~6 words of the bullet body).
    let label: String
    /// Full bullet body — what gets composed when the item is picked.
    let body: String
}

/// One approval candidate from a "✅ / ❌ each" style message. Rendered as
/// a row in the decision grid with per-item ✅ / ❌ buttons.
struct DecisionSection: Identifiable, Hashable {
    let id = UUID()
    let title: String   // short display name (e.g. "Issue 1a — GitHub repo tree…")
    let body: String    // full section text for the reply payload
}

/// Optional extras attached to the chip bar for a specific assistant message.
/// Supports: pickable list (multi-select "do all"), approval grid (✅/❌
/// per section).
struct QuickReplyExtras {
    var pickableItems: [PickableItem] = []
    var verb: String = "Do"
    var decisions: [DecisionSection] = []
    var hasDoAll: Bool { !pickableItems.isEmpty }
    var hasDecisions: Bool { !decisions.isEmpty }
}

/// Detects when an assistant message is offering the user an action or
/// asking a question, and turns it into 1–3 tappable reply suggestions.
///
/// Fast path: hand-written regex patterns cover the common "want me to X?",
/// "should I X?", "continue?", "yes/no ?" shapes.
/// Fallback path (optional): send the message to claude-haiku for
/// suggestions when the fast path finds nothing but the message is clearly
/// a question.
enum QuickReplies {
    /// Regex-based extraction. Pure, cheap, synchronous.
    static func extractReplies(from assistantText: String) -> [QuickReply] {
        let cleaned = stripCodeBlocks(assistantText)
        // Only look at the last ~4 sentences — questions live near the tail.
        let tail = lastSentences(of: cleaned, count: 4)

        for pattern in patterns {
            if let r = pattern.match(tail) { return applyOrSplit(r) }
        }

        // Final sentence ends in "?" but we couldn't parse a predicate —
        // return nothing so the Haiku fallback can try.
        return []
    }

    /// Runs the Haiku fallback when regex fails and the message ends in "?".
    /// Returns [] if the API key is missing, the request fails, or the
    /// message doesn't look like a question at all.
    static func fetchHaikuReplies(for assistantText: String) async -> [QuickReply] {
        let tail = lastSentences(of: stripCodeBlocks(assistantText), count: 6)
        guard tail.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") else { return [] }
        guard let key = try? Keychain.get(account: "anthropic-api-key",
                                          service: Keychain.serviceClaudeElite),
              !key.isEmpty
        else { return [] }

        let sys = """
        You read a single assistant message and decide if it contains a direct \
        question or action offer to the user. If yes, return up to 3 reply chips \
        the user could tap. Each chip has a short `label` (<= 30 chars) and a \
        `text` the user would actually send. Be contextual: if the message asks \
        "want me to use ce_deploy.sh?", a chip is {label:"Yes, use ce_deploy.sh", \
        text:"Yes, use ce_deploy.sh"}. If the message is not asking anything, \
        return an empty list. Return ONLY valid JSON of shape \
        {"replies":[{"label":"...","text":"..."}]}. No prose, no code fences.
        """
        let body: [String: Any] = [
            "model": "claude-haiku-4-5-20251001",
            "max_tokens": 200,
            "system": sys,
            "messages": [["role": "user", "content": tail]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = 8
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let text = content.first?["text"] as? String
        else { return [] }

        return applyOrSplit(parseRepliesJSON(text))
    }

    /// Pulls {replies: [{label, text}]} out of Haiku's raw text. Tolerates
    /// surrounding whitespace but rejects messages with leading prose.
    private static func parseRepliesJSON(_ raw: String) -> [QuickReply] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["replies"] as? [[String: Any]]
        else { return [] }
        return arr.compactMap { dict in
            guard let l = dict["label"] as? String,
                  let t = dict["text"] as? String,
                  !l.isEmpty, !t.isEmpty
            else { return nil }
            return QuickReply(label: String(l.prefix(40)), text: t)
        }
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
        // "is it a macOS app, backend service, script, or something else?" —
        // option-list question anchored on a lead-in phrase ("is it/this",
        // "are these/they", "do you want", "would you like", etc.). Only the
        // text *after* the lead-in becomes chips, so surrounding prose like
        // "What's the project — rough idea, problem it solves, and is it
        // a macOS app, ..." doesn't pollute the first chip. Requires at
        // least one comma in the captured portion so single-option ("is it
        // ready?") and binary ("is it X or Y?") cases fall through to the
        // existing patterns / applyOrSplit.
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
        // "want me to X?" / "want you to X?"
        Pattern(regex: #"want\s+(?:me|you)\s+to\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No, skip that for now"),
            ]
        },
        // "do you want (me) to X?"
        Pattern(regex: #"do\s+you\s+want\s+(?:me\s+to\s+)?([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No, skip that for now"),
            ]
        },
        // "should I X?" / "should we X?"
        Pattern(regex: #"should\s+(?:I|we)\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        // "want to X?" / "want to proceed?"
        Pattern(regex: #"want\s+to\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        // "shall I/we X?"
        Pattern(regex: #"shall\s+(?:I|we)\s+([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No", text: "No"),
            ]
        },
        // "ready to X?" / "ready for me to X?"
        Pattern(regex: #"ready\s+(?:for\s+me\s+to\s+|to\s+)([^?.!]+)\?"#) { action in
            let trimmed = tidy(action)
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "Not yet", text: "Not yet"),
            ]
        },
        // "say the word" / "just say the word" — implicit yes prompt
        Pattern(regex: #"(?:just\s+)?say\s+the\s+word"#) { _ in
            [
                QuickReply(label: "Go ahead", text: "Yes, go ahead"),
                QuickReply(label: "Not yet", text: "Not yet"),
            ]
        },
        // `say "<phrase>"` / `say '<phrase>'` / `type "<phrase>"` /
        // `reply with "<phrase>"` / `just say "<phrase>"` — the model is
        // literally telling the user what to say back. Chip auto-sends that
        // exact phrase.
        Pattern(regex: #"(?:just\s+)?(?:say|type|reply\s+with|respond\s+with)\s+["“']([^"”']{1,80})["”']"#) { action in
            let phrase = tidy(action)
            guard !phrase.isEmpty else { return [] }
            return [QuickReply(label: chipLabel("\u{201C}\(phrase)\u{201D}"), text: phrase)]
        },
        // "if you want X, say the word" / "if you'd like X, let me know" —
        // an inline offer with the action phrased as "X" rather than "I can
        // Y". Split the captured phrase on commas / "and" / "or" so
        // "if you want A, B, or C, say the word" produces one chip per
        // option. Kept BEFORE the "I can Y" variant so it takes precedence
        // when both terminators appear.
        Pattern(regex: #"if\s+you(?:'d)?\s+(?:want|like)\s+([^.!?\n]{2,160}?)[,\s]+(?:say\s+the\s+word|let\s+me\s+know)"#) { captured in
            let items = splitInlineOffers(captured)
            guard !items.isEmpty else { return [] }
            return items.map { item in
                let text = "Yes, build \(item)"
                return QuickReply(label: chipLabel("Build \(item)"), text: text)
            }
        },
        // "if you want X(,) I can/will/'ll Y" / "if you'd like X, I can Y" —
        // the model is offering an optional follow-up action. Chip auto-sends
        // "Yes, <action>" and a decline option.
        Pattern(regex: #"if\s+you(?:'d)?\s+(?:want|like)(?:\s+[^,.!?\n]{1,80})?[,.]?\s+I(?:'ll|\s+can|\s+will|\s+could)\s+([^.!?\n]{2,80})"#) { action in
            let trimmed = tidy(action)
            guard !trimmed.isEmpty else { return [] }
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No thanks", text: "No, skip that for now"),
            ]
        },
        // Bare "I can X" / "I'll X" / "I could X" offer at message tail —
        // matches only when it's clearly the final sentence so we don't
        // fire on narrative prose ("I can see the error…"). Requires an
        // ending period or end-of-message.
        Pattern(regex: #"(?:^|\n)\s*I(?:'ll|\s+can|\s+could)\s+([^.!?\n]{2,80})\.\s*$"#) { action in
            let trimmed = tidy(action)
            guard !trimmed.isEmpty else { return [] }
            return [
                QuickReply(label: chipLabel("Yes, \(trimmed)"), text: "Yes, \(trimmed)"),
                QuickReply(label: "No thanks", text: "No, skip that for now"),
            ]
        },
        // "let me know" / "let me know if" — passive offer
        Pattern(regex: #"let\s+me\s+know\s+(?:if|when)\s+([^.!?]+)[.?!]"#) { action in
            let trimmed = tidy(action)
            return [QuickReply(label: chipLabel("Yes — \(trimmed)"), text: "Yes — \(trimmed)")]
        },
        // Bare "continue?" / "continue." near the end
        Pattern(regex: #"\bcontinue\??\s*$"#) { _ in
            [QuickReply(label: "Continue", text: "Continue")]
        },
        // "proceed?" at end
        Pattern(regex: #"\bproceed\??\s*$"#) { _ in
            [QuickReply(label: "Proceed", text: "Yes, proceed")]
        },
        // Generic tail "?" — let the Haiku fallback handle it, but give a
        // yes/no default so something always appears if the user has the
        // fallback disabled.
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
        // Drop trailing punctuation that slipped past the regex.
        while let last = t.last, ".,;:".contains(last) { t.removeLast() }
        return t
    }

    private static func chipLabel(_ s: String) -> String {
        let max = 34
        if s.count <= max { return s }
        return String(s.prefix(max - 1)) + "…"
    }

    /// Walk a list of generated chips and, for any chip whose text reads as
    /// "X, or Y" (two offered alternatives), replace it with two chips — one
    /// per alternative. "Yes, retry the edit, or commit the change" becomes
    /// ["Yes, retry the edit", "Commit the change"].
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

    /// If `text` reads as two alternatives joined by "or", return both halves.
    /// `, or ` is a strong split signal; bare ` or ` only splits when both
    /// halves are multi-word phrases so "two or three retries" stays intact.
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

    /// Split an "if you want X, Y, or Z" capture into individual offered
    /// items. Handles commas, "and", "or", and Oxford-comma "A, B, and C".
    private static func splitInlineOffers(_ text: String) -> [String] {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ",;:".contains(last) { s.removeLast() }
        // Replace separators with a sentinel we can split on safely.
        let sep = "\u{0001}"
        let normalized = s
            .replacingOccurrences(of: ", and ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: ", or ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: " and ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: " or ", with: sep, options: .caseInsensitive)
            .replacingOccurrences(of: ", ", with: sep)
        let parts = normalized
            .components(separatedBy: sep)
            .map { tidy($0) }
            .filter { !$0.isEmpty }
        return parts
    }

    private static func stripCodeBlocks(_ s: String) -> String {
        // Remove ```...``` blocks so "what's the plan?" inside a code sample
        // doesn't falsely trigger. Keep inline `code` since it's usually part
        // of the surrounding prose.
        let re = try? NSRegularExpression(pattern: "```[\\s\\S]*?```", options: [])
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return re?.stringByReplacingMatches(in: s, range: range, withTemplate: " ") ?? s
    }

    // MARK: - Approval-grid detection

    /// If the assistant message is asking the user to ✅/❌ each of a set
    /// of options (a `---`-separated document), returns one DecisionSection
    /// per section. Triggers on `✅ / ❌`, `approve / reject`, `yes/no each`
    /// style solicits.
    static func extractDecisionGrid(from assistantText: String) -> QuickReplyExtras? {
        let cleaned = stripCodeBlocks(assistantText)
        let lower = cleaned.lowercased()
        let approveHint: [String] = [
            "\u{2705}", "\u{274c}",       // literal ✅ ❌
            "approve or reject",
            "approve/reject",
            "approve each",
            "reject each",
            "yes/no each",
            "✓/✗ each",
            "please ✅",
            "please ❌",
        ]
        guard approveHint.contains(where: { lower.contains($0.lowercased()) }) else { return nil }

        let sections = splitHRSections(cleaned)
        // Need at least 2 `---` separated sections for the grid to be useful.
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
        // Split on a line that's only dashes (3+) — the markdown `---` rule.
        guard let re = try? NSRegularExpression(
            pattern: #"(?m)^\s*-{3,}\s*$"#, options: []
        ) else { return [] }
        var parts: [String] = []
        var lastEnd = text.startIndex
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        re.enumerateMatches(in: text, range: full) { m, _, _ in
            guard let m = m, let r = Range(m.range, in: text) else { return }
            let chunk = String(text[lastEnd..<r.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { parts.append(chunk) }
            lastEnd = r.upperBound
        }
        let tail = String(text[lastEnd..<text.endIndex])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    /// Pull a concise title out of a section. Priority: explicit "Issue Xa —
    /// …" / markdown headers (`##`, `###`) / first bold run / first clause.
    private static func sectionTitle(_ section: String) -> String? {
        let lines = section.components(separatedBy: "\n")
        for raw in lines.prefix(6) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // "Issue 1a — …" / "Question 1:" / similar
            if line.range(of: #"^(Issue|Question|Item|Step|Fix|Task|Part)\s+[^\s—:–\-]+[—:–\-]?\s*"#,
                          options: .regularExpression) != nil {
                return chipLabel(line.replacingOccurrences(of: "**", with: ""))
            }
            // Markdown header
            if line.hasPrefix("### ") { return chipLabel(String(line.dropFirst(4))) }
            if line.hasPrefix("## ") { return chipLabel(String(line.dropFirst(3))) }
            if line.hasPrefix("# ") { return chipLabel(String(line.dropFirst(2))) }
            // Bold-run at start
            if let re = try? NSRegularExpression(pattern: #"^\*\*([^*]{3,100})\*\*"#),
               let m = re.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)),
               m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: line) {
                return chipLabel(String(line[r]))
            }
        }
        // Fallback: first sentence / clause of the section.
        if let first = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let clause = String(first.prefix(80)).replacingOccurrences(of: "**", with: "")
            return chipLabel(clause)
        }
        return nil
    }

    // MARK: - Pickable-list detection

    /// If the assistant message has a bullet / numbered list of 3+ items AND
    /// reads like it's asking the user to pick something, return the items
    /// plus a verb hint ("Build", "Do", etc.) so the chip bar can render
    /// multi-select + "do all".
    static func extractPickableList(from assistantText: String) -> QuickReplyExtras? {
        let cleaned = stripCodeBlocks(assistantText)
        let items = parseListItems(cleaned)
        guard items.count >= 3 else { return nil }

        // Solicit phrase check — must appear somewhere in the message, not
        // just inside the bullets.
        let lower = cleaned.lowercased()
        let solicit: [String] = [
            "let me know which", "let me know if", "let me know when",
            "which to build", "which one", "which ones", "which should i",
            "which should we", "which do you want", "what to build next",
            "what next", "what should i", "what should we",
            "say the word", "pick which", "say which",
            "tell me which",
            // Conversational "pick from this menu" prompts at the tail of a
            // brainstorm list — "Any of these grab you?", "Catch your eye?",
            // "Sound good?", "Or want a different direction?".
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

    /// Parse bullet (`- ` / `* `) and numbered (`1. `) list items from an
    /// assistant message, returning short labels + full bodies.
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
            // Skip visual-separator-only bullets ("---", "…", etc.).
            if bullet.allSatisfy({ "-—–·…".contains($0) }) { continue }
            // Strip leading markdown (`**Foo**`) from display label.
            let label = conciseLabel(bullet)
            // Normalize bolds in the body so the composed message reads cleanly.
            bullet = bullet.replacingOccurrences(of: "**", with: "")
            items.append(PickableItem(label: label, body: bullet))
        }
        return items
    }

    /// Turn a bullet body into a short chip label. Prefers the bold prefix
    /// if present, else the first clause / ~6 words.
    private static func conciseLabel(_ body: String) -> String {
        // **Foo** — description
        if let re = try? NSRegularExpression(pattern: #"^\*\*([^*]{1,60})\*\*"#),
           let m = re.firstMatch(in: body, range: NSRange(location: 0, length: body.utf16.count)),
           m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: body) {
            return chipLabel(String(body[r]))
        }
        // First chunk before — / : / . — whichever comes first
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
        // Preserve the final punctuation from the original.
        if let last = s.last, ".!?".contains(last) {
            return pick + String(last)
        }
        return pick
    }
}

// MARK: - UI helpers

private extension String {
    var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}

/// Multi-select chip bar for list-picking situations. Renders one toggle
/// chip per parsed list item, a primary "Do all <verb>" chip, and — once
/// the user has picked ≥1 item — a "Do selected" chip that auto-sends a
/// composed message like "Do X, Y, Z".
struct PickableListBar: View {
    let extras: QuickReplyExtras
    let onSend: (String) -> Void

    @State private var picked: Set<UUID> = []

    private var selectedItems: [PickableItem] {
        extras.pickableItems.filter { picked.contains($0.id) }
    }

    private var selectedMessage: String {
        let lines = selectedItems.map { "- \($0.body)" }
        return "\(extras.verb) the following:\n\n\(lines.joined(separator: "\n"))"
    }

    private var allMessage: String {
        let lines = extras.pickableItems.map { "- \($0.body)" }
        return "\(extras.verb) all of these:\n\n\(lines.joined(separator: "\n"))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header row: action chips pinned at top.
            HStack(spacing: 6) {
                SolidActionChip(label: "\(extras.verb) all", systemImage: "checkmark.circle.fill") {
                    onSend(allMessage)
                }
                if !picked.isEmpty {
                    SolidActionChip(
                        label: "\(extras.verb) \(picked.count) selected",
                        systemImage: "paperplane.fill"
                    ) {
                        let msg = selectedMessage
                        picked.removeAll()
                        onSend(msg)
                    }
                    Button {
                        picked.removeAll()
                    } label: {
                        Text("clear")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(Theme.dimText)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            // Item chips — toggle-on to queue into the "do selected" action.
            ChipFlow(spacing: 5, lineSpacing: 4) {
                ForEach(extras.pickableItems) { item in
                    let on = picked.contains(item.id)
                    Button {
                        if on { picked.remove(item.id) } else { picked.insert(item.id) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 10, weight: .semibold))
                            Text(item.label)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundColor(on ? Theme.claudeOrange : Theme.text.opacity(0.8))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(on ? Theme.claudeOrange.opacity(0.12) : Theme.surfaceBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .stroke(on ? Theme.claudeOrange.opacity(0.55) : Theme.border.opacity(0.7),
                                        lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .help(item.body)
                }
            }
        }
    }
}

/// Per-section ✅ / ❌ grid for approval-style messages. Each row carries a
/// tri-state (none / approved / rejected). "Approve all" / "Reject all"
/// macros set every row. "Send decisions" fires the composed summary.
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
            case nil:      break   // skip undecided rows silently
            }
        }
        return lines.joined(separator: "\n")
    }

    private var approveAllMessage: String {
        "Approve all:\n" + decisions.map { "- ✅ \($0.title)" }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                SolidActionChip(label: "✅ Approve all", systemImage: "checkmark.circle.fill") {
                    onSend(approveAllMessage)
                }
                Button {
                    for d in decisions { choices[d.id] = .approve }
                } label: {
                    Text("✅ all · review")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.claudeOrange.opacity(0.5)))
                }
                .buttonStyle(.plain)
                .help("Mark all approved — won't send until you press Send")
                if anyChoice {
                    SolidActionChip(label: "Send", systemImage: "paperplane.fill") {
                        let msg = composedMessage
                        choices.removeAll()
                        onSend(msg)
                    }
                    Button {
                        choices.removeAll()
                    } label: {
                        Text("clear")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                    }.buttonStyle(.plain)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(decisions) { d in
                    DecisionRow(
                        title: d.title,
                        choice: choices[d.id],
                        onApprove: {
                            choices[d.id] = choices[d.id] == .approve ? nil : .approve
                        },
                        onReject: {
                            choices[d.id] = choices[d.id] == .reject ? nil : .reject
                        }
                    )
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
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onApprove) {
                Text("✅")
                    .font(.system(size: 12))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(choice == .approve ? Color.green.opacity(0.22) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(choice == .approve ? Color.green.opacity(0.7) : Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Approve")
            Button(action: onReject) {
                Text("❌")
                    .font(.system(size: 12))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(choice == .reject ? Color.red.opacity(0.22) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(choice == .reject ? Color.red.opacity(0.7) : Theme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Reject")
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
                Image(systemName: systemImage).font(.system(size: 10, weight: .bold))
                Text(label).font(.system(size: 11, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(
                LinearGradient(colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                               startPoint: .top, endPoint: .bottom)
            )
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Quick-reply bar

struct QuickReplyBar: View {
    let replies: [QuickReply]
    let onPick: (QuickReply) -> Void

    var body: some View {
        // Wraps cleanly under any assistant bubble. No background — chips
        // sit on the terminal background with just their own pill shape.
        ChipFlow(spacing: 6, lineSpacing: 4) {
            ForEach(replies) { r in
                Button {
                    onPick(r)
                } label: {
                    Text(r.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.claudeOrange.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Theme.claudeOrange.opacity(0.5), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .help(r.text)
            }
        }
    }
}

/// Minimal flow layout so chips wrap to a new line when they exceed the
/// available width instead of clipping or scrolling.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, contentWidth: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > maxWidth && x > 0 {
                contentWidth = max(contentWidth, x - spacing)
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += s.width + spacing
            lineHeight = max(lineHeight, s.height)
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
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            lineHeight = max(lineHeight, s.height)
        }
    }
}
