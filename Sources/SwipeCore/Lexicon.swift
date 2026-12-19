import Foundation

public struct LexEntry: Sendable {
    public let word: String
    /// Key indices the swipe passes through; consecutive repeats collapsed
    /// ("класс" -> к л а с).
    public let keys: [UInt8]
    public let logFreq: Float
}

/// Word list plus the indexes the decoder and prefix completion need.
/// Templates are computed on the fly rather than stored: 100k words × 64
/// points would cost ~50 MB, far over a keyboard extension's memory budget.
public final class Lexicon: @unchecked Sendable {
    public let layout: KeyboardLayout
    public let entries: [LexEntry]
    /// (firstKey, lastKey) -> entry indices, for start/end candidate filtering.
    private let byEnds: [Int: [Int32]]
    /// Entry indices sorted by word, for prefix lookup.
    private let sorted: [Int32]

    public init(words: [(String, Int)], layout: KeyboardLayout) {
        self.layout = layout
        var entries: [LexEntry] = []
        entries.reserveCapacity(words.count)
        let total = Float(words.reduce(0) { $0 + $1.1 })
        for (w, count) in words {
            var keys: [UInt8] = []
            var ok = true
            for c in w {
                guard let k = layout.keyIndex(for: c) else { ok = false; break }
                if keys.last != UInt8(k) { keys.append(UInt8(k)) }
            }
            if !ok { continue }
            entries.append(LexEntry(word: w, keys: keys, logFreq: log(Float(max(count, 1)) / total)))
        }

        var byEnds: [Int: [Int32]] = [:]
        for (i, e) in entries.enumerated() where e.keys.count >= 2 {
            byEnds[Int(e.keys.first!) << 8 | Int(e.keys.last!), default: []].append(Int32(i))
        }
        self.entries = entries
        self.byEnds = byEnds
        self.sorted = entries.indices.map(Int32.init).sorted { entries[Int($0)].word < entries[Int($1)].word }
    }

    /// Loads "word<TAB>count" lines.
    public convenience init(contentsOf url: URL, layout: KeyboardLayout = .russian, limit: Int? = nil) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var words: [(String, Int)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            guard parts.count == 2, let c = Int(parts[1]) else { continue }
            words.append((String(parts[0]), c))
            if let limit, words.count >= limit { break }
        }
        self.init(words: words, layout: layout)
    }

    /// The bundled top-30k word list of a language.
    public static func bundled(_ language: Language, limit: Int? = nil) throws -> Lexicon {
        guard let url = Bundle.module.url(forResource: "\(language.id)_words", withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Lexicon(contentsOf: url, layout: language.letterLayout, limit: limit)
    }

    public static func bundledRussian(limit: Int? = nil) throws -> Lexicon { try bundled(.russian, limit: limit) }

    public func candidates(firstKey: Int, lastKey: Int) -> [Int32] {
        byEnds[firstKey << 8 | lastKey] ?? []
    }

    /// Most frequent words starting with `prefix` (entries are frequency-ordered,
    /// so the smallest index wins).
    public func completions(prefix: String, limit: Int) -> [String] {
        guard !prefix.isEmpty else { return [] }
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if entries[Int(sorted[mid])].word < prefix { lo = mid + 1 } else { hi = mid }
        }
        var hits: [Int32] = []
        var i = lo
        while i < sorted.count, entries[Int(sorted[i])].word.hasPrefix(prefix) {
            hits.append(sorted[i]); i += 1
        }
        return hits.sorted().prefix(limit).map { entries[Int($0)].word }
    }

    public func contains(_ word: String) -> Bool {
        var lo = 0, hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let w = entries[Int(sorted[mid])].word
            if w == word { return true }
            if w < word { lo = mid + 1 } else { hi = mid }
        }
        return false
    }
}
