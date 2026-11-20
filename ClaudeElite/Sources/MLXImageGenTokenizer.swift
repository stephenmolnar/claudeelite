import Foundation

// MARK: - CLIP BPE tokenizer (native Swift, from vocab.json + merges.txt).
// Matches the OpenAI/CLIP tokenizer diffusers uses: byte-level BPE, lowercase,
// <|startoftext|>=49406 / <|endoftext|>=49407, padded to 77 with EOS.

final class CLIPBPETokenizer {
    private let encoder: [String: Int]
    private let bpeRanks: [String: Int]
    private let byteToUnicode: [UInt8: String]
    private let bos = 49406, eos = 49407, maxLen = 77
    private let pattern = try! NSRegularExpression(
        pattern: "<\\|startoftext\\|>|<\\|endoftext\\|>|'s|'t|'re|'ve|'m|'ll|'d|[\\p{L}]+|[\\p{N}]|[^\\s\\p{L}\\p{N}]+",
        options: [.caseInsensitive])

    init(vocab: URL, merges: URL) throws {
        encoder = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: vocab))
        let mergeLines = (try String(contentsOf: merges, encoding: .utf8))
            .split(separator: "\n").map(String.init)
        var ranks: [String: Int] = [:]
        var rank = 0
        for line in mergeLines {
            if line.hasPrefix("#") || line.isEmpty { continue }
            ranks[line] = rank; rank += 1
        }
        bpeRanks = ranks
        byteToUnicode = CLIPBPETokenizer.makeByteToUnicode()
    }

    private static func makeByteToUnicode() -> [UInt8: String] {
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0...255 where !bs.contains(b) {
            bs.append(b); cs.append(256 + n); n += 1
        }
        var map: [UInt8: String] = [:]
        for (b, c) in zip(bs, cs) { map[UInt8(b)] = String(UnicodeScalar(c)!) }
        return map
    }

    private func bpe(_ token: String) -> [String] {
        var word = token.map { String($0) }
        if word.isEmpty { return [] }
        // mark end-of-word on the last symbol
        word[word.count - 1] = word[word.count - 1] + "</w>"
        while word.count > 1 {
            var best: (rank: Int, i: Int)? = nil
            for i in 0 ..< word.count - 1 {
                if let r = bpeRanks[word[i] + " " + word[i + 1]] {
                    if best == nil || r < best!.rank { best = (r, i) }
                }
            }
            guard let b = best else { break }
            word.replaceSubrange(b.i ... b.i + 1, with: [word[b.i] + word[b.i + 1]])
        }
        return word
    }

    func encode(_ text: String) -> [Int] {
        let clean = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var ids = [bos]
        let ns = clean as NSString
        for m in pattern.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
            let piece = ns.substring(with: m.range)
            let unicoded = Array(piece.utf8).compactMap { byteToUnicode[$0] }.joined()
            for sym in bpe(unicoded) {
                if let id = encoder[sym] { ids.append(id) }
            }
        }
        ids.append(eos)
        if ids.count > maxLen { ids = Array(ids[0 ..< maxLen]); ids[maxLen - 1] = eos }
        while ids.count < maxLen { ids.append(eos) }   // CLIP pads with EOS
        return ids
    }
}
