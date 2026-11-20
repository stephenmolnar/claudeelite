import Foundation

// MARK: - Guest agent loop
//
// A provider-agnostic ReAct loop that turns any single-shot GuestProvider into
// a tool-using agent — the same tools for every agent (MLX in-process + cloud).
// The model emits a JSON tool call, we execute it against the project folder,
// feed back an OBSERVATION, and repeat until it answers in plain prose.

enum GuestAgentLoop {
    // A multi-file task (write ~4 files, build, run, fix) needs more than 12
    // steps once any are spent recovering from a mistake. With the repetition
    // breaker reclaiming wasted steps, a larger budget now buys real attempts
    // rather than more of the same call.
    static let defaultMaxSteps = 24

    struct ToolCall { let name: String; let args: [String: Any] }

    /// Run the loop. `onStep` is called (off main) with a short description each
    /// time a tool runs, for live UI. `maxSteps` bounds tool turns (chat turns
    /// use the app default; multi-file agentic tasks pass a higher budget).
    /// Returns the model's final prose answer.
    static func run(provider: GuestProvider,
                    model: String,
                    baseSystem: String,
                    history: [GuestMessage],
                    apiKey: String,
                    workingDir: String,
                    // Chat turns (general questions) answer directly; agent turns
                    // (about this project's files) use the tool loop. This flips the
                    // protocol prompt so a conceptual question isn't forced through
                    // list_dir/write_file — the root cause of buried/looped answers.
                    chatFirst: Bool = false,
                    maxSteps: Int = defaultMaxSteps,
                    // Mandatory verification. When the model tries to finish, this
                    // runs the ground-truth check (e.g. `swift build`) and returns
                    // a failure string to inject, or nil to accept the finish. The
                    // model literally cannot declare success on a broken build.
                    verify: (@Sendable () async -> String?)? = nil,
                    onStep: (@Sendable (String) async -> Void)? = nil,
                    onTurn: (@Sendable (_ assistant: String, _ observation: String?) async -> Void)? = nil) async throws -> String {
        // Constrained providers get a much shorter protocol prompt: the grammar
        // enforces what that prose otherwise had to plead for.
        let guided = provider.usesGuidedToolCalls

        // CHAT LANE — a general question. Free-decode plain prose and run NO
        // tools: the whole reply IS the answer. Nothing to execute means a plain
        // question can't be derailed into files or loops, and skipping the
        // tool-call grammar removes the prose-truncation entirely. Build/edit
        // turns take the agent lane below instead (see needsProject).
        if chatFirst {
            let chatSystem = baseSystem + "\n\n" + chatProtocolPrompt(root: workingDir)
            let raw = try await provider.generate(
                model: model, system: chatSystem, history: history,
                apiKey: apiKey, chatOnly: true)
            var answer = stripThink(raw)
            // If a model still wraps its reply in a final_answer envelope, unwrap it.
            if let unwrapped = unwrapFinalAnswer(answer) { answer = unwrapped }
            answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            await onTurn?(answer, nil)
            return answer.isEmpty ? "(no reply)" : answer
        }

        let system = baseSystem + "\n\n" + (guided
            ? MLXGuidedTools.protocolPrompt(root: workingDir)
            : GuestTools.protocolPrompt(root: workingDir))
        var messages = history
        var actions: [String] = []
        var executed: Set<String> = []      // tool names that ACTUALLY ran
        var nudged = false                   // spent our one anti-fabrication nudge?
        var promissoryNudges = 0             // times we pushed "stop narrating, act"
        var seenCalls: [String: String] = [:] // call signature -> its observation
        var seenAtMutation: [String: Int] = [:] // signature -> mutation count when it last ran
        var mutationCounter = 0               // bumps whenever a side-effecting tool runs
        let mutatingTools: Set<String> = ["write_file", "edit_file", "run_command", "deploy_app"]
        var repeats = 0                       // identical calls short-circuited
        var verifyRejections = 0              // times we bounced a failing finish
        let maxVerifyRejections = 4           // then accept, to bound the loop

        // Last-resort: instead of ending a stuck turn with a canned "(Stopped)"
        // message, ask the model ONE more time to just answer the user's question
        // directly (no tools). A model that loops on list_dir still usually knows
        // the answer — this is what turns a dead loop into a real reply.
        func forcedAnswer(_ msgs: [GuestMessage]) async -> String {
            var m = msgs
            m.append(GuestMessage(role: .user, text: """
            Stop calling tools now. Answer the user's original question directly and \
            completely, in plain prose. Do not mention tools, files, or the project \
            folder. If constrained to JSON, reply with \
            {"tool":"final_answer","args":{"text":"<your full answer>"}}.
            """))
            let raw = (try? await provider.generate(
                model: model, system: system, history: m, apiKey: apiKey,
                chatOnly: true)) ?? ""
            let text = stripThink(raw)
            if let call = parseToolCall(text), call.name == MLXGuidedTools.finalAnswerTool {
                return ((call.args["text"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Envelope emitted as (possibly malformed) text — unwrap it.
            if let unwrapped = unwrapFinalAnswer(text) { return unwrapped }
            // A non-final tool call here isn't an answer — discard it. Otherwise
            // the stripped prose IS the answer.
            if parseToolCall(text) != nil { return "" }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for _ in 0..<maxSteps {
            try Task.checkCancellation()   // stop button: bail between agent steps
            let raw = try await provider.generate(
                model: model, system: system, history: messages, apiKey: apiKey,
                chatOnly: chatFirst)
            let text = stripThink(raw)

            // Chat lane = NO tools, period. Return the model's reply as the final
            // answer and never execute a tool call, even if the model emitted one.
            // This guarantees "don't use tools" is honored regardless of what the
            // model outputs (small models sometimes emit an edit call anyway).
            if chatFirst {
                let final = (unwrapFinalAnswer(text) ?? text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                await onTurn?(final, nil)
                return final
            }

            guard let call = parseToolCall(text) else {
                // A reasoning model may hand back the final_answer envelope as
                // literal (often malformed) text — unwrap it so the user sees the
                // prose answer, not the raw JSON wrapper.
                if let unwrapped = unwrapFinalAnswer(text) {
                    await onTurn?(unwrapped, nil)
                    let trail = actions.isEmpty ? "" : "🔧 " + actions.joined(separator: " · ") + "\n\n"
                    return trail + unwrapped
                }
                await onTurn?(text, nil)   // full transcript: model's final/no-tool reply
                // No real tool call in this reply. Weak models (e.g. 1B local)
                // often narrate a whole fake transcript here — inventing
                // OBSERVATION:/Output: lines and claiming a file was created —
                // without ever emitting a parseable tool call. Never relay that.
                let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let honest = fabricationGuard(answer: answer, executed: executed) {
                    if !nudged {
                        // Give a capable model one chance to actually act.
                        nudged = true
                        messages.append(GuestMessage(role: .assistant, text: text))
                        messages.append(GuestMessage(role: .user, text: fabricationNudge))
                        continue
                    }
                    let trail = actions.isEmpty ? "" : "🔧 " + actions.joined(separator: " · ") + "\n\n"
                    return trail + honest
                }
                // Same mandatory verify as the final_answer path — a free-decoding
                // model finishes here (no JSON tool call), and it mustn't declare
                // success on a broken build either.
                if let verify, verifyRejections < maxVerifyRejections, !actions.isEmpty {
                    if let failure = await verify() {
                        verifyRejections += 1
                        let obs = """
                        You said you were done, but verification FAILED:

                        \(failure)

                        This is not finished. Fix the problem above and continue.
                        """
                        await onTurn?(text, obs)
                        await onStep?("verify: rejected (\(verifyRejections)/\(maxVerifyRejections))")
                        messages.append(GuestMessage(role: .assistant, text: text))
                        messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + obs))
                        continue
                    }
                }
                // Same punt guard as the final_answer path: a free-decoding model
                // that narrates "I'll build it" without a mutating tool gets pushed
                // to actually act instead of finishing on a promise.
                if executed.isDisjoint(with: mutatingTools),
                   promissoryNudges < 3, looksPromissory(answer) {
                    promissoryNudges += 1
                    let obs = """
                    You described what you WILL do but did not call any tool, so \
                    nothing has happened yet. Do NOT answer — make the FIRST real \
                    tool call now to actually do it.
                    """
                    await onTurn?(text, obs)
                    messages.append(GuestMessage(role: .assistant, text: text))
                    messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + obs))
                    continue
                }
                guard !actions.isEmpty else { return answer }
                return "🔧 " + actions.joined(separator: " · ") + "\n\n" + answer
            }

            // Constrained models can't "stop calling tools" — every reply must be
            // JSON — so they answer via the final_answer pseudo-tool instead.
            if call.name == MLXGuidedTools.finalAnswerTool {
                let answer = (call.args["text"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                // Mandatory verify-in-the-loop: don't accept "done" on a broken
                // build. Run the ground-truth check; on failure, inject the real
                // error and force the model to keep going. It can't declare
                // success while the compiler disagrees.
                if let verify, verifyRejections < maxVerifyRejections {
                    if let failure = await verify() {
                        verifyRejections += 1
                        let obs = """
                        You said you were done, but verification FAILED:

                        \(failure)

                        This is not finished. Fix the problem above and continue — \
                        do NOT call final_answer again until it passes.
                        """
                        await onTurn?(answer, obs)
                        await onStep?("verify: rejected (\(verifyRejections)/\(maxVerifyRejections))")
                        messages.append(GuestMessage(role: .assistant, text: text))
                        messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + obs))
                        continue
                    }
                }

                // Punt guard: the model called final_answer without running any
                // MUTATING tool, and the "answer" is just a promise to act ("I'll
                // create the files and build it"). verify can't catch this (nothing
                // was built), and a trivial list_dir doesn't count as acting. Push
                // it (up to 3×) to actually do the work.
                if executed.isDisjoint(with: mutatingTools),
                   promissoryNudges < 3, looksPromissory(answer) {
                    promissoryNudges += 1
                    let obs = """
                    You described what you WILL do but did not call any tool, so \
                    nothing has happened yet — no files exist and nothing was built. \
                    Do NOT answer. Make the FIRST real tool call now to actually do \
                    it (e.g. {"tool":"write_file","args":{"path":"...","content":"..."}}).
                    """
                    await onTurn?(answer, obs)
                    messages.append(GuestMessage(role: .assistant, text: text))
                    messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + obs))
                    continue
                }

                await onTurn?(answer, nil)
                guard !actions.isEmpty else { return answer }
                return "🔧 " + actions.joined(separator: " · ") + "\n\n" + answer
            }

            let desc = shortDesc(call)

            // Repetition breaker. Left alone, models re-issue the *identical*
            // call until the step budget dies — 11x the same write_file, 12x the
            // same list_dir. Re-running it would return the same result and
            // teach them nothing, so short-circuit and say so explicitly.
            //
            // BUT only when nothing has changed since: if a side-effecting tool
            // ran between two identical calls, re-running CAN yield a different
            // result — e.g. deploy_app after an edit_file fixed the Package.swift
            // that made the previous deploy_app fail. Gating on mutationCounter
            // lets that legitimate retry through while still killing true no-op
            // loops (the same call with no intervening change).
            let signature = callSignature(call)
            if let previous = seenCalls[signature],
               seenAtMutation[signature] == mutationCounter {
                repeats += 1
                let nudge = """
                You already made this exact call and it returned:

                \(previous.prefix(400))

                Repeating it changes nothing. Do something DIFFERENT now — a \
                different tool, a different path, or if you have enough \
                information, answer with final_answer.
                """
                await onTurn?(text, nudge)
                messages.append(GuestMessage(role: .assistant, text: text))
                messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + nudge))
                // A model that keeps looping through the nudge isn't going to
                // recover by repeating — but it usually still knows the answer.
                // Force one direct answer instead of dying with a canned message.
                if repeats >= 3 {
                    let answer = await forcedAnswer(messages)
                    await onTurn?(answer, nil)
                    let trail = actions.isEmpty ? "" : "🔧 " + actions.joined(separator: " · ") + "\n\n"
                    return answer.isEmpty
                        ? trail + "(Stopped — repeated the same tool call \(repeats)× without making progress.)"
                        : trail + answer
                }
                continue
            }

            actions.append(desc)
            executed.insert(call.name)
            await onStep?(desc)
            let observation = GuestTools.execute(name: call.name, args: call.args, root: workingDir)
            if mutatingTools.contains(call.name) { mutationCounter += 1 }
            seenCalls[signature] = observation
            seenAtMutation[signature] = mutationCounter
            await onTurn?(text, observation)   // full transcript: reply + tool result

            messages.append(GuestMessage(role: .assistant, text: text))
            messages.append(GuestMessage(role: .user, text: "OBSERVATION:\n" + observation))
        }

        // Ran out of tool steps — force a direct answer from what it has gathered
        // rather than ending on a bare "(Stopped)".
        let answer = await forcedAnswer(messages)
        await onTurn?(answer, nil)
        let trail = actions.isEmpty ? "" : "🔧 " + actions.joined(separator: " · ") + "\n\n"
        return answer.isEmpty
            ? trail + "(Stopped after \(maxSteps) tool steps — ask me to continue if there's more to do.)"
            : trail + answer
    }

    // MARK: Turn classification

    /// Explicit "do something to the project" signals. Kept broad — including
    /// natural build phrasings ("give the…", "wire up…", "put a…") — because the
    /// costly misroute is a real build request landing in the tool-free chat lane.
    static let projectSignals: [String] = [
        "build", "compile", "deploy", "install", "codesign", "sign it", "xcode",
        "swift build", "run the", "run it", "./", "package.swift", "readme",
        "fix ", "bug", "stack trace", "traceback", "refactor", "implement",
        "add a ", "add an ", "create a ", "make a ", "write a file", "edit ",
        "change the", "update the", "rename", "delete the", "remove the",
        "give the", "give it", "wire up", "hook up", "put a ", "put an ",
        "set up", "show me the", "move the", "replace", "convert", "migrate",
        "scaffold", "generate a", "generate the", "hook it up",
        "this project", "this app", "the app", "this repo", "codebase",
        "the file", "this file", "in this folder", "the folder", "the directory",
        "open the", "list the files", "what files", "where is", "find the",
        "test ", "unit test", "the function", "the class", "the method",
        ".swift", ".py", ".js", ".ts", ".go", ".json", ".md", ".txt", ".rs",
        ".java", ".c ", ".cpp", ".rb", ".sh",
    ]

    /// Decide whether a turn needs the project (agent lane, tools) or is a general
    /// question (chat lane, tool-free prose). AGENT-BIASED: only a clear
    /// standalone question routes to chat; anything ambiguous defaults to agent,
    /// because a misrouted question can still just answer, but a misrouted build
    /// request stranded without tools cannot act.
    static func needsProject(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        // 0) An EXPLICIT instruction to not use tools / just answer / don't touch
        // files ALWAYS wins — it overrides every other signal. Without this, a
        // "write a recipe" request routed to the agent lane and the model edited
        // a file despite the user forbidding tools.
        let noToolIntent = [
            "without tools", "without using tools", "don't use tools", "do not use tools",
            "dont use tools", "no tools", "don't use any tool", "do not use any tool",
            "no tool use", "answer directly", "just answer", "answer here", "answer in chat",
            "in your reply", "in the chat", "just write", "write it here",
            "don't save", "do not save", "dont save", "don't edit", "do not edit",
            "don't open", "do not open", "don't create a file", "do not create a file",
            "don't touch", "do not touch", "no file",
        ]
        if noToolIntent.contains(where: { t.contains($0) }) { return false }
        // 1) Explicit build / file / code intent → definitely the agent lane.
        if projectSignals.contains(where: { t.contains($0) }) { return true }
        // 2) Clearly a standalone question with no action intent → chat lane.
        let openers = [
            "explain", "what is", "what are", "what's", "whats", "how does",
            "how do", "how would", "how can", "why is", "why does", "why do",
            "why are", "define", "tell me about", "who is", "who was", "who were",
            "when did", "when was", "describe", "summarize", "summarise",
            "compare", "difference between", "is there", "are there",
            "can you explain", "give me an overview", "overview of", "help me understand",
        ]
        if openers.contains(where: { t.hasPrefix($0) }) || t.hasSuffix("?") { return false }
        // 3) Ambiguous → default to the agent lane. Never strand a build request.
        return true
    }

    /// Chat-lane system instructions: plain prose, no tools, no JSON. Paired with
    /// a free-decode generation, so there is no tool-call grammar to truncate the
    /// answer and nothing to execute.
    static func chatProtocolPrompt(root: String) -> String {
        """
        Answer the user's question directly and completely, in clear prose, like a \
        knowledgeable expert would in conversation. Do NOT output JSON or tool \
        calls, do NOT save your answer to a file, and do NOT ask to inspect the \
        project — just write the answer.
        """
    }

    /// True when an answer is a promise to act ("I'll create…", "let's build…")
    /// rather than an actual answer or result. A model that finishes with this
    /// while having run NO tools has punted — it narrated intent and stopped. The
    /// build verify can't catch it (nothing was built to fail), so the loop checks
    /// this explicitly and pushes the model to actually make the first tool call.
    static func looksPromissory(_ answer: String) -> Bool {
        let a = answer.lowercased()
        guard a.count < 600 else { return false }   // a real answer, not a preamble
        let cues = ["i'll ", "i will ", "let's ", "let me ", "i'm going to ",
                    "i am going to ", "first, i", "i'll start by", "start by creating",
                    "here's how i", "i plan to", "we'll ", "then build", "then run",
                    "i'll create", "i'll write", "i'll add", "i'll build"]
        return cues.contains { a.contains($0) }
    }

    // MARK: Anti-fabrication

    static let fabricationNudge = """
    STOP — you did not actually call any tool, so NOTHING happened: no file was \
    created, nothing was read, no command ran. Do NOT write "OBSERVATION:", \
    "Output:", "Step N:", or invent tool results — I supply those, and only after \
    a real tool call. If you need to act, reply with ONLY one JSON tool call, e.g. \
    {"tool":"write_file","args":{"path":"AGENT_TEST.md","content":"..."}} and \
    nothing else. If you are genuinely done, answer plainly and do NOT claim to \
    have created, edited, or run anything you did not.
    """

    /// If `answer` fabricates tool activity — invents its own OBSERVATION/Output
    /// transcript, or claims a write/edit/run that never actually executed —
    /// return an honest replacement to show the user instead. Returns nil when
    /// the answer is trustworthy. `executed` is the set of tool names that really
    /// ran this turn.
    static func fabricationGuard(answer: String, executed: Set<String>) -> String? {
        let lower = answer.lowercased()
        // A model writing its own tool-result transcript is always fabrication —
        // those markers only ever come from us, after a real tool call.
        let inventsResults = answer.contains("OBSERVATION:")
            || lower.contains("\noutput:") || lower.hasPrefix("output:")
            || lower.contains("\nstep 1:") || lower.contains("\nstep 2:")

        let didWrite = executed.contains("write_file") || executed.contains("edit_file")
        let didRun = executed.contains("run_command")
        let mentionsFile = lower.contains("file") || lower.contains(".md")
            || lower.contains(".swift") || lower.contains(".json") || lower.contains(".txt")
        let claimsWrite = !didWrite && mentionsFile && ["created", "wrote", "appended",
            "saved", "written", "now contains", "verified by"].contains { lower.contains($0) }
        let claimsRun = !didRun && ["i ran ", "ran the command", "the output was",
            "command output", "executed the"].contains { lower.contains($0) }

        guard inventsResults || claimsWrite || claimsRun else { return nil }
        let ran = executed.isEmpty ? "none" : executed.sorted().joined(separator: ", ")
        return """
        ⚠️ I described tool actions I didn't actually perform, so nothing was \
        created or changed on disk. Tools that really ran this turn: \(ran).

        This model isn't reliably following the tool-calling protocol. For real \
        file edits or commands, switch to a more capable agent (a Claude model, or \
        a larger local model).
        """
    }

    // MARK: Parsing

    /// Strip <think>…</think> reasoning blocks (DeepSeek-R1 etc.) and any chat
    /// end-of-turn markers that leak into free-decoded text (Gemma's
    /// `<end_of_turn>`, Llama's `<|eot_id|>`, Qwen's `<|im_end|>`, `</s>`, …).
    static func stripThink(_ s: String) -> String {
        var out = s
        if let r = out.range(of: "</think>") { out = String(out[r.upperBound...]) }
        for marker in ["<end_of_turn>", "<start_of_turn>", "<|im_end|>",
                       "<|eot_id|>", "<|end|>", "<|endoftext|>", "</s>", "<eos>"] {
            out = out.replacingOccurrences(of: marker, with: "")
        }
        return out
    }

    /// A free-decoding model (reasoning models don't use the grammar) may emit the
    /// final_answer envelope as literal text — often with unescaped newlines that
    /// make it invalid JSON, so JSONSerialization can't parse it and the user
    /// would see the raw `{"tool":"final_answer","args":{"text":"…"}}` wrapper.
    /// Pull the answer text out by hand and unescape it. Returns nil if this isn't
    /// a final_answer envelope.
    static func unwrapFinalAnswer(_ s: String) -> String? {
        guard s.contains("\"final_answer\""),
              let textKey = s.range(of: "\"text\"") else { return nil }
        guard let colon = s.range(of: ":", range: textKey.upperBound..<s.endIndex) else { return nil }
        var i = colon.upperBound
        while i < s.endIndex, s[i] == " " || s[i] == "\n" || s[i] == "\r" { i = s.index(after: i) }
        guard i < s.endIndex, s[i] == "\"" else { return nil }
        var rest = String(s[s.index(after: i)...])
        // Drop the envelope's trailing `"}}` / `"}` (allowing whitespace).
        if let rr = rest.range(of: "\"}}", options: .backwards) { rest = String(rest[..<rr.lowerBound]) }
        else if let rr = rest.range(of: "\"}", options: .backwards) { rest = String(rest[..<rr.lowerBound]) }
        // Only unescape quote/newline/backslash. NOT \t → tab: reasoning models
        // emit LaTeX (\times, \theta, \tau) and a blind \t replace corrupts it.
        rest = rest
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Find the first balanced `{…}` JSON object containing a "tool" key.
    static func parseToolCall(_ text: String) -> ToolCall? {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            guard chars[i] == "{" else { i += 1; continue }
            if let (obj, end) = scanObject(chars, from: i),
               let name = obj["tool"] as? String,
               GuestTools.names.contains(name) || name == MLXGuidedTools.finalAnswerTool {
                let args = obj["args"] as? [String: Any] ?? [:]
                return ToolCall(name: name, args: args)
            }
            i += 1
        }
        return nil
    }

    /// Scan a balanced brace object starting at `start`; parse via JSONSerialization.
    private static func scanObject(_ chars: [Character], from start: Int) -> ([String: Any], Int)? {
        var depth = 0, inString = false, escaped = false
        var i = start
        while i < chars.count {
            let c = chars[i]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                if c == "\"" { inString = true }
                else if c == "{" { depth += 1 }
                else if c == "}" {
                    depth -= 1
                    if depth == 0 {
                        let json = String(chars[start...i])
                        if let data = json.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                            return (obj, i)
                        }
                        return nil
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// Stable identity for a call, so re-issuing the same tool with the same
    /// arguments is recognised regardless of key order.
    private static func callSignature(_ call: ToolCall) -> String {
        let args = call.args
            .map { "\($0.key)=\(String(describing: $0.value))" }
            .sorted()
            .joined(separator: "&")
        return call.name + "(" + args + ")"
    }

    private static func shortDesc(_ call: ToolCall) -> String {
        let a = call.args
        let target = (a["path"] as? String) ?? (a["pattern"] as? String)
            ?? (a["command"] as? String) ?? ""
        let short = target.count > 42 ? String(target.prefix(42)) + "…" : target
        return short.isEmpty ? call.name : "\(call.name)(\(short))"
    }
}
