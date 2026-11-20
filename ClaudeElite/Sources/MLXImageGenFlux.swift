import Foundation
import MLX
import MLXNN
import MLXRandom

// MARK: - Native FLUX.1-schnell pipeline, in-process, on mlx-swift.
//
// A faithful Swift port of the validated pure-Python FLUX architecture
// (mlx-imagegen/mlximg): MMDiT transformer
// (19 double + 38 single stream blocks, EmbedND RoPE, per-head RMSNorm QK,
// joint attention), the BFL AutoencoderKL decoder, CLIP-L pooled + T5-XXL
// encoders, the flux time-shift schedule and CFG-free Euler denoise. Module
// attribute keys are matched 1:1 to the BFL safetensors so
// `update(parameters:verify:)` maps a flat `loadArrays()` dict straight on.
//
// FLUX schnell: 4 steps, NO classifier-free guidance, guidance_embeds=false.
// hidden 3072, 24 heads, head_dim 128, T5 ctx 4096, CLIP pooled 768,
// axes_dim [16,56,56], 2x2 patch pack (in_channels 64), VAE scale 0.3611
// shift 0.1159.
//
// NOTE (memory/precision): the transformer file is BF16 (~24GB). We cast to
// FLOAT32 on load to mirror the validated Python numerics (Python casts BF16
// file weights to the fp32 module dtype). That ~doubles resident size (~48GB).
// To trade precision for memory, change `fluxComputeDtype` to `.bfloat16` and
// ensure the timestep/rope inputs are cast to match.

private let fluxComputeDtype: DType = .float32

// MARK: helpers

private func silu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(x) }

private func geluTanh(_ x: MLXArray) -> MLXArray {
    let c: Float = 0.7978845608028654 // sqrt(2/pi)
    return 0.5 * x * (1 + MLX.tanh(c * (x + 0.044715 * (x * x * x))))
}

private func quickGelu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(1.702 * x) }

/// LayerNorm with no affine params (BFL LayerNormNoAffine), eps 1e-6.
private func layerNormNoAffine(_ x: MLXArray, eps: Float = 1e-6) -> MLXArray {
    let xf = x.asType(.float32)
    let mu = MLX.mean(xf, axis: -1, keepDims: true)
    let d = xf - mu
    let v = MLX.mean(d * d, axis: -1, keepDims: true)
    return ((d) * MLX.rsqrt(v + eps)).asType(x.dtype)
}

/// Nearest 2x upsample on NHWC.
private func upsampleNearest2x(_ x: MLXArray) -> MLXArray {
    let (b, h, w, c) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
    var y = x.reshaped(b, h, 1, w, 1, c)
    y = MLX.broadcast(y, to: [b, h, 2, w, 2, c])
    return y.reshaped(b, h * 2, w * 2, c)
}

/// BFL sinusoidal timestep embedding (cos first, then sin, scaled by 1000).
private func fluxTimestepEmbedding(_ t: MLXArray, dim: Int,
                                   maxPeriod: Float = 10000, timeFactor: Float = 1000) -> MLXArray {
    let tt = (t * timeFactor).asType(.float32)
    let half = dim / 2
    let freqs = MLX.exp(-Foundation.log(maxPeriod) * MLXArray(0 ..< half).asType(.float32) / Float(half))
    let args = tt.reshaped(-1, 1) * freqs.reshaped(1, -1)
    return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)
}

// A parameter-less placeholder used to occupy an index in a module array
// (e.g. the GELU in img_mlp, the SiLU in adaLN_modulation) so downstream
// keys land on ".0" / ".2" exactly as in the safetensors.
private final class PassthroughModule: Module {
    func callAsFunction(_ x: MLXArray) -> MLXArray { x }
}

// MARK: RoPE (EmbedND) — precomputed cos/sin [1,1,L,64]

private struct RoPETables {
    let cos: MLXArray  // [1,1,L,64]
    let sin: MLXArray  // [1,1,L,64]
}

/// Build the interleaved-RoPE cos/sin tables for a concatenated
/// (txt zeros then img row/col) position set. axes_dim = [16,56,56] -> 8+28+28
/// = 64 frequency pairs. txtLen tokens are all-zero position (identity rotation).
private func buildRoPE(txtLen: Int, gridH: Int, gridW: Int,
                       axesDim: [Int] = [16, 56, 56], theta: Double = 10000) -> RoPETables {
    let sImg = gridH * gridW
    let L = txtLen + sImg
    // per-axis omega tables
    func omega(_ dim: Int) -> [Double] {
        var o = [Double]()
        var j = 0
        while j < dim { o.append(pow(theta, -Double(j) / Double(dim))); j += 2 }
        return o // length dim/2
    }
    let om0 = omega(axesDim[0]), om1 = omega(axesDim[1]), om2 = omega(axesDim[2])
    let freqCount = om0.count + om1.count + om2.count // 64
    var cosFlat = [Float](repeating: 0, count: L * freqCount)
    var sinFlat = [Float](repeating: 0, count: L * freqCount)
    for l in 0 ..< L {
        // coords per axis: axis0 always 0; for img tokens axis1=row, axis2=col
        var c0 = 0.0, c1 = 0.0, c2 = 0.0
        if l >= txtLen {
            let s = l - txtLen
            c1 = Double(s / gridW)
            c2 = Double(s % gridW)
        }
        var f = 0
        for om in om0 { let a = c0 * om; cosFlat[l * freqCount + f] = Float(cos(a)); sinFlat[l * freqCount + f] = Float(sin(a)); f += 1 }
        for om in om1 { let a = c1 * om; cosFlat[l * freqCount + f] = Float(cos(a)); sinFlat[l * freqCount + f] = Float(sin(a)); f += 1 }
        for om in om2 { let a = c2 * om; cosFlat[l * freqCount + f] = Float(cos(a)); sinFlat[l * freqCount + f] = Float(sin(a)); f += 1 }
    }
    let cosA = MLXArray(cosFlat).reshaped(1, 1, L, freqCount)
    let sinA = MLXArray(sinFlat).reshaped(1, 1, L, freqCount)
    return RoPETables(cos: cosA, sin: sinA)
}

/// Apply interleaved RoPE to q [B,H,L,D] using cos/sin [1,1,L,D/2].
private func applyRope(_ q: MLXArray, _ rope: RoPETables) -> MLXArray {
    let (b, h, l, d) = (q.dim(0), q.dim(1), q.dim(2), q.dim(3))
    let q2 = q.reshaped(b, h, l, d / 2, 2)
    let xe = q2[.ellipsis, 0 ..< 1].reshaped(b, h, l, d / 2)
    let xo = q2[.ellipsis, 1 ..< 2].reshaped(b, h, l, d / 2)
    let oe = rope.cos * xe - rope.sin * xo
    let oo = rope.sin * xe + rope.cos * xo
    let out = MLX.concatenated([oe.reshaped(b, h, l, d / 2, 1),
                                oo.reshaped(b, h, l, d / 2, 1)], axis: -1)
    return out.reshaped(b, h, l, d)
}

/// Multi-head attention with RoPE. q,k,v: [B,H,L,D] -> [B,L,H*D].
private func fluxAttention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, _ rope: RoPETables) -> MLXArray {
    let (b, h, l, d) = (q.dim(0), q.dim(1), q.dim(2), q.dim(3))
    let qr = applyRope(q, rope), kr = applyRope(k, rope)
    let scale = 1.0 / Float(d).squareRoot()
    let scores = matmul(qr, kr.transposed(0, 1, 3, 2)) * scale
    let attn = softmax(scores, axis: -1)
    let out = matmul(attn, v)                       // [B,H,L,D]
    return out.transposed(0, 2, 1, 3).reshaped(b, l, h * d)
}

/// qkv [B,L,3*dim] -> (q,k,v) each [B,H,L,D].
private func splitHeads(_ qkv: MLXArray, heads: Int) -> (MLXArray, MLXArray, MLXArray) {
    let (b, l) = (qkv.dim(0), qkv.dim(1))
    let d = qkv.dim(2) / (3 * heads)
    let t = qkv.reshaped(b, l, 3, heads, d).transposed(2, 0, 3, 1, 4)  // [3,B,H,L,D]
    return (t[0], t[1], t[2])
}

// MARK: FLUX MMDiT building blocks

private final class FluxRMSNorm: Module {
    @ParameterInfo(key: "scale") var scale: MLXArray
    init(_ dim: Int) { _scale.wrappedValue = MLX.ones([dim]) }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let xf = x.asType(.float32)
        let rrms = MLX.rsqrt(MLX.mean(xf * xf, axis: -1, keepDims: true) + 1e-6)
        return (xf * rrms).asType(x.dtype) * scale
    }
}

private final class QKNorm: Module {
    @ModuleInfo(key: "query_norm") var queryNorm: FluxRMSNorm
    @ModuleInfo(key: "key_norm") var keyNorm: FluxRMSNorm
    init(_ dim: Int) {
        _queryNorm.wrappedValue = FluxRMSNorm(dim)
        _keyNorm.wrappedValue = FluxRMSNorm(dim)
    }
}

private final class MLPEmbedder: Module {
    @ModuleInfo(key: "in_layer") var inLayer: Linear
    @ModuleInfo(key: "out_layer") var outLayer: Linear
    init(_ inDim: Int, _ hidden: Int) {
        _inLayer.wrappedValue = Linear(inDim, hidden, bias: true)
        _outLayer.wrappedValue = Linear(hidden, hidden, bias: true)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { outLayer(silu(inLayer(x))) }
}

private final class Modulation: Module {
    @ModuleInfo(key: "lin") var lin: Linear
    let multiplier: Int
    let dim: Int
    init(_ dim: Int, double: Bool) {
        self.dim = dim
        self.multiplier = double ? 6 : 3
        _lin.wrappedValue = Linear(dim, multiplier * dim, bias: true)
    }
    /// Returns `multiplier` chunks, each [B,1,dim].
    func callAsFunction(_ vec: MLXArray) -> [MLXArray] {
        let out = lin(silu(vec)).reshaped(vec.dim(0), 1, -1)
        var chunks = [MLXArray]()
        for j in 0 ..< multiplier { chunks.append(out[.ellipsis, (j * dim) ..< ((j + 1) * dim)]) }
        return chunks
    }
}

private final class SelfAttentionQKV: Module {
    @ModuleInfo(key: "qkv") var qkv: Linear
    @ModuleInfo(key: "norm") var norm: QKNorm
    @ModuleInfo(key: "proj") var proj: Linear
    init(_ dim: Int, heads: Int, qkvBias: Bool) {
        let headDim = dim / heads
        _qkv.wrappedValue = Linear(dim, dim * 3, bias: qkvBias)
        _norm.wrappedValue = QKNorm(headDim)
        _proj.wrappedValue = Linear(dim, dim)
    }
}

private final class DoubleStreamBlock: Module {
    @ModuleInfo(key: "img_mod") var imgMod: Modulation
    @ModuleInfo(key: "img_attn") var imgAttn: SelfAttentionQKV
    @ModuleInfo(key: "img_mlp") var imgMlp: [Module]
    @ModuleInfo(key: "txt_mod") var txtMod: Modulation
    @ModuleInfo(key: "txt_attn") var txtAttn: SelfAttentionQKV
    @ModuleInfo(key: "txt_mlp") var txtMlp: [Module]
    let heads: Int
    init(_ dim: Int, heads: Int, mlpRatio: Float, qkvBias: Bool) {
        self.heads = heads
        let mlpHidden = Int(Float(dim) * mlpRatio)
        _imgMod.wrappedValue = Modulation(dim, double: true)
        _imgAttn.wrappedValue = SelfAttentionQKV(dim, heads: heads, qkvBias: qkvBias)
        _imgMlp.wrappedValue = [Linear(dim, mlpHidden, bias: true), PassthroughModule(), Linear(mlpHidden, dim, bias: true)]
        _txtMod.wrappedValue = Modulation(dim, double: true)
        _txtAttn.wrappedValue = SelfAttentionQKV(dim, heads: heads, qkvBias: qkvBias)
        _txtMlp.wrappedValue = [Linear(dim, mlpHidden, bias: true), PassthroughModule(), Linear(mlpHidden, dim, bias: true)]
    }
    private func mlp(_ layers: [Module], _ x: MLXArray) -> MLXArray {
        let l0 = layers[0] as! Linear
        let l2 = layers[2] as! Linear
        return l2(geluTanh(l0(x)))
    }
    func callAsFunction(_ img0: MLXArray, _ txt0: MLXArray, _ vec: MLXArray, _ rope: RoPETables) -> (MLXArray, MLXArray) {
        var img = img0, txt = txt0
        let im = imgMod(vec)   // 6 chunks
        let tm = txtMod(vec)
        let (iSh, iSc, iG, iSh2, iSc2, iG2) = (im[0], im[1], im[2], im[3], im[4], im[5])
        let (tSh, tSc, tG, tSh2, tSc2, tG2) = (tm[0], tm[1], tm[2], tm[3], tm[4], tm[5])

        let imgModded = (1 + iSc) * layerNormNoAffine(img) + iSh
        let imgQKV = imgAttn.qkv(imgModded)
        var (iq, ik, iv) = splitHeads(imgQKV, heads: heads)
        iq = imgAttn.norm.queryNorm(iq); ik = imgAttn.norm.keyNorm(ik)

        let txtModded = (1 + tSc) * layerNormNoAffine(txt) + tSh
        let txtQKV = txtAttn.qkv(txtModded)
        var (tq, tk, tv) = splitHeads(txtQKV, heads: heads)
        tq = txtAttn.norm.queryNorm(tq); tk = txtAttn.norm.keyNorm(tk)

        // joint attention (txt first, then img) along the L axis (=2)
        let q = MLX.concatenated([tq, iq], axis: 2)
        let k = MLX.concatenated([tk, ik], axis: 2)
        let v = MLX.concatenated([tv, iv], axis: 2)
        let attn = fluxAttention(q, k, v, rope)         // [B, Ttxt+Simg, dim]
        let tLen = txt.dim(1)
        let txtAttnOut = attn[0..., 0 ..< tLen]
        let imgAttnOut = attn[0..., tLen...]

        img = img + iG * imgAttn.proj(imgAttnOut)
        img = img + iG2 * mlp(imgMlp, (1 + iSc2) * layerNormNoAffine(img) + iSh2)
        txt = txt + tG * txtAttn.proj(txtAttnOut)
        txt = txt + tG2 * mlp(txtMlp, (1 + tSc2) * layerNormNoAffine(txt) + tSh2)
        return (img, txt)
    }
}

private final class SingleStreamBlock: Module {
    @ModuleInfo(key: "linear1") var linear1: Linear
    @ModuleInfo(key: "linear2") var linear2: Linear
    @ModuleInfo(key: "norm") var norm: QKNorm
    @ModuleInfo(key: "modulation") var modulation: Modulation
    let heads: Int
    let hidden: Int
    let mlpHidden: Int
    init(_ dim: Int, heads: Int, mlpRatio: Float) {
        self.heads = heads
        self.hidden = dim
        self.mlpHidden = Int(Float(dim) * mlpRatio)
        let headDim = dim / heads
        _linear1.wrappedValue = Linear(dim, dim * 3 + mlpHidden, bias: true)
        _linear2.wrappedValue = Linear(dim + mlpHidden, dim, bias: true)
        _norm.wrappedValue = QKNorm(headDim)
        _modulation.wrappedValue = Modulation(dim, double: false)
    }
    func callAsFunction(_ x: MLXArray, _ vec: MLXArray, _ rope: RoPETables) -> MLXArray {
        let m = modulation(vec)  // 3 chunks
        let (sh, sc, g) = (m[0], m[1], m[2])
        let xMod = (1 + sc) * layerNormNoAffine(x) + sh
        let proj = linear1(xMod)
        let qkv = proj[.ellipsis, 0 ..< (3 * hidden)]
        let mlp = proj[.ellipsis, (3 * hidden)...]
        var (q, k, v) = splitHeads(qkv, heads: heads)
        q = norm.queryNorm(q); k = norm.keyNorm(k)
        let attn = fluxAttention(q, k, v, rope)
        let out = linear2(MLX.concatenated([attn, geluTanh(mlp)], axis: -1))
        return x + g * out
    }
}

private final class LastLayer: Module {
    @ModuleInfo(key: "linear") var linear: Linear
    @ModuleInfo(key: "adaLN_modulation") var adaLN: [Module]
    init(_ hidden: Int, _ outChannels: Int) {
        _linear.wrappedValue = Linear(hidden, outChannels, bias: true)
        _adaLN.wrappedValue = [PassthroughModule(), Linear(hidden, 2 * hidden, bias: true)]
    }
    func callAsFunction(_ x: MLXArray, _ vec: MLXArray) -> MLXArray {
        let lin = adaLN[1] as! Linear
        let mod = lin(silu(vec))               // [B, 2*hidden]
        let hidden = mod.dim(-1) / 2
        let shift = mod[.ellipsis, 0 ..< hidden].reshaped(x.dim(0), 1, hidden)
        let scale = mod[.ellipsis, hidden ..< (2 * hidden)].reshaped(x.dim(0), 1, hidden)
        let h = (1 + scale) * layerNormNoAffine(x) + shift
        return linear(h)
    }
}

private final class Flux: Module {
    @ModuleInfo(key: "img_in") var imgIn: Linear
    @ModuleInfo(key: "time_in") var timeIn: MLPEmbedder
    @ModuleInfo(key: "vector_in") var vectorIn: MLPEmbedder
    @ModuleInfo(key: "txt_in") var txtIn: Linear
    @ModuleInfo(key: "double_blocks") var doubleBlocks: [DoubleStreamBlock]
    @ModuleInfo(key: "single_blocks") var singleBlocks: [SingleStreamBlock]
    @ModuleInfo(key: "final_layer") var finalLayer: LastLayer

    init(hidden: Int = 3072, heads: Int = 24, mlpRatio: Float = 4.0,
         depth: Int = 19, depthSingle: Int = 38,
         inChannels: Int = 64, contextDim: Int = 4096, vecDim: Int = 768,
         qkvBias: Bool = true) {
        _imgIn.wrappedValue = Linear(inChannels, hidden, bias: true)
        _timeIn.wrappedValue = MLPEmbedder(256, hidden)
        _vectorIn.wrappedValue = MLPEmbedder(vecDim, hidden)
        _txtIn.wrappedValue = Linear(contextDim, hidden, bias: true)
        _doubleBlocks.wrappedValue = (0 ..< depth).map { _ in DoubleStreamBlock(hidden, heads: heads, mlpRatio: mlpRatio, qkvBias: qkvBias) }
        _singleBlocks.wrappedValue = (0 ..< depthSingle).map { _ in SingleStreamBlock(hidden, heads: heads, mlpRatio: mlpRatio) }
        _finalLayer.wrappedValue = LastLayer(hidden, inChannels)
    }

    /// img [1,S,64], txt [1,T,4096], y [1,768], timesteps [1], rope covers T+S.
    func callAsFunction(_ imgIn0: MLXArray, _ txt0: MLXArray, _ y: MLXArray,
                        _ timesteps: MLXArray, _ rope: RoPETables, txtLen: Int) -> MLXArray {
        var img = imgIn(imgIn0)
        var vec = timeIn(fluxTimestepEmbedding(timesteps, dim: 256))
        vec = vec + vectorIn(y)
        var txt = txtIn(txt0)
        for blk in doubleBlocks { (img, txt) = blk(img, txt, vec, rope) }
        var x = MLX.concatenated([txt, img], axis: 1)
        for blk in singleBlocks { x = blk(x, vec, rope) }
        let imgOut = x[0..., txtLen...]
        return finalLayer(imgOut, vec)
    }
}

// MARK: BFL AutoencoderKL decoder

private final class FluxVAEResnet: Module {
    @ModuleInfo(key: "norm1") var norm1: GroupNorm
    @ModuleInfo(key: "conv1") var conv1: Conv2d
    @ModuleInfo(key: "norm2") var norm2: GroupNorm
    @ModuleInfo(key: "conv2") var conv2: Conv2d
    @ModuleInfo(key: "nin_shortcut") var shortcut: Conv2d?
    init(_ inC: Int, _ outC: Int) {
        _norm1.wrappedValue = GroupNorm(groupCount: 32, dimensions: inC, eps: 1e-6, pytorchCompatible: true)
        _conv1.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 3, padding: 1)
        _norm2.wrappedValue = GroupNorm(groupCount: 32, dimensions: outC, eps: 1e-6, pytorchCompatible: true)
        _conv2.wrappedValue = Conv2d(inputChannels: outC, outputChannels: outC, kernelSize: 3, padding: 1)
        if inC != outC { _shortcut.wrappedValue = Conv2d(inputChannels: inC, outputChannels: outC, kernelSize: 1) }
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = conv1(silu(norm1(x)))
        h = conv2(silu(norm2(h)))
        return (shortcut?(x) ?? x) + h
    }
}

private final class VAEAttn: Module {
    @ModuleInfo(key: "norm") var norm: GroupNorm
    @ModuleInfo(key: "q") var q: Conv2d
    @ModuleInfo(key: "k") var k: Conv2d
    @ModuleInfo(key: "v") var v: Conv2d
    @ModuleInfo(key: "proj_out") var projOut: Conv2d
    init(_ c: Int) {
        _norm.wrappedValue = GroupNorm(groupCount: 32, dimensions: c, eps: 1e-6, pytorchCompatible: true)
        _q.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 1)
        _k.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 1)
        _v.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 1)
        _projOut.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 1)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let h = norm(x)
        let (b, hh, ww, c) = (h.dim(0), h.dim(1), h.dim(2), h.dim(3))
        let qf = q(h).reshaped(b, hh * ww, c)
        let kf = k(h).reshaped(b, hh * ww, c)
        let vf = v(h).reshaped(b, hh * ww, c)
        var attn = matmul(qf, kf.transposed(0, 2, 1)) * (1.0 / Float(c).squareRoot())
        attn = softmax(attn, axis: -1)
        let out = matmul(attn, vf).reshaped(b, hh, ww, c)
        return x + projOut(out)
    }
}

private final class VAEUpsample: Module {
    @ModuleInfo(key: "conv") var conv: Conv2d
    init(_ c: Int) { _conv.wrappedValue = Conv2d(inputChannels: c, outputChannels: c, kernelSize: 3, padding: 1) }
    func callAsFunction(_ x: MLXArray) -> MLXArray { conv(upsampleNearest2x(x)) }
}

private final class VAEUpLevel: Module {
    @ModuleInfo(key: "block") var block: [FluxVAEResnet]
    @ModuleInfo(key: "upsample") var upsample: VAEUpsample?
    init(_ blocks: [FluxVAEResnet], upsampleCh: Int?) {
        _block.wrappedValue = blocks
        if let c = upsampleCh { _upsample.wrappedValue = VAEUpsample(c) }
    }
}

private final class FluxVAEMid: Module {
    @ModuleInfo(key: "block_1") var block1: FluxVAEResnet
    @ModuleInfo(key: "attn_1") var attn1: VAEAttn
    @ModuleInfo(key: "block_2") var block2: FluxVAEResnet
    init(_ c: Int) {
        _block1.wrappedValue = FluxVAEResnet(c, c)
        _attn1.wrappedValue = VAEAttn(c)
        _block2.wrappedValue = FluxVAEResnet(c, c)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray { block2(attn1(block1(x))) }
}

private final class VAEDecoderInner: Module {
    @ModuleInfo(key: "conv_in") var convIn: Conv2d
    @ModuleInfo(key: "mid") var mid: FluxVAEMid
    @ModuleInfo(key: "up") var up: [VAEUpLevel]
    @ModuleInfo(key: "norm_out") var normOut: GroupNorm
    @ModuleInfo(key: "conv_out") var convOut: Conv2d
    init(ch: Int = 128, chMult: [Int] = [1, 2, 4, 4], numResBlocks: Int = 2,
         zChannels: Int = 16, outCh: Int = 3) {
        let numRes = chMult.count
        let blockIn = ch * chMult[numRes - 1]  // 512
        _convIn.wrappedValue = Conv2d(inputChannels: zChannels, outputChannels: blockIn, kernelSize: 3, padding: 1)
        _mid.wrappedValue = FluxVAEMid(blockIn)
        var levels = [VAEUpLevel?](repeating: nil, count: numRes)
        var curIn = blockIn
        for iLevel in stride(from: numRes - 1, through: 0, by: -1) {
            let blockOut = ch * chMult[iLevel]
            var blocks = [FluxVAEResnet]()
            for _ in 0 ..< (numResBlocks + 1) { blocks.append(FluxVAEResnet(curIn, blockOut)); curIn = blockOut }
            levels[iLevel] = VAEUpLevel(blocks, upsampleCh: iLevel != 0 ? curIn : nil)
        }
        _up.wrappedValue = levels.compactMap { $0 }
        _normOut.wrappedValue = GroupNorm(groupCount: 32, dimensions: curIn, eps: 1e-6, pytorchCompatible: true)
        _convOut.wrappedValue = Conv2d(inputChannels: curIn, outputChannels: outCh, kernelSize: 3, padding: 1)
    }
    func callAsFunction(_ z: MLXArray) -> MLXArray {
        var h = convIn(z)
        h = mid(h)
        for iLevel in stride(from: up.count - 1, through: 0, by: -1) {
            let lvl = up[iLevel]
            for blk in lvl.block { h = blk(h) }
            if let u = lvl.upsample { h = u(h) }
        }
        return convOut(silu(normOut(h)))
    }
}

private final class FluxVAE: Module {
    @ModuleInfo(key: "decoder") var decoder: VAEDecoderInner
    let scale: Float = 0.3611
    let shift: Float = 0.1159
    override init() { _decoder.wrappedValue = VAEDecoderInner() }
    /// latent NHWC [1,latH,latW,16] -> image NHWC [1,H,W,3] in ~[-1,1].
    func callAsFunction(_ latent: MLXArray) -> MLXArray {
        let z = latent / scale + shift
        return decoder(z)
    }
}

// MARK: CLIP-L pooled text encoder (manual over a weight dict)

private final class FluxCLIP {
    private let w: [String: MLXArray]
    private let layers = 12, heads = 12, hidden = 768, eps: Float = 1e-5

    init(url: URL) throws {
        var raw = try loadArrays(url: url)
        var m = [String: MLXArray]()
        for (k, v) in raw where k.hasPrefix("text_model.") { m[k] = v.asType(.float32) }
        raw = [:]
        w = m
    }

    private func lin(_ x: MLXArray, _ base: String) -> MLXArray {
        var y = matmul(x, w[base + ".weight"]!.transposed())
        if let b = w[base + ".bias"] { y = y + b }
        return y
    }
    private func layerNorm(_ x: MLXArray, _ base: String) -> MLXArray {
        let xf = x.asType(.float32)
        let mu = MLX.mean(xf, axis: -1, keepDims: true)
        let d = xf - mu
        let v = MLX.mean(d * d, axis: -1, keepDims: true)
        return d * MLX.rsqrt(v + eps) * w[base + ".weight"]! + w[base + ".bias"]!
    }

    /// ids: 77 CLIP token ids. Returns pooled [1,768] at the EOT position.
    func encode(_ ids: [Int]) -> MLXArray {
        let t = ids.count
        let idsA = MLXArray(ids.map { Int32($0) })
        let tokEmb = MLX.take(w["text_model.embeddings.token_embedding.weight"]!, idsA, axis: 0)
        let posEmb = w["text_model.embeddings.position_embedding.weight"]![0 ..< t]
        var x = (tokEmb + posEmb).reshaped(1, t, hidden)
        let causal = MLX.triu(MLXArray.full([t, t], values: MLXArray(Float(-1e9))), k: 1).reshaped(1, 1, t, t)
        for i in 0 ..< layers {
            let p = "text_model.encoder.layers.\(i)."
            var h = layerNorm(x, p + "layer_norm1")
            x = x + attn(h, p + "self_attn.", causal: causal)
            h = layerNorm(x, p + "layer_norm2")
            h = lin(h, p + "mlp.fc1")
            h = quickGelu(h)
            h = lin(h, p + "mlp.fc2")
            x = x + h
        }
        x = layerNorm(x, "text_model.final_layer_norm")
        // EOT position = first index of the max token id (eot=49407 is max)
        let eot = ids.firstIndex(of: ids.max()!) ?? (t - 1)
        return x[0][eot].reshaped(1, hidden)
    }

    private func attn(_ x: MLXArray, _ p: String, causal: MLXArray) -> MLXArray {
        let (b, t, d) = (x.dim(0), x.dim(1), x.dim(2))
        let hd = d / heads
        func sh(_ y: MLXArray) -> MLXArray { y.reshaped(b, t, heads, hd).transposed(0, 2, 1, 3) }
        let q = sh(lin(x, p + "q_proj")), k = sh(lin(x, p + "k_proj")), v = sh(lin(x, p + "v_proj"))
        var scores = matmul(q, k.transposed(0, 1, 3, 2)) * (1.0 / Float(hd).squareRoot())
        scores = scores + causal
        let a = softmax(scores.asType(.float32), axis: -1)
        let out = matmul(a, v).transposed(0, 2, 1, 3).reshaped(b, t, d)
        return lin(out, p + "out_proj")
    }
}

// MARK: T5-XXL encoder (manual over a weight dict; keeps fp16, computes in fp32)

private final class FluxT5 {
    private let w: [String: MLXArray]
    private let layers = 24, heads = 64, dKV = 64, eps: Float = 1e-6
    private let numBuckets = 32, maxDistance = 128

    init(url: URL) throws {
        var m = try loadArrays(url: url)
        if m["shared.weight"] == nil, let e = m["encoder.embed_tokens.weight"] { m["shared.weight"] = e }
        w = m
    }

    private func lin(_ x: MLXArray, _ key: String) -> MLXArray {
        matmul(x.asType(.float32), w[key]!.asType(.float32).transposed())
    }
    private func rmsNorm(_ x: MLXArray, _ key: String) -> MLXArray {
        let xf = x.asType(.float32)
        let v = MLX.mean(xf * xf, axis: -1, keepDims: true)
        return xf * MLX.rsqrt(v + eps) * w[key]!.asType(.float32)
    }
    private func geluNew(_ x: MLXArray) -> MLXArray { geluTanh(x) }

    private func relBucket(_ rel: Int) -> Int {
        var ret = 0
        let nb = numBuckets / 2
        if rel > 0 { ret += nb }
        let n = abs(rel)
        let maxExact = nb / 2
        var val: Int
        if n < maxExact { val = n }
        else {
            val = maxExact + Int((log(Double(n) / Double(maxExact)) / log(Double(maxDistance) / Double(maxExact))) * Double(nb - maxExact))
            val = min(val, nb - 1)
        }
        return ret + val
    }

    private func positionBias(_ t: Int) -> MLXArray {
        var idx = [Int32](repeating: 0, count: t * t)
        for qi in 0 ..< t { for ki in 0 ..< t { idx[qi * t + ki] = Int32(relBucket(ki - qi)) } }
        let idxA = MLXArray(idx)
        let bw = w["encoder.block.0.layer.0.SelfAttention.relative_attention_bias.weight"]!.asType(.float32) // [32,64]
        let gathered = MLX.take(bw, idxA, axis: 0).reshaped(t, t, heads) // [T,T,H]
        return gathered.transposed(2, 0, 1).reshaped(1, heads, t, t)
    }

    /// ids padded to length T. Returns [1,T,4096] (fp32).
    func encode(_ ids: [Int]) -> MLXArray {
        let t = ids.count
        let idsA = MLXArray(ids.map { Int32($0) })
        var x = MLX.take(w["shared.weight"]!, idsA, axis: 0).asType(.float32).reshaped(1, t, -1)
        let posBias = positionBias(t)
        for i in 0 ..< layers {
            let p = "encoder.block.\(i)."
            var h = rmsNorm(x, p + "layer.0.layer_norm.weight")
            x = x + attn(h, p + "layer.0.SelfAttention.", posBias: posBias)
            h = rmsNorm(x, p + "layer.1.layer_norm.weight")
            x = x + ffn(h, p + "layer.1.DenseReluDense.")
        }
        return rmsNorm(x, "encoder.final_layer_norm.weight")
    }

    private func attn(_ x: MLXArray, _ p: String, posBias: MLXArray) -> MLXArray {
        let (b, t, d) = (x.dim(0), x.dim(1), x.dim(2))
        func sh(_ y: MLXArray) -> MLXArray { y.reshaped(b, t, heads, dKV).transposed(0, 2, 1, 3) }
        let q = sh(lin(x, p + "q.weight")), k = sh(lin(x, p + "k.weight")), v = sh(lin(x, p + "v.weight"))
        let scores = matmul(q, k.transposed(0, 1, 3, 2)) + posBias   // NO 1/sqrt(d)
        let a = softmax(scores, axis: -1)
        let out = matmul(a, v).transposed(0, 2, 1, 3).reshaped(b, t, d)
        return lin(out, p + "o.weight")
    }
    private func ffn(_ x: MLXArray, _ p: String) -> MLXArray {
        let h = geluNew(lin(x, p + "wi_0.weight")) * lin(x, p + "wi_1.weight")
        return lin(h, p + "wo.weight")
    }
}

// MARK: T5 SentencePiece (Unigram) tokenizer — Viterbi over tokenizer.json/spiece

private final class T5UnigramTokenizer {
    private let idToPiece: [String]
    private let pieceToId: [String: Int]
    private let scores: [Float]
    private let maxPieceLen: Int
    private let unkPenalty: Float
    private let padId = 0, eosId = 1, unkId = 2
    private let maxLength: Int
    private let metaspace = "\u{2581}" // ▁

    init(vocab: [(String, Float)], maxLength: Int = 256) {
        var i2p = [String](), p2i = [String: Int](), sc = [Float]()
        var mpl = 0
        for (i, (piece, score)) in vocab.enumerated() {
            i2p.append(piece); p2i[piece] = i; sc.append(score)
            mpl = max(mpl, piece.unicodeScalars.count)
        }
        idToPiece = i2p; pieceToId = p2i; scores = sc
        maxPieceLen = max(1, mpl)
        unkPenalty = (sc.min() ?? 0) - 10.0
        self.maxLength = maxLength
    }

    private func normalize(_ text: String) -> [String] {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let collapsed = nfkc.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let spaced = collapsed.isEmpty ? metaspace : metaspace + collapsed.replacingOccurrences(of: " ", with: metaspace)
        return spaced.unicodeScalars.map { String($0) }
    }

    private func viterbi(_ s: [String]) -> [Int] {
        let n = s.count
        let NEG = -Float.greatestFiniteMagnitude
        var best = [Float](repeating: NEG, count: n + 1)
        var back = [(Int, Int)?](repeating: nil, count: n + 1)
        best[0] = 0
        for i in 0 ..< n {
            if best[i] == NEG { continue }
            let base = best[i]
            let hi = min(n, i + maxPieceLen)
            var j = i + 1
            while j <= hi {
                let sub = s[i ..< j].joined()
                if let pid = pieceToId[sub] {
                    let cand = base + scores[pid]
                    if cand > best[j] { best[j] = cand; back[j] = (i, pid) }
                }
                j += 1
            }
            let cand = base + unkPenalty
            if cand > best[i + 1] { best[i + 1] = cand; back[i + 1] = (i, unkId) }
        }
        var ids = [Int](); var pos = n
        while pos > 0 { let (prev, pid) = back[pos]!; ids.append(pid); pos = prev }
        return ids.reversed()
    }

    func encode(_ text: String) -> [Int] {
        var ids = viterbi(normalize(text))
        if ids.count > maxLength - 1 { ids = Array(ids[0 ..< (maxLength - 1)]) }
        ids.append(eosId)
        while ids.count < maxLength { ids.append(padId) }
        return ids
    }

    // ---- asset resolution + parsing ----

    static func load(maxLength: Int = 256) throws -> T5UnigramTokenizer {
        let repos = ["google/t5-v1_1-xxl", "google/flan-t5-xxl"]
        // Prefer tokenizer.json (Unigram vocab is a plain array), else spiece.model.
        for repo in repos {
            if let d = ImageGenRuntime.snapshotDir(for: repo) {
                let j = d.appendingPathComponent("tokenizer.json")
                if FileManager.default.fileExists(atPath: j.path) {
                    return T5UnigramTokenizer(vocab: try parseTokenizerJSON(j), maxLength: maxLength)
                }
            }
        }
        for repo in repos {
            if let d = ImageGenRuntime.snapshotDir(for: repo) {
                let s = d.appendingPathComponent("spiece.model")
                if FileManager.default.fileExists(atPath: s.path) {
                    return T5UnigramTokenizer(vocab: try parseSpiece(s), maxLength: maxLength)
                }
            }
        }
        throw ImageGenError.weightsMissing("T5 tokenizer (google/t5-v1_1-xxl or google/flan-t5-xxl) not found")
    }

    private static func parseTokenizerJSON(_ url: URL) throws -> [(String, Float)] {
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let model = obj?["model"] as? [String: Any],
              let vocab = model["vocab"] as? [[Any]] else {
            throw ImageGenError.weightsMissing("tokenizer.json has no model.vocab")
        }
        var out = [(String, Float)]()
        out.reserveCapacity(vocab.count)
        for entry in vocab {
            let piece = entry.count > 0 ? (entry[0] as? String ?? "") : ""
            let score = entry.count > 1 ? Float((entry[1] as? NSNumber)?.doubleValue ?? 0) : 0
            out.append((piece, score))
        }
        return out
    }

    /// Minimal SentencePiece ModelProto parse: repeated pieces (field 1),
    /// each {string piece = 1, float score = 2}.
    private static func parseSpiece(_ url: URL) throws -> [(String, Float)] {
        let data = [UInt8](try Data(contentsOf: url))
        var pos = 0; let n = data.count
        func readVarint(_ p: inout Int) -> UInt64 {
            var shift: UInt64 = 0, result: UInt64 = 0
            while true {
                let b = data[p]; p += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { break }
                shift += 7
            }
            return result
        }
        var pieces = [(String, Float)]()
        while pos < n {
            let key = readVarint(&pos)
            let field = key >> 3, wire = key & 7
            if field == 1 && wire == 2 {
                let ln = Int(readVarint(&pos)); let end = pos + ln
                var p = pos; var piece = ""; var score: Float = 0
                while p < end {
                    let k2 = readVarint(&p); let f2 = k2 >> 3, w2 = k2 & 7
                    if f2 == 1 && w2 == 2 {
                        let l2 = Int(readVarint(&p))
                        piece = String(decoding: data[p ..< (p + l2)], as: UTF8.self); p += l2
                    } else if f2 == 2 && w2 == 5 {
                        let bits = UInt32(data[p]) | UInt32(data[p + 1]) << 8 | UInt32(data[p + 2]) << 16 | UInt32(data[p + 3]) << 24
                        score = Float(bitPattern: bits); p += 4
                    } else if f2 == 3 && w2 == 0 {
                        _ = readVarint(&p)
                    } else {
                        switch w2 {
                        case 0: _ = readVarint(&p)
                        case 2: let l2 = Int(readVarint(&p)); p += l2
                        case 5: p += 4
                        case 1: p += 8
                        default: throw ImageGenError.weightsMissing("bad spiece wire")
                        }
                    }
                }
                pieces.append((piece, score)); pos = end
            } else {
                switch wire {
                case 0: _ = readVarint(&pos)
                case 2: let ln = Int(readVarint(&pos)); pos += ln
                case 5: pos += 4
                case 1: pos += 8
                default: throw ImageGenError.weightsMissing("bad spiece top wire")
                }
            }
        }
        return pieces
    }
}

// MARK: latent pack / unpack + schedule

private func packLatents(_ x: MLXArray) -> MLXArray {
    // x [1,16,H,W] -> [1, (H/2*W/2), 64]
    let (b, c, h, w) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
    var y = x.reshaped(b, c, h / 2, 2, w / 2, 2)
    y = y.transposed(0, 2, 4, 1, 3, 5)             // b h w c ph pw
    return y.reshaped(b, (h / 2) * (w / 2), c * 4)
}

private func unpackLatents(_ x: MLXArray, gridH: Int, gridW: Int) -> MLXArray {
    // x [1, gridH*gridW, 64] -> [1,16,gridH*2,gridW*2]
    let b = x.dim(0); let c = 16
    var y = x.reshaped(b, gridH, gridW, c, 2, 2)   // b h w c ph pw
    y = y.transposed(0, 3, 1, 4, 2, 5)             // b c h ph w pw
    return y.reshaped(b, c, gridH * 2, gridW * 2)
}

private func timeShift(_ mu: Double, _ sigma: Double, _ t: Double) -> Double {
    if t <= 0 { return 0 }
    return exp(mu) / (exp(mu) + pow(1.0 / t - 1.0, sigma))
}
private func linMu(_ seqLen: Int, x1: Double = 256, y1: Double = 0.5, x2: Double = 4096, y2: Double = 1.15) -> Double {
    let m = (y2 - y1) / (x2 - x1)
    let b = y1 - m * x1
    return m * Double(seqLen) + b
}
private func fluxSchedule(numSteps: Int, imageSeqLen: Int, shift: Bool = true) -> [Float] {
    var sigmas = (0 ... numSteps).map { 1.0 - Double($0) / Double(numSteps) }
    if shift {
        let mu = linMu(imageSeqLen)
        sigmas = sigmas.map { timeShift(mu, 1.0, $0) }
    }
    return sigmas.map { Float($0) }
}

// MARK: Pipeline

final class FluxPipeline: DiffusionPipeline {
    let arch: ImageArch
    private let model: Flux
    private let vae: FluxVAE
    private let clip: FluxCLIP
    private let t5: FluxT5
    private let clipTokenizer: CLIPBPETokenizer
    private let t5Tokenizer: T5UnigramTokenizer
    private let t5MaxLen = 256

    init(arch: ImageArch, dir: URL) throws {
        self.arch = arch

        // Transformer lives in `dir` (Comfy-Org/flux1-schnell). Other components
        // live in their own HF-cache repos, resolved independently.
        let transformerURL = dir.appendingPathComponent("flux1-schnell.safetensors")

        guard let vaeDir = ImageGenRuntime.snapshotDir(for: "Comfy-Org/Lumina_Image_2.0_Repackaged") else {
            throw ImageGenError.weightsMissing("Comfy-Org/Lumina_Image_2.0_Repackaged (VAE) not downloaded")
        }
        let vaeURL = vaeDir.appendingPathComponent("split_files/vae/ae.safetensors")

        guard let clipDir = ImageGenRuntime.snapshotDir(for: "openai/clip-vit-large-patch14") else {
            throw ImageGenError.weightsMissing("openai/clip-vit-large-patch14 not downloaded")
        }
        guard let t5Dir = ImageGenRuntime.snapshotDir(for: "comfyanonymous/flux_text_encoders") else {
            throw ImageGenError.weightsMissing("comfyanonymous/flux_text_encoders (T5) not downloaded")
        }
        let t5URL = t5Dir.appendingPathComponent("t5xxl_fp16.safetensors")

        // Tokenizers
        clipTokenizer = try CLIPBPETokenizer(vocab: clipDir.appendingPathComponent("vocab.json"),
                                             merges: clipDir.appendingPathComponent("merges.txt"))
        t5Tokenizer = try T5UnigramTokenizer.load(maxLength: t5MaxLen)

        // Text encoders (run once each; light)
        clip = try FluxCLIP(url: clipDir.appendingPathComponent("model.safetensors"))
        t5 = try FluxT5(url: t5URL)

        // Transformer (BFL layout; cast BF16 -> fluxComputeDtype)
        model = Flux()
        try Self.loadModule(model, transformerURL, castTo: fluxComputeDtype, transposeConv: false,
                            strip: ["model.diffusion_model.", "diffusion_model.", "model."])

        // VAE decoder (F32; conv weights OIHW -> OHWI; only decoder.* keys)
        vae = FluxVAE()
        try Self.loadModule(vae, vaeURL, castTo: .float32, transposeConv: true,
                            keep: { $0.hasPrefix("decoder.") })
    }

    private static func loadModule(_ module: Module, _ url: URL, castTo: DType,
                                   transposeConv: Bool, keep: ((String) -> Bool)? = nil,
                                   strip: [String] = []) throws {
        var raw = try loadArrays(url: url)
        var mapped = [String: MLXArray]()
        // Pop each source array as we cast so the BF16/F16 originals can be
        // released, keeping the peak resident set closer to one copy.
        for k0 in Array(raw.keys) {
            guard let v0 = raw[k0] else { continue }
            raw[k0] = nil
            var k = k0
            for p in strip where k.hasPrefix(p) { k = String(k.dropFirst(p.count)); break }
            if let keep, !keep(k) { continue }
            var v = v0
            if transposeConv && v.ndim == 4 && k.hasSuffix(".weight") { v = v.transposed(0, 2, 3, 1) }
            mapped[k] = v.asType(castTo)
        }
        try module.update(parameters: ModuleParameters.unflattened(mapped), verify: [.all])
        eval(module)
    }

    func generate(prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> MLXArray {
        // ---- text ----
        let pooled = clip.encode(clipTokenizer.encode(prompt))       // [1,768]
        let context = t5.encode(t5Tokenizer.encode(prompt))          // [1,256,4096]
        eval(pooled, context)
        let txtLen = context.dim(1)

        // ---- geometry ----
        let size = params.size
        let latH = size / 8, latW = size / 8
        let gridH = latH / 2, gridW = latW / 2
        let seqLen = gridH * gridW
        let rope = buildRoPE(txtLen: txtLen, gridH: gridH, gridW: gridW)

        // ---- noise + packing ----
        let key = MLXRandom.key(params.seed)
        let noise = MLXRandom.normal([1, 16, latH, latW], key: key).asType(fluxComputeDtype)
        var img = packLatents(noise)                                 // [1,S,64]
        let ctx = context.asType(fluxComputeDtype)
        let y = pooled.asType(fluxComputeDtype)

        // ---- CFG-free flow-matching Euler denoise (schnell: 4 steps) ----
        let steps = max(1, params.steps)
        let sigmas = fluxSchedule(numSteps: steps, imageSeqLen: seqLen, shift: true)
        for i in 0 ..< steps {
            let tCurr = sigmas[i], tPrev = sigmas[i + 1]
            let tVec = MLXArray([tCurr]).asType(fluxComputeDtype)
            let pred = model(img, ctx, y, tVec, rope, txtLen: txtLen)
            img = img + (tPrev - tCurr) * pred
            eval(img)
            onStep(i + 1, steps)
        }

        // ---- decode ----
        let latentCF = unpackLatents(img, gridH: gridH, gridW: gridW)  // [1,16,latH,latW]
        let latentNHWC = latentCF.transposed(0, 2, 3, 1).asType(.float32)
        let px = vae(latentNHWC)                                       // [1,H,W,3] ~[-1,1]
        let image = ((px + 1) * 127.5)
        return image[0]                                                // [H,W,3]
    }
}

/*
 INTEGRATOR: add this ONE case to `makePipeline(_:)`'s switch in MLXImageGen.swift
 (alongside the existing `case .sdTurbo:`):

     case .fluxSchnell:
         return try FluxPipeline(arch: spec.arch, dir: dir)
*/
