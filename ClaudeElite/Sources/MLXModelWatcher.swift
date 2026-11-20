import Foundation

// MARK: - Local (MLX) model release watcher
//
// Keeps the local model roster current the same way ChangelogStore keeps Claude
// models current: poll a source, diff against what we already know, and surface
// genuinely-new things as feed entries + notifications.
//
// Source of truth is the `mlx-community` org on HuggingFace rather than each
// vendor's announcement, because that org is exactly the set of models this app
// can actually load in-process. A model only appears there once somebody has
// converted it to MLX, so the feed self-filters to "runnable today" — no
// alerting on a release we couldn't run for another month.
//
// Two signals are merged:
//   1. NEW      — recently created repos (catches a release on day one)
//   2. TRENDING — high-download repos (catches the ones that actually matter)
// plus an UPGRADE check against MLXCatalog, so it tells you what to *replace*
// ("you run Qwen3-8B; Qwen3.5-35B-A3B is out"), not just what exists.

struct HFModelInfo: Codable, Hashable {
    let id: String                  // "mlx-community/Qwen3.5-35B-A3B-4bit"
    var downloads: Int = 0
    var likes: Int = 0
    var createdAt: String? = nil

    var leaf: String { id.split(separator: "/").last.map(String.init) ?? id }

    /// Rough on-disk size from the parameter count + quantisation in the name.
    /// Good enough to warn "this is a 20GB download" before you commit.
    var approxGB: Double {
        let n = leaf.lowercased()
        var params = 0.0
        if let m = n.range(of: #"(\d+(?:\.\d+)?)b"#, options: .regularExpression) {
            params = Double(n[m].dropLast()) ?? 0
        }
        // MoE repos are named "35B-A3B" — the first number is what's stored.
        var bitsPerParam = 0.5                       // 4-bit default
        if n.contains("8bit") { bitsPerParam = 1.0 }
        else if n.contains("6bit") { bitsPerParam = 0.75 }
        else if n.contains("bf16") || n.contains("fp16") { bitsPerParam = 2.0 }
        return (params * bitsPerParam).rounded(toPlaces: 1)
    }

    /// Family key used for upgrade comparison ("qwen", "llama", …). Broad on
    /// purpose: it should recognize every text-LLM family MLXLLM can load, so
    /// new releases actually surface. (Non-text repos are filtered separately by
    /// `isLikelyNonText`, so a wide family list here doesn't add noise.)
    var family: String? {
        let n = leaf.lowercased()
        for f in MLXModelWatcher.knownFamilies {
            if n.contains(f) { return f }
        }
        return nil
    }

    /// Generation number for the family ("Qwen3.5-…" -> 3.5). Used to decide
    /// whether this is genuinely newer than what's already in the catalog.
    var generation: Double? {
        let n = leaf.lowercased()
        guard let fam = family,
              let r = n.range(of: fam + #"[-_]?(\d+(?:\.\d+)?)"#, options: .regularExpression)
        else { return nil }
        let digits = n[r].dropFirst(fam.count).drop(while: { !$0.isNumber })
        return Double(digits)
    }
}

private extension Double {
    func rounded(toPlaces p: Int) -> Double {
        let f = Foundation.pow(10.0, Double(p)); return (self * f).rounded() / f
    }
}

@MainActor
final class MLXModelWatcher {
    static let shared = MLXModelWatcher()

    /// Every text-LLM family MLXLLM can load — the watcher was only tracking 11
    /// of these, so whole new families (Cohere, EXAONE, GPT-OSS, Nemotron, Kimi,
    /// SeedOSS, ERNIE, InternLM, Jamba, Falcon, MiniMax, Hunyuan, abliterated/
    /// "heretic" fine-tunes…) never surfaced. Uncensored variants carry their
    /// base family name (e.g. "qwen…uncensored"), so they match here too.
    static let knownFamilies: [String] = [
        "qwen", "llama", "mistral", "mixtral", "gemma", "deepseek", "glm", "phi",
        "smollm", "granite", "olmo", "starcoder", "cohere", "command", "aya",
        "exaone", "ernie", "minimax", "gpt-oss", "gptoss", "gpt_oss", "internlm",
        "baichuan", "jamba", "falcon", "nemotron", "apertus", "kimi", "hunyuan",
        "seed-oss", "seedoss", "lfm2", "bitnet", "minicpm", "openelm", "olmoe",
        "mamba", "yi-", "acereason", "bailing", "neuraldaredevil", "dolphin",
        "hermes", "qwq", "magistral", "devstral", "ling", "arcee", "afmoe",
    ]
    private var trackedFamilies: Set<String> { Set(MLXModelWatcher.knownFamilies) }

    /// Non-text repos (image/audio/video/vision/embeddings/diffusion) that a
    /// broad family match might still let through — skip so the feed stays LLMs.
    static func isLikelyNonText(_ leaf: String) -> Bool {
        let n = leaf.lowercased()
        return ["-vl", "vision", "audio", "video", "omni", "image", "-vae",
                "clip", "whisper", "embed", "reranker", "diffusion", "flux",
                "stable-diffusion", "sdxl", "musicgen", "parler", "kokoro", "tts",
                "wav2vec", "siglip", "florence", "-ocr"].contains { n.contains($0) }
    }
    /// A brand-new repo has no downloads yet, so "new" and "popular" need
    /// different bars — otherwise you either miss day-one releases or drown in
    /// every experimental upload.
    private let trendingMinDownloads = 500
    private let newWithinDays = 21.0

    private var seenPath: String {
        DemoMode.supportRoot
            .appendingPathComponent("mlx_seen_models.json").path
    }

    private func loadSeen() -> Set<String> {
        guard let d = FileManager.default.contents(atPath: seenPath),
              let a = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Set(a)
    }
    private func saveSeen(_ s: Set<String>) {
        let url = URL(fileURLWithPath: seenPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(Array(s).sorted()) { try? d.write(to: url) }
    }

    // MARK: fetching

    private func fetch(_ urlString: String) async -> [HFModelInfo] {
        guard let url = URL(string: urlString) else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return (try? JSONDecoder().decode([HFModelInfo].self, from: data)) ?? []
    }

    private func isRecent(_ iso: String?) -> Bool {
        guard let iso else { return false }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let d = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let d else { return false }
        return Date().timeIntervalSince(d) < newWithinDays * 86_400
    }

    /// Poll HuggingFace and return feed entries for anything genuinely new.
    /// Returns (entries, notifications) — notifications are only for the
    /// high-signal subset so the phone doesn't buzz for every conversion.
    func poll(firstRun: Bool) async -> (entries: [ChangelogEntry], notify: [String]) {
        let base = "https://huggingface.co/api/models?author=mlx-community&limit=100"
        async let newest = fetch(base + "&sort=createdAt&direction=-1")
        async let popular = fetch(base + "&sort=downloads&direction=-1")
        let all = await newest + popular

        // A failed fetch and "nothing new" look identical downstream. Bail before
        // touching the seen-set, otherwise an offline poll persists an empty seed
        // and we lose a cycle re-seeding once the network returns.
        guard !all.isEmpty else { return ([], []) }

        // Dedupe, keep only tracked families, drop non-4bit noise unless popular.
        var byID: [String: HFModelInfo] = [:]
        for m in all {
            guard let f = m.family, trackedFamilies.contains(f) else { continue }
            guard !MLXModelWatcher.isLikelyNonText(m.leaf) else { continue }
            let n = m.leaf.lowercased()
            let usableQuant = n.contains("4bit") || n.contains("6bit") || n.contains("8bit")
            guard usableQuant else { continue }
            if let e = byID[m.id], e.downloads >= m.downloads { continue }
            byID[m.id] = m
        }

        var seen = loadSeen()
        // First run seeds silently — otherwise the very first poll would fire a
        // hundred notifications for models that have existed for months.
        if firstRun || seen.isEmpty {
            saveSeen(Set(byID.keys))
            return ([], [])
        }

        // What generation of each family do we already run locally?
        var localGen: [String: Double] = [:]
        for spec in MLXCatalog.models {
            let info = HFModelInfo(id: spec.repo)
            if let f = info.family, let g = info.generation {
                localGen[f] = max(localGen[f] ?? 0, g)
            }
        }

        var entries: [ChangelogEntry] = []
        var notify: [String] = []
        let catalogRepos = Set(MLXCatalog.models.map { $0.repo })

        for (id, m) in byID where !seen.contains(id) {
            seen.insert(id)
            guard !catalogRepos.contains(id) else { continue }

            let isTrending = m.downloads >= trendingMinDownloads
            let isNew = isRecent(m.createdAt)
            // An upgrade = newer generation of a family already in the catalog.
            var isUpgrade = false
            if let f = m.family, let g = m.generation, let have = localGen[f], g > have {
                isUpgrade = true
            }
            guard isTrending || isNew || isUpgrade else { continue }

            var why: [String] = []
            if isUpgrade, let f = m.family, let have = localGen[f], let g = m.generation {
                why.append("**Newer than what you run** — you have \(f.capitalized) \(clean(have)), this is \(clean(g)).")
            }
            if isTrending { why.append("\(m.downloads.formatted()) downloads.") }
            if isNew { why.append("Published in the last \(Int(newWithinDays)) days.") }

            let size = m.approxGB > 0 ? String(format: " · ~%.1fGB", m.approxGB) : ""
            entries.append(ChangelogEntry(
                id: "mlx:\(id)",
                source: .localModel,
                title: "New local model: \(m.leaf)",
                dateText: shortDate(Date()),
                sortKey: Date().timeIntervalSince1970,
                body: """
                `\(id)`\(size)

                \(why.joined(separator: " "))

                Runs in-process via MLX. Add it to `MLXCatalog` to use it as a guest agent.
                """,
                url: "https://huggingface.co/\(id)",
                firstSeen: Date()))

            // Only buzz the phone for upgrades or genuinely popular releases.
            if isUpgrade || m.downloads >= trendingMinDownloads * 4 { notify.append(m.leaf) }
        }

        saveSeen(seen)
        return (entries, notify)
    }

    private func clean(_ d: Double) -> String {
        d == d.rounded() ? String(Int(d)) : String(d)
    }
    private func shortDate(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MMM d, yyyy"; return f.string(from: d)
    }
}
