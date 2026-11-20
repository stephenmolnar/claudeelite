import Foundation
import MLXGuidedGeneration
import MLXLMCommon

// MARK: - Grammar-constrained tool calling for local models
//
// The guest loop asks models to emit `{"tool":…,"args":{…}}` as plain text and
// then parses it back out. Strong models manage; small ones don't — in the
// bake-off, four of eight 7-9B models scored zero having never emitted a single
// parseable call. They didn't fail at reasoning, they failed at *formatting*:
// narrating "I'll create the file…" instead of emitting JSON, or inventing a
// tool that doesn't exist (`mkdir`).
//
// Constrained decoding removes that failure mode at the sampler. XGrammar masks
// the logits at every step so only tokens that keep the output valid against a
// JSON Schema can be sampled. Malformed JSON and invented tool names become
// *structurally impossible* rather than merely discouraged.
//
// Because every reply must now be JSON, the schema includes a `final_answer`
// pseudo-tool — otherwise a constrained model could never stop calling tools and
// just answer the user.

enum MLXGuidedTools {

    /// Tool names the grammar will permit, plus the escape hatch for prose.
    static let toolNames = ["list_dir", "read_file", "grep", "glob",
                            "write_file", "edit_file", "run_command",
                            "deploy_app", "final_answer"]

    /// The pseudo-tool a constrained model uses to answer instead of acting.
    static let finalAnswerTool = "final_answer"

    /// One object: which tool, and its arguments. `additionalProperties:false`
    /// on args matters as much as the tool enum — it stops a model inventing
    /// `{"filename":…}` when the tool wants `{"path":…}`, which is a large slice
    /// of real-world tool-call failures.
    /// One `oneOf` branch per tool, each with its own `required` args.
    ///
    /// A single generic `args` object (the first version of this) let a model
    /// emit `{"tool":"glob","args":{}}` — structurally valid, semantically
    /// useless, and GLM-4 did exactly that. Per-tool branches make a call that
    /// omits its required arguments impossible to express, the same way the
    /// tool-name enum already made invented tools impossible.
    static let schema: String = {
        func branch(_ name: String, required: [String], optional: [String] = []) -> String {
            let all = required + optional
            let props = all.map { key -> String in
                let type = (key == "offset" || key == "limit")
                    ? "\"integer\"" : "\"string\""
                return "\"\(key)\": { \"type\": \(type) }"
            }.joined(separator: ", ")
            let req = required.map { "\"\($0)\"" }.joined(separator: ", ")
            return """
            {
              "type": "object", "additionalProperties": false,
              "required": ["tool", "args"],
              "properties": {
                "tool": { "type": "string", "enum": ["\(name)"] },
                "args": { "type": "object", "additionalProperties": false,
                          "required": [\(req)],
                          "properties": { \(props) } }
              }
            }
            """
        }
        let branches = [
            branch("list_dir",     required: ["path"]),
            branch("read_file",    required: ["path"], optional: ["offset", "limit"]),
            branch("grep",         required: ["pattern"], optional: ["path", "glob"]),
            branch("glob",         required: ["pattern"]),
            branch("write_file",   required: ["path", "content"]),
            branch("edit_file",    required: ["path", "find", "replace"]),
            branch("run_command",  required: ["command"]),
            branch("deploy_app",   required: [], optional: ["name", "path"]),
            branch("final_answer", required: ["text"]),
        ].joined(separator: ",\n")
        return "{ \"oneOf\": [\n\(branches)\n] }"
    }()

    /// Chat-mode schema: the ONLY legal reply is a final_answer. Used when the
    /// turn is a general question — it makes writing a file, listing a directory,
    /// or running a command *structurally impossible*, so a determined doc-writer
    /// (Mistral) or a disobedient tiny model (Gemma-2-2B) cannot bury the answer
    /// in a file or loop on tools. It has no choice but to answer the user.
    static let chatSchema: String = """
    { "type": "object", "additionalProperties": false,
      "required": ["tool", "args"],
      "properties": {
        "tool": { "type": "string", "enum": ["final_answer"] },
        "args": { "type": "object", "additionalProperties": false,
                  "required": ["text"],
                  "properties": { "text": { "type": "string" } } }
      }
    }
    """

    // Vocab extraction + grammar-tokenizer construction is expensive and depends
    // only on the tokenizer, so cache it per model. (XGrammar itself caches the
    // compiled grammar, so re-creating the constraint per call is cheap.)
    private static let lock = NSLock()
    private nonisolated(unsafe) static var tokenizerCache: [String: GrammarTokenizer] = [:]

    /// Models that can't finish inside the grammar. Some models (verbose ones,
    /// and reasoning models that want to think in prose first) never reach a
    /// stop state and run to the token ceiling — which costs minutes per turn
    /// before we fall back. Remember them and stop paying that cost twice.
    /// Failure count per model, not a one-strike flag. A single overrun can be
    /// one unlucky long turn — latching on it disabled guided decoding for
    /// Mistral for a whole run after one bad step, dropping it back to zero tool
    /// calls. Give it a second chance, then stop paying the cost.
    private nonisolated(unsafe) static var guidedFailures: [String: Int] = [:]
    private static let failureLimit = 2

    static func isGuidedIncapable(_ repo: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (guidedFailures[repo] ?? 0) >= failureLimit
    }
    static func noteGuidedFailure(_ repo: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = (guidedFailures[repo] ?? 0) + 1
        guidedFailures[repo] = n
        return n
    }

    private static func grammarTokenizer(repo: String,
                                         tokenizer: any MLXLMCommon.Tokenizer) throws -> GrammarTokenizer {
        lock.lock()
        if let cached = tokenizerCache[repo] { lock.unlock(); return cached }
        lock.unlock()

        let v = TokenizerVocabExtractor.extractForGrammar(from: tokenizer)
        let gt = try GrammarTokenizer(vocab: v.vocab,
                                      vocabType: v.vocabType,
                                      eosTokenId: Int32(tokenizer.eosTokenId ?? 0))
        lock.lock(); tokenizerCache[repo] = gt; lock.unlock()
        return gt
    }

    /// Generate exactly one schema-valid tool call.
    ///
    /// Runs inside `container.perform`, i.e. off the main actor — the first
    /// compile of a grammar blocks for hundreds of milliseconds and would
    /// otherwise freeze the UI.
    static func generateToolCall(container: ModelContainer,
                                 repo: String,
                                 chat: [Chat.Message],
                                 // Chat mode: constrain to final_answer only, so
                                 // the model cannot call file/shell tools at all.
                                 chatOnly: Bool = false,
                                 // A write_file carrying real source needs room;
                                 // too low and the grammar never reaches a stop
                                 // state, which surfaces as `incompleteOutput`.
                                 maxTokens: Int = 4096,
                                 // Quantise the KV cache for big models. The KV
                                 // cache grows with context across a 24-step
                                 // agent turn, and on the 19.5GB MoE that growth
                                 // on top of resident weights is what pushed the
                                 // bake-off into OOM. 8-bit KV roughly halves it
                                 // with negligible quality loss.
                                 kvBits: Int? = nil) async throws -> String {
        try await container.perform { context in
            let gt = try grammarTokenizer(repo: repo, tokenizer: context.tokenizer)
            let constraint = try GrammarConstraint(
                tokenizer: gt,
                jsonSchema: chatOnly ? chatSchema : schema,
                fastForward: true,          // required by GuidedGenerationLoop
                hostTokenizer: context.tokenizer)

            let input = try await context.processor.prepare(input: UserInput(chat: chat))

            // Without these the model gets stuck in a whitespace loop: after `{`
            // the grammar always permits more whitespace, so an uncertain model
            // samples spaces forever and never commits to a key — observed as
            // 4096 tokens of pure blanks. The whitespace bias penalises those
            // tokens; the closing bias favours `"`, `}`, `]` and digits so the
            // model actually terminates the object.
            let (wsBias, wsIDs) = WhitespaceTokenBias.compute(tokenizer: context.tokenizer)
            let closeBias = ClosingTokenBias.compute(tokenizer: context.tokenizer,
                                                     eosTokenId: context.tokenizer.eosTokenId)

            var out = ""
            let started = Date()
            var produced = 0
            do {
                produced = try GuidedGenerationLoop.run(
                    input: input,
                    context: context,
                    constraint: constraint,
                    maxTokens: maxTokens,
                    vocabSize: gt.vocabSize,
                    kvBits: kvBits,
                    closingBias: closeBias,
                    whitespaceBias: wsBias,
                    whitespaceTokenIDs: wsIDs
                ) { delta in
                    out += delta
                    return !Task.isCancelled   // stop button: halt guided generation
                }
            } catch {
                // Surface what the grammar actually produced — an empty or
                // garbled partial points at a vocab/mask mismatch, whereas a
                // sensible-but-truncated one just means the budget was short.
                FileHandle.standardError.write(Data("""
                GUIDED_DEBUG error=\(error) grammarVocab=\(gt.vocabSize) chars=\(out.count)
                GUIDED_PARTIAL >>>\(out.prefix(300))<<<

                """.utf8))
                throw error
            }
            // The guided loop bypasses `streamDetails`, which is where the stats
            // footer used to get its numbers — without this the footer silently
            // loses tokens/sec after enabling constrained decoding.
            MLXRunMetrics.shared.record(
                genTokens: produced,
                promptTokens: input.text.tokens.size,
                genSeconds: Date().timeIntervalSince(started))
            return out
        }
    }

    /// Protocol text for constrained mode (AGENT lane only — chat turns take the
    /// tool-free free-decode path and never call this). It is action-first: the
    /// task requires changing/building the project, so the model must DO the work
    /// with tools, not describe it. `final_answer` is a report-when-done tool, not
    /// a way to announce a plan — announcing intent via final_answer without acting
    /// was a real failure (Qwen2.5-Coder-7B punted "I'll create the files…" and
    /// stopped). The `chatFirst` parameter is retained for signature compatibility
    /// but ignored; routing decides chat vs agent upstream.
    static func protocolPrompt(root: String, chatFirst: Bool = false) -> String {
        """
        # Tools

        You are doing a task in the project at \(root). You do NOT already know its
        contents — use the tools below to inspect and CHANGE it. Every reply is a
        single JSON object and nothing else:

        {"tool":"<name>","args":{ ... }}

        DO the work with the tools — do NOT just describe what you would do. After
        each tool call I reply with `OBSERVATION:` and the real result. Keep going,
        one tool call per reply, until the task is actually finished.

        Tools:
        - list_dir    {"path":"."}
        - read_file   {"path":"src/foo.swift"}          (optional "offset","limit")
        - grep        {"pattern":"regex","path":"."}    (optional "glob")
        - glob        {"pattern":"**/*.swift"}
        - write_file  {"path":"src/foo.swift","content":"..."}   (creates parent dirs)
        - edit_file   {"path":"src/foo.swift","find":"old","replace":"new"}
        - run_command {"command":"swift build"}
        - deploy_app  {"name":"MyApp"}    (build release + code-sign with the user's Developer ID + install to /Applications + launch — ONE call)
        - final_answer {"text":"..."}

        Call `final_answer` ONLY when the work is REALLY done (files written, build
        passing) to report what you did — NEVER to announce a plan or say what you
        WILL do, because that ends the turn without doing anything. To create a file
        you MUST emit a write_file call and wait for my OK; describing it is not
        doing it. (If the user only asked a question that needs no change, you may
        answer directly with final_answer.)

        You are on the user's real Mac with the full developer toolchain and their
        Apple Developer ID signing certificate installed. You CAN build, sign, and
        deploy their apps — never refuse by claiming you lack Xcode, certificates,
        an Apple account, or permission (false here). To ship a macOS app, build a
        SwiftUI app then call deploy_app; do not hand-roll codesign steps.

        Rules:
        - Inspect before you change; read a file before editing it.
        - `find` in edit_file must match the file exactly and uniquely.
        - Don't re-run a tool that already succeeded.
        """
    }
}
