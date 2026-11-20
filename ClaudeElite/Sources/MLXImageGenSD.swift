import Foundation
import MLX
import MLXNN
import MLXRandom

// MARK: - Native Stable-Diffusion (SD 2.1 / SD-Turbo) pipeline, in-process.
// CLIP text encoder + UNet2DConditionModel + AutoencoderKL decoder + Euler
// scheduler, implemented on mlx-swift and loaded straight from the diffusers
// safetensors (keys matched 1:1 so `update(parameters:)` just works). NHWC.

// MARK: helpers

/// Load diffusers safetensors into a module: optional key filter + remap, then
/// transpose conv weights OIHW->OHWI (mlx layout), then update + eval. Shared by
/// all UNet/VAE-family pipelines (SD, SDXL).
func imageLoadWeights(_ module: Module, _ url: URL,
                      keep: ((String) -> Bool)? = nil,
                      remap: ((String) -> String)? = nil) throws {
    var w = try loadArrays(url: url)
    if let keep { w = w.filter { keep($0.key) } }
    if let remap {
        var m: [String: MLXArray] = [:]
        for (k, v) in w { m[remap(k)] = v }
        w = m
    }
    for (k, v) in w where v.ndim == 4 && k.hasSuffix(".weight") {
        w[k] = v.transposed(0, 2, 3, 1)
    }
    try module.update(parameters: ModuleParameters.unflattened(w), verify: [.all])
    eval(module)
}

private func silu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(x) }

/// Multi-head attention over [B, L, dim] (and optional context for cross-attn).
private func attention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray,
                       heads: Int, mask: MLXArray? = nil) -> MLXArray {
    let (b, lq, dim) = (q.dim(0), q.dim(1), q.dim(2))
    let hd = dim / heads
    let lk = k.dim(1)
    let scale = 1.0 / Float(hd).squareRoot()
    func sh(_ t: MLXArray, _ l: Int) -> MLXArray {
        t.reshaped(b, l, heads, hd).transposed(0, 2, 1, 3)   // [B,H,L,hd]
    }
    let qh = sh(q, lq), kh = sh(k, lk), vh = sh(v, lk)
    var scores = matmul(qh, kh.transposed(0, 1, 3, 2)) * scale     // [B,H,Lq,Lk]
    if let mask { scores = scores + mask }
    let attn = softmax(scores, axis: -1)
    let out = matmul(attn, vh)                                     // [B,H,Lq,hd]
    return out.transposed(0, 2, 1, 3).reshaped(b, lq, dim)
}

/// Nearest 2x upsample on NHWC.
private func upsampleNearest2x(_ x: MLXArray) -> MLXArray {
    let (b, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
    var y = x.reshaped(b, h, 1, w, 1, c)
    y = MLX.broadcast(y, to: [b, h, 2, w, 2, c])
    return y.reshaped(b, h * 2, w * 2, c)
}

/// diffusers get_timestep_embedding(flip_sin_to_cos=True, shift=0).
private func timestepEmbedding(_ t: MLXArray, dim: Int) -> MLXArray {
    let half = dim / 2
    let exponent = (-Foundation.log(10000.0) * MLXArray(0 ..< half).asType(.float32)) / Float(half)
    let emb = MLX.exp(exponent)                          // [half]
    let args = t.reshaped(-1, 1) * emb.reshaped(1, -1)   // [B,half]
    return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)
}

// MARK: CLIP text encoder

private final class CLIPLayer: Module {
    @ModuleInfo(key: "layer_norm1") var norm1: LayerNorm
    @ModuleInfo(key: "layer_norm2") var norm2: LayerNorm
    @ModuleInfo(key: "self_attn") var attn: CLIPAttention
    @ModuleInfo var mlp: CLIPMLP
    let heads: Int
    init(_ dim: Int, _ heads: Int, _ interm: Int) {
        self.heads = heads
        _norm1.wrappedValue = LayerNorm(dimensions: dim)
        _norm2.wrappedValue = LayerNorm(dimensions: dim)
        _attn.wrappedValue = CLIPAttention(dim)
        _mlp.wrappedValue = CLIPMLP(dim, interm)
    }
    func callAsFunction(_ x: MLXArray, mask: MLXArray) -> MLXArray {
        var h = x + attn(norm1(x), heads: heads, mask: mask)
        h = h + mlp(norm2(h))
        return h
    }
}
private final class CLIPAttention: Module {
    @ModuleInfo(key: "q_proj") var q: Linear
    @ModuleInfo(key: "k_proj") var k: Linear
    @ModuleInfo(key: "v_proj") var v: Linear
    @ModuleInfo(key: "out_proj") var out: Linear
    init(_ dim: Int) {
        _q.wrappedValue = Linear(dim, dim); _k.wrappedValue = Linear(dim, dim)
        _v.wrappedValue = Linear(dim, dim); _out.wrappedValue = Linear(dim, dim)
    }
    func callAsFunction(_ x: MLXArray, heads: Int, mask: MLXArray) -> MLXArray {
        out(attention(q(x), k(x), v(x), heads: heads, mask: mask))
    }
}
private final class CLIPMLP: Module {
    @ModuleInfo var fc1: Linear
    @ModuleInfo var fc2: Linear
    init(_ dim: Int, _ interm: Int) {
        _fc1.wrappedValue = Linear(dim, interm); _fc2.wrappedValue = Linear(interm, dim)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { fc2(gelu(fc1(x))) }
}
private final class CLIPTextEncoder: Module {
    @ModuleInfo(key: "token_embedding") var token: Embedding
    @ModuleInfo(key: "position_embedding") var position: Embedding
    @ModuleInfo(key: "layers") var layers: [CLIPLayer]
    @ModuleInfo(key: "final_layer_norm") var finalNorm: LayerNorm
    let maxLen = 77
    init(dim: Int = 1024, layerCount: Int = 23, heads: Int = 16, interm: Int = 4096, vocab: Int = 49408) {
        _token.wrappedValue = Embedding(embeddingCount: vocab, dimensions: dim)
        _position.wrappedValue = Embedding(embeddingCount: maxLen, dimensions: dim)
        _layers.wrappedValue = (0 ..< layerCount).map { _ in CLIPLayer(dim, heads, interm) }
        _finalNorm.wrappedValue = LayerNorm(dimensions: dim)
    }
    func callAsFunction(_ ids: MLXArray) -> MLXArray {
        let t = ids.dim(0)
        var h = token(ids).reshaped(1, t, -1) + position(MLXArray(0 ..< t)).reshaped(1, t, -1)
        let causal = MLX.triu(MLXArray.full([t, t], values: MLXArray(-Float.greatestFiniteMagnitude)), k: 1)
            .reshaped(1, 1, t, t)
        for l in layers { h = l(h, mask: causal) }
        return finalNorm(h)
    }
    /// Wrap the encoder under the `text_model.` prefix used by CLIPTextModel.
    static func loadContext(from dir: URL) throws -> CLIPTextEncoder {
        let enc = CLIPTextEncoder()
        var w = try loadArrays(url: dir.appendingPathComponent("model.safetensors"))
        // strip the "text_model." prefix; drop the unused text_projection.
        var mapped: [String: MLXArray] = [:]
        for (k, v) in w where k.hasPrefix("text_model.") {
            var kk = String(k.dropFirst("text_model.".count))
            kk = kk.replacingOccurrences(of: "embeddings.", with: "")
            kk = kk.replacingOccurrences(of: "encoder.", with: "")
            mapped[kk] = v
        }
        w = mapped
        try enc.update(parameters: ModuleParameters.unflattened(w), verify: [.all])
        eval(enc)
        return enc
    }
}

// MARK: UNet building blocks

final class ResnetBlock2D: Module {
    @ModuleInfo var norm1: GroupNorm
    @ModuleInfo var conv1: Conv2d
    @ModuleInfo(key: "time_emb_proj") var timeProj: Linear
    @ModuleInfo var norm2: GroupNorm
    @ModuleInfo var conv2: Conv2d
    @ModuleInfo(key: "conv_shortcut") var shortcut: Conv2d?
    init(_ inC: Int, _ outC: Int, tdim: Int = 1280) {
        _norm1.wrappedValue = GroupNorm(groupCount: 32, dimensions: inC, pytorchCompatible: true)
        _conv1.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 3, padding: 1)
        _timeProj.wrappedValue = Linear(tdim, outC)
        _norm2.wrappedValue = GroupNorm(groupCount: 32, dimensions: outC, pytorchCompatible: true)
        _conv2.wrappedValue = Conv2d(inputChannels: outC, outputChannels: outC, kernelSize: 3, padding: 1)
        if inC != outC {
            _shortcut.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 1)
        }
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray) -> MLXArray {
        var h = conv1(silu(norm1(x)))
        h = h + timeProj(silu(temb)).reshaped(x.dim(0), 1, 1, -1)
        h = conv2(silu(norm2(h)))
        return (shortcut?(x) ?? x) + h
    }
}

final class GEGLU: Module {
    @ModuleInfo var proj: Linear
    init(_ dim: Int, _ inner: Int) { _proj.wrappedValue = Linear(dim, inner * 2) }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let p = proj(x); let i = p.dim(-1) / 2
        return p[.ellipsis, 0 ..< i] * gelu(p[.ellipsis, i ..< (2 * i)])
    }
}
final class IdentityModule: Module {   // net.1 = Dropout (no params)
    func callAsFunction(_ x: MLXArray) -> MLXArray { x }
}
final class FeedForward: Module {   // ff.net.0=GEGLU, .1=Dropout, .2=Linear
    @ModuleInfo(key: "net") var net: [Module]
    init(_ dim: Int) {
        let inner = dim * 4
        _net.wrappedValue = [GEGLU(dim, inner), IdentityModule(), Linear(inner, dim)]
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let g = net[0] as! GEGLU
        let o = net[2] as! Linear
        return o(g(x))
    }
}

final class BasicTransformerBlock: Module {
    @ModuleInfo var norm1: LayerNorm
    @ModuleInfo var norm2: LayerNorm
    @ModuleInfo var norm3: LayerNorm
    @ModuleInfo var attn1: CrossAttention
    @ModuleInfo var attn2: CrossAttention
    @ModuleInfo var ff: FeedForward
    let heads: Int
    init(_ dim: Int, heads: Int, contextDim: Int) {
        self.heads = heads
        _norm1.wrappedValue = LayerNorm(dimensions: dim)
        _norm2.wrappedValue = LayerNorm(dimensions: dim)
        _norm3.wrappedValue = LayerNorm(dimensions: dim)
        _attn1.wrappedValue = CrossAttention(dim, dim)
        _attn2.wrappedValue = CrossAttention(dim, contextDim)
        _ff.wrappedValue = FeedForward(dim)
    }
    func callAsFunction(_ x: MLXArray, _ context: MLXArray) -> MLXArray {
        var h = x + attn1(norm1(x), context: norm1(x), heads: heads)
        h = h + attn2(norm2(h), context: context, heads: heads)
        h = h + ff(norm3(h))
        return h
    }
}
final class CrossAttention: Module {
    @ModuleInfo(key: "to_q") var toQ: Linear
    @ModuleInfo(key: "to_k") var toK: Linear
    @ModuleInfo(key: "to_v") var toV: Linear
    @ModuleInfo(key: "to_out") var toOut: [Linear]
    init(_ dim: Int, _ contextDim: Int) {
        _toQ.wrappedValue = Linear(dim, dim, bias: false)
        _toK.wrappedValue = Linear(contextDim, dim, bias: false)
        _toV.wrappedValue = Linear(contextDim, dim, bias: false)
        _toOut.wrappedValue = [Linear(dim, dim)]
    }
    func callAsFunction(_ x: MLXArray, context: MLXArray, heads: Int) -> MLXArray {
        toOut[0](attention(toQ(x), toK(context), toV(context), heads: heads))
    }
}

final class Transformer2DModel: Module {
    @ModuleInfo var norm: GroupNorm
    @ModuleInfo(key: "proj_in") var projIn: Linear
    @ModuleInfo(key: "proj_out") var projOut: Linear
    @ModuleInfo(key: "transformer_blocks") var blocks: [BasicTransformerBlock]
    init(_ dim: Int, heads: Int, contextDim: Int, depth: Int = 1) {
        _norm.wrappedValue = GroupNorm(groupCount: 32, dimensions: dim, pytorchCompatible: true)
        _projIn.wrappedValue = Linear(dim, dim)
        _projOut.wrappedValue = Linear(dim, dim)
        _blocks.wrappedValue = (0 ..< depth).map { _ in BasicTransformerBlock(dim, heads: heads, contextDim: contextDim) }
    }
    func callAsFunction(_ x: MLXArray, _ context: MLXArray) -> MLXArray {
        let (b, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        var t = projIn(norm(x).reshaped(b, h * w, c))
        for blk in blocks { t = blk(t, context) }
        return x + projOut(t).reshaped(b, h, w, c)
    }
}

final class Downsample2D: Module {
    @ModuleInfo var conv: Conv2d
    init(_ c: Int) { _conv.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 3, stride: 2, padding: 1) }
    func callAsFunction(_ x: MLXArray) -> MLXArray { conv(x) }
}
final class Upsample2D: Module {
    @ModuleInfo var conv: Conv2d
    init(_ c: Int) { _conv.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 3, padding: 1) }
    func callAsFunction(_ x: MLXArray) -> MLXArray { conv(upsampleNearest2x(x)) }
}

private final class DownBlock: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    @ModuleInfo var downsamplers: [Downsample2D]
    init(_ inC: Int, _ outC: Int, heads: Int, hasAttn: Bool, hasDown: Bool, contextDim: Int) {
        _resnets.wrappedValue = [ResnetBlock2D(inC, outC), ResnetBlock2D(outC, outC)]
        _attentions.wrappedValue = hasAttn ? [Transformer2DModel(outC, heads: heads, contextDim: contextDim),
                                              Transformer2DModel(outC, heads: heads, contextDim: contextDim)] : []
        _downsamplers.wrappedValue = hasDown ? [Downsample2D(outC)] : []
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ ctx: MLXArray, skips: inout [MLXArray]) -> MLXArray {
        var h = x
        for i in 0 ..< resnets.count {
            h = resnets[i](h, temb)
            if !attentions.isEmpty { h = attentions[i](h, ctx) }
            skips.append(h)
        }
        if let d = downsamplers.first { h = d(h); skips.append(h) }
        return h
    }
}
private final class UpBlock: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    @ModuleInfo var upsamplers: [Upsample2D]
    let heads: Int
    init(_ inChannels: [Int], _ outC: Int, heads: Int, hasAttn: Bool, hasUp: Bool, contextDim: Int) {
        self.heads = heads
        _resnets.wrappedValue = inChannels.map { ResnetBlock2D($0, outC) }
        _attentions.wrappedValue = hasAttn ? inChannels.map { _ in Transformer2DModel(outC, heads: heads, contextDim: contextDim) } : []
        _upsamplers.wrappedValue = hasUp ? [Upsample2D(outC)] : []
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ ctx: MLXArray, skips: inout [MLXArray]) -> MLXArray {
        var h = x
        for i in 0 ..< resnets.count {
            h = MLX.concatenated([h, skips.removeLast()], axis: -1)
            h = resnets[i](h, temb)
            if !attentions.isEmpty { h = attentions[i](h, ctx) }
        }
        if let u = upsamplers.first { h = u(h) }
        return h
    }
}
private final class MidBlock: Module {
    @ModuleInfo var resnets: [ResnetBlock2D]
    @ModuleInfo var attentions: [Transformer2DModel]
    init(_ c: Int, heads: Int, contextDim: Int) {
        _resnets.wrappedValue = [ResnetBlock2D(c, c), ResnetBlock2D(c, c)]
        _attentions.wrappedValue = [Transformer2DModel(c, heads: heads, contextDim: contextDim)]
    }
    func callAsFunction(_ x: MLXArray, _ temb: MLXArray, _ ctx: MLXArray) -> MLXArray {
        var h = resnets[0](x, temb)
        h = attentions[0](h, ctx)
        return resnets[1](h, temb)
    }
}

private final class UNet2DConditionModel: Module {
    @ModuleInfo(key: "conv_in") var convIn: Conv2d
    @ModuleInfo(key: "time_embedding") var timeEmb: TimeEmbedding
    @ModuleInfo(key: "down_blocks") var down: [DownBlock]
    @ModuleInfo(key: "mid_block") var mid: MidBlock
    @ModuleInfo(key: "up_blocks") var up: [UpBlock]
    @ModuleInfo(key: "conv_norm_out") var normOut: GroupNorm
    @ModuleInfo(key: "conv_out") var convOut: Conv2d
    let ctxDim = 1024

    final class TimeEmbedding: Module {
        @ModuleInfo(key: "linear_1") var l1: Linear
        @ModuleInfo(key: "linear_2") var l2: Linear
        override init() { _l1.wrappedValue = Linear(320, 1280); _l2.wrappedValue = Linear(1280, 1280) }
        func callAsFunction(_ x: MLXArray) -> MLXArray { l2(silu(l1(x))) }
    }

    override init() {
        _convIn.wrappedValue = Conv2d(inputChannels: 4, outputChannels: 320, kernelSize: 3, padding: 1)
        _timeEmb.wrappedValue = TimeEmbedding()
        _down.wrappedValue = [
            DownBlock(320, 320, heads: 5, hasAttn: true, hasDown: true, contextDim: ctxDim),
            DownBlock(320, 640, heads: 10, hasAttn: true, hasDown: true, contextDim: ctxDim),
            DownBlock(640, 1280, heads: 20, hasAttn: true, hasDown: true, contextDim: ctxDim),
            DownBlock(1280, 1280, heads: 20, hasAttn: false, hasDown: false, contextDim: ctxDim),
        ]
        _mid.wrappedValue = MidBlock(1280, heads: 20, contextDim: ctxDim)
        _up.wrappedValue = [
            UpBlock([2560, 2560, 2560], 1280, heads: 20, hasAttn: false, hasUp: true, contextDim: ctxDim),
            UpBlock([2560, 2560, 1920], 1280, heads: 20, hasAttn: true, hasUp: true, contextDim: ctxDim),
            UpBlock([1920, 1280, 960], 640, heads: 10, hasAttn: true, hasUp: true, contextDim: ctxDim),
            UpBlock([960, 640, 640], 320, heads: 5, hasAttn: true, hasUp: false, contextDim: ctxDim),
        ]
        _normOut.wrappedValue = GroupNorm(groupCount: 32, dimensions: 320, pytorchCompatible: true)
        _convOut.wrappedValue = Conv2d(inputChannels: 320, outputChannels: 4, kernelSize: 3, padding: 1)
    }

    /// latent [1,H,W,4], t scalar, context [1,77,1024] -> eps [1,H,W,4]
    func callAsFunction(_ latent: MLXArray, _ t: MLXArray, _ context: MLXArray) -> MLXArray {
        let temb = timeEmb(timestepEmbedding(t, dim: 320))
        var h = convIn(latent)
        var skips: [MLXArray] = [h]
        for d in down { h = d(h, temb, context, skips: &skips) }
        h = mid(h, temb, context)
        for u in up { h = u(h, temb, context, skips: &skips) }
        return convOut(silu(normOut(h)))
    }
}

// MARK: VAE decoder (AutoencoderKL)

final class VAEResnet: Module {
    @ModuleInfo var norm1: GroupNorm
    @ModuleInfo var conv1: Conv2d
    @ModuleInfo var norm2: GroupNorm
    @ModuleInfo var conv2: Conv2d
    @ModuleInfo(key: "conv_shortcut") var shortcut: Conv2d?
    init(_ inC: Int, _ outC: Int) {
        _norm1.wrappedValue = GroupNorm(groupCount: 32, dimensions: inC, pytorchCompatible: true)
        _conv1.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 3, padding: 1)
        _norm2.wrappedValue = GroupNorm(groupCount: 32, dimensions: outC, pytorchCompatible: true)
        _conv2.wrappedValue = Conv2d(inputChannels: outC, outputChannels: outC, kernelSize: 3, padding: 1)
        if inC != outC { _shortcut.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 1) }
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = conv1(silu(norm1(x)))
        h = conv2(silu(norm2(h)))
        return (shortcut?(x) ?? x) + h
    }
}
final class VAEAttention: Module {
    @ModuleInfo(key: "group_norm") var norm: GroupNorm
    @ModuleInfo(key: "to_q") var q: Linear
    @ModuleInfo(key: "to_k") var k: Linear
    @ModuleInfo(key: "to_v") var v: Linear
    @ModuleInfo(key: "to_out") var out: [Linear]
    init(_ c: Int) {
        _norm.wrappedValue = GroupNorm(groupCount: 32, dimensions: c, pytorchCompatible: true)
        _q.wrappedValue = Linear(c, c); _k.wrappedValue = Linear(c, c); _v.wrappedValue = Linear(c, c)
        _out.wrappedValue = [Linear(c, c)]
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let (b, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let n = norm(x).reshaped(b, h * w, c)
        let a = attention(q(n), k(n), v(n), heads: 1)
        return x + out[0](a).reshaped(b, h, w, c)
    }
}
final class VAEUpBlock: Module {
    @ModuleInfo var resnets: [VAEResnet]
    @ModuleInfo var upsamplers: [Upsample2D]
    init(_ inC: Int, _ outC: Int, hasUp: Bool) {
        _resnets.wrappedValue = [VAEResnet(inC, outC), VAEResnet(outC, outC), VAEResnet(outC, outC)]
        _upsamplers.wrappedValue = hasUp ? [Upsample2D(outC)] : []
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = x
        for r in resnets { h = r(h) }
        if let u = upsamplers.first { h = u(h) }
        return h
    }
}
final class VAEMid: Module {
    @ModuleInfo var resnets: [VAEResnet]
    @ModuleInfo var attentions: [VAEAttention]
    init(_ c: Int) {
        _resnets.wrappedValue = [VAEResnet(c, c), VAEResnet(c, c)]
        _attentions.wrappedValue = [VAEAttention(c)]
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { resnets[1](attentions[0](resnets[0](x))) }
}
final class VAEDecoder: Module {
    @ModuleInfo(key: "post_quant_conv") var postQuant: Conv2d
    @ModuleInfo(key: "decoder") var decoder: Inner
    var scale: Float = 0.18215

    final class Inner: Module {
        @ModuleInfo(key: "conv_in") var convIn: Conv2d
        @ModuleInfo(key: "mid_block") var mid: VAEMid
        @ModuleInfo(key: "up_blocks") var up: [VAEUpBlock]
        @ModuleInfo(key: "conv_norm_out") var normOut: GroupNorm
        @ModuleInfo(key: "conv_out") var convOut: Conv2d
        override init() {
            _convIn.wrappedValue = Conv2d(inputChannels: 4, outputChannels: 512, kernelSize: 3, padding: 1)
            _mid.wrappedValue = VAEMid(512)
            // decoder up_blocks operate high->low channels: 512,512,256,128
            _up.wrappedValue = [
                VAEUpBlock(512, 512, hasUp: true),
                VAEUpBlock(512, 512, hasUp: true),
                VAEUpBlock(512, 256, hasUp: true),
                VAEUpBlock(256, 128, hasUp: false),
            ]
            _normOut.wrappedValue = GroupNorm(groupCount: 32, dimensions: 128, pytorchCompatible: true)
            _convOut.wrappedValue = Conv2d(inputChannels: 128, outputChannels: 3, kernelSize: 3, padding: 1)
        }
        func callAsFunction(_ x: MLXArray) -> MLXArray {
            var h = mid(convIn(x))
            for u in up { h = u(h) }
            return convOut(silu(normOut(h)))
        }
    }
    override init() {
        _postQuant.wrappedValue = Conv2d(inputChannels: 4, outputChannels: 4, kernelSize: 1)
        _decoder.wrappedValue = Inner()
    }
    /// latent [1,H,W,4] -> image [1,H*8,W*8,3] in ~[-1,1]
    func callAsFunction(_ latent: MLXArray) -> MLXArray { decoder(postQuant(latent / scale)) }
}

// MARK: Euler scheduler (epsilon, trailing)

struct EulerScheduler {
    let sigmas: [Float]     // length steps+1, ending 0
    let timesteps: [Float]

    init(steps: Int, trainSteps: Int = 1000, betaStart: Float = 0.00085, betaEnd: Float = 0.012) {
        var acp = [Float](); var prod: Float = 1
        for i in 0 ..< trainSteps {
            let beta = powf(sqrtf(betaStart) + (sqrtf(betaEnd) - sqrtf(betaStart)) * Float(i) / Float(trainSteps - 1), 2)
            prod *= (1 - beta); acp.append(prod)
        }
        let full = acp.map { sqrtf((1 - $0) / $0) }   // sigma per train step
        // trailing spacing
        let ratio = Float(trainSteps) / Float(steps)
        var ts = [Float]()
        var v = Float(trainSteps)
        for _ in 0 ..< steps { ts.append((v).rounded() - 1); v -= ratio }
        var sig = ts.map { t -> Float in
            let idx = max(0, min(trainSteps - 1, Int(t.rounded())))
            return full[idx]
        }
        sig.append(0)
        self.sigmas = sig
        self.timesteps = ts
    }
}

// MARK: Pipeline

final class StableDiffusionPipeline: DiffusionPipeline {
    let arch: ImageArch
    private let text: CLIPTextEncoder
    private let unet: UNet2DConditionModel
    private let vae: VAEDecoder
    private let tokenizer: CLIPBPETokenizer

    init(arch: ImageArch, dir: URL) throws {
        self.arch = arch
        let tok = dir.appendingPathComponent("tokenizer")
        tokenizer = try CLIPBPETokenizer(vocab: tok.appendingPathComponent("vocab.json"),
                                         merges: tok.appendingPathComponent("merges.txt"))
        text = try CLIPTextEncoder.loadContext(from: dir.appendingPathComponent("text_encoder"))
        unet = UNet2DConditionModel()
        try Self.load(unet, dir.appendingPathComponent("unet/diffusion_pytorch_model.safetensors"))
        vae = VAEDecoder()
        try Self.load(vae, dir.appendingPathComponent("vae/diffusion_pytorch_model.safetensors"),
                      keep: { $0.hasPrefix("decoder.") || $0.hasPrefix("post_quant_conv") })
    }

    /// Load diffusers safetensors into a module, transposing conv weights
    /// (OIHW -> OHWI) which is the only layout difference from mlx.
    private static func load(_ module: Module, _ url: URL, keep: ((String) -> Bool)? = nil) throws {
        var w = try loadArrays(url: url)
        if let keep { w = w.filter { keep($0.key) } }
        for (k, v) in w where v.ndim == 4 && k.hasSuffix(".weight") {
            w[k] = v.transposed(0, 2, 3, 1)
        }
        try module.update(parameters: ModuleParameters.unflattened(w), verify: [.all])
        eval(module)
    }

    func generate(prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> MLXArray {
        let ids = MLXArray(tokenizer.encode(prompt).map { Int32($0) })
        let context = text(ids)                                    // [1,77,1024]
        let latSize = params.size / 8
        let sched = EulerScheduler(steps: max(1, params.steps))
        let key = MLXRandom.key(params.seed)
        var latent = MLXRandom.normal([1, latSize, latSize, 4], key: key) * sched.sigmas[0]
        let total = sched.timesteps.count
        for i in 0 ..< total {
            let sigma = sched.sigmas[i]
            let latIn = latent / sqrtf(sigma * sigma + 1).asMLX
            let eps = unet(latIn, MLXArray([sched.timesteps[i]]), context)
            latent = latent + eps * (sched.sigmas[i + 1] - sigma)
            eval(latent)
            onStep(i + 1, total)
        }
        var img = vae(latent)                                      // [1,H,W,3] ~[-1,1]
        img = ((img / 2 + 0.5) * 255)
        return img[0]                                              // [H,W,3]
    }
}

private extension Float {
    var asMLX: MLXArray { MLXArray(self) }
}
