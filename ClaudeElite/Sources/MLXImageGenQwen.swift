import Foundation
import MLX
import MLXNN
import MLXRandom

// MARK: - Native Qwen-Image (60-block MMDiT) pipeline, in-process.
//
// Full Qwen-Image text->image on mlx-swift, loaded straight from the diffusers
// safetensors in the HF cache. Direct Swift port of the ALREADY-VALIDATED pure
// MLX-python reference at mlx-imagegen/mlximg/ (qwen_tok / qwen_text /
// qwen_transformer / qwen_sampler / qwen_vae). Components:
//
//   Qwen2 byte-level BPE tokenizer  (vocab.json + merges.txt + added_tokens)
//   Qwen2.5-VL text encoder         (28-layer Qwen2 decoder, GQA, RoPE, SwiGLU)
//   QwenImageTransformer2DModel     (60 double-stream MMDiT blocks, joint attn,
//                                    per-head RMSNorm, adaLN, RoPE axes 16/56/56)
//   FlowMatch sampler               (2x2 latent pack, dynamic-shift schedule, true-CFG)
//   AutoencoderKLQwenImage decoder  (Wan-2.1 causal-3D VAE, single-frame T=1 reduction)
//
// The 20B transformer (~40GB bf16) and 7B text encoder are groupwise-quantized
// per-shard AT LOAD (int4 / int8) so the full-precision model is never resident
// and the whole thing fits a 64GB Mac. All keys are matched 1:1 to the diffusers
// safetensors (verified against the *.safetensors.index.json files). Weights are
// consumed functionally (dict-keyed) rather than via nn.Module so each shard can
// be quantized-and-freed on load — the memory strategy the huge model requires.
// Runs on the CPU device (the runtime sets Device.setDefault(.cpu)).

// MARK: element-wise helpers

private func silu(_ x: MLXArray) -> MLXArray { x * MLX.sigmoid(x) }

private func geluTanh(_ x: MLXArray) -> MLXArray {
    0.5 * x * (1.0 + MLX.tanh(0.7978845608028654 * (x + 0.044715 * x * x * x)))
}

/// affine=False LayerNorm over the last axis.
private func layerNormNA(_ x: MLXArray, eps: Float = 1e-6) -> MLXArray {
    let mu = MLX.mean(x, axis: -1, keepDims: true)
    let d = x - mu
    let v = MLX.mean(d * d, axis: -1, keepDims: true)
    return d * MLX.rsqrt(v + eps)
}

/// RMSNorm with weight over the last axis (no upcast — matches the transformer ref).
private func rmsNorm(_ x: MLXArray, _ weight: MLXArray, eps: Float = 1e-6) -> MLXArray {
    let ms = MLX.mean(x * x, axis: -1, keepDims: true)
    return x * MLX.rsqrt(ms + eps) * weight
}

// MARK: - quantized weight store (functional)

private struct QTensor {
    let wq: MLXArray
    let scales: MLXArray
    let biases: MLXArray?
    let bits: Int
}

/// x @ W.T using a stored quantized weight triple.
private func qmatmul(_ x: MLXArray, _ q: QTensor) -> MLXArray {
    MLX.quantizedMM(x, q.wq, scales: q.scales, biases: q.biases,
                    transpose: true, groupSize: 64, bits: q.bits)
}

/// Flat, key-addressed weight bag. `linear(name, x)` computes `x @ W.T (+ bias)`,
/// dispatching to quantized_matmul when the weight was quantized at load, exactly
/// like the reference `_linear`. Bias is added automatically iff `<name>.bias`
/// is present (so bias-less projections just skip it).
private final class QWeights {
    var arrays: [String: MLXArray] = [:]
    var quant: [String: QTensor] = [:]

    func has(_ name: String) -> Bool { arrays[name] != nil || quant[name] != nil }
    func array(_ name: String) -> MLXArray { arrays[name]! }

    func linear(_ name: String, _ x: MLXArray) -> MLXArray {
        var y: MLXArray
        if let q = quant[name + ".weight"] {
            var xx = x
            if xx.dtype != q.scales.dtype { xx = xx.asType(q.scales.dtype) }
            y = qmatmul(xx, q)
        } else {
            y = MLX.matmul(x, arrays[name + ".weight"]!.T)
        }
        if let b = arrays[name + ".bias"] { y = y + b }
        return y
    }
}

// MARK: - weight loading (per-shard quantize + free)

private enum QwenLoad {
    static let group = 64

    /// A weight worth quantizing: a 2D Linear matrix whose in-features are a
    /// multiple of the group size. Skip embeddings, norms, and anything 1D.
    static func eligible(_ name: String, _ w: MLXArray) -> Bool {
        guard name.hasSuffix(".weight") else { return false }
        guard w.ndim == 2, w.dim(-1) % group == 0 else { return false }
        let low = name.lowercased()
        if low.contains("embed") || low.contains("norm") { return false }
        return true
    }

    /// Shard file list for a component, read from its safetensors index.json.
    static func shardFiles(dir: URL, indexName: String) throws -> [URL] {
        let indexURL = dir.appendingPathComponent(indexName)
        if let data = try? Data(contentsOf: indexURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let wm = obj["weight_map"] as? [String: String] {
            let names = Array(Set(wm.values)).sorted()
            return names.map { dir.appendingPathComponent($0) }
        }
        // fallback: every *.safetensors in the dir
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.pathExtension == "safetensors" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Load a component's shards into a QWeights, quantizing eligible matrices on
    /// the fly. `skip` drops keys we never use (vision tower, encoder, etc.).
    static func load(dir: URL, indexName: String, quantize: Bool, bits: Int,
                     castTo: DType? = nil,
                     skip: (String) -> Bool = { _ in false },
                     convert: ((String, MLXArray) -> MLXArray)? = nil) throws -> QWeights {
        let W = QWeights()
        for shard in try shardFiles(dir: dir, indexName: indexName) {
            let part = try loadArrays(url: shard)
            for (name, v0) in part {
                if skip(name) { continue }
                var v = v0
                if let convert { v = convert(name, v) }
                if quantize, convert == nil, eligible(name, v) {
                    let src = v.asType(.bfloat16)
                    let (wq, scales, biases) = MLX.quantized(src, groupSize: group, bits: bits)
                    eval(wq); eval(scales); if let b = biases { eval(b) }
                    W.quant[name] = QTensor(wq: wq, scales: scales, biases: biases, bits: bits)
                } else {
                    if let castTo, v.dtype != castTo { v = v.asType(castTo) }
                    eval(v)
                    W.arrays[name] = v
                }
            }
            MLX.Memory.clearCache()
        }
        return W
    }
}

// MARK: - Qwen2 byte-level BPE tokenizer

private final class QwenBPETokenizer {
    private let encoder: [String: Int]
    private let bpeRanks: [String: Int]
    private let byteEncoder: [UInt8: Character]
    private let specialToId: [String: Int]
    private let specialSorted: [String]
    private var cache: [String: [String]] = [:]

    // Qwen-Image T2I template; the pipeline drops the first 34 tokens (system prefix).
    static let promptPrefix =
        "<|im_start|>system\nDescribe the image by detailing the color, shape, " +
        "size, texture, quantity, text, spatial relationships of the objects and " +
        "background:<|im_end|>\n<|im_start|>user\n"
    static let promptSuffix = "<|im_end|>\n<|im_start|>assistant\n"
    static let templateDropIdx = 34

    init(dir: URL) throws {
        // vocab.json : token(byte-unicode) -> id
        let vdata = try Data(contentsOf: dir.appendingPathComponent("vocab.json"))
        let vobj = try JSONSerialization.jsonObject(with: vdata) as! [String: Any]
        var enc: [String: Int] = [:]
        enc.reserveCapacity(vobj.count)
        for (k, v) in vobj { enc[k] = (v as! NSNumber).intValue }
        self.encoder = enc

        // merges.txt : ranked bigrams
        let mtext = try String(contentsOf: dir.appendingPathComponent("merges.txt"), encoding: .utf8)
        var ranks: [String: Int] = [:]
        var i = 0
        for line in mtext.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty || line.hasPrefix("#version") { continue }
            let parts = line.split(separator: " ")
            if parts.count == 2 { ranks[parts[0] + " " + parts[1]] = i; i += 1 }
        }
        self.bpeRanks = ranks

        // added_tokens.json : special token -> id
        let adata = try Data(contentsOf: dir.appendingPathComponent("added_tokens.json"))
        let aobj = try JSONSerialization.jsonObject(with: adata) as! [String: Any]
        var sp: [String: Int] = [:]
        for (k, v) in aobj { sp[k] = (v as! NSNumber).intValue }
        self.specialToId = sp
        self.specialSorted = sp.keys.sorted { $0.count > $1.count }

        self.byteEncoder = QwenBPETokenizer.bytesToUnicode()
    }

    private static func bytesToUnicode() -> [UInt8: Character] {
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) { bs.append(b); cs.append(256 + n); n += 1 }
        var map: [UInt8: Character] = [:]
        for (b, c) in zip(bs, cs) { map[UInt8(b)] = Character(Unicode.Scalar(c)!) }
        return map
    }

    // -- unicode-category helpers (\p{L}, \p{N}) --
    private static func isL(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default: return false
        }
    }
    private static func isN(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
    private static func isSpace(_ c: Unicode.Scalar) -> Bool { c.properties.isWhitespace }

    private static let contractions = ["'s", "'t", "'re", "'ve", "'m", "'ll", "'d"]

    /// Replicates the Qwen2 PRETOKENIZE_REGEX as a hand scanner over unicode scalars.
    private func pretokenize(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        let n = s.count
        var out: [String] = []
        func piece(_ a: Int, _ b: Int) -> String { String(String.UnicodeScalarView(s[a..<b])) }

        var i = 0
        while i < n {
            let c = s[i]
            // alt1: contractions (case-insensitive)
            let remEnd = min(i + 4, n)
            let rem = String(String.UnicodeScalarView(s[i..<remEnd])).lowercased()
            var hit = 0
            for cc in QwenBPETokenizer.contractions where rem.hasPrefix(cc) { hit = cc.count; break }
            if hit > 0 { out.append(piece(i, i + hit)); i += hit; continue }

            // alt2: [^\r\n\p{L}\p{N}]? \p{L}+
            var opt = 0
            if c != "\r" && c != "\n" && !QwenBPETokenizer.isL(c) && !QwenBPETokenizer.isN(c) { opt = 1 }
            if QwenBPETokenizer.isL(c) || (opt == 1 && i + 1 < n && QwenBPETokenizer.isL(s[i + 1])) {
                let k = i + opt
                if k < n && QwenBPETokenizer.isL(s[k]) {
                    var m = k + 1
                    while m < n && QwenBPETokenizer.isL(s[m]) { m += 1 }
                    out.append(piece(i, m)); i = m; continue
                }
            }

            // alt3: single \p{N}
            if QwenBPETokenizer.isN(c) { out.append(piece(i, i + 1)); i += 1; continue }

            // alt4: ' ?[^\s\p{L}\p{N}]+[\r\n]*'
            let sp = (c == " ") ? 1 : 0
            let k = i + sp
            if k < n {
                let d = s[k]
                if !QwenBPETokenizer.isSpace(d) && !QwenBPETokenizer.isL(d) && !QwenBPETokenizer.isN(d) {
                    var m = k + 1
                    while m < n && !QwenBPETokenizer.isSpace(s[m]) && !QwenBPETokenizer.isL(s[m]) && !QwenBPETokenizer.isN(s[m]) { m += 1 }
                    while m < n && (s[m] == "\r" || s[m] == "\n") { m += 1 }
                    out.append(piece(i, m)); i = m; continue
                }
            }

            // alt5/6/7: whitespace runs
            if QwenBPETokenizer.isSpace(c) {
                var r = i
                while r < n && QwenBPETokenizer.isSpace(s[r]) { r += 1 }
                var lastNL = -1
                var p = i
                while p < r { if s[p] == "\r" || s[p] == "\n" { lastNL = p }; p += 1 }
                if lastNL >= 0 { out.append(piece(i, lastNL + 1)); i = lastNL + 1; continue }
                if r < n && r - i > 1 { out.append(piece(i, r - 1)); i = r - 1; continue }
                out.append(piece(i, r)); i = r; continue
            }

            out.append(piece(i, i + 1)); i += 1
        }
        return out
    }

    private func getPairs(_ w: [String]) -> [(String, String)] {
        var res: [(String, String)] = []
        var seen = Set<String>()
        guard w.count > 1 else { return res }
        for idx in 1..<w.count {
            let key = w[idx - 1] + " " + w[idx]
            if !seen.contains(key) { seen.insert(key); res.append((w[idx - 1], w[idx])) }
        }
        return res
    }

    private func bpe(_ token: String) -> [String] {
        if let c = cache[token] { return c }
        var word = token.unicodeScalars.map { String($0) }
        if word.count < 2 { return word }
        while true {
            let pairs = getPairs(word)
            var best: (String, String)? = nil
            var bestRank = Int.max
            for pr in pairs {
                if let rk = bpeRanks[pr.0 + " " + pr.1], rk < bestRank { bestRank = rk; best = pr }
            }
            guard let (first, second) = best else { break }
            var newWord: [String] = []
            var i = 0
            while i < word.count {
                if let j = word[i...].firstIndex(of: first) {
                    newWord.append(contentsOf: word[i..<j])
                    if j < word.count - 1 && word[j + 1] == second {
                        newWord.append(first + second); i = j + 2
                    } else {
                        newWord.append(word[j]); i = j + 1
                    }
                } else {
                    newWord.append(contentsOf: word[i...]); break
                }
            }
            word = newWord
            if word.count == 1 { break }
        }
        cache[token] = word
        return word
    }

    private func splitSpecial(_ text: String) -> [(String, Bool)] {
        var pieces: [(String, Bool)] = [(text, false)]
        for sp in specialSorted {
            var new: [(String, Bool)] = []
            for (chunk, isSp) in pieces {
                if isSp { new.append((chunk, true)); continue }
                let parts = chunk.components(separatedBy: sp)
                for (k, part) in parts.enumerated() {
                    if !part.isEmpty { new.append((part, false)) }
                    if k != parts.count - 1 { new.append((sp, true)) }
                }
            }
            pieces = new
        }
        return pieces
    }

    func encode(_ text: String) -> [Int] {
        var ids: [Int] = []
        for (chunk, isSp) in splitSpecial(text) {
            if isSp { ids.append(specialToId[chunk]!); continue }
            for p in pretokenize(chunk) {
                var byteStr = ""
                for b in Array(p.utf8) { byteStr.append(byteEncoder[b]!) }
                for sub in bpe(byteStr) where encoder[sub] != nil { ids.append(encoder[sub]!) }
            }
        }
        return ids
    }

    func encodeWithTemplate(_ prompt: String) -> [Int] {
        encode(QwenBPETokenizer.promptPrefix + prompt + QwenBPETokenizer.promptSuffix)
    }
}

// MARK: - Qwen2.5-VL text encoder (language stack only)

private final class QwenTextEncoder {
    let w: QWeights
    let nLayers = 28
    let nHeads = 28
    let nKV = 4
    let headDim = 128
    let group = 7            // nHeads / nKV
    let eps: Float = 1e-6
    let theta: Float = 1_000_000
    let scale: Float = 1.0 / 128.0.squareRoot().float

    init(dir: URL) throws {
        w = try QwenLoad.load(
            dir: dir, indexName: "model.safetensors.index.json",
            quantize: true, bits: 8, castTo: .bfloat16,
            skip: { $0.hasPrefix("visual.") || $0 == "lm_head.weight" })
    }

    private func ql(_ x: MLXArray, _ key: String) -> MLXArray {
        // like QWeights.linear but WITHOUT auto-bias (bias handled by callers).
        if let q = w.quant[key] {
            var xx = x
            if xx.dtype != q.scales.dtype { xx = xx.asType(q.scales.dtype) }
            return qmatmul(xx, q)
        }
        return MLX.matmul(x, w.array(key).T)
    }

    private func rope(_ T: Int) -> (MLXArray, MLXArray) {
        let d = headDim
        let e = MLXArray(stride(from: 0, to: d, by: 2).map { Float($0) }) / Float(d)
        let invFreq = MLX.exp(e * (-logf(theta)))    // theta^{-e}
        let t = MLXArray((0..<T).map { Float($0) })
        let freqs = MLX.outer(t, invFreq)                        // [T, d/2]
        let emb = MLX.concatenated([freqs, freqs], axis: -1)     // [T, d]
        return (MLX.cos(emb), MLX.sin(emb))
    }

    private func rotateHalf(_ x: MLXArray) -> MLXArray {
        let pr = MLX.split(x, parts: 2, axis: -1)
        return MLX.concatenated([-pr[1], pr[0]], axis: -1)
    }
    private func applyRope(_ x: MLXArray, _ cos: MLXArray, _ sin: MLXArray) -> MLXArray {
        let T = x.dim(1), d = x.dim(2)
        return x * cos.reshaped(1, T, d) + rotateHalf(x) * sin.reshaped(1, T, d)
    }

    private func rmsF32(_ x: MLXArray, _ weight: MLXArray) -> MLXArray {
        let x32 = x.asType(.float32)
        let v = MLX.mean(x32 * x32, axis: -1, keepDims: true)
        return (x32 * MLX.rsqrt(v + eps)) * weight
    }

    private func attn(_ h: MLXArray, _ i: Int, _ cos: MLXArray, _ sin: MLXArray, _ mask: MLXArray) -> MLXArray {
        let T = h.dim(0)
        let p = "model.layers.\(i).self_attn."
        var q = ql(h, p + "q_proj.weight") + w.array(p + "q_proj.bias")
        var k = ql(h, p + "k_proj.weight") + w.array(p + "k_proj.bias")
        var v = ql(h, p + "v_proj.weight") + w.array(p + "v_proj.bias")
        q = q.reshaped(T, nHeads, headDim).transposed(1, 0, 2)   // [H,T,d]
        k = k.reshaped(T, nKV, headDim).transposed(1, 0, 2)      // [KV,T,d]
        v = v.reshaped(T, nKV, headDim).transposed(1, 0, 2)
        q = applyRope(q, cos, sin)
        k = applyRope(k, cos, sin)
        if group > 1 {
            k = MLX.repeated(k, count: group, axis: 0)
            v = MLX.repeated(v, count: group, axis: 0)
        }
        var scores = MLX.matmul(q, k.transposed(0, 2, 1)) * scale + mask
        scores = MLX.softmax(scores.asType(.float32), axis: -1).asType(q.dtype)
        var o = MLX.matmul(scores, v)                            // [H,T,d]
        o = o.transposed(1, 0, 2).reshaped(T, nHeads * headDim)
        return ql(o, p + "o_proj.weight")
    }

    private func mlp(_ h: MLXArray, _ i: Int) -> MLXArray {
        let p = "model.layers.\(i).mlp."
        let gate = ql(h, p + "gate_proj.weight")
        let up = ql(h, p + "up_proj.weight")
        return ql(silu(gate) * up, p + "down_proj.weight")
    }

    /// ids -> hidden states [1, T, 3584].
    private func forward(_ ids: [Int]) -> MLXArray {
        let T = ids.count
        let idx = MLXArray(ids.map { Int32($0) })
        var x = w.array("model.embed_tokens.weight").take(idx, axis: 0)   // [T,D]
        let (cos, sin) = rope(T)
        let mask = MLX.triu(MLXArray.full([T, T], values: MLXArray(Float(-1e9))), k: 1)
        for i in 0..<nLayers {
            let hn = rmsF32(x, w.array("model.layers.\(i).input_layernorm.weight")).asType(x.dtype)
            x = x + attn(hn, i, cos, sin, mask)
            let hn2 = rmsF32(x, w.array("model.layers.\(i).post_attention_layernorm.weight")).asType(x.dtype)
            x = x + mlp(hn2, i)
            if (i & 3) == 3 { eval(x) }   // bound the Metal command buffer / graph
        }
        x = rmsF32(x, w.array("model.norm.weight"))
        return x.reshaped(1, T, x.dim(-1))
    }

    /// Encode a prompt through the T2I template and drop the 34-token prefix.
    func encode(_ prompt: String, _ tok: QwenBPETokenizer) -> MLXArray {
        let ids = tok.encodeWithTemplate(prompt)
        let hidden = forward(ids)                                // [1,T,D]
        let drop = QwenBPETokenizer.templateDropIdx
        let kept = MLX.split(hidden, indices: [drop], axis: 1)   // [prefix, rest]
        let ctx = kept[1]
        eval(ctx)
        return ctx
    }
}

// MARK: - QwenImageTransformer2DModel (60 double-stream MMDiT blocks)

private final class QwenImageTransformer {
    let w: QWeights
    let heads = 24
    let headDim = 128
    let numLayers = 60
    let axesRope = [16, 56, 56]
    let ropeTheta: Float = 10000
    let scale: Float = 1.0 / 128.0.squareRoot().float
    let dtype: DType = .bfloat16

    init(dir: URL) throws {
        w = try QwenLoad.load(
            dir: dir, indexName: "diffusion_pytorch_model.safetensors.index.json",
            quantize: true, bits: 4, castTo: nil)
    }

    // ---- RoPE (QwenEmbedRope, scale_rope=True) ----

    private func ropeAxisAngles(_ index: MLXArray, _ dim: Int, _ theta: Float) -> MLXArray {
        let e = MLXArray(stride(from: 0, to: dim, by: 2).map { Float($0) }) / Float(dim)
        let inv = MLX.exp(e * (-logf(theta)))         // [dim/2] = theta^{-e}
        return index.reshaped(-1, 1) * inv.reshaped(1, -1)       // [N, dim/2]
    }

    /// Returns (imgCos, imgSin, txtCos, txtSin) as the reference compute_rope.
    private func computeRope(frame: Int, height: Int, width: Int, txtLen: Int, n: Int = 4096)
        -> (MLXArray, MLXArray, MLXArray, MLXArray) {
        let posIndex = MLXArray((0..<n).map { Float($0) })
        let negIndex = MLXArray((0..<n).map { Float($0 - n) })   // [-n .. -1]
        let posAng = axesRope.map { ropeAxisAngles(posIndex, $0, ropeTheta) }
        let negAng = axesRope.map { ropeAxisAngles(negIndex, $0, ropeTheta) }

        let hLo = height - height / 2
        let wLo = width - width / 2
        var aFrame = posAng[0][0..<frame]                                            // [frame, 8]
        var aH = MLX.concatenated([negAng[1][(n - hLo)..<n], posAng[1][0..<(height / 2)]], axis: 0) // [height,28]
        var aW = MLX.concatenated([negAng[2][(n - wLo)..<n], posAng[2][0..<(width / 2)]], axis: 0)  // [width,28]

        aFrame = MLX.broadcast(aFrame.reshaped(frame, 1, 1, -1), to: [frame, height, width, aFrame.dim(-1)])
        aH = MLX.broadcast(aH.reshaped(1, height, 1, -1), to: [frame, height, width, aH.dim(-1)])
        aW = MLX.broadcast(aW.reshaped(1, 1, width, -1), to: [frame, height, width, aW.dim(-1)])
        let imgAng = MLX.concatenated([aFrame, aH, aW], axis: -1).reshaped(frame * height * width, -1)

        let maxVid = max(height / 2, width / 2)
        let fullPos = MLX.concatenated([posAng[0], posAng[1], posAng[2]], axis: -1)  // [n, 64]
        let txtAng = fullPos[maxVid..<(maxVid + txtLen)]

        return (MLX.cos(imgAng), MLX.sin(imgAng), MLX.cos(txtAng), MLX.sin(txtAng))
    }

    /// x: [B,H,S,D]; cos/sin: [S,D/2] (interleaved-pair convention).
    private func applyRope(_ x: MLXArray, _ cos: MLXArray, _ sin: MLXArray) -> MLXArray {
        let (B, H, S, D) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let xp = x.reshaped(B, H, S, D / 2, 2)
        let pair = MLX.split(xp, parts: 2, axis: -1)
        let x0 = pair[0].reshaped(B, H, S, D / 2)
        let x1 = pair[1].reshaped(B, H, S, D / 2)
        let c = cos.reshaped(1, 1, S, D / 2)
        let s = sin.reshaped(1, 1, S, D / 2)
        let o0 = x0 * c - x1 * s
        let o1 = x0 * s + x1 * c
        return MLX.stacked([o0, o1], axis: -1).reshaped(B, H, S, D)
    }

    private func timestepEmbedding(_ t: MLXArray, dim: Int = 256) -> MLXArray {
        let half = dim / 2
        let exponent = (-logf(10000.0) * MLXArray((0..<half).map { Float($0) })) / Float(half)
        let freq = MLX.exp(exponent)
        let args = t.reshaped(-1, 1) * freq.reshaped(1, -1)
        return MLX.concatenated([MLX.cos(args), MLX.sin(args)], axis: -1)   // cos first
    }

    // ---- one double-stream block ----

    private func attention(_ prefix: String, _ img: MLXArray, _ txt: MLXArray,
                           _ rope: (MLXArray, MLXArray, MLXArray, MLXArray)) -> (MLXArray, MLXArray) {
        let B = img.dim(0), Si = img.dim(1), St = txt.dim(1)
        func sh(_ t: MLXArray) -> MLXArray {
            t.reshaped(B, t.dim(1), heads, headDim).transposed(0, 2, 1, 3)   // [B,H,S,D]
        }
        var imgQ = sh(w.linear(prefix + "attn.to_q", img))
        var imgK = sh(w.linear(prefix + "attn.to_k", img))
        let imgV = sh(w.linear(prefix + "attn.to_v", img))
        var txtQ = sh(w.linear(prefix + "attn.add_q_proj", txt))
        var txtK = sh(w.linear(prefix + "attn.add_k_proj", txt))
        let txtV = sh(w.linear(prefix + "attn.add_v_proj", txt))

        imgQ = rmsNorm(imgQ, w.array(prefix + "attn.norm_q.weight"))
        imgK = rmsNorm(imgK, w.array(prefix + "attn.norm_k.weight"))
        txtQ = rmsNorm(txtQ, w.array(prefix + "attn.norm_added_q.weight"))
        txtK = rmsNorm(txtK, w.array(prefix + "attn.norm_added_k.weight"))

        let (imgCos, imgSin, txtCos, txtSin) = rope
        imgQ = applyRope(imgQ, imgCos, imgSin)
        imgK = applyRope(imgK, imgCos, imgSin)
        txtQ = applyRope(txtQ, txtCos, txtSin)
        txtK = applyRope(txtK, txtCos, txtSin)

        // joint: text first, then image
        let q = MLX.concatenated([txtQ, imgQ], axis: 2)
        let k = MLX.concatenated([txtK, imgK], axis: 2)
        let v = MLX.concatenated([txtV, imgV], axis: 2)

        var out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: nil)
        out = out.transposed(0, 2, 1, 3).reshaped(B, St + Si, heads * headDim)

        let parts = MLX.split(out, indices: [St], axis: 1)       // [txt, img]
        let imgOut = w.linear(prefix + "attn.to_out.0", parts[1])
        let txtOut = w.linear(prefix + "attn.to_add_out", parts[0])
        return (imgOut, txtOut)
    }

    /// mod: [B, 3*dim] -> (modulated x, gate [B,1,dim]).
    private func modulate(_ x: MLXArray, _ mod: MLXArray) -> (MLXArray, MLXArray) {
        let p = MLX.split(mod, parts: 3, axis: -1)               // shift, scale, gate
        let B = mod.dim(0)
        let shift = p[0].reshaped(B, 1, -1)
        let scaleM = p[1].reshaped(B, 1, -1)
        let gate = p[2].reshaped(B, 1, -1)
        return (x * (1 + scaleM) + shift, gate)
    }

    private func block(_ i: Int, _ img0: MLXArray, _ txt0: MLXArray, _ temb: MLXArray,
                       _ rope: (MLXArray, MLXArray, MLXArray, MLXArray)) -> (MLXArray, MLXArray) {
        var img = img0, txt = txt0
        let p = "transformer_blocks.\(i)."

        let imgMod = MLX.split(w.linear(p + "img_mod.1", silu(temb)), parts: 2, axis: -1)  // [6d]->2x[3d]
        let txtMod = MLX.split(w.linear(p + "txt_mod.1", silu(temb)), parts: 2, axis: -1)

        let (imgM, imgGate1) = modulate(layerNormNA(img), imgMod[0])
        let (txtM, txtGate1) = modulate(layerNormNA(txt), txtMod[0])

        let (imgAttn, txtAttn) = attention(p, imgM, txtM, rope)
        img = img + imgGate1 * imgAttn
        txt = txt + txtGate1 * txtAttn

        let (imgM2, imgGate2) = modulate(layerNormNA(img), imgMod[1])
        let imgH = w.linear(p + "img_mlp.net.2", geluTanh(w.linear(p + "img_mlp.net.0.proj", imgM2)))
        img = img + imgGate2 * imgH

        let (txtM2, txtGate2) = modulate(layerNormNA(txt), txtMod[1])
        let txtH = w.linear(p + "txt_mlp.net.2", geluTanh(w.linear(p + "txt_mlp.net.0.proj", txtM2)))
        txt = txt + txtGate2 * txtH

        return (img, txt)
    }

    /// hidden: packed latent tokens [1,S,64]; ctx: [1,T,3584]; timestep: [1].
    /// returns velocity [1,S,64].
    func callAsFunction(_ hidden: MLXArray, frame: Int, gh: Int, gw: Int,
                        _ ctx: MLXArray, txtLen: Int, timestep: MLXArray) -> MLXArray {
        let hs = hidden.asType(dtype)
        let ehs = ctx.asType(dtype)

        var img = w.linear("img_in", hs)                         // [1,S,3072]
        var txt = rmsNorm(ehs, w.array("txt_norm.weight"))
        txt = w.linear("txt_in", txt)                            // [1,T,3072]

        let tProj = timestepEmbedding(timestep, dim: 256).asType(dtype)
        var temb = w.linear("time_text_embed.timestep_embedder.linear_1", tProj)
        temb = w.linear("time_text_embed.timestep_embedder.linear_2", silu(temb))   // [1,3072]

        var rope = computeRope(frame: frame, height: gh, width: gw, txtLen: txtLen)
        rope = (rope.0.asType(dtype), rope.1.asType(dtype), rope.2.asType(dtype), rope.3.asType(dtype))

        for i in 0..<numLayers {
            (img, txt) = block(i, img, txt, temb, rope)
            if (i & 7) == 7 { eval(img); eval(txt) }             // bound the graph
        }

        let mod = MLX.split(w.linear("norm_out.linear", silu(temb)), parts: 2, axis: -1)  // scale, shift
        let B = img.dim(0)
        let scaleM = mod[0].reshaped(B, 1, -1)
        let shift = mod[1].reshaped(B, 1, -1)
        img = layerNormNA(img) * (1 + scaleM) + shift
        return w.linear("proj_out", img)                         // [1,S,64]
    }
}

// MARK: - flow-matching sampler (2x2 pack, dynamic shift, true-CFG)

private enum QwenSampler {
    // scheduler/scheduler_config.json
    static let baseImageSeqLen: Float = 256
    static let maxImageSeqLen: Float = 8192
    static let baseShift: Float = 0.5
    static let maxShift: Float = 0.9
    static let shiftTerminal: Float = 0.02

    static func packLatents(_ latent: MLXArray) -> MLXArray {
        let (b, c, h, w) = (latent.dim(0), latent.dim(1), latent.dim(2), latent.dim(3))
        var x = latent.reshaped(b, c, h / 2, 2, w / 2, 2)
        x = x.transposed(0, 2, 4, 1, 3, 5)
        return x.reshaped(b, (h / 2) * (w / 2), c * 4)
    }
    static func unpackLatents(_ tokens: MLXArray, _ gh: Int, _ gw: Int) -> MLXArray {
        let (b, cc) = (tokens.dim(0), tokens.dim(2))
        let c = cc / 4
        var x = tokens.reshaped(b, gh, gw, c, 2, 2)
        x = x.transposed(0, 3, 1, 4, 2, 5)
        return x.reshaped(b, c, gh * 2, gw * 2)
    }

    static func calculateShift(_ seqLen: Float) -> Float {
        let m = (maxShift - baseShift) / (maxImageSeqLen - baseImageSeqLen)
        let b = baseShift - m * baseImageSeqLen
        return seqLen * m + b
    }

    static func makeSigmas(_ numSteps: Int, seqLen: Int) -> [Float] {
        var sigmas: [Float]
        if numSteps > 1 {
            sigmas = (0..<numSteps).map { 1.0 - Float($0) * (1.0 - 1.0 / Float(numSteps)) / Float(numSteps - 1) }
        } else {
            sigmas = [1.0]
        }
        let mu = calculateShift(Float(seqLen))
        let em = expf(mu)
        sigmas = sigmas.map { em / (em + (1.0 / $0 - 1.0)) }     // exponential time shift
        let oneMinus = sigmas.map { 1.0 - $0 }
        let scale = oneMinus.last! / (1.0 - shiftTerminal)
        sigmas = oneMinus.map { 1.0 - ($0 / scale) }
        sigmas.append(0.0)
        return sigmas
    }
}

// MARK: - AutoencoderKLQwenImage decoder (single-frame T=1 reduction)

private final class QwenVAEDecoder {
    let w: QWeights
    let dims: [Int]                     // [384,384,384,192,96]
    let nBlocks = 4
    let nRes = 3                        // num_res_blocks + 1
    let latentsMean: MLXArray
    let latentsStd: MLXArray

    init(dir: URL) throws {
        // config.json (latents_mean/std)
        let cfg = (try? JSONSerialization.jsonObject(
            with: Data(contentsOf: dir.appendingPathComponent("config.json"))) as? [String: Any]) ?? [:]
        let baseDim = (cfg["base_dim"] as? Int) ?? 96
        let dimMult = (cfg["dim_mult"] as? [Int]) ?? [1, 2, 4, 4]
        let mults = Array(dimMult.reversed())                   // [4,4,2,1]
        self.dims = [baseDim * mults[0]] + mults.map { baseDim * $0 }
        let mean = (cfg["latents_mean"] as? [Double])?.map { Float($0) } ?? []
        let std = (cfg["latents_std"] as? [Double])?.map { Float($0) } ?? []
        self.latentsMean = MLXArray(mean)
        self.latentsStd = MLXArray(std)

        // Load decoder weights, applying the pytorch->mlx conv conversion with the
        // exact single-frame causal-conv reduction (keep last temporal tap).
        w = try QwenLoad.load(
            dir: dir, indexName: "diffusion_pytorch_model.safetensors.index.json",
            quantize: false, bits: 8, castTo: .float32,
            skip: { $0.hasPrefix("encoder.") || $0.hasPrefix("quant_conv.") || $0.contains("time_conv") },
            convert: { key, a in QwenVAEDecoder.convert(key, a.asType(.float32)) })
    }

    private static func convert(_ key: String, _ a0: MLXArray) -> MLXArray {
        if key.hasSuffix("gamma") || key.hasSuffix("bias") { return a0.reshaped(-1) }
        var a = a0
        if a.ndim == 5 {                                        // [out,in,kt,kh,kw] causal conv3d
            let kt = a.dim(2)
            a = a.take(MLXArray(Int32(kt - 1)), axis: 2)        // keep last temporal tap
        }
        // now [out,in,kh,kw]
        if a.dim(2) == 1 && a.dim(3) == 1 {
            return a.reshaped(a.dim(0), a.dim(1))               // 1x1 conv -> linear [out,in]
        }
        return a.transposed(0, 2, 3, 1)                         // spatial conv -> mlx [out,kh,kw,in]
    }

    private func blockDims(_ i: Int) -> (Int, Int) {
        let inDim = i > 0 ? dims[i] / 2 : dims[i]
        return (inDim, dims[i + 1])
    }

    private func rmsC(_ x: MLXArray, _ gamma: MLXArray, eps: Float = 1e-12) -> MLXArray {
        let x32 = x.asType(.float32)
        let n = x32 * MLX.rsqrt(MLX.mean(x32 * x32, axis: -1, keepDims: true) + eps)
        return n * gamma
    }

    private func upsample2x(_ x: MLXArray) -> MLXArray {
        let (N, H, W, C) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let y = MLX.broadcast(x.reshaped(N, H, 1, W, 1, C), to: [N, H, 2, W, 2, C])
        return y.reshaped(N, H * 2, W * 2, C)
    }

    private func conv(_ x: MLXArray, _ key: String, pad: Int) -> MLXArray {
        MLX.conv2d(x, w.array(key + ".weight"), stride: 1, padding: IntOrPair(pad)) + w.array(key + ".bias")
    }
    private func lin(_ x: MLXArray, _ key: String) -> MLXArray {
        MLX.matmul(x, w.array(key + ".weight").T) + w.array(key + ".bias")
    }

    private func resnet(_ x: MLXArray, _ prefix: String, hasShortcut: Bool) -> MLXArray {
        var h = rmsC(x, w.array(prefix + ".norm1.gamma")); h = silu(h)
        h = conv(h, prefix + ".conv1", pad: 1)
        h = rmsC(h, w.array(prefix + ".norm2.gamma")); h = silu(h)
        h = conv(h, prefix + ".conv2", pad: 1)
        let res = hasShortcut ? lin(x, prefix + ".conv_shortcut") : x
        return res + h
    }

    private func attention(_ x: MLXArray, _ prefix: String) -> MLXArray {
        let (N, H, W, C) = (x.dim(0), x.dim(1), x.dim(2), x.dim(3))
        let h = rmsC(x, w.array(prefix + ".norm.gamma"))
        let qkv = lin(h, prefix + ".to_qkv").reshaped(N, H * W, 3 * C)
        let q = qkv[.ellipsis, 0..<C]
        let k = qkv[.ellipsis, C..<(2 * C)]
        let v = qkv[.ellipsis, (2 * C)..<(3 * C)]
        let s = powf(Float(C), -0.5)
        var scores = MLX.matmul(q, k.transposed(0, 2, 1)) * s
        scores = MLX.softmax(scores.asType(.float32), axis: -1).asType(q.dtype)
        var o = MLX.matmul(scores, v).reshaped(N, H, W, C)
        o = lin(o, prefix + ".proj")
        return x + o
    }

    /// latent [1,16,H,W] -> image [1,3,H*8,W*8] in ~[-1,1].
    func decode(_ latent: MLXArray) -> MLXArray {
        var x = latent.asType(.float32).transposed(0, 2, 3, 1)  // NCHW -> NHWC
        x = x * latentsStd + latentsMean
        x = lin(x, "post_quant_conv")
        x = conv(x, "decoder.conv_in", pad: 1)

        x = resnet(x, "decoder.mid_block.resnets.0", hasShortcut: false)
        x = attention(x, "decoder.mid_block.attentions.0")
        x = resnet(x, "decoder.mid_block.resnets.1", hasShortcut: false)

        for i in 0..<nBlocks {
            let (inDim, outDim) = blockDims(i)
            for r in 0..<nRes {
                let hasSC = (r == 0 && inDim != outDim)
                x = resnet(x, "decoder.up_blocks.\(i).resnets.\(r)", hasShortcut: hasSC)
            }
            if i < nBlocks - 1 {
                x = upsample2x(x)
                x = conv(x, "decoder.up_blocks.\(i).upsamplers.0.resample.1", pad: 1)
            }
            eval(x)
        }

        x = rmsC(x, w.array("decoder.norm_out.gamma")); x = silu(x)
        x = conv(x, "decoder.conv_out", pad: 1)
        return x.transposed(0, 3, 1, 2)                         // -> [1,3,H*8,W*8]
    }
}

// MARK: - Pipeline

final class QwenImagePipeline: DiffusionPipeline {
    let arch: ImageArch
    private let tokenizer: QwenBPETokenizer
    private let text: QwenTextEncoder
    private let transformer: QwenImageTransformer
    private let vae: QwenVAEDecoder

    init(arch: ImageArch, dir: URL) throws {
        self.arch = arch
        tokenizer = try QwenBPETokenizer(dir: dir.appendingPathComponent("tokenizer"))
        text = try QwenTextEncoder(dir: dir.appendingPathComponent("text_encoder"))
        transformer = try QwenImageTransformer(dir: dir.appendingPathComponent("transformer"))
        vae = try QwenVAEDecoder(dir: dir.appendingPathComponent("vae"))
    }

    func generate(prompt: String, params: ImageGenParams,
                  onStep: @escaping @Sendable (Int, Int) -> Void) throws -> MLXArray {
        // ---- text: positive + negative (true-CFG) ----
        let ctxPos = text.encode(prompt, tokenizer)                    // [1,Tpos,3584]
        let ctxNeg = text.encode(params.negative, tokenizer)           // [1,Tneg,3584]
        let tPos = ctxPos.dim(1), tNeg = ctxNeg.dim(1)

        // ---- initial packed noise + rope grid ----
        let size = params.size
        let lh = size / 8, lw = size / 8
        let key = MLXRandom.key(params.seed)
        let noise = MLXRandom.normal([1, 16, lh, lw], key: key)        // [1,16,lh,lw]
        var img = QwenSampler.packLatents(noise)                       // [1,S,64]
        let (gh, gw) = (lh / 2, lw / 2)
        let seqLen = img.dim(1)
        eval(img)

        // ---- true-CFG flow-matching denoise ----
        let steps = max(1, params.steps)
        let cfg = params.cfg
        let sigmas = QwenSampler.makeSigmas(steps, seqLen: seqLen)
        for i in 0..<steps {
            let s = sigmas[i], sNext = sigmas[i + 1]
            let t = MLXArray([s * 1000.0])
            let vPos = transformer(img, frame: 1, gh: gh, gw: gw, ctxPos, txtLen: tPos, timestep: t)
            let vNeg = transformer(img, frame: 1, gh: gh, gw: gw, ctxNeg, txtLen: tNeg, timestep: t)
            let v = vNeg + cfg * (vPos - vNeg)
            img = img + (sNext - s) * v
            eval(img)
            onStep(i + 1, steps)
        }

        // ---- unpack -> VAE decode -> [H,W,3] 0...255 ----
        let latent = QwenSampler.unpackLatents(img, gh, gw)            // [1,16,lh,lw]
        var px = vae.decode(latent)                                   // [1,3,H,W] ~[-1,1]
        px = px[0].transposed(1, 2, 0)                               // [H,W,3]
        px = MLX.clip((px + 1.0) * 0.5 * 255.0, min: 0, max: 255)
        eval(px)
        return px
    }
}

private extension Double {
    var float: Float { Float(self) }
}

// MARK: - Integrator wiring
//
// Register this pipeline in ImageGenRuntime.makePipeline(_:) by adding this case
// to the `switch spec.arch` (alongside the existing `.sdTurbo` case):
//
//     case .qwenImage: return try QwenImagePipeline(arch: spec.arch, dir: dir)
