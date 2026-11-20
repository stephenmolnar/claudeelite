import Foundation
import SwiftUI
import MLX
import MLXLLM
import MLXVLM
import MLXLMCommon
import HuggingFace
import Tokenizers

// MARK: - In-process MLX inference
//
// Runs open-weight models (Qwen, Llama, Mistral, DeepSeek, Phi, Gemma, SmolLM…)
// entirely inside ClaudeElite using Apple's MLX — no Ollama, no server, no
// daemon, no third-party app. Weights are pulled once from Hugging Face into the
// on-disk cache and then executed on the Apple-Silicon GPU via Metal.
//
// mlx-swift-lm is deliberately agnostic about *how* you download weights and
// load tokenizers, exposing MLXHuggingFace macros for the glue. We inline the
// exact adapters those macros generate (so we depend only on MLXLLM +
// MLXLMCommon and never pull the macOS-27-only MLXFoundationModels target).

enum MLXProviderError: LocalizedError {
    case invalidRepo(String)
    case unknownModel(String)

    var errorDescription: String? {
        switch self {
        case .invalidRepo(let id):
            return "Invalid Hugging Face repo id: '\(id)'. Expected 'namespace/name'."
        case .unknownModel(let id):
            return "Unknown MLX model: '\(id)'."
        }
    }
}

// MARK: - HF adapters (inlined from MLXHuggingFace macro expansions)

/// Wraps `HuggingFace.HubClient` as an MLX `Downloader`.
struct MLXHubDownloader: MLXLMCommon.Downloader {
    private let upstream: HuggingFace.HubClient

    init(_ upstream: HuggingFace.HubClient = HubClient()) { self.upstream = upstream }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        guard let repoID = HuggingFace.Repo.ID(rawValue: id) else {
            throw MLXProviderError.invalidRepo(id)
        }
        let dir = try await upstream.downloadSnapshot(
            of: repoID,
            revision: revision ?? "main",
            matching: patterns,
            progressHandler: { @MainActor progress in progressHandler(progress) }
        )
        // Safety gate: audit the downloaded snapshot BEFORE it can be loaded.
        // Throws (refusing the model) on any hard failure; cached per-snapshot.
        try MLXModelAudit.gate(repo: id, directory: dir)
        return dir
    }
}

/// Wraps a swift-transformers `Tokenizers.Tokenizer` as an MLX `Tokenizer`.
private struct MLXTokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    // swift-transformers uses `decode(tokens:)` rather than `decode(tokenIds:)`.
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

/// Loads tokenizers from a local model folder via swift-transformers.
private struct MLXTransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return MLXTokenizerBridge(upstream)
    }
}

// MARK: - Curated model catalog

/// A single MLX-runnable model. `repo` is the Hugging Face repo id (also used as
/// the guest wire-id). Everything is a 4-bit mlx-community quantization so it
/// fits comfortably in unified memory and downloads fast.
struct MLXModelSpec: Identifiable, Sendable, Hashable {
    let repo: String            // e.g. "mlx-community/Qwen2.5-7B-Instruct-4bit"
    let displayName: String
    let tagline: String
    let family: String          // "Qwen" | "Llama" | …
    let approxGB: Double
    let accentHex: String
    var vision: Bool = false     // vision-language (loads via VLMModelFactory)
    var id: String { repo }
}

enum MLXCatalog {
    /// Broad coverage across the open-weight families MLXLLM implements. Small
    /// models first (fast, low-memory); larger flagships after.
    static let models: [MLXModelSpec] = [
        // Qwen 2.5 (+ Coder)
        .init(repo: "mlx-community/Qwen2.5-1.5B-Instruct-4bit",
              displayName: "Qwen2.5 1.5B", tagline: "Tiny · fast · in-process",
              family: "Qwen", approxGB: 1.0, accentHex: "615CED"),
        .init(repo: "mlx-community/Qwen2.5-Coder-1.5B-Instruct-4bit",
              displayName: "Qwen2.5 Coder 1.5B", tagline: "Small coder · in-process",
              family: "Qwen", approxGB: 1.0, accentHex: "615CED"),
        .init(repo: "mlx-community/Qwen2.5-7B-Instruct-4bit",
              displayName: "Qwen2.5 7B", tagline: "Balanced generalist",
              family: "Qwen", approxGB: 4.3, accentHex: "615CED"),
        .init(repo: "mlx-community/Qwen2.5-Coder-7B-Instruct-4bit",
              displayName: "Qwen2.5 Coder 7B", tagline: "Strong local coder",
              family: "Qwen", approxGB: 4.3, accentHex: "615CED"),
        // Qwen3.5 MoE — 35B total but only 3B active per token, so it generates
        // at roughly 3B speed with far more knowledge behind it. Built for
        // agentic tool-calling, which is exactly where the 7-9B dense models
        // fall over. Arch `qwen3_5_moe`, implemented by MLXLLM.
        .init(repo: "mlx-community/Qwen3.5-35B-A3B-4bit",
              displayName: "Qwen3.5 35B-A3B", tagline: "MoE · 3B active · agentic + tools",
              family: "Qwen", approxGB: 19.5, accentHex: "615CED"),
        // Qwen3.6 MoE — Apr 2026 successor to 3.5, same 35B/3B-active envelope but a
        // generational jump on agentic coding: SWE-bench Multilingual 60.3 -> 67.2,
        // 73.4% SWE-bench Verified, +43% frontend gen. The current flagship local coder.
        .init(repo: "mlx-community/Qwen3.6-35B-A3B-4bit",
              displayName: "Qwen3.6 35B-A3B", tagline: "MoE · 3B active · agentic flagship",
              family: "Qwen", approxGB: 20.4, accentHex: "615CED"),
        // Qwen3-Coder MoE — 30B total / 3B active coding specialist. ~130 tok/s on
        // Apple Silicon, tuned for tool-calling and long-horizon code edits.
        .init(repo: "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit",
              displayName: "Qwen3 Coder 30B-A3B", tagline: "MoE · 3B active · coding specialist",
              family: "Qwen", approxGB: 17.2, accentHex: "615CED"),
        // Qwen3-30B-A3B-Instruct 2507 — general-purpose sibling of the coder MoE.
        // Same 30B-total / 3B-active envelope (fast, ~3B decode speed) but tuned as
        // a general agentic instruct model rather than a coding specialist. Dense
        // `qwen3_moe` (ForCausalLM, text-only) and one of the most-downloaded new
        // mlx-community conversions — the go-to local agentic generalist.
        .init(repo: "mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit",
              displayName: "Qwen3 30B-A3B 2507", tagline: "MoE · 3B active · agentic generalist",
              family: "Qwen", approxGB: 17.2, accentHex: "615CED"),
        // GLM (Zhipu) — dense `glm4` arch, which MLXLLM implements natively.
        .init(repo: "mlx-community/GLM-4-9B-0414-4bit",
              displayName: "GLM-4 9B", tagline: "Zhipu · strong agentic coder",
              family: "GLM", approxGB: 5.3, accentHex: "2E8BF0"),
        // GLM-4.7 Flash — Zhipu's newer-gen `glm4_moe_lite` MoE (ForCausalLM,
        // text-only). A generational jump over GLM-4-9B: lightweight MoE decode
        // speed with a strong agentic/coding profile. Non-Qwen family diversity.
        .init(repo: "mlx-community/GLM-4.7-Flash-4bit",
              displayName: "GLM-4.7 Flash", tagline: "Zhipu · newer-gen MoE · agentic",
              family: "GLM", approxGB: 16.9, accentHex: "2E8BF0"),
        // Qwen 3
        .init(repo: "mlx-community/Qwen3-4B-4bit",
              displayName: "Qwen3 4B", tagline: "Newer gen · reasoning",
              family: "Qwen", approxGB: 2.4, accentHex: "615CED"),
        // Qwen3-4B-Instruct 2507 — the 2507 refresh of the 4B dense. Notably
        // stronger instruction-following + agentic tool-use than base Qwen3-4B at
        // the same tiny footprint. Dense `qwen3` (ForCausalLM, text-only).
        .init(repo: "mlx-community/Qwen3-4B-Instruct-2507-4bit",
              displayName: "Qwen3 4B 2507", tagline: "Small · updated instruct",
              family: "Qwen", approxGB: 2.3, accentHex: "615CED"),
        .init(repo: "mlx-community/Qwen3-8B-4bit",
              displayName: "Qwen3 8B", tagline: "Newer gen · flagship",
              family: "Qwen", approxGB: 4.7, accentHex: "615CED"),
        // Qwen3-14B — dense mid-size that fills the gap between the 8B and the 30B
        // MoEs. Most-downloaded new mlx-community Qwen conversion. Dense `qwen3`
        // (ForCausalLM, text-only); more headroom than 8B without MoE memory.
        .init(repo: "mlx-community/Qwen3-14B-4bit",
              displayName: "Qwen3 14B", tagline: "Dense mid · more headroom",
              family: "Qwen", approxGB: 8.3, accentHex: "615CED"),

        // Llama 3.x
        .init(repo: "mlx-community/Llama-3.2-1B-Instruct-4bit",
              displayName: "Llama 3.2 1B", tagline: "Tiny Meta · fast",
              family: "Llama", approxGB: 0.7, accentHex: "4E7FFF"),
        .init(repo: "mlx-community/Llama-3.2-3B-Instruct-4bit",
              displayName: "Llama 3.2 3B", tagline: "Small Meta generalist",
              family: "Llama", approxGB: 1.8, accentHex: "4E7FFF"),
        .init(repo: "mlx-community/Meta-Llama-3.1-8B-Instruct-4bit",
              displayName: "Llama 3.1 8B", tagline: "Meta flagship",
              family: "Llama", approxGB: 4.5, accentHex: "4E7FFF"),

        // Mistral
        .init(repo: "mlx-community/Mistral-7B-Instruct-v0.3-4bit",
              displayName: "Mistral 7B", tagline: "European challenger",
              family: "Mistral", approxGB: 4.1, accentHex: "FF7000"),

        // DeepSeek R1 distills (reasoning)
        .init(repo: "mlx-community/DeepSeek-R1-Distill-Qwen-1.5B-4bit",
              displayName: "DeepSeek R1 1.5B", tagline: "Tiny reasoning distill",
              family: "DeepSeek", approxGB: 1.0, accentHex: "5C6FF7"),
        .init(repo: "mlx-community/DeepSeek-R1-Distill-Qwen-7B-4bit",
              displayName: "DeepSeek R1 7B", tagline: "Reasoning distill",
              family: "DeepSeek", approxGB: 4.3, accentHex: "5C6FF7"),

        // Phi
        .init(repo: "mlx-community/Phi-3.5-mini-instruct-4bit",
              displayName: "Phi-3.5 mini", tagline: "Small + sharp",
              family: "Phi", approxGB: 2.2, accentHex: "00A3A3"),

        // Gemma
        .init(repo: "mlx-community/gemma-2-2b-it-4bit",
              displayName: "Gemma 2 2B", tagline: "Google small",
              family: "Gemma", approxGB: 1.5, accentHex: "1A73E8"),
        .init(repo: "mlx-community/gemma-2-9b-it-4bit",
              displayName: "Gemma 2 9B", tagline: "Google mid flagship",
              family: "Gemma", approxGB: 5.0, accentHex: "1A73E8"),

        // SmolLM
        .init(repo: "mlx-community/SmolLM-1.7B-Instruct-4bit",
              displayName: "SmolLM 1.7B", tagline: "Ultra-light",
              family: "SmolLM", approxGB: 1.0, accentHex: "8B5CF6"),

        // --- Newest-generation large dense models (2026, security-audited) ---
        // Gemma 4 — Google's newest generation (arch `gemma4`, MLXLLM-native).
        // Big dense 31B flagship; a generational jump over the Gemma 2 above.
        .init(repo: "mlx-community/gemma-4-31b-it-4bit",
              displayName: "Gemma 4 31B", tagline: "Google newest · dense flagship",
              family: "Gemma", approxGB: 18.0, accentHex: "1A73E8"),
        // Qwen3.6 dense 27B — the dense sibling of the Qwen3.6-35B-A3B MoE above
        // (arch `qwen3_5`). Strong all-round reasoning/coding without the MoE.
        .init(repo: "mlx-community/Qwen3.6-27B-4bit",
              displayName: "Qwen3.6 27B", tagline: "Newest Qwen · dense · reasoning",
              family: "Qwen", approxGB: 16.0, accentHex: "615CED"),
        // Mistral Small 3.1 24B — newest Mistral (arch `mistral3`); fills the gap
        // between the 7B and the big MoEs.
        .init(repo: "mlx-community/Mistral-Small-3.1-24B-Instruct-2503-4bit",
              displayName: "Mistral Small 24B", tagline: "Newest Mistral · strong mid-flagship",
              family: "Mistral", approxGB: 13.0, accentHex: "FF7000"),

        // --- Uncensored / abliterated (safety classifiers removed; still
        // security-audited on download). Text causal-LMs that load in-process. ---
        .init(repo: "mlx-community/Qwen2.5-7B-Instruct-Uncensored-4bit",
              displayName: "Qwen2.5 7B Uncensored", tagline: "Abliterated · no refusals · fast",
              family: "Qwen", approxGB: 4.3, accentHex: "615CED"),
        .init(repo: "mlx-community/Meta-Llama-3.1-8B-Instruct-abliterated-4bit",
              displayName: "Llama 3.1 8B Abliterated", tagline: "Uncensored Meta · no refusals",
              family: "Llama", approxGB: 4.5, accentHex: "4E7FFF"),

        // --- Vision-language models (VLM). Load through VLMModelFactory (auto-
        // routed by the `vision_config` in their config.json). They answer text
        // chats like any LLM and additionally accept images. ---
        .init(repo: "mlx-community/Qwen2.5-VL-3B-Instruct-4bit",
              displayName: "Qwen2.5-VL 3B", tagline: "Vision + text · small · fast",
              family: "Qwen", approxGB: 2.0, accentHex: "615CED", vision: true),
        .init(repo: "mlx-community/Qwen2.5-VL-7B-Instruct-4bit",
              displayName: "Qwen2.5-VL 7B", tagline: "Vision + text · balanced",
              family: "Qwen", approxGB: 4.5, accentHex: "615CED", vision: true),
        // Qwen3.8-27B — the newest Qwen VL flagship (arch `qwen3_5`, has a
        // vision tower). Now loadable natively via the VLM factory.
        .init(repo: "mlx-community/Qwen3.8-27B-4bit",
              displayName: "Qwen3.8-27B VL", tagline: "Newest Qwen · vision + text · flagship",
              family: "Qwen", approxGB: 16.0, accentHex: "615CED", vision: true),
    ]

    static func spec(for repo: String) -> MLXModelSpec? {
        models.first { $0.repo == repo }
    }
}

// MARK: - Runtime (loads + caches model containers, runs generation)

/// Owns the loaded `ModelContainer` cache off the main actor. A container is
/// downloaded/loaded once and reused for every subsequent turn.
actor MLXRuntime {
    static let shared = MLXRuntime()

    // Force MLXLLM to link so its Obj-C `TrampolineModelFactory` is present in
    // the runtime — `loadModelContainer` finds the LLM factory via
    // NSClassFromString("MLXLLM.TrampolineModelFactory"), which only resolves if
    // the module isn't dead-stripped. Referencing a symbol guarantees inclusion.
    private nonisolated(unsafe) static let _linkLLM: Any = LLMModelFactory.shared
    // Same for the vision-language factory — lets us load VLM checkpoints
    // (Qwen-VL, Qwen3.8-27B, Pixtral, Gemma-VL…) that the text factory can't.
    private nonisolated(unsafe) static let _linkVLM: Any = VLMModelFactory.shared

    // Cap MLX's Metal buffer cache. By default `cacheLimit` is ~1.5x the device
    // working-set size, so on a large-RAM Mac MLX hoards MANY GB of freed buffers
    // (its own docs warn about this). Across a 24-step agent turn on a ~20GB MoE
    // that freed-buffer cache ballooned the app to 100+GB of wired memory and
    // OOM'd the whole system during bake-offs — even though the model itself
    // fits. Bounding the cache makes freed buffers return to the OS instead of
    // accumulating. Runs exactly once (static let) before any model loads.
    private nonisolated(unsafe) static let _boundMemory: Void = {
        MLX.Memory.cacheLimit = 512 * 1024 * 1024   // 512 MB buffer-cache ceiling
    }()

    private var containers: [String: ModelContainer] = [:]

    /// Fetch (downloading + loading on first use) the container for a repo.
    func container(
        repo: String,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> ModelContainer {
        if let existing = containers[repo] { return existing }
        // MLX model weights live in unified memory and are NOT reclaimed until the
        // container is released AND the Metal buffer cache is cleared. Each 7–9B
        // 4-bit model is ~4–5 GB; holding several resident at once OOMs the app
        // (this is exactly what killed it during a 7-model bake-off). Keep the
        // resident set to a single model: drop the others and hand their buffers
        // back to the OS before loading the next one.
        if !containers.isEmpty {
            containers.removeAll()
            MLX.Memory.clearCache()
        }
        _ = Self._linkLLM     // ensure MLXLLM factory is registered before lookup
        _ = Self._linkVLM     // …and the VLM factory
        _ = Self._boundMemory // ensure the buffer-cache ceiling is set before load

        // Route by architecture: a vision-language checkpoint (has `vision_config`)
        // must go through the VLM factory — the text factory chokes on the extra
        // vision-tower weights. Text models keep using the LLM factory unchanged,
        // so there's no regression and no wasted VLM load attempt. Both return a
        // `ModelContainer` that ChatSession drives identically for text prompts.
        let cfg = ModelConfiguration(id: repo)
        let downloader = MLXHubDownloader()
        let tok = MLXTransformersTokenizerLoader()
        let ph: @Sendable (Progress) -> Void = { p in progress(p.fractionCompleted) }
        let container: ModelContainer
        if await Self.isVisionLanguage(repo: repo) {
            container = try await VLMModelFactory.shared.loadContainer(
                from: downloader, using: tok, configuration: cfg, progressHandler: ph)
        } else {
            container = try await LLMModelFactory.shared.loadContainer(
                from: downloader, using: tok, configuration: cfg, progressHandler: ph)
        }
        containers[repo] = container
        return container
    }

    /// True when a repo is a vision-language model. The reliable marker is a
    /// `vision_config` block in config.json. Checks the already-downloaded
    /// snapshot first (fast, offline); falls back to a tiny remote fetch so a
    /// not-yet-downloaded VLM still routes correctly on first load.
    static func isVisionLanguage(repo: String) async -> Bool {
        func hasVision(_ data: Data) -> Bool {
            guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            if o["vision_config"] != nil { return true }
            if let tc = o["text_config"] as? [String: Any], tc["vision_config"] != nil { return true }
            return false
        }
        // 1. local snapshot config.json (same cache resolution the audit uses)
        if let snap = MLXModelAudit.snapshotDirectory(for: repo),
           let data = try? Data(contentsOf: snap.appendingPathComponent("config.json")) {
            return hasVision(data)
        }
        // 2. remote config.json (tiny)
        if let url = URL(string: "https://huggingface.co/\(repo)/resolve/main/config.json"),
           let (data, _) = try? await URLSession.shared.data(from: url) {
            return hasVision(data)
        }
        return false
    }

    /// Release the currently-loaded model(s) and return GPU memory to the OS.
    /// Called when a run finishes so an idle app isn't sitting on ~5 GB.
    func unloadAll() {
        guard !containers.isEmpty else { return }
        containers.removeAll()
        MLX.Memory.clearCache()
    }

    func isLoaded(_ repo: String) -> Bool { containers[repo] != nil }

    /// Download a model's files to the HF cache WITHOUT loading it into the GPU
    /// (so batch-downloading many models doesn't accumulate memory). Fetches
    /// exactly the files MLX needs to later load the model.
    func downloadFiles(
        repo: String,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws {
        _ = try await MLXHubDownloader().download(
            id: repo,
            revision: nil,
            matching: ["*.safetensors", "*.json", "*.txt", "*.model",
                       "*.tiktoken", "*.jinja", "tokenizer*"],
            useLatest: false,
            progressHandler: { p in progress(p.fractionCompleted) })
    }
}

// MARK: - UI-facing status store

/// Observable per-model status for the settings pane and picker. Mirrors the
/// `OllamaDiscovery` role but for in-process MLX models.
@Observable
@MainActor
final class MLXModelStore {
    static let shared = MLXModelStore()

    enum State: Equatable {
        case idle
        case downloading(Double)   // 0…1
        case loading
        case ready
        case error(String)
    }

    var states: [String: State] = [:]   // keyed by repo

    func state(for repo: String) -> State { states[repo] ?? .idle }

    func note(repo: String, fraction: Double) {
        if fraction >= 1.0 {
            // Download done; model is finishing load into memory.
            if case .ready = states[repo] ?? .idle {} else { states[repo] = .loading }
        } else {
            states[repo] = .downloading(fraction)
        }
    }

    func markReady(_ repo: String) { states[repo] = .ready }
    func markError(_ repo: String, _ message: String) { states[repo] = .error(message) }

    /// Kick off a download/load without generating (used by the settings UI).
    func prewarm(_ repo: String) {
        if case .ready = state(for: repo) { return }
        states[repo] = .downloading(0)
        Task.detached {
            do {
                _ = try await MLXRuntime.shared.container(repo: repo) { frac in
                    Task { @MainActor in MLXModelStore.shared.note(repo: repo, fraction: frac) }
                }
                await MainActor.run { MLXModelStore.shared.markReady(repo) }
            } catch {
                await MainActor.run {
                    MLXModelStore.shared.markError(repo, error.localizedDescription)
                }
            }
        }
    }
}

// MARK: - Run metrics (real token/throughput counters)

/// Side-channel that accumulates the real MLX token stats for the current
/// process's run — prompt/generation token counts and generation seconds,
/// summed across every turn. `MLXGuestProvider` records into it; the benchmark
/// harness reads the totals to show tokens + tok/s (like Claude's usage panel).
/// A no-op for normal app use (nobody reads it). One model per process, so the
/// singleton never mixes models even when runs go in parallel.
final class MLXRunMetrics: @unchecked Sendable {
    static let shared = MLXRunMetrics()
    private let lock = NSLock()
    private var _gen = 0, _prompt = 0, _turns = 0
    private var _genSecs = 0.0

    func reset() { lock.lock(); _gen = 0; _prompt = 0; _turns = 0; _genSecs = 0; lock.unlock() }
    func record(genTokens: Int, promptTokens: Int, genSeconds: Double) {
        lock.lock(); _gen += genTokens; _prompt += promptTokens
        _genSecs += genSeconds; _turns += 1; lock.unlock()
    }
    var genTokens: Int { lock.lock(); defer { lock.unlock() }; return _gen }
    var promptTokens: Int { lock.lock(); defer { lock.unlock() }; return _prompt }
    var turns: Int { lock.lock(); defer { lock.unlock() }; return _turns }
    var tokensPerSecond: Double {
        lock.lock(); defer { lock.unlock() }
        return _genSecs > 0 ? Double(_gen) / _genSecs : 0
    }
}

// MARK: - Guest provider

/// `GuestProvider` that runs the model in-process via MLX. The guest `model`
/// wire-id is the Hugging Face repo id (see `MLXCatalog`).
struct MLXGuestProvider: GuestProvider {
    let id = "mlx"
    /// In-process generation is the only path where we control the sampler, so
    /// this is where grammar-constrained tool calls are possible.
    var usesGuidedToolCalls: Bool { true }

    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await generate(model: model, system: system, history: history,
                           apiKey: apiKey, chatOnly: false)
    }

    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String,
                  chatOnly: Bool) async throws -> String {
        let repo = model
        guard MLXCatalog.spec(for: repo) != nil else { throw MLXProviderError.unknownModel(repo) }
        // Refuse to run if the configured model store isn't mounted, rather
        // than let HuggingFace silently re-download onto the boot volume.
        try MLXStorage.ensureAvailable()

        // Per-step MLX memory footprint (active weights+KV vs. freed cache vs.
        // high-water). If `cache` or `peak` ever climbs into the tens of GB the
        // buffer-cache ceiling has regressed — this is the canary for the
        // bake-off OOM.
        defer {
            let s = MLX.Memory.snapshot()
            let leaf = repo.split(separator: "/").last.map(String.init) ?? repo
            FileHandle.standardError.write(Data(
                "MLX_MEM \(leaf) active=\(s.activeMemory >> 20)MB cache=\(s.cacheMemory >> 20)MB peak=\(s.peakMemory >> 20)MB\n".utf8))
        }

        let container = try await MLXRuntime.shared.container(repo: repo) { frac in
            Task { @MainActor in MLXModelStore.shared.note(repo: repo, fraction: frac) }
        }
        await MainActor.run { MLXModelStore.shared.markReady(repo) }

        let messages: [Chat.Message] = history.map { m in
            switch m.role {
            case .user:      return .user(m.text)
            case .assistant: return .assistant(m.text)
            case .system:    return .system(m.text)
            }
        }

        // Grammar-constrained path: mask logits so the reply can only be a valid
        // tool call. Falls back to free generation if the grammar can't compile
        // for this tokenizer — a degraded model is better than a dead one.
        //
        // The fallback ChatSession allocates its own KV cache, so build it ONLY
        // when we actually fall back — creating it eagerly doubled the resident
        // cache alongside the guided loop's, which mattered on the 19.5GB MoE.
        let guidedChat: [Chat.Message] = system.isEmpty
            ? messages
            : [.system(system)] + messages
        // Reasoning distills (DeepSeek-R1) think in prose inside <think>…</think>
        // and fight the JSON grammar — the constrained sampler produced corrupted
        // tool calls (e.g. `.}/run_command{`). Let them decode freely and strip the
        // reasoning afterward; the loop parses any JSON tool call out of the result.
        let family = MLXCatalog.spec(for: repo)?.family
        let isReasoning = family == "DeepSeek"
        // Free-decode plain prose (no tool-call grammar) for:
        //  - chat turns: the answer is unstructured text, and the grammar's
        //    termination biases truncate long prose (or loop without them). The
        //    chat lane runs no tools anyway, so there's no reason to constrain it.
        //  - reasoning distills: they think in <think> prose and fight the grammar.
        let freeDecode = chatOnly || isReasoning
        if !freeDecode && !MLXGuidedTools.isGuidedIncapable(repo) {
            do {
                // Big models get an 8-bit KV cache so a long agent turn doesn't
                // OOM on top of ~20GB of resident weights.
                let kvBits = (MLXCatalog.spec(for: repo)?.approxGB ?? 0) > 10 ? 8 : nil
                return try await MLXGuidedTools.generateToolCall(
                    container: container, repo: repo, chat: guidedChat,
                    chatOnly: chatOnly, kvBits: kvBits)
            } catch {
                let n = MLXGuidedTools.noteGuidedFailure(repo)
                FileHandle.standardError.write(Data(
                    "MLX guided generation failed for \(repo) (\(error)) [\(n)]; free decoding this turn\n".utf8))
            }
        }
        // Stream the typed generation so we can capture the terminal `.info`
        // event's real token counts + timing. Text output is identical to
        // `respond(to:)` (which just concatenates the chunks).
        // Reasoning models (think first) and chat answers (can be long prose) get
        // headroom; a single agent-mode free-decode step doesn't need as much.
        let params = GenerateParameters(maxTokens: freeDecode ? 4096 : 2048,
                                        temperature: 0.7, topP: 0.95)
        let session = ChatSession(
            container,
            instructions: system.isEmpty ? nil : system,
            generateParameters: params)
        var output = ""
        for try await gen in session.streamDetails(to: messages) {
            // Stop button: cancelling the guest Task halts generation here,
            // within one token, instead of running to maxTokens.
            if Task.isCancelled { break }
            if let chunk = gen.chunk { output += chunk }
            if let info = gen.info {
                MLXRunMetrics.shared.record(
                    genTokens: info.generationTokenCount,
                    promptTokens: info.promptTokenCount,
                    genSeconds: info.generateTime)
            }
        }
        return output
    }
}
