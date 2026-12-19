import Foundation

/// Byte-pair-encoding tokenizer matching the one scripts/lm/prepare.py trains
/// (HF tokenizers BPE with a Metaspace pre-tokenizer: every word gets a "▁" prefix).
public final class BPETokenizer {
    public let vocab: [String: Int32]
    public let tokens: [String]
    public let bos: Int32
    public let unk: Int32
    private let ranks: [String: Int]          // "a b" -> merge priority
    private var cache: [String: [Int32]] = [:]
    private let lock = NSLock()

    public init(vocabURL: URL, mergesURL: URL) throws {
        let tokens = try String(contentsOf: vocabURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var vocab: [String: Int32] = [:]
        for (i, t) in tokens.enumerated() where !t.isEmpty { vocab[t] = Int32(i) }
        var ranks: [String: Int] = [:]
        for (i, line) in try String(contentsOf: mergesURL, encoding: .utf8).split(separator: "\n").enumerated() {
            ranks[String(line)] = i
        }
        guard let bos = vocab["<s>"], let unk = vocab["<unk>"] else { throw CocoaError(.fileReadCorruptFile) }
        self.tokens = tokens
        self.vocab = vocab
        self.ranks = ranks
        self.bos = bos
        self.unk = unk
    }

    /// Must match common.normalize in scripts/lm: lowercase, ё->е, keep
    /// letters/digits/basic punctuation, collapse spaces.
    public static func normalize(_ text: String) -> String {
        var out = ""
        var lastSpace = true
        for ch in text.lowercased() {
            let c: Character = ch == "ё" ? "е" : ch
            let keep = ("а"..."я").contains(c) || ("a"..."z").contains(c) || ("0"..."9").contains(c) || ".,!?'-".contains(c)
            if keep {
                out.append(c)
                lastSpace = false
            } else if !lastSpace {
                out.append(" ")
                lastSpace = true
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    public func encode(_ text: String) -> [Int32] {
        Self.normalize(text).split(separator: " ").flatMap { encodeWord(String($0)) }
    }

    /// Tokens of one normalized word, including its leading "▁".
    public func encodeWord(_ word: String) -> [Int32] {
        lock.lock()
        if let hit = cache[word] { lock.unlock(); return hit }
        lock.unlock()

        var symbols = ["▁"] + word.map(String.init)
        while symbols.count > 1 {
            var best: (rank: Int, index: Int)?
            for i in 0..<(symbols.count - 1) {
                if let r = ranks[symbols[i] + " " + symbols[i + 1]], r < best?.rank ?? .max { best = (r, i) }
            }
            guard let b = best else { break }
            let a = symbols[b.index], c = symbols[b.index + 1]
            var merged: [String] = []
            var i = 0
            while i < symbols.count {
                if i < symbols.count - 1 && symbols[i] == a && symbols[i + 1] == c {
                    merged.append(a + c)
                    i += 2
                } else {
                    merged.append(symbols[i])
                    i += 1
                }
            }
            symbols = merged
        }
        let ids = symbols.map { vocab[$0] ?? unk }

        lock.lock()
        if cache.count > 20_000 { cache.removeAll() }
        cache[word] = ids
        lock.unlock()
        return ids
    }
}
