import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import MLX
import MLXNN
import MLXRandom

// MARK: - Native (in-process) image generation framework
//
// Diffusion image models run INSIDE ClaudeElite on the same mlx-swift runtime
// the app already uses for LLMs — no Python, no subprocess, no separate repo.
// The design is multi-model: each architecture (Stable Diffusion / SDXL, FLUX
// MMDiT, Qwen-Image MMDiT) is a `DiffusionPipeline` the runtime can load and
// drive. Shared machinery (weight loading + on-the-fly quantization, schedulers,
// latent<->image, native PNG output, memory caps) lives here once.

// MARK: Architectures + catalog

enum ImageArch: String, Codable, CaseIterable {
    case sd15            // Stable Diffusion 1.x  (UNet + CLIP-L + VAE)
    case sdTurbo         // SD-Turbo (1–4 step distilled sd21)
    case sdxl            // SDXL (UNet + CLIP-L + CLIP-bigG + VAE)
    case sdxlTurbo       // SDXL-Turbo (1–4 step)
    case fluxSchnell     // FLUX.1-schnell (MMDiT + CLIP-L + T5-XXL + VAE)
    case qwenImage       // Qwen-Image (60-layer MMDiT + Qwen2.5-VL + 3D VAE)

    /// Whether this arch needs classifier-free guidance (turbo/schnell don't).
    var usesCFG: Bool {
        switch self {
        case .sdTurbo, .sdxlTurbo, .fluxSchnell: return false
        case .sd15, .sdxl, .qwenImage: return true
        }
    }
    var defaultSteps: Int {
        switch self {
        case .sdTurbo, .sdxlTurbo: return 2
        case .fluxSchnell: return 4
        case .sd15: return 20
        case .sdxl: return 25
        case .qwenImage: return 20
        }
    }
    var defaultSize: Int {
        switch self {
        case .sd15, .sdTurbo: return 512
        default: return 1024
        }
    }
    var defaultCFG: Float {
        switch self {
        case .sd15: return 7.5
        case .sdxl: return 6.0
        case .qwenImage: return 4.0
        default: return 0.0
        }
    }
}

/// One installable image model. `repo` is the Hugging Face repo id; `guestId`
/// is the id used in the guest-model picker (`image:<guestId>`).
struct ImageGenModelSpec: Identifiable, Hashable {
    let guestId: String
    let displayName: String
    let repo: String
    let arch: ImageArch
    let approxGB: Double
    var id: String { guestId }
}

enum ImageGenCatalog {
    /// Broad coverage across the open diffusion families the framework can host.
    /// Small/fast first (these actually fly in-process on Apple Silicon).
    static let models: [ImageGenModelSpec] = [
        .init(guestId: "sd-turbo", displayName: "SD-Turbo",
              repo: "stabilityai/sd-turbo", arch: .sdTurbo, approxGB: 2.6),
        .init(guestId: "sdxl-turbo", displayName: "SDXL-Turbo",
              repo: "stabilityai/sdxl-turbo", arch: .sdxlTurbo, approxGB: 6.9),
        .init(guestId: "sd15", displayName: "Stable Diffusion 1.5",
              repo: "stable-diffusion-v1-5/stable-diffusion-v1-5", arch: .sd15, approxGB: 2.1),
        .init(guestId: "flux-schnell", displayName: "FLUX.1 schnell",
              repo: "black-forest-labs/FLUX.1-schnell", arch: .fluxSchnell, approxGB: 34.0),
        .init(guestId: "qwen-image", displayName: "Qwen-Image",
              repo: "Qwen/Qwen-Image", arch: .qwenImage, approxGB: 58.0),
    ]

    static func spec(guestId: String) -> ImageGenModelSpec? {
        models.first { $0.guestId == guestId }
    }
}

// MARK: Errors + progress

enum ImageGenError: LocalizedError {
    case archNotYetImplemented(ImageArch)
    case weightsMissing(String)
    case badOutput(String)
    var errorDescription: String? {
        switch self {
        case .archNotYetImplemented(let a): return "In-process pipeline for \(a.rawValue) is not wired up yet."
        case .weightsMissing(let s): return "Model weights not found: \(s). Download the model first."
        case .badOutput(let s): return "Image generation produced no valid output: \(s)"
        }
    }
}

struct ImageGenParams {
    var size: Int
    var steps: Int
    var cfg: Float
    var seed: UInt64
    var negative: String = ""
}

// MARK: Pipeline protocol (one per architecture)

/// A loaded, ready-to-run diffusion pipeline. Implementations own their model
/// modules and produce a pixel array [H, W, 3] in 0...255.
protocol DiffusionPipeline: AnyObject {
    var arch: ImageArch { get }
    /// Generate one image. `onStep` reports (currentStep, totalSteps) for UI.
    func generate(prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> MLXArray
}

// MARK: Native image output (no Pillow, no zlib hack — CoreGraphics)

enum ImageOutput {
    /// [H, W, 3] float (0...255) -> CGImage.
    static func cgImage(from pixels: MLXArray) -> CGImage? {
        let a = clip(pixels, min: 0, max: 255).asType(.uint8)
        eval(a)
        let h = a.dim(0), w = a.dim(1)
        let rgb = a.asArray(UInt8.self)                 // H*W*3, row-major
        var rgba = [UInt8](repeating: 255, count: h * w * 4)
        for i in 0 ..< (h * w) {
            rgba[i * 4 + 0] = rgb[i * 3 + 0]
            rgba[i * 4 + 1] = rgb[i * 3 + 1]
            rgba[i * 4 + 2] = rgb[i * 3 + 2]
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        return ctx.makeImage()
    }

    @discardableResult
    static func savePNG(_ pixels: MLXArray, to url: URL) throws -> URL {
        guard let cg = cgImage(from: pixels) else {
            throw ImageGenError.badOutput("could not build CGImage")
        }
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageGenError.badOutput("could not create PNG destination")
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageGenError.badOutput("PNG finalize failed")
        }
        return url
    }
}

// MARK: Runtime (loads + caches pipelines, generates in-process)

/// Owns loaded pipelines off the main actor and runs generation. One pipeline
/// resident at a time (they're multi-GB); loading a new arch evicts the old.
actor ImageGenRuntime {
    static let shared = ImageGenRuntime()

    // Bound MLX's Metal buffer cache like MLXRuntime does, so image models don't
    // balloon wired memory across a multi-step denoise. Runs once.
    private static let _boundMemory: Void = {
        MLX.Memory.cacheLimit = 512 * 1024 * 1024
    }()

    private var loaded: (guestId: String, pipeline: DiffusionPipeline)?

    /// Where generated PNGs are written (rendered inline in chat via @path).
    static func outputDirectory() -> URL {
        let base = DemoMode.supportRoot
            .appendingPathComponent("generated-images")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// Build the pipeline for a spec. Per-arch pipelines are added as they are
    /// implemented; unimplemented arches throw a clear error.
    /// Newest snapshot dir for a repo in the active HF cache.
    static func snapshotDir(for repo: String) -> URL? {
        let env = ProcessInfo.processInfo.environment
        let hub: String
        if let c = env["HF_HUB_CACHE"] { hub = c }
        else if let h = env["HF_HOME"] { hub = h + "/hub" }
        else { hub = "/Volumes/MLXModels/hf-cache/hub" }
        let folder = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        let snaps = URL(fileURLWithPath: hub).appendingPathComponent(folder).appendingPathComponent("snapshots")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: snaps, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]), !entries.isEmpty else { return nil }
        return entries.max {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast <
            (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
    }

    private func makePipeline(_ spec: ImageGenModelSpec) throws -> DiffusionPipeline {
        _ = ImageGenRuntime._boundMemory
        guard let dir = ImageGenRuntime.snapshotDir(for: spec.repo) else {
            throw ImageGenError.weightsMissing("\(spec.repo) not downloaded")
        }
        switch spec.arch {
        case .sdTurbo:
            return try StableDiffusionPipeline(arch: spec.arch, dir: dir)
        case .sdxlTurbo:
            return try SDXLPipeline(arch: spec.arch, dir: dir)
        case .qwenImage:
            return try QwenImagePipeline(arch: spec.arch, dir: dir)
        case .fluxSchnell:
            return try FluxPipeline(arch: spec.arch, dir: dir)
        // sd15 pipeline registers here when it lands.
        default:
            throw ImageGenError.archNotYetImplemented(spec.arch)
        }
    }

    private func pipeline(for spec: ImageGenModelSpec) throws -> DiffusionPipeline {
        if let l = loaded, l.guestId == spec.guestId { return l.pipeline }
        loaded = nil
        MLX.Memory.clearCache()
        let p = try makePipeline(spec)
        loaded = (spec.guestId, p)
        return p
    }

    /// Generate an image and return the written PNG path plus rich telemetry.
    func generate(guestId: String, prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> (path: String, stats: ImageGenStats) {
        guard let spec = ImageGenCatalog.spec(guestId: guestId) else {
            throw ImageGenError.weightsMissing("unknown image model \(guestId)")
        }
        // Run the whole pipeline on the CPU device. On a machine whose CPU is
        // pinned by other work, Metal command buffers get starved and the macOS
        // GPU watchdog kills them mid-denoise; the CPU path can't trip that and
        // completes regardless of system load. Set the device GLOBALLY (not the
        // task-local scoped variant) so it survives the actor's thread hops and
        // MLX's lazy eval. (Toggle via `imageGen.device` = "gpu".)
        let pref = ProcessInfo.processInfo.environment["IMAGEGEN_DEVICE"]
            ?? (UserDefaults.standard.object(forKey: "imageGen.device") as? String)
        let useCPU = pref != "gpu"
        Device.setDefault(device: Device(useCPU ? .cpu : .gpu))

        let t0 = Date()
        let timer = StepTimer(onStep)
        let pipe = try pipeline(for: spec)                       // load (once, cached)
        let loadedAt = Date()
        let pixels = try pipe.generate(prompt: prompt, params: params, onStep: timer.tick)
        let denoiseEnd = Date()
        let out = ImageGenRuntime.outputDirectory()
            .appendingPathComponent("\(guestId)-\(UUID().uuidString.prefix(8)).png")
        let path = try ImageOutput.savePNG(pixels, to: out).path
        let end = Date()

        let firstStep = timer.first ?? loadedAt
        let denoise = max(0, timer.last.timeIntervalSince(firstStep))
        let steps = max(1, timer.count)
        let stats = ImageGenStats(
            device: useCPU ? "CPU" : "GPU",
            setupSeconds: firstStep.timeIntervalSince(t0),        // model load + text-encode
            denoiseSeconds: denoise,
            decodeSeconds: end.timeIntervalSince(denoiseEnd),     // VAE decode + PNG encode
            totalSeconds: end.timeIntervalSince(t0),
            steps: steps,
            stepsPerSecond: denoise > 0 ? Double(steps) / denoise : 0,
            width: params.size, height: params.size,
            latent: params.size / 8,
            activeMemoryMB: MLX.Memory.activeMemory >> 20,
            peakMemoryMB: MLX.Memory.peakMemory >> 20)
        return (path, stats)
    }
}

/// Telemetry for one image generation, shown in the result signature.
struct ImageGenStats: Sendable {
    var device: String
    var setupSeconds: Double
    var denoiseSeconds: Double
    var decodeSeconds: Double
    var totalSeconds: Double
    var steps: Int
    var stepsPerSecond: Double
    var width: Int
    var height: Int
    var latent: Int
    var activeMemoryMB: Int
    var peakMemoryMB: Int
}

/// Records per-step timing while forwarding to the user's progress callback.
/// onStep is called sequentially from the pipeline's compute thread.
final class StepTimer: @unchecked Sendable {
    private let lock = NSLock()
    var first: Date?
    var last = Date()
    var count = 0
    private let user: @Sendable (Int, Int) -> Void
    init(_ u: @escaping @Sendable (Int, Int) -> Void) { user = u }
    func tick(_ s: Int, _ t: Int) {
        lock.lock()
        if first == nil { first = Date() }
        last = Date(); count = s
        lock.unlock()
        user(s, t)
    }
}

// MARK: - Headless CLI: `ClaudeElite --imagegen-test <guestId> --prompt "<text>"`

enum ImageGenSelfTest {
    static func run() -> Never {
        func out(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        let args = CommandLine.arguments
        func val(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count, !args[i + 1].hasPrefix("--") else { return nil }
            return args[i + 1]
        }
        let gid = val("--imagegen-test") ?? "sd-turbo"
        let prompt = val("--prompt") ?? "a red fox sitting in a snowy pine forest, golden hour"
        guard let spec = ImageGenCatalog.spec(guestId: gid) else { out("unknown model \(gid)"); exit(2) }
        var params = ImageGenParams(size: spec.arch.defaultSize, steps: spec.arch.defaultSteps,
                                    cfg: spec.arch.defaultCFG, seed: 42)
        if let s = val("--size").flatMap({ Int($0) }) { params.size = s }
        if let s = val("--steps").flatMap({ Int($0) }) { params.steps = s }
        out("imagegen-test: \(spec.displayName)  size=\(params.size) steps=\(params.steps)\n  prompt: \(prompt)")

        let sema = DispatchSemaphore(value: 0)
        var code: Int32 = 0
        Task {
            let t0 = Date()
            do {
                let (path, st) = try await ImageGenRuntime.shared.generate(
                    guestId: gid, prompt: prompt, params: params,
                    onStep: { s, t in out("  step \(s)/\(t)") })
                out(String(format: "OK  %@  (%.1fs)", path, Date().timeIntervalSince(t0)))
                out(String(format: "  %@ · %.2f steps/s · setup %.1fs · denoise %.1fs · decode %.1fs · active %dMB peak %dMB",
                           st.device, st.stepsPerSecond, st.setupSeconds, st.denoiseSeconds,
                           st.decodeSeconds, st.activeMemoryMB, st.peakMemoryMB))
            } catch {
                out("FAIL: \(error)"); code = 1
            }
            sema.signal()
        }
        sema.wait()
        exit(code)
    }
}
