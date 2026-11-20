import Foundation
import SwiftUI

// MARK: - Guest model registry

/// Identity of a single invokable guest model. `id` is the provider's wire
/// model id (sent to the API verbatim); `providerId` namespaces it so two
/// providers can have a model with the same name without collision.
struct GuestModel: Identifiable, Hashable {
    let providerId: String      // "anthropic" | "openai" | "xai" | "gemini" | "deepseek" | "mistral" | "groq" | "openrouter"
    let id: String              // wire id, e.g. "gpt-4o"
    let displayName: String
    let tagline: String         // short pitch shown in the picker
    let avatarSymbol: String    // SF Symbol fallback when no provider glyph
    let accent: Color
}

/// Static catalog of every model Get Agent can invite. New models can be
/// added with one line — the rest of the app (picker, persistence, search)
/// keeps working with no other changes.
enum GuestModelCatalog {
    /// Static seed catalog. Ollama models are appended dynamically at runtime
    /// from `OllamaDiscovery.discoveredModels` — see `all` below.
    static let staticCatalog: [GuestModel] = [
        // Local image generators — native in-process diffusion (MLXImageGen,
        // same mlx-swift runtime as the LLMs). Selecting one turns the thread
        // into an image thread: your message is the prompt, the reply is the
        // generated image, rendered inline. Small/fast first.
        .init(providerId: "image", id: "sd-turbo",
              displayName: "SD-Turbo", tagline: "Local · 1–4 step · fast",
              avatarSymbol: "bolt.fill", accent: Color(hex: "16A34A")),
        .init(providerId: "image", id: "sdxl-turbo",
              displayName: "SDXL-Turbo", tagline: "Local · 1–4 step · higher-res",
              avatarSymbol: "wand.and.stars", accent: Color(hex: "0EA5E9")),
        .init(providerId: "image", id: "sd15",
              displayName: "Stable Diffusion 1.5", tagline: "Local · classic · CFG",
              avatarSymbol: "photo", accent: Color(hex: "8B5CF6")),
        .init(providerId: "image", id: "flux-schnell",
              displayName: "FLUX.1 schnell", tagline: "Local · 4-step MMDiT",
              avatarSymbol: "wand.and.stars.inverse", accent: Color(hex: "FF5C8A")),
        .init(providerId: "image", id: "qwen-image",
              displayName: "Qwen-Image", tagline: "Local · 20B MMDiT (heavy)",
              avatarSymbol: "photo.stack", accent: Color(hex: "615CED")),

        // Grok Build via local CLI — no API key, uses your installed grok binary + cached auth.
        .init(providerId: "grokbuild", id: "grok-build",
              displayName: "Grok Build (local)", tagline: "Local CLI · full Grok Build, no key",
              avatarSymbol: "x.circle.fill", accent: Color(hex: "1DA1F2")),

        // Ollama defaults — replaced/augmented at runtime by whatever
        // `ollama list` reports. These keep the picker non-empty when the
        // local server isn't running yet.
        .init(providerId: "ollama", id: "llama3.3",
              displayName: "Llama 3.3 (local)", tagline: "Local · unlimited · private",
              avatarSymbol: "house.fill", accent: Color(hex: "00B894")),
        .init(providerId: "ollama", id: "qwen2.5",
              displayName: "Qwen 2.5 (local)", tagline: "Local · unlimited · private",
              avatarSymbol: "house.fill", accent: Color(hex: "00B894")),
        .init(providerId: "ollama", id: "deepseek-r1",
              displayName: "DeepSeek R1 (local)", tagline: "Local · reasoning · unlimited",
              avatarSymbol: "house.fill", accent: Color(hex: "00B894")),
        .init(providerId: "ollama", id: "mistral",
              displayName: "Mistral (local)", tagline: "Local · unlimited · private",
              avatarSymbol: "house.fill", accent: Color(hex: "00B894")),
        .init(providerId: "ollama", id: "phi4",
              displayName: "Phi-4 (local)", tagline: "Local · small + sharp",
              avatarSymbol: "house.fill", accent: Color(hex: "00B894")),

        // Cerebras (free tier · fastest open-weight inference on the planet)
        .init(providerId: "cerebras", id: "gpt-oss-120b",
              displayName: "GPT-OSS 120B (Cerebras)", tagline: "Free · ~2000 tok/s",
              avatarSymbol: "bolt.horizontal.fill", accent: Color(hex: "F08C00")),
        .init(providerId: "cerebras", id: "zai-glm-4.7",
              displayName: "GLM-4.7 (Cerebras)", tagline: "Free · reasoning + coding",
              avatarSymbol: "bolt.horizontal.fill", accent: Color(hex: "F08C00")),

        // Qwen (DashScope international)
        .init(providerId: "qwen", id: "qwen3.7-max",
              displayName: "Qwen3.7 Max", tagline: "Alibaba flagship · agentic",
              avatarSymbol: "q.square.fill", accent: Color(hex: "615CED")),
        .init(providerId: "qwen", id: "qwen3.7-plus",
              displayName: "Qwen3.7 Plus", tagline: "Balanced · multimodal",
              avatarSymbol: "q.square.fill", accent: Color(hex: "615CED")),
        .init(providerId: "qwen", id: "qwen3.6-flash",
              displayName: "Qwen3.6 Flash", tagline: "Fast · low-cost",
              avatarSymbol: "q.square.fill", accent: Color(hex: "615CED")),

        // OpenRouter :free models — routed to free hosts when available
        .init(providerId: "openrouter", id: "deepseek/deepseek-r1:free",
              displayName: "DeepSeek R1 (OpenRouter free)", tagline: "Free reasoning · routed",
              avatarSymbol: "arrow.triangle.branch", accent: Color(hex: "00B894")),
        .init(providerId: "openrouter", id: "qwen/qwen3-coder:free",
              displayName: "Qwen3 Coder (OpenRouter free)", tagline: "Free · strong coder",
              avatarSymbol: "arrow.triangle.branch", accent: Color(hex: "00B894")),
        .init(providerId: "openrouter", id: "meta-llama/llama-3.3-70b-instruct:free",
              displayName: "Llama 3.3 70B (OpenRouter free)", tagline: "Free · Meta open",
              avatarSymbol: "arrow.triangle.branch", accent: Color(hex: "00B894")),
        .init(providerId: "openrouter", id: "google/gemini-2.0-flash-exp:free",
              displayName: "Gemini 2.0 Flash (OpenRouter free)", tagline: "Free · routed Gemini",
              avatarSymbol: "arrow.triangle.branch", accent: Color(hex: "00B894")),

        .init(providerId: "xai", id: "grok-4.3",
              displayName: "Grok 4.3", tagline: "xAI flagship · agentic, low hallucination",
              avatarSymbol: "x.circle.fill", accent: Color(hex: "1DA1F2")),
        .init(providerId: "xai", id: "grok-build-0.1",
              displayName: "Grok Build", tagline: "Coding specialist from xAI",
              avatarSymbol: "x.circle.fill", accent: Color(hex: "1DA1F2")),

    ] + [
        // Anthropic — same chat host, different model
        .init(providerId: "anthropic", id: "claude-opus-4-8",
              displayName: "Claude Opus 4.8", tagline: "Second opinion · most capable",
              avatarSymbol: "sparkles", accent: Theme.claudeOrange),
        .init(providerId: "anthropic", id: "claude-sonnet-4-6",
              displayName: "Claude Sonnet 4.6", tagline: "Fast, balanced reviewer",
              avatarSymbol: "sparkles", accent: Color(hex: "9C7DEB")),
        .init(providerId: "anthropic", id: "claude-haiku-4-5",
              displayName: "Claude Haiku 4.5", tagline: "Snappy quick-take",
              avatarSymbol: "sparkles", accent: Color(hex: "5EC9D3")),

        // OpenAI
        .init(providerId: "openai", id: "gpt-5.5",
              displayName: "ChatGPT (GPT-5.5)", tagline: "OpenAI flagship",
              avatarSymbol: "bubble.left.and.bubble.right.fill", accent: Color(hex: "10A37F")),
        .init(providerId: "openai", id: "gpt-5.4",
              displayName: "ChatGPT (GPT-5.4)", tagline: "Prior flagship · long-context",
              avatarSymbol: "bubble.left.and.bubble.right.fill", accent: Color(hex: "10A37F")),
        .init(providerId: "openai", id: "o3",
              displayName: "OpenAI o3", tagline: "Deep-thinking reasoning",
              avatarSymbol: "brain", accent: Color(hex: "10A37F")),

        // Google Gemini
        .init(providerId: "gemini", id: "gemini-3.5-flash",
              displayName: "Gemini 3.5 Flash", tagline: "Google fast flagship",
              avatarSymbol: "diamond.fill", accent: Color(hex: "4285F4")),
        .init(providerId: "gemini", id: "gemini-3.1-pro-preview",
              displayName: "Gemini 3.1 Pro", tagline: "Google reasoning flagship",
              avatarSymbol: "diamond.fill", accent: Color(hex: "4285F4")),

        // DeepSeek
        .init(providerId: "deepseek", id: "deepseek-chat",
              displayName: "DeepSeek Chat", tagline: "Open-weights generalist",
              avatarSymbol: "hexagon.fill", accent: Color(hex: "5C6FF7")),
        .init(providerId: "deepseek", id: "deepseek-reasoner",
              displayName: "DeepSeek R1", tagline: "Reasoning specialist",
              avatarSymbol: "hexagon.fill", accent: Color(hex: "5C6FF7")),

        // Mistral
        .init(providerId: "mistral", id: "mistral-large-latest",
              displayName: "Mistral Large", tagline: "European challenger",
              avatarSymbol: "wind", accent: Color(hex: "FF7000")),

        // Groq (super-fast Llama-3 hosting)
        .init(providerId: "groq", id: "openai/gpt-oss-120b",
              displayName: "GPT-OSS 120B (Groq)", tagline: "Fast open-weight · reasoning",
              avatarSymbol: "bolt.fill", accent: Color(hex: "F55036")),

        // OpenRouter — universal fallback for any model the user has access to
        .init(providerId: "openrouter", id: "anthropic/claude-3.5-sonnet",
              displayName: "OpenRouter (any model)", tagline: "Catch-all router",
              avatarSymbol: "arrow.triangle.branch", accent: Color(hex: "8E8E93")),
    ]

    /// Live catalog merging the static seed with any Ollama models that
    /// `OllamaDiscovery` has surfaced. Local models always sort to the top
    /// since they're the highest-leverage "no limits" option.
    @MainActor
    static var all: [GuestModel] {
        let dyn = OllamaDiscovery.shared.discoveredModels
        // Drop the seed Ollama entries when we have a real list — otherwise
        // the picker shows phantom models the user never installed.
        let base: [GuestModel] = dyn.isEmpty
            ? staticCatalog
            : staticCatalog.filter { $0.providerId != "ollama" }
        // In-process Apple MLX models — no key, no server. Surfaced near the top
        // alongside local Ollama since they're the highest-leverage private option.
        let mlx: [GuestModel] = MLXCatalog.models.map { spec in
            GuestModel(providerId: "mlx", id: spec.repo,
                       displayName: "\(spec.displayName) (MLX)",
                       tagline: spec.tagline,
                       avatarSymbol: "cpu.fill",
                       accent: Color(hex: spec.accentHex))
        }
        return dyn + mlx + base
    }

    @MainActor
    static func model(forKey key: String) -> GuestModel? {
        // key format: "<providerId>:<modelId>"
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return all.first { $0.providerId == parts[0] && $0.id == parts[1] }
    }

    static func key(for m: GuestModel) -> String { "\(m.providerId):\(m.id)" }
}

// MARK: - Provider info (auth + display)

struct GuestProviderInfo {
    let id: String
    let displayName: String
    let homepage: String
    /// Human label shown next to the API key field.
    let keyLabel: String
    /// Keychain account name we read/write under serviceClaudeElite.
    let keychainAccount: String
    /// True when the provider needs a user-supplied API key. False for local
    /// providers like Ollama that run on the user's machine and need no auth.
    let requiresApiKey: Bool

    init(id: String, displayName: String, homepage: String,
         keyLabel: String, keychainAccount: String,
         requiresApiKey: Bool = true) {
        self.id = id; self.displayName = displayName; self.homepage = homepage
        self.keyLabel = keyLabel; self.keychainAccount = keychainAccount
        self.requiresApiKey = requiresApiKey
    }

    static let all: [GuestProviderInfo] = [
        .init(id: "image",      displayName: "Image gen (local · pure MLX)", homepage: "https://github.com/ml-explore/mlx",
              keyLabel: "— (runs locally)", keychainAccount: "guest.image.unused",
              requiresApiKey: false),
        .init(id: "ollama",     displayName: "Ollama (local · unlimited)", homepage: "https://ollama.com/download",
              keyLabel: "OLLAMA_HOST",        keychainAccount: "guest.ollama.host",
              requiresApiKey: false),
        .init(id: "grokbuild",  displayName: "Grok Build (local CLI · no key)", homepage: "https://x.ai",
              keyLabel: "— (local ~/.grok)",  keychainAccount: "guest.grokbuild.unused",
              requiresApiKey: false),
        .init(id: "anthropic",  displayName: "Anthropic (Claude)",   homepage: "https://console.anthropic.com",
              keyLabel: "ANTHROPIC_API_KEY",  keychainAccount: "guest.anthropic.apiKey"),
        .init(id: "openai",     displayName: "OpenAI (ChatGPT)",     homepage: "https://platform.openai.com/api-keys",
              keyLabel: "OPENAI_API_KEY",     keychainAccount: "guest.openai.apiKey"),
        .init(id: "xai",        displayName: "xAI (Grok)",            homepage: "https://console.x.ai",
              keyLabel: "XAI_API_KEY",        keychainAccount: "guest.xai.apiKey"),
        .init(id: "gemini",     displayName: "Google (Gemini · free tier)",       homepage: "https://aistudio.google.com/app/apikey",
              keyLabel: "GEMINI_API_KEY",     keychainAccount: "guest.gemini.apiKey"),
        .init(id: "deepseek",   displayName: "DeepSeek",              homepage: "https://platform.deepseek.com",
              keyLabel: "DEEPSEEK_API_KEY",   keychainAccount: "guest.deepseek.apiKey"),
        .init(id: "mistral",    displayName: "Mistral (free tier)",   homepage: "https://console.mistral.ai",
              keyLabel: "MISTRAL_API_KEY",    keychainAccount: "guest.mistral.apiKey"),
        .init(id: "groq",       displayName: "Groq (free Llama hosting)",  homepage: "https://console.groq.com",
              keyLabel: "GROQ_API_KEY",       keychainAccount: "guest.groq.apiKey"),
        .init(id: "cerebras",   displayName: "Cerebras (free, ultra-fast)", homepage: "https://cloud.cerebras.ai",
              keyLabel: "CEREBRAS_API_KEY",   keychainAccount: "guest.cerebras.apiKey"),
        .init(id: "qwen",       displayName: "Qwen (Alibaba DashScope)",   homepage: "https://dashscope.console.aliyun.com",
              keyLabel: "DASHSCOPE_API_KEY",  keychainAccount: "guest.qwen.apiKey"),
        .init(id: "mlx",        displayName: "MLX (Apple · in-process · no server)", homepage: "https://github.com/ml-explore/mlx-swift-lm",
              keyLabel: "— (runs inside ClaudeElite)", keychainAccount: "guest.mlx.unused",
              requiresApiKey: false),
        .init(id: "openrouter", displayName: "OpenRouter (incl. :free models)", homepage: "https://openrouter.ai/keys",
              keyLabel: "OPENROUTER_API_KEY", keychainAccount: "guest.openrouter.apiKey"),
    ]

    static func info(for providerId: String) -> GuestProviderInfo? {
        all.first { $0.id == providerId }
    }
}

// MARK: - Guest provider protocol

/// Any LLM endpoint the "Get Agent" feature can call. Implementors only have
/// to encode the right request body for their provider — everything else
/// (history shaping, persistence, UI) lives in GuestStore + GuestProviders.
protocol GuestProvider {
    var id: String { get }
    /// True when this provider constrains generation to the tool-call grammar,
    /// so every reply is guaranteed-valid JSON. The agent loop uses this to pick
    /// the shorter protocol prompt and to skip the anti-fabrication pass, which
    /// can't trigger when a fabricated result isn't expressible.
    var usesGuidedToolCalls: Bool { get }
    /// Send the full conversation history (already formatted as plain
    /// role-tagged messages) and return the guest's reply text. Throws on
    /// network / auth / parse errors.
    func generate(model: String,
                  system: String,
                  history: [GuestMessage],
                  apiKey: String) async throws -> String

    /// Chat-mode generation. When `chatOnly` is true, a guided provider must
    /// constrain output so no file/shell tool can be called — the reply can only
    /// be a direct answer. Non-guided providers ignore it (the chat-first system
    /// prompt already tells them to just answer). Has a default so only the MLX
    /// provider needs to implement it; the default forwards to `generate`.
    func generate(model: String,
                  system: String,
                  history: [GuestMessage],
                  apiKey: String,
                  chatOnly: Bool) async throws -> String
}

extension GuestProvider {
    /// Cloud providers stream free text; only the in-process MLX path can mask
    /// logits, so guided decoding is off unless a provider opts in.
    var usesGuidedToolCalls: Bool { false }

    /// Default: ignore `chatOnly` and generate normally. Overridden by the MLX
    /// provider, which can actually restrict the sampler's grammar.
    func generate(model: String, system: String, history: [GuestMessage],
                  apiKey: String, chatOnly: Bool) async throws -> String {
        try await generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

/// Provider-agnostic message format. The provider adapter reshapes this into
/// whatever wire format its API expects (Anthropic blocks, OpenAI messages,
/// Gemini contents, etc.).
struct GuestMessage {
    enum Role: String { case system, user, assistant }
    let role: Role
    let text: String
}

// MARK: - Provider registry

enum GuestProviders {
    static func provider(for id: String) -> GuestProvider? {
        switch id {
        case "ollama":     return OllamaGuestProvider()
        case "grokbuild":  return GrokBuildGuestProvider()
        case "anthropic":  return AnthropicGuestProvider()
        case "openai":     return OpenAIGuestProvider()
        case "xai":        return XAIGuestProvider()
        case "gemini":     return GeminiGuestProvider()
        case "deepseek":   return DeepSeekGuestProvider()
        case "mistral":    return MistralGuestProvider()
        case "groq":       return GroqGuestProvider()
        case "cerebras":   return CerebrasGuestProvider()
        case "qwen":       return QwenGuestProvider()
        case "mlx":        return MLXGuestProvider()
        case "openrouter": return OpenRouterGuestProvider()
        default: return nil
        }
    }

    /// Local no-key provider check used by the picker (binary presence).
    static func grokBuildAvailable() -> Bool {
        GrokBuildGuestProvider.isAvailable()
    }

    /// True if a Keychain entry exists for this provider's API key.
    static func hasKey(for providerId: String) -> Bool {
        guard let info = GuestProviderInfo.info(for: providerId) else { return false }
        return (try? Keychain.get(account: info.keychainAccount)) != nil
    }

    static func apiKey(for providerId: String) -> String? {
        guard let info = GuestProviderInfo.info(for: providerId) else { return nil }
        return try? Keychain.get(account: info.keychainAccount)
    }

    static func setApiKey(_ key: String, for providerId: String) throws {
        guard let info = GuestProviderInfo.info(for: providerId) else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try Keychain.delete(account: info.keychainAccount)
        } else {
            try Keychain.set(trimmed, account: info.keychainAccount)
        }
    }
}

// MARK: - HTTP helper

private enum GuestHTTP {
    static func postJSON(_ urlString: String,
                         headers: [String: String],
                         body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "GuestHTTP", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "bad URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 90
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let any = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if !(200...299).contains(code) {
            let raw = String(data: data, encoding: .utf8)?.prefix(500) ?? ""
            throw NSError(domain: "GuestHTTP", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(raw)"])
        }
        return any
    }
}

// MARK: - Anthropic adapter

struct AnthropicGuestProvider: GuestProvider {
    let id = "anthropic"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        var msgs: [[String: Any]] = []
        for m in history where m.role != .system {
            msgs.append(["role": m.role.rawValue, "content": m.text])
        }
        let body: [String: Any] = [
            "model": model,
            "system": system,
            "max_tokens": 4096,
            "messages": msgs,
        ]
        let json = try await GuestHTTP.postJSON(
            "https://api.anthropic.com/v1/messages",
            headers: [
                "x-api-key": apiKey,
                "anthropic-version": "2023-06-01",
            ],
            body: body)
        if let content = json["content"] as? [[String: Any]] {
            var out = ""
            for blk in content where (blk["type"] as? String) == "text" {
                out += blk["text"] as? String ?? ""
            }
            return out
        }
        return ""
    }
}

// MARK: - OpenAI-compatible chat-completions

private struct OpenAICompatibleClient {
    let baseURL: String
    let authHeader: String   // "Authorization" or "api-key"
    let authPrefix: String   // "Bearer " or ""
    let extraHeaders: [String: String]

    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        var msgs: [[String: Any]] = []
        if !system.isEmpty { msgs.append(["role": "system", "content": system]) }
        for m in history { msgs.append(["role": m.role.rawValue, "content": m.text]) }
        let body: [String: Any] = [
            "model": model,
            "messages": msgs,
            "stream": false,
        ]
        var headers = extraHeaders
        headers[authHeader] = "\(authPrefix)\(apiKey)"
        let json = try await GuestHTTP.postJSON(baseURL, headers: headers, body: body)
        if let choices = json["choices"] as? [[String: Any]],
           let first = choices.first,
           let msg = first["message"] as? [String: Any],
           let content = msg["content"] as? String {
            return content
        }
        return ""
    }
}

struct OpenAIGuestProvider: GuestProvider {
    let id = "openai"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.openai.com/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct XAIGuestProvider: GuestProvider {
    let id = "xai"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.x.ai/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct DeepSeekGuestProvider: GuestProvider {
    let id = "deepseek"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.deepseek.com/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct MistralGuestProvider: GuestProvider {
    let id = "mistral"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.mistral.ai/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct GroqGuestProvider: GuestProvider {
    let id = "groq"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.groq.com/openai/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct OpenRouterGuestProvider: GuestProvider {
    let id = "openrouter"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://openrouter.ai/api/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [
                "HTTP-Referer": "https://claudeelite.local",
                "X-Title": "ClaudeElite",
            ]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

// MARK: - Gemini adapter (own request shape)

struct GeminiGuestProvider: GuestProvider {
    let id = "gemini"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        // Gemini uses contents[].parts[].text; system_instruction is separate.
        var contents: [[String: Any]] = []
        for m in history {
            let role = (m.role == .assistant) ? "model" : "user"
            contents.append(["role": role, "parts": [["text": m.text]]])
        }
        var body: [String: Any] = [
            "contents": contents,
        ]
        if !system.isEmpty {
            body["system_instruction"] = ["parts": [["text": system]]]
        }
        let url = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)"
        let json = try await GuestHTTP.postJSON(url, headers: [:], body: body)
        if let candidates = json["candidates"] as? [[String: Any]],
           let first = candidates.first,
           let content = first["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }
}

// MARK: - Cerebras + Qwen (OpenAI-compatible)

struct CerebrasGuestProvider: GuestProvider {
    let id = "cerebras"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://api.cerebras.ai/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

struct QwenGuestProvider: GuestProvider {
    let id = "qwen"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        try await OpenAICompatibleClient(
            baseURL: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions",
            authHeader: "Authorization", authPrefix: "Bearer ",
            extraHeaders: [:]
        ).generate(model: model, system: system, history: history, apiKey: apiKey)
    }
}

// MARK: - Ollama (local · no API key)

struct OllamaGuestProvider: GuestProvider {
    let id = "ollama"
    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        // Ollama exposes a native /api/chat that doesn't require any auth.
        // We bypass OpenAICompatibleClient because we don't want to send a
        // stale "Authorization: Bearer " header to a local server.
        var msgs: [[String: Any]] = []
        if !system.isEmpty { msgs.append(["role": "system", "content": system]) }
        for m in history { msgs.append(["role": m.role.rawValue, "content": m.text]) }
        let body: [String: Any] = [
            "model": model,
            "messages": msgs,
            "stream": false,
        ]
        let host = OllamaDiscovery.host
        let json = try await GuestHTTP.postJSON(
            "\(host)/api/chat",
            headers: [:],
            body: body)
        if let msg = json["message"] as? [String: Any],
           let content = msg["content"] as? String {
            return content
        }
        return ""
    }
}

// MARK: - Grok Build (local CLI, no API key)
// Spawns the user's installed `grok` binary in headless mode (`grok -p ...`).
// Uses cached auth from ~/.grok (no key needed in ClaudeElite). Restricted
// tools + temp cwd + single turn to make it behave as a pure "draft a reply"
// guest rather than a full agent mutating files.
struct GrokBuildGuestProvider: GuestProvider {
    let id = "grokbuild"

    static func binaryPath() -> String {
        (NSString(string: "~/.grok/bin/grok").expandingTildeInPath)
    }

    static func isAvailable() -> Bool {
        FileManager.default.fileExists(atPath: binaryPath())
    }

    func generate(model: String, system: String,
                  history: [GuestMessage], apiKey: String) async throws -> String {
        let bin = Self.binaryPath()
        guard Self.isAvailable() else {
            throw NSError(domain: "GrokBuildGuestProvider", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "Grok Build CLI not found at \(bin). Make sure ~/.grok is installed and the binary is present."])
        }

        // Format history as plain text for the prompt. The system prompt (guest framing)
        // is passed via --system-prompt-override so the CLI uses it as the core instructions.
        let historyText = history.map { m in
            let r: String
            switch m.role {
            case .user: r = "User"
            case .assistant: r = "Assistant"
            case .system: r = "System"
            }
            return "\(r): \(m.text)"
        }.joined(separator: "\n\n")

        let userPrompt = """
        Conversation so far:

        \(historyText)

        Draft the next reply. Output ONLY the reply body text. No labels, no salutations, no extra text.
        """

        let tmpDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("claudeelite-guest-grokbuild-\(UUID().uuidString.prefix(12))")
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

        let args: [String] = [
            "-p", userPrompt,
            "--system-prompt-override", system,
            "--model", model.isEmpty ? "grok-build" : model,
            "--output-format", "json",
            "--max-turns", "5",
            "--no-subagents",
            "--no-plan",
            "--disallowed-tools", "Agent,run_terminal_cmd,search_replace,write_file,read_file,grep,list_dir,web_search,web_fetch,mcp",
            "--cwd", tmpDir,
            "--yolo"
        ]

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    var text = ""
                    if let json = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any],
                       let t = json["text"] as? String {
                        text = t
                    } else {
                        text = (String(data: outData, encoding: .utf8) ?? "")
                    }
                    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if proc.terminationStatus == 0 {
                        if text.lowercased().contains("max turns reached") && text.count < 100 {
                            text = ""  // will be treated as failure upstream or retried by caller
                        }
                        continuation.resume(returning: text)
                    } else {
                        let errStr = String(data: errData, encoding: .utf8) ?? ""
                        continuation.resume(throwing: NSError(domain: "GrokBuildGuestProvider", code: Int(proc.terminationStatus),
                                                              userInfo: [NSLocalizedDescriptionKey: "grok exited \(proc.terminationStatus): \(errStr.prefix(500))"]))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Ollama discovery

/// Polls the local Ollama daemon (default: http://localhost:11434) and
/// republishes the installed models into `GuestModelCatalog`. The settings
/// pane and Get Agent picker observe this so newly-pulled models appear
/// without an app restart.
@Observable
@MainActor
final class OllamaDiscovery {
    static let shared = OllamaDiscovery()

    /// Allow override via Keychain (account "guest.ollama.host"); falls back
    /// to localhost. Stored as a plain string, no auth header.
    /// `nonisolated` so the network adapter (off-main-actor) can read it.
    nonisolated static var host: String {
        if let custom = try? Keychain.get(account: "guest.ollama.host"),
           !custom.trimmingCharacters(in: .whitespaces).isEmpty {
            return custom
        }
        return "http://localhost:11434"
    }

    enum DaemonStatus: Equatable {
        case unknown, online, offline(String)
    }

    var status: DaemonStatus = .unknown
    var discoveredModels: [GuestModel] = []
    var lastRefresh: Date?
    var isRefreshing: Bool = false

    init() {
        Task { await refresh() }
    }

    /// Hit GET /api/tags and rebuild discoveredModels.
    func refresh() async {
        if isRefreshing { return }
        isRefreshing = true
        defer { isRefreshing = false; lastRefresh = Date() }

        guard let url = URL(string: "\(Self.host)/api/tags") else {
            status = .offline("bad url")
            discoveredModels = []
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                status = .offline("HTTP \(code)")
                discoveredModels = []
                return
            }
            guard let any = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = any["models"] as? [[String: Any]] else {
                status = .offline("bad response")
                discoveredModels = []
                return
            }
            let parsed: [GuestModel] = models.compactMap { row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                let detail = row["details"] as? [String: Any]
                let param = detail?["parameter_size"] as? String ?? ""
                let family = detail?["family"] as? String ?? ""
                let tagline = [param, family]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                return GuestModel(
                    providerId: "ollama",
                    id: name,
                    displayName: prettifyOllamaName(name),
                    tagline: tagline.isEmpty ? "Local · unlimited · private" : "Local · \(tagline)",
                    avatarSymbol: "house.fill",
                    accent: Color(hex: "00B894")
                )
            }
            discoveredModels = parsed
            status = .online
        } catch {
            status = .offline(error.localizedDescription)
            discoveredModels = []
        }
    }

    /// "qwen2.5:14b" → "Qwen 2.5 · 14b"
    private func prettifyOllamaName(_ name: String) -> String {
        let parts = name.split(separator: ":", maxSplits: 1).map(String.init)
        let base = parts.first.map { $0.replacingOccurrences(of: "-", with: " ") } ?? name
        let cap = base
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        if parts.count == 2 {
            return "\(cap) · \(parts[1])"
        }
        return cap
    }

    /// Convenience for the settings pane "Open ollama.com" link.
    static let downloadURL = URL(string: "https://ollama.com/download")!
}
