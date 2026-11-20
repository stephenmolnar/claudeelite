import Foundation
import MLX
import MLXNN
import MLXRandom

// MARK: - Native SDXL / SDXL-Turbo pipeline, in-process.
// Two text encoders (CLIP-L 768 + OpenCLIP-bigG 1280, penultimate hidden states
// concatenated to 2048 for cross-attention; bigG pooled + size time_ids for the
// "text_time" added conditioning), a 3-level UNet with variable transformer
// depth [1,2,10], and the shared AutoencoderKL decoder. Reuses the generic
// blocks from MLXImageGenSD.swift (ResnetBlock2D, Transformer2DModel, VAEDecoder…).

private func sxSilu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(x) }

private func sxAttention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, heads: Int, mask: MLXArray? = nil) -> MLXArray {
    let (b, lq, dim) = (q.dim(0), q.dim(1), q.dim(2)); let hd = dim / heads; let lk = k.dim(1)
    let scale = 1.0 / Float(hd).squareRoot()
    func sh(_ t: MLXArray, _ l: Int) -> MLXArray { t.reshaped(b, l, heads, hd).transposed(0, 2, 1, 3) }
    var s = matmul(sh(q, lq), sh(k, lk).transposed(0, 1, 3, 2)) * scale
    if let mask { s = s + mask }
    return matmul(softmax(s, axis: -1), sh(v, lk)).transposed(0, 2, 1, 3).reshaped(b, lq, dim)
}

/// diffusers Timesteps(flip_sin_to_cos=True, downscale_freq_shift=0).
private func sxTimestep(_ t: MLXArray, dim: Int) -> MLXArray {
    let half = dim / 2
    let exponent = (-Foundation.log(10000.0) * MLXArray(0 ..< half).asType(.float32)) / Float(half)
    let emb = MLX.exp(exponent)
    let args = t.reshaped(-1, 1) * emb.reshaped(1, -1)
    return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)
}

// MARK: SDXL CLIP (penultimate hidden states + optional pooled projection)

private final class SXClipMLP: Module {
    @ModuleInfo var fc1: Linear
    @ModuleInfo var fc2: Linear
    let quick: Bool
    init(_ dim: Int, _ interm: Int, quick: Bool) {
        self.quick = quick
        _fc1.wrappedValue = Linear(dim, interm); _fc2.wrappedValue = Linear(interm, dim)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let h = fc1(x)
        return fc2(quick ? h * MLX.sigmoid(1.702 * h) : gelu(h))
    }
}
private final class SXClipAttn: Module {
    @ModuleInfo(key: "q_proj") var q: Linear
    @ModuleInfo(key: "k_proj") var k: Linear
    @ModuleInfo(key: "v_proj") var v: Linear
    @ModuleInfo(key: "out_proj") var out: Linear
    init(_ d: Int) { _q.wrappedValue = Linear(d, d); _k.wrappedValue = Linear(d, d); _v.wrappedValue = Linear(d, d); _out.wrappedValue = Linear(d, d) }
    func callAsFunction(_ x: MLXArray, heads: Int, mask: MLXArray) -> MLXArray {
        out(sxAttention(q(x), k(x), v(x), heads: heads, mask: mask))
    }
}
private final class SXClipLayer: Module {
    @ModuleInfo(key: "layer_norm1") var norm1: LayerNorm
    @ModuleInfo(key: "layer_norm2") var norm2: LayerNorm
    @ModuleInfo(key: "self_attn") var attn: SXClipAttn
    @ModuleInfo var mlp: SXClipMLP
    let heads: Int
    init(_ dim: Int, _ heads: Int, _ interm: Int, quick: Bool) {
        self.heads = heads
        _norm1.wrappedValue = LayerNorm(dimensions: dim); _norm2.wrappedValue = LayerNorm(dimensions: dim)
        _attn.wrappedValue = SXClipAttn(dim); _mlp.wrappedValue = SXClipMLP(dim, interm, quick: quick)
    }
    func callAsFunction(_ x: MLXArray, mask: MLXArray) -> MLXArray {
        var h = x + attn(norm1(x), heads: heads, mask: mask)
        h = h + mlp(norm2(h)); return h
    }
}
private final class SXClip: Module {
    @ModuleInfo(key: "token_embedding") var token: Embedding
    @ModuleInfo(key: "position_embedding") var position: Embedding
    @ModuleInfo(key: "layers") var layers: [SXClipLayer]
    @ModuleInfo(key: "final_layer_norm") var finalNorm: LayerNorm
    @ModuleInfo(key: "text_projection") var textProjection: Linear?
    let heads: Int
    init(dim: Int, layerCount: Int, heads: Int, interm: Int, quick: Bool, projection: Bool, vocab: Int = 49408) {
        self.heads = heads
        _token.wrappedValue = Embedding(embeddingCount: vocab, dimensions: dim)
        _position.wrappedValue = Embedding(embeddingCount: 77, dimensions: dim)
        _layers.wrappedValue = (0 ..< layerCount).map { _ in SXClipLayer(dim, heads, interm, quick: quick) }
        _finalNorm.wrappedValue = LayerNorm(dimensions: dim)
        if projection { _textProjection.wrappedValue = Linear(dim, dim, bias: false) }
    }
    /// Returns penultimate hidden states [1,77,dim] (no final norm) + pooled [1,dim] (bigG only).
    func callAsFunction(_ ids: MLXArray) -> (MLXArray, MLXArray?) {
        let t = ids.dim(0)
        var h = token(ids).reshaped(1, t, -1) + position(MLXArray(0 ..< t)).reshaped(1, t, -1)
        let mask = MLX.triu(MLXArray.full([t, t], values: MLXArray(-Float.greatestFiniteMagnitude)), k: 1).reshaped(1, 1, t, t)
        let n = layers.count
        for i in 0 ..< (n - 1) { h = layers[i](h, mask: mask) }
        let penult = h
        h = layers[n - 1](h, mask: mask)
        var pooled: MLXArray? = nil
        if let proj = textProjection {
            let final = finalNorm(h)
            let ids32 = ids.asArray(Int32.self)
            let eos = ids32.firstIndex(of: 49407) ?? (t - 1)
            pooled = proj(final[0, eos].reshaped(1, -1))
        }
        return (penult, pooled)
    }
    static func load(_ dir: URL, dim: Int, layers: Int, heads: Int, interm: Int, quick: Bool, projection: Bool) throws -> SXClip {
        let m = SXClip(dim: dim, layerCount: layers, heads: heads, interm: interm, quick: quick, projection: projection)
        try imageLoadWeights(m, dir.appendingPathComponent("model.safetensors"),
            keep: { $0.hasPrefix("text_model.") || $0 == "text_projection.weight" },
            remap: { k in
                guard k.hasPrefix("text_model.") else { return k }
                var kk = String(k.dropFirst("text_model.".count))
                kk = kk.replacingOccurrences(of: "embeddings.", with: "")
                kk = kk.replacingOccurrences(of: "encoder.", with: "")
                return kk
            })
        return m
    }
}

// MARK: SDXL UNet blocks (reuse ResnetBlock2D / Transformer2DModel / Down-Upsample2D)

private final class SXDown: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    @ModuleInfo var downsamplers: [Downsample2D]
    init(_ inC: Int, _ outC: Int, heads: Int, depth: Int, hasAttn: Bool, hasDown: Bool, ctx: Int) {
        resnets = [ResnetBlock2D(inC, outC), ResnetBlock2D(outC, outC)]
        attentions = hasAttn ? [Transformer2DModel(outC, heads: heads, contextDim: ctx, depth: depth),
                                Transformer2DModel(outC, heads: heads, contextDim: ctx, depth: depth)] : []
        downsamplers = hasDown ? [Downsample2D(outC)] : []
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ c: MLXArray, skips: inout [MLXArray]) -> MLXArray {
        var h = x
        for i in 0 ..< resnets.count {
            h = resnets[i](h, temb)
            if !attentions.isEmpty { h = attentions[i](h, c) }
            skips.append(h)
        }
        if let d = downsamplers.first { h = d(h); skips.append(h) }
        return h
    }
}
private final class SXUp: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    @ModuleInfo var upsamplers: [Upsample2D]
    init(_ ins: [Int], _ outC: Int, heads: Int, depth: Int, hasAttn: Bool, hasUp: Bool, ctx: Int) {
        resnets = ins.map { ResnetBlock2D($0, outC) }
        attentions = hasAttn ? ins.map { _ in Transformer2DModel(outC, heads: heads, contextDim: ctx, depth: depth) } : []
        upsamplers = hasUp ? [Upsample2D(outC)] : []
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ c: MLXArray, skips: inout [MLXArray]) -> MLXArray {
        var h = x
        for i in 0 ..< resnets.count {
            h = MLX.concatenated([h, skips.removeLast()], axis: -1)
            h = resnets[i](h, temb)
            if !attentions.isEmpty { h = attentions[i](h, c) }
        }
        if let u = upsamplers.first { h = u(h) }
        return h
    }
}
private final class SXMid: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    init(_ c: Int, heads: Int, depth: Int, ctx: Int) {
        resnets = [ResnetBlock2D(c, c), ResnetBlock2D(c, c)]
        attentions = [Transformer2DModel(c, heads: heads, contextDim: ctx, depth: depth)]
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ c: MLXArray) -> MLXArray {
        resnets[1](attentions[0](resnets[0](x, temb), c), temb)
    }
}

private final class SXAddEmbedding: Module {
    @ModuleInfo(key: "linear_1") var l1: Linear
    @ModuleInfo(key: "linear_2") var l2: Linear
    override init() { _l1.wrappedValue = Linear(2816, 1280); _l2.wrappedValue = Linear(1280, 1280) }
    func callAsFunction(_ x: MLXArray) -> MLXArray { l2(sxSilu(l1(x))) }
}
private final class SXTimeEmbedding: Module {
    @ModuleInfo(key: "linear_1") var l1: Linear
    @ModuleInfo(key: "linear_2") var l2: Linear
    override init() { _l1.wrappedValue = Linear(320, 1280); _l2.wrappedValue = Linear(1280, 1280) }
    func callAsFunction(_ x: MLXArray) -> MLXArray { l2(sxSilu(l1(x))) }
}

private final class SDXLUNet: Module {
    @ModuleInfo(key: "conv_in") var convIn: Conv2d
    @ModuleInfo(key: "time_embedding") var timeEmb: SXTimeEmbedding
    @ModuleInfo(key: "add_embedding") var addEmb: SXAddEmbedding
    @ModuleInfo(key: "down_blocks") var down: [SXDown]
    @ModuleInfo(key: "mid_block") var mid: SXMid
    @ModuleInfo(key: "up_blocks") var up: [SXUp]
    @ModuleInfo(key: "conv_norm_out") var normOut: GroupNorm
    @ModuleInfo(key: "conv_out") var convOut: Conv2d
    let ctx = 2048

    override init() {
        _convIn.wrappedValue = Conv2d(inputChannels: 4, outputChannels: 320, kernelSize: 3, padding: 1)
        _timeEmb.wrappedValue = SXTimeEmbedding()
        _addEmb.wrappedValue = SXAddEmbedding()
        _down.wrappedValue = [
            SXDown(320, 320, heads: 5, depth: 1, hasAttn: false, hasDown: true, ctx: ctx),
            SXDown(320, 640, heads: 10, depth: 2, hasAttn: true, hasDown: true, ctx: ctx),
            SXDown(640, 1280, heads: 20, depth: 10, hasAttn: true, hasDown: false, ctx: ctx),
        ]
        _mid.wrappedValue = SXMid(1280, heads: 20, depth: 10, ctx: ctx)
        _up.wrappedValue = [
            SXUp([2560, 2560, 1920], 1280, heads: 20, depth: 10, hasAttn: true, hasUp: true, ctx: ctx),
            SXUp([1920, 1280, 960], 640, heads: 10, depth: 2, hasAttn: true, hasUp: true, ctx: ctx),
            SXUp([960, 640, 640], 320, heads: 5, depth: 1, hasAttn: false, hasUp: false, ctx: ctx),
        ]
        _normOut.wrappedValue = GroupNorm(groupCount: 32, dimensions: 320, pytorchCompatible: true)
        _convOut.wrappedValue = Conv2d(inputChannels: 320, outputChannels: 4, kernelSize: 3, padding: 1)
    }

    func callAsFunction(_ latent: MLXArray, _ t: MLXArray, _ context: MLXArray, _ addEmbeds: MLXArray) -> MLXArray {
        var temb = timeEmb(sxTimestep(t, dim: 320))
        temb = temb + addEmb(addEmbeds)
        var h = convIn(latent)
        var skips: [MLXArray] = [h]
        for d in down { h = d(h, temb, context, skips: &skips) }
        h = mid(h, temb, context)
        for u in up { h = u(h, temb, context, skips: &skips) }
        return convOut(sxSilu(normOut(h)))
    }
}

// MARK: SDXL pipeline

final class SDXLPipeline: DiffusionPipeline {
    let arch: ImageArch
    private let te1: SXClip
    private let te2: SXClip
    private let unet: SDXLUNet
    private let vae: VAEDecoder
    private let tok: CLIPBPETokenizer

    init(arch: ImageArch, dir: URL) throws {
        self.arch = arch
        tok = try CLIPBPETokenizer(vocab: dir.appendingPathComponent("tokenizer/vocab.json"),
                                   merges: dir.appendingPathComponent("tokenizer/merges.txt"))
        te1 = try SXClip.load(dir.appendingPathComponent("text_encoder"),
                              dim: 768, layers: 12, heads: 12, interm: 3072, quick: true, projection: false)
        te2 = try SXClip.load(dir.appendingPathComponent("text_encoder_2"),
                              dim: 1280, layers: 32, heads: 20, interm: 5120, quick: false, projection: true)
        unet = SDXLUNet()
        try imageLoadWeights(unet, dir.appendingPathComponent("unet/diffusion_pytorch_model.safetensors"))
        vae = VAEDecoder(); vae.scale = 0.13025
        try imageLoadWeights(vae, dir.appendingPathComponent("vae/diffusion_pytorch_model.safetensors"),
                             keep: { $0.hasPrefix("decoder.") || $0.hasPrefix("post_quant_conv") })
    }

    func generate(prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> MLXArray {
        let ids = MLXArray(tok.encode(prompt).map { Int32($0) })
        let (c1, _) = te1(ids)
        let (c2, pooled) = te2(ids)
        let context = MLX.concatenated([c1, c2], axis: -1)          // [1,77,2048]
        // "text_time" added conditioning: 6 size time_ids embedded (256 each) + pooled(1280) = 2816
        let sz = Float(params.size)
        let timeIds = MLXArray([sz, sz, 0, 0, sz, sz])
        let addTime = sxTimestep(timeIds, dim: 256).reshaped(1, -1)  // [1,1536]
        let addEmbeds = MLX.concatenated([pooled ?? MLXArray.zeros([1, 1280]), addTime], axis: -1)  // [1,2816]

        let latSize = params.size / 8
        let sched = EulerScheduler(steps: max(1, params.steps))
        var latent = MLXRandom.normal([1, latSize, latSize, 4], key: MLXRandom.key(params.seed)) * sched.sigmas[0]
        let total = sched.timesteps.count
        for i in 0 ..< total {
            let sigma = sched.sigmas[i]
            let latIn = latent / MLXArray(sqrtf(sigma * sigma + 1))
            let eps = unet(latIn, MLXArray([sched.timesteps[i]]), context, addEmbeds)
            latent = latent + eps * (sched.sigmas[i + 1] - sigma)
            eval(latent)
            onStep(i + 1, total)
        }
        var img = vae(latent)
        img = ((img / 2 + 0.5) * 255)
        return img[0]
    }
}

// INTEGRATOR: add to MLXImageGen.swift makePipeline switch:
//   case .sdxlTurbo: return try SDXLPipeline(arch: spec.arch, dir: dir)
