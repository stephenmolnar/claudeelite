import Foundation
import SwiftUI
import AppKit

/// Heuristic classifier that scans a draft prompt and proposes a ticket to
/// be created from it. Drives the "Want to create a ticket?" banner above
/// the composer. Confidence-scored so we can hide noisy low-quality matches.
///
/// The classifier is intentionally rule-based (not LLM): it runs on every
/// keystroke and must be sub-millisecond. False positives are easy to
/// dismiss; false negatives just mean the user falls back to the manual
/// "+ attach ticket" flow they already had.
enum SmartTicketSuggest {

    struct Suggestion: Equatable {
        var kind: TicketStore.Kind
        var title: String
        var description: String
        var priority: TicketStore.Priority
        /// 0.0 (skip) … 1.0 (very confident). UI shows banner at >= 0.45.
        var confidence: Double
        /// Short human reason ("matched: crash, error, broken") — shown
        /// in the banner subline so the user understands why this kind
        /// was picked and can correct it with one click.
        var reason: String
    }

    // MARK: - Public entry point

    /// Returns nil if the draft is too short / too vague to bother the user.
    static func classify(_ raw: String) -> Suggestion? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 12 else { return nil }
        // Skip if the message is itself a slash command / shell-y thing —
        // those aren't tickets, they're commands the user is about to run.
        if text.hasPrefix("/") || text.hasPrefix("$") || text.hasPrefix("```") {
            return nil
        }
        let lower = text.lowercased()

        // Score every kind, take the winner above floor.
        var scored: [(TicketStore.Kind, Double, [String])] = []
        for kind in TicketStore.Kind.allCases {
            let (score, hits) = scoreKind(kind, lower: lower, raw: text)
            if score > 0 { scored.append((kind, score, hits)) }
        }
        guard let winner = scored.max(by: { $0.1 < $1.1 }) else { return nil }

        let confidence = min(1.0, winner.1)
        guard confidence >= 0.35 else { return nil }

        let priority = inferPriority(lower: lower, kind: winner.0)
        let title = draftTitle(text, kind: winner.0)
        let description = draftDescription(text, kind: winner.0)
        let reason = winner.2.isEmpty ? "matched \(winner.0.label.lowercased()) signal"
                                      : "matched: " + winner.2.prefix(3).joined(separator: ", ")

        return Suggestion(
            kind: winner.0,
            title: title,
            description: description,
            priority: priority,
            confidence: confidence,
            reason: reason
        )
    }

    // MARK: - Per-kind scoring

    /// Returns (score, matchedKeywords). Higher score = stronger signal.
    /// Keywords act as evidence — multiple hits stack.
    private static func scoreKind(_ kind: TicketStore.Kind, lower: String, raw: String) -> (Double, [String]) {
        var hits: [String] = []
        var score = 0.0

        func bump(_ amount: Double, _ kw: String) {
            score += amount
            hits.append(kw)
        }

        // Per-kind keyword tables. Tuned by hand — order doesn't matter,
        // just the set membership. Keep these as whole-word patterns where
        // possible to avoid "performance" matching "performant string".
        switch kind {
        case .bug:
            // Strong signals — explicit bug-y nouns.
            for kw in ["bug", "issue", "glitch", "defect", "regression"] {
                if containsWord(lower, kw) { bump(0.50, kw) }
            }
            // Symptom verbs / phrases.
            for kw in ["crash", "crashes", "crashing", "crashed",
                       "broken", "broke", "breaks",
                       "doesn't work", "does not work", "not working",
                       "stopped working", "stops working", "won't work",
                       "throws", "throwing", "throwed", "thrown",
                       "error", "errors", "errored", "exception", "stack trace",
                       "nil pointer", "null pointer", "segfault", "panic",
                       "wrong result", "wrong output", "wrong value",
                       "buggy", "fails", "failing", "failed", "failure",
                       "blank screen", "white screen", "black screen",
                       "freezes", "freezing", "frozen", "hangs", "hung",
                       "incorrect", "garbled", "corrupt", "corrupted",
                       "weird behavior", "weird behaviour",
                       "off by one", "off-by-one",
                       "not rendering", "not showing", "not displaying",
                       "doesn't render", "doesn't show", "doesn't display",
                       "missing data", "duplicate", "duplicated entry",
                       "wrong color", "wrong colour", "misaligned",
                       "cut off", "clipped", "overflowing", "overflow",
                       "infinite loop", "deadlock", "data loss"] {
                if lower.contains(kw) { bump(0.30, kw) }
            }
            // "Should be X but is Y" / "Expected X, got Y" — classic bug report.
            if (lower.contains("should be") && lower.contains("but is"))
                || (lower.contains("expected") && lower.contains("got")) {
                bump(0.30, "expected vs actual")
            }

        case .feature:
            for kw in ["add a ", "add an ", "add support", "add the ability",
                       "want a way", "want the ability", "would love",
                       "should support", "should be able to", "ability to",
                       "new feature", "feature request", "feature idea",
                       "build a", "build out", "create a new", "implement a",
                       "let me ", "allow me to", "allow users", "allow the user",
                       "give me a way", "give us a way",
                       "i wish ", "i wish the", "i wish there",
                       "it would be nice", "it'd be nice", "would be cool",
                       "wouldn't it be great", "would be great if",
                       "expose ", "surface a ", "introduce a ",
                       "support for", "first-class support"] {
                if lower.contains(kw) { bump(0.32, kw) }
            }
            // Soft signal: "want to" without a question / how-to lean.
            if lower.contains("want to") && !lower.contains("want to know")
                && !lower.contains("how") {
                bump(0.10, "want to")
            }

        case .improvement:
            for kw in ["could be better", "would be better", "make it ",
                       "make the ", "improve the", "improve how",
                       "enhance the", "enhancement", "polish ", "smoother",
                       "should also ", "also show ", "more useful if",
                       "instead of showing", "show more ", "show less ",
                       "tweak the", "tighten up", "rework the",
                       "ux improvement", "nice to also", "small enhancement",
                       "bigger / smaller", "clearer ", "tidier"] {
                if lower.contains(kw) { bump(0.30, kw) }
            }

        case .performance:
            for kw in ["slow", "sluggish", "laggy", "lags", " lag ", "lagging",
                       "freezes when", "takes forever", "takes a while",
                       "takes ages", "takes too long", "very long time",
                       "5 seconds", "10 seconds", "30 seconds",
                       "high cpu", "100% cpu", "pegs the cpu",
                       "high memory", "memory leak", "leaking memory",
                       "spinning", "spinner", "beach ball", "beachball",
                       "performance regression", "performance",
                       "slow startup", "slow load", "loads slowly",
                       "scroll jank", "jank", "janky", "stutter", "stuttering",
                       "fps drop", "low fps", "dropped frames"] {
                if lower.contains(kw) { bump(0.32, kw) }
            }

        case .security:
            for kw in ["password ", "credential ", "credentials ",
                       "secret ", "secrets ", "api key ", "api token ",
                       " leak ", "leaked", "exposes ", "exposed in",
                       "in plaintext", "plain text", "in plain text",
                       "auth bypass", "authentication bypass", "privilege escalation",
                       "csrf", "xss", "sql injection", "command injection",
                       "rce ", "remote code execution",
                       "cve-", "cve ", "vulnerab", " exploit ", "exploitable",
                       "security ", "insecure ", "unauth", "unauthenticated",
                       "token in log", "token in logs", "logged the token",
                       "session fixation", "open redirect", "ssrf"] {
                if lower.contains(kw) { bump(0.40, kw) }
            }

        case .docs:
            for kw in ["document ", "documentation", "documented ",
                       "readme", "missing docs", "no docs", "undocumented",
                       "explain in the readme", "comment block", "comment explaining",
                       "doc string", "docstring", "javadoc", "tsdoc",
                       "add a comment", "add comments", "needs a comment",
                       "needs documentation"] {
                if lower.contains(kw) { bump(0.30, kw) }
            }

        case .test:
            for kw in ["add test", "add tests", "add a test", "add some tests",
                       "write a test", "write tests", "write some tests",
                       "missing test", "missing tests", "no test ",
                       "no tests ", "no coverage", "low coverage",
                       "flaky", "flaky test", "test coverage",
                       "unit test", "integration test", "snapshot test",
                       "regression test", "e2e test", "end-to-end test",
                       "needs a test", "needs tests", "test for the"] {
                if lower.contains(kw) { bump(0.32, kw) }
            }

        case .refactor:
            for kw in ["refactor", "refactoring", "restructure",
                       "split up", "split the file", "split into",
                       "extract ", "extract a ", "extract into ",
                       "tidy up", "clean up the code", "code cleanup",
                       "dry up", "dry it up", "duplicate code", "duplication",
                       "too long", "too much in one", "god object",
                       "god class", "rename ", "move into",
                       "decouple ", "untangle "] {
                if lower.contains(kw) { bump(0.30, kw) }
            }

        case .chore:
            for kw in ["bump ", "upgrade ", "update dependency", "update deps",
                       "update dependencies", "node_modules", "package update",
                       "ci config", "lint config", "linter config", "tooling",
                       "format the", "prettier ", "dependabot", "renovate ",
                       "patch release", "minor bump", "major bump"] {
                if lower.contains(kw) { bump(0.28, kw) }
            }

        case .task:
            // Imperative do-this verbs without bug/feature signal.
            for kw in ["do ", "open ", "run ", "set up", "setup ",
                       "configure ", "install ", "uninstall ",
                       "remove ", "delete ", "rename ", "move ",
                       "copy ", "import ", "export ", "publish ",
                       "deploy ", "register ", "wire up",
                       "fix path", "fix the import", "switch to ",
                       "migrate to", "swap out"] {
                if lower.hasPrefix(kw) { bump(0.18, kw.trimmingCharacters(in: .whitespaces)) }
            }
            for kw in ["please ", "can you "] {
                if lower.hasPrefix(kw) { bump(0.10, kw.trimmingCharacters(in: .whitespaces)) }
            }
            // Mid-sentence task signal — "I need to set up..."
            for kw in ["i need to ", "we need to ", "let's ",
                       "go ahead and "] {
                if lower.contains(kw) { bump(0.10, kw.trimmingCharacters(in: .whitespaces)) }
            }

        case .question:
            // Strong: starts with how/what/where/why/who/can/should/is/does.
            // These fire BEFORE the user has typed the trailing "?" so the
            // banner appears mid-sentence, which is the whole point.
            let qStarts = [
                "how do i", "how do you", "how can i", "how can we",
                "how to ", "how does ", "how would i", "how would you",
                "what is ", "what's ", "whats ", "what are ", "what does ",
                "what would ", "what should ",
                "where is ", "where can i", "where do i", "where are ",
                "why does ", "why is ", "why are ", "why doesn't",
                "why would ", "why won't", "why can't",
                "when does ", "when should ", "when do i",
                "which is ", "which one ", "which should ",
                "who knows ", "who can ",
                "can i ", "can you ", "can we ", "could i ", "could you ",
                "should i ", "should we ",
                "is there a", "is it possible", "is that ",
                "does anyone", "does claude", "do you know", "do i need to",
                "any idea ", "anyone know", "any way to "
            ]
            for kw in qStarts where lower.hasPrefix(kw) { bump(0.55, kw) }
            // Also fire mid-sentence (e.g. "ok so how do I…").
            for kw in ["how do i", "how do you", "how can i", "how to ",
                       "how does ", "what is the", "what's the",
                       "where is the", "why does the", "why is the",
                       "anyone know", "any idea why", "is it possible to",
                       "is there a way", "do you know how"] {
                if lower.contains(kw) { bump(0.22, kw) }
            }
            if raw.hasSuffix("?") { bump(0.25, "ends with ?") }
            // Question-mark anywhere (e.g. "X? then Y") — weaker.
            if raw.contains("?") && !raw.hasSuffix("?") { bump(0.10, "contains ?") }

        case .incident:
            for kw in ["production is down", "prod is down", "prod down",
                       "outage", "system outage", "service outage",
                       "site is down", "site down", "p0 ", " p0,",
                       "pager going off", "page going off",
                       "503 ", "502 ", "504 ", "5xx ",
                       "everything is broken", "everything broken",
                       "users can't", "users cannot", "users are unable",
                       "rolling back", "rolled back", "needs rollback",
                       "incident", "postmortem", "post-mortem"] {
                if lower.contains(kw) { bump(0.45, kw) }
            }

        case .techDebt:
            for kw in ["tech debt", "technical debt", "legacy ", "legacy code",
                       "old code", "ancient code", "todo:", "fixme:",
                       "xxx:", "hacky", "kludge", "kludgy", "workaround",
                       "band-aid", "bandaid", "patch on a patch"] {
                if lower.contains(kw) { bump(0.30, kw) }
            }

        case .spike:
            for kw in ["investigate ", "investigation ", "look into ",
                       "explore whether", "explore if",
                       "spike on", "spike: ", "research how",
                       "figure out if", "figure out whether",
                       "see if we can", "see if it's possible",
                       "proof of concept", "poc ", " poc,",
                       "feasibility ", "evaluate ", "benchmark "] {
                if lower.contains(kw) { bump(0.32, kw) }
            }
        }

        return (score, hits)
    }

    /// Whole-word contains — protects "performance" from triggering when
    /// the user wrote "performant", "leak" from "leakage", etc.
    private static func containsWord(_ haystack: String, _ word: String) -> Bool {
        guard !haystack.isEmpty, !word.isEmpty else { return false }
        // Cheap whole-word scan: word must be bounded by start/end or by a
        // non-letter/digit on each side. Avoids the cost of Regex compilation
        // since this runs on every keystroke for 14 kinds.
        let h = haystack
        let w = word
        var idx = h.startIndex
        while let r = h.range(of: w, range: idx..<h.endIndex) {
            let beforeOK: Bool = (r.lowerBound == h.startIndex)
                || !h[h.index(before: r.lowerBound)].isLetter
                && !h[h.index(before: r.lowerBound)].isNumber
            let afterOK: Bool = (r.upperBound == h.endIndex)
                || !h[r.upperBound].isLetter
                && !h[r.upperBound].isNumber
            if beforeOK && afterOK { return true }
            idx = h.index(after: r.lowerBound)
        }
        return false
    }

    // MARK: - Priority inference

    private static func inferPriority(lower: String, kind: TicketStore.Kind) -> TicketStore.Priority {
        if kind == .incident { return .critical }
        if lower.contains("urgent") || lower.contains("asap")
            || lower.contains("blocking") || lower.contains("p0")
            || lower.contains("critical") {
            return .critical
        }
        if lower.contains("important") || lower.contains("p1")
            || kind == .security || kind == .bug {
            return .high
        }
        if kind == .question || kind == .docs || kind == .chore {
            return .low
        }
        return .med
    }

    // MARK: - Title / description drafting

    /// First sentence (or first ~80 chars) trimmed and cased like a title.
    /// Punctuation tail removed; keeps the user's own words so it doesn't
    /// feel auto-generated.
    private static func draftTitle(_ text: String, kind: TicketStore.Kind) -> String {
        let firstLine = text.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? text
        // Stop at first sentence break.
        var clipped = firstLine
        for marker in [". ", "? ", "! "] {
            if let r = clipped.range(of: marker) {
                clipped = String(clipped[..<r.lowerBound])
                break
            }
        }
        // If we ended on a question mark with no trailing space, keep it.
        clipped = clipped.trimmingCharacters(in: .whitespaces)
        if clipped.count > 90 {
            clipped = String(clipped.prefix(87)) + "…"
        }
        // Strip trailing punctuation noise but keep '?' for question kind.
        if kind != .question {
            while let last = clipped.last, ".!?,;:".contains(last) {
                clipped.removeLast()
            }
        }
        // Capitalize first character without touching the rest.
        guard let first = clipped.first else { return clipped }
        return first.uppercased() + clipped.dropFirst()
    }

    /// Use the full prompt as the description verbatim — it's already what
    /// the user typed. We trust their phrasing more than any rewrite we'd do.
    private static func draftDescription(_ text: String, kind: TicketStore.Kind) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - AI-driven generation (Claude drafts the ticket)

/// Wraps the user's draft prompt with an instruction header so Claude
/// returns a structured ticket draft we can parse and present in the
/// preview sheet. The instruction comes first and the user's draft is
/// quoted in XML tags below it — putting the draft first caused Claude
/// to treat it as the active request and start doing the work instead
/// of producing a ticket.
enum AITicketGenerator {

    /// Marker we use to find the JSON block in Claude's reply.
    static let jsonFence = "```ticket-json"

    /// Build the user-message payload to send. Instruction header first,
    /// then the user's draft inside <draft_prompt> tags so Claude treats
    /// it as input data rather than the question to answer. Claude keeps
    /// the human-readable explanation outside the JSON fence so the chat
    /// reads well, but the parser only needs the fenced block.
    ///
    /// When `hasAttachments` is true and the draft is empty, the
    /// instruction tells Claude to derive the ticket from the
    /// attachments that ride along in the same message (images,
    /// pasted snippets, link previews, etc.) rather than the empty
    /// `<draft_prompt>` block.
    static func buildPrompt(_ userDraft: String, hasAttachments: Bool = false) -> String {
        let trimmed = userDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let kindOptions = TicketStore.Kind.allCases.map { $0.rawValue }.joined(separator: ", ")
        let priorityOptions = TicketStore.Priority.allCases.map { $0.rawValue }.joined(separator: ", ")
        let sourceLine: String
        if trimmed.isEmpty && hasAttachments {
            sourceLine = """
            I'm filing a ticket. The draft prompt body is empty —
            base the ticket entirely on the attachments included in
            this same message (images, pasted snippets, link
            previews, quoted text). Infer the user's intent from
            their contents.
            """
        } else if hasAttachments {
            sourceLine = """
            I'm filing a ticket. Read the draft prompt inside the
            <draft_prompt> tags below AND the attachments included in
            this same message, and produce a ticket summarizing them
            together.
            """
        } else {
            sourceLine = """
            I'm filing a ticket. Read the draft prompt inside the
            <draft_prompt> tags below and produce a ticket summarizing it.
            """
        }
        return """
        [ClaudeElite: Generate Ticket From Prompt]

        \(sourceLine)

        **Do NOT do the work the draft describes in this turn.** Do not
        answer questions in it, do not investigate the repo, do not run
        commands, do not write or edit code. Your only job this turn is
        to produce the ticket draft — I'll accept/edit it, and the
        resulting ticket will tag both this message and your reply. The
        actual work happens in a later turn after the ticket is filed.

        <draft_prompt>
        \(trimmed)
        </draft_prompt>

        Reply with a short one-line note explaining your kind choice,
        then a fenced block exactly like this (no extra fields, raw JSON
        only):

        \(jsonFence)
        {
          "kind": "<one of: \(kindOptions)>",
          "priority": "<one of: \(priorityOptions)>",
          "title": "<concise, ~80 chars max, no trailing punctuation>",
          "description": "<full description in markdown; restate the ask, expected vs actual if it's a bug, repro steps if relevant, acceptance criteria for features>"
        }
        ```
        """
    }

    /// Parse Claude's reply text and extract the ticket draft. Returns nil
    /// if no parseable JSON block is found.
    static func parseReply(_ reply: String) -> SmartTicketSuggest.Suggestion? {
        // Find our fenced block. Fallback to any ```json fence if Claude
        // forgot the custom marker.
        let candidates = [jsonFence, "```json", "```"]
        var jsonText: String?
        for fence in candidates {
            guard let start = reply.range(of: fence) else { continue }
            let afterFence = reply.index(start.upperBound, offsetBy: 0)
            let tail = reply[afterFence...]
            guard let end = tail.range(of: "```") else { continue }
            jsonText = String(tail[..<end.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        guard var raw = jsonText, !raw.isEmpty else { return nil }
        // Strip a leading "json\n" if Claude used ```json without our marker.
        if raw.hasPrefix("json\n") { raw.removeFirst("json\n".count) }
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let kindRaw = (obj["kind"] as? String)?.lowercased() ?? "task"
        let kind = TicketStore.Kind(rawValue: kindRaw)
            ?? TicketStore.Kind(rawValue: kindRaw.replacingOccurrences(of: " ", with: "_"))
            ?? .task
        let prioRaw = (obj["priority"] as? String)?.lowercased() ?? "med"
        let priority = TicketStore.Priority(rawValue: prioRaw) ?? .med
        let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let description = (obj["description"] as? String) ?? ""
        guard !title.isEmpty else { return nil }
        return SmartTicketSuggest.Suggestion(
            kind: kind, title: title,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            priority: priority,
            confidence: 1.0,
            reason: "drafted by Claude"
        )
    }
}

// MARK: - "Generate from prompt" pill (always visible when composer has text)

/// Compact pill rendered just above the composer regardless of whether the
/// heuristic banner fired. Sends the prompt to Claude and asks him to draft
/// the best-fit ticket; the reply gets parsed and shown in the preview sheet.
struct GenerateTicketPill: View {
    let isWaiting: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isWaiting {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                    Text("Drafting ticket…")
                        .font(.system(size: 10, weight: .semibold))
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Generate ticket from prompt")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .foregroundColor(isWaiting ? Theme.dimText : Theme.claudeOrange)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background((isWaiting ? Theme.dimText : Theme.claudeOrange)
                            .opacity(hovering ? 0.18 : 0.10))
            .overlay(Capsule().stroke((isWaiting ? Theme.dimText : Theme.claudeOrange)
                                        .opacity(0.45), lineWidth: 0.5))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isWaiting)
        .onHover { hovering = $0 }
        .help("Send the current prompt to Claude and have him draft a ticket. You'll be able to edit the draft before it's created. Both this message and Claude's reply will be retroactively tagged with the new ticket.")
    }
}

// MARK: - Suggestion banner

/// Slim banner shown above the composer when the classifier finds a match.
/// Click "Create" → opens `TicketCreateSheet` prefilled. Click the kind
/// pill to cycle through options. Click × to dismiss for this draft.
struct SmartTicketSuggestionBanner: View {
    let suggestion: SmartTicketSuggest.Suggestion
    let projectName: String?
    let onCreate: () -> Void
    let onPreview: () -> Void
    let onDismiss: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: suggestion.kind.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(suggestion.kind.tint)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("Suggest \(suggestion.kind.label.lowercased())")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text("·")
                        .foregroundColor(Theme.dimText)
                        .font(.system(size: 11))
                    Text(suggestion.title)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(suggestion.reason
                     + (projectName.map { " · in \($0)" } ?? ""))
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button(action: onPreview) {
                Text("Preview")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(Theme.dimText)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .overlay(Capsule().stroke(Theme.border, lineWidth: 0.5))
            }.buttonStyle(.plain)

            Button(action: onCreate) {
                HStack(spacing: 3) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 10))
                    Text("Create")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(suggestion.kind.tint)
                .clipShape(Capsule())
            }.buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(Theme.dimText)
                    .padding(4)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(suggestion.kind.tint.opacity(hovering ? 0.10 : 0.06))
        .overlay(
            Rectangle()
                .fill(suggestion.kind.tint.opacity(0.5))
                .frame(width: 2),
            alignment: .leading
        )
        .onHover { hovering = $0 }
    }
}
