import Foundation

/// Word bigram model of the phrase mode, built by scripts/build_bigrams.py:
/// -ln P(word | previous word) for frequent pairs, memory-mapped.
/// Interpolated with the unigram frequency, so unseen pairs still score:
///   P(w | prev) = λ·P_bigram(w | prev) + (1-λ)·P_unigram(w).
public final class BigramModel: @unchecked Sendable {
    public var lambda: Float = 0.6
    /// Context of a word that starts a clause.
    public static let start = hash("<s>")

    private let file: MappedFile
    private let keys: UnsafePointer<UInt64>
    private let costs: UnsafePointer<UInt8>
    private let count: Int

    public init(url: URL) throws {
        file = try MappedFile(url: url)
        try file.checkMagic("BIGR")
        count = Int(file.u32(at: 4))
        guard file.size >= 8 + count * 9 else { throw CocoaError(.fileReadCorruptFile) }
        keys = (file.base + 8).assumingMemoryBound(to: UInt64.self)
        costs = (file.base + 8 + count * 8).assumingMemoryBound(to: UInt8.self)
    }

    /// The bundled model of a language, nil if there is none.
    public static func bundled(_ language: Language) -> BigramModel? {
        guard let dir = Language.resourceDirectory else { return nil }
        return try? BigramModel(url: dir.appendingPathComponent("\(language.id)_bigram.bin"))
    }

    /// Word hash used as bigram context (lowercased, ё -> е, like the corpus).
    public static func hash(_ word: String) -> UInt64 {
        MorphModel.fnv1a(word.lowercased().replacingOccurrences(of: "ё", with: "е"))
    }

    /// -ln P(word | prev), given the word's unigram cost (-ln P(word)).
    public func cost(prev: UInt64, word: UInt64, unigramCost: Float) -> Float {
        let pu = (1 - lambda) * expf(-unigramCost)
        let key = (prev &* 0x9E3779B97F4A7C15) ^ word
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keys[mid] < key { lo = mid + 1 } else { hi = mid }
        }
        guard lo < count, keys[lo] == key else { return -logf(pu) }
        return -logf(lambda * expf(-Float(costs[lo]) / 8) + pu)
    }
}

public struct PhraseWord: Sendable {
    public var text: String
    public var isKnown: Bool
    /// Language cost of the word in its place (bigram), or char model + OOV penalty.
    public var cost: Float
    /// Trajectory indices of the first and last letter: words of different
    /// hypotheses with the same span are alternatives for one slot.
    public var start: Int32
    public var end: Int32
}

public struct PhraseHypothesis: Sendable {
    public var words: [PhraseWord]
    /// Geometric cost, on BeamDecoder's scale.
    public var geo: Float
    /// geo + language costs; lower is better.
    public var total: Float
    public var text: String { words.map(\.text).joined(separator: " ") }
}

/// Experimental: one continuous swipe for several words, finger not lifted
/// between them. BeamDecoder with one extra transition: a hypothesis that
/// has just spelled a complete word may close it (paying the word's language
/// cost, by the bigram model when there is one) and start the next word from
/// the dictionary root further along the same trajectory. The motion between
/// words is scored like the motion between letters.
public final class PhraseDecoder: @unchecked Sendable {
    public struct Params: Sendable {
        public var spacing: Float = 0.25
        public var passRadius: Float = 1.0
        public var sigmaPass: Float = 0.45
        public var sigmaStraight: Float = 0.45
        public var charWeight: Float = 1.0
        public var wordWeight: Float = 1.0
        public var unknownWordCost: Float = 18
        public var oovPenalty: Float = 8
        public var repeatCost: Float = 1.5
        public var beamKnown = 300
        public var beamFree = 150
        /// Word-boundary states kept per trajectory point. They all have the
        /// same future (up to the bigram context), so a few pasts are enough.
        public var beamBoundary = 24
        public var maxSegmentCost: Float = 25
        public var maxEndCost: Float = 12
        public var maxLetters = 30
        /// Extra cost per word boundary (> 0 prefers fewer, longer words).
        public var splitPenalty: Float = 0
        public var nbest = 40
        /// Longest trajectory handled, in resampled points (key widths / spacing).
        public var maxPoints = 1600
        public init() {}
    }

    public let model: MorphModel
    public let layout: KeyboardLayout
    public let bigram: BigramModel?
    public var params: Params
    let keyOfCode: [Int]
    let centers: [Pt]
    let space: Int
    let oneLetterWords: Set<Int>

    public init(model: MorphModel, layout: KeyboardLayout, bigram: BigramModel?, params: Params = Params()) {
        self.model = model
        self.layout = layout
        self.bigram = bigram
        self.params = params
        centers = layout.keys.map(\.center)
        keyOfCode = model.alphabet.map { layout.keyIndex(for: $0)! }
        space = model.alphabet.count
        let singles = model.language.id == "ru" ? "вксуояиа" : "ai"
        oneLetterWords = Set(singles.compactMap { model.code($0) })
    }

    /// Word before the cursor that a phrase continues, nil at the start of a clause.
    public static func previousWord(in context: String) -> String? {
        var word = ""
        for c in context.reversed() {
            if c.isLetter || c == "-" || c == "'" { word.append(c); continue }
            if word.isEmpty && c == " " { continue }
            if word.isEmpty { return nil }   // sentence punctuation or start of a line
            break
        }
        return word.isEmpty ? nil : String(word.reversed())
    }

    /// Best phrases for the trajectory, lowest total cost first.
    public func decode(_ raw: [Pt], previousWord: String? = nil) -> [PhraseHypothesis] {
        guard raw.count >= 2 else { return [] }
        var s = Search(d: self, raw: raw)
        s.startPrev = previousWord.map(BigramModel.hash) ?? BigramModel.start
        return s.run()
    }

    struct State {
        var parent: Int32
        var code: UInt8            // letter code, or `space` for a word boundary
        var length: UInt8          // letters in the current word
        var repeated: Bool
        var j: Int32
        var geo: Float
        var lm: Float              // char model of the current word
        var words: Float           // language cost of the closed words
        var ctx: MorphModel.LMContext
        var node: MorphModel.Node?
        var hash: UInt64
        var prev: UInt64           // previous word, for the bigram model
        var score: Float { geo + lm + words }
        var isBoundary: Bool { length == 0 }
    }

    struct Search {
        let d: PhraseDecoder
        let p: Params
        let pts: [Pt]
        let n: Int
        var passes: [[Int32]]
        var passCost: [[Float]]
        var cumDist: [[Float]]
        var committed: [State] = []
        var buckets: [[State]]
        var boundaries: [[State]]
        var finals: [String: (total: Float, idx: Int32, geo: Float)] = [:]
        var worstFinal: Float = .infinity
        var startPrev = BigramModel.start

        init(d: PhraseDecoder, raw: [Pt]) {
            self.d = d
            p = d.params
            n = max(4, min(p.maxPoints, Int(Polyline.length(raw) / p.spacing) + 1))
            pts = Polyline.resample(raw, count: n)
            let keyCount = d.layout.keys.count
            passes = Array(repeating: [], count: keyCount)
            passCost = Array(repeating: [], count: keyCount)
            cumDist = Array(repeating: [], count: keyCount)
            buckets = Array(repeating: [], count: n)
            boundaries = Array(repeating: [], count: n)
            let r2 = p.passRadius * p.passRadius
            let inv2sp = 1 / (2 * p.sigmaPass * p.sigmaPass)
            for key in Set(d.keyOfCode) {
                let c = d.centers[key]
                let d2 = pts.map { $0.dist2(c) }
                var cum = [Float](repeating: 0, count: n + 1)
                for i in 0..<n { cum[i + 1] = cum[i] + d2[i] }
                cumDist[key] = cum
                passCost[key] = d2.map { $0 * inv2sp }
                var list: [Int32] = []
                for i in 0..<n where d2[i] <= r2 {
                    let leftOK = i == 0 || d2[i] <= d2[i - 1]
                    let rightOK = i == n - 1 || d2[i] < d2[i + 1]
                    if leftOK && rightOK { list.append(Int32(i)) }
                }
                passes[key] = list
            }
        }

        var straightScale: Float { p.spacing / (2 * p.sigmaStraight * p.sigmaStraight) }
        func headCost(_ key: Int, _ j: Int) -> Float { cumDist[key][j] * straightScale }
        func tailCost(_ key: Int, _ j: Int) -> Float { (cumDist[key][n] - cumDist[key][j + 1]) * straightScale }

        func straightness(_ a: Int, _ b: Int) -> Float {
            guard b - a > 1 else { return 0 }
            let A = pts[a], B = pts[b]
            let ab = B - A
            let len2 = max(ab.x * ab.x + ab.y * ab.y, 1e-6)
            var sum: Float = 0
            for k in (a + 1)..<b {
                let ap = pts[k] - A
                let t = min(1, max(0, (ap.x * ab.x + ap.y * ab.y) / len2))
                sum += pts[k].dist2(A + ab * t)
            }
            return sum * straightScale
        }

        func mix(_ h: UInt64, _ code: Int) -> UInt64 { (h ^ UInt64(code + 1)) &* 0x100000001b3 }

        mutating func run() -> [PhraseHypothesis] {
            let model = d.model
            for code in 0..<model.alphabet.count {
                let key = d.keyOfCode[code]
                for j32 in passes[key] {
                    let j = Int(j32)
                    let head = headCost(key, j)
                    if head > p.maxEndCost { break }
                    buckets[j].append(State(
                        parent: -1, code: UInt8(code), length: 1, repeated: false, j: j32,
                        geo: passCost[key][j] + head, lm: p.charWeight * model.charCost(model.startContext, code),
                        words: 0, ctx: model.advance(model.startContext, code),
                        node: model.child(model.root, code), hash: mix(0xcbf29ce484222325, code), prev: startPrev))
                }
            }
            for j in 0..<n {
                let kept = prune(buckets[j])
                buckets[j] = []
                for s in kept { expand(s) }
                let closed = pruneBoundaries(boundaries[j])
                boundaries[j] = []
                for s in closed { expandBoundary(s) }
            }
            return finals.values
                .map { PhraseHypothesis(words: words($0.idx), geo: $0.geo, total: $0.total) }
                .sorted { $0.total < $1.total }
                .prefix(p.nbest).map { $0 }
        }

        func prune(_ bucket: [State]) -> [State] {
            guard !bucket.isEmpty else { return [] }
            var seen = Set<UInt64>()
            var out: [State] = []
            var nKnown = 0, nFree = 0
            for s in bucket.sorted(by: { $0.score < $1.score }) {
                if s.node != nil { if nKnown >= p.beamKnown { continue } } else if nFree >= p.beamFree { continue }
                if !seen.insert(s.hash).inserted { continue }
                if s.node != nil { nKnown += 1 } else { nFree += 1 }
                out.append(s)
                if nKnown >= p.beamKnown && nFree >= p.beamFree { break }
            }
            return out
        }

        func pruneBoundaries(_ bucket: [State]) -> [State] {
            guard !bucket.isEmpty else { return [] }
            var seen = Set<UInt64>()
            var out: [State] = []
            for s in bucket.sorted(by: { $0.score < $1.score }) where seen.insert(s.hash).inserted {
                out.append(s)
                if out.count >= p.beamBoundary { break }
            }
            return out
        }

        mutating func push(_ s: State) {
            let j = Int(s.j)
            buckets[j].append(s)
            if buckets[j].count > 6 * (p.beamKnown + p.beamFree) { buckets[j] = prune(buckets[j]) }
        }

        /// Language cost of closing the current word of `s`, nil if it can't end here.
        func closeCost(_ s: State) -> (cost: Float, known: Bool, hash: UInt64)? {
            if let node = s.node, node.isFinal {
                if s.length == 1 && !d.oneLetterWords.contains(Int(s.code)) { return nil }
                let w = currentWord(s)
                let key = d.model.variants[w]?.first?.lowercased() ?? w
                var wc = d.model.wordCost(key) ?? d.model.wordCost(w) ?? p.unknownWordCost
                let h = BigramModel.hash(key)
                if let bg = d.bigram { wc = bg.cost(prev: s.prev, word: h, unigramCost: wc) }
                return (p.wordWeight * wc, true, h)
            }
            guard s.length >= 2 else { return nil }
            return (s.lm + p.charWeight * d.model.charCost(s.ctx, d.model.boundary) + p.oovPenalty, false, 0)
        }

        mutating func expand(_ s: State) {
            committed.append(s)
            let idx = Int32(committed.count - 1)
            let key = d.keyOfCode[Int(s.code)]
            if let (wc, _, h) = closeCost(s) {
                // The phrase ends here...
                let tail = tailCost(key, Int(s.j))
                if tail <= p.maxEndCost {
                    let total = s.geo + tail + s.words + wc
                    if finals.count < 4 * p.nbest || total < worstFinal { addFinal(idx, total: total, geo: s.geo + tail) }
                }
                // ...or the next word starts.
                boundaries[Int(s.j)].append(State(
                    parent: idx, code: UInt8(d.space), length: 0, repeated: false, j: s.j, geo: s.geo,
                    lm: 0, words: s.words + wc + p.splitPenalty, ctx: d.model.startContext,
                    node: d.model.root, hash: mix(s.hash, d.space), prev: h))
            }
            guard Int(s.length) < p.maxLetters else { return }
            expandLetters(s, idx: idx, fromKey: key)
        }

        mutating func expandBoundary(_ s: State) {
            committed.append(s)
            let idx = Int32(committed.count - 1)
            expandLetters(s, idx: idx, fromKey: d.keyOfCode[Int(committed[Int(s.parent)].code)])
        }

        mutating func expandLetters(_ s: State, idx: Int32, fromKey aKey: Int) {
            let model = d.model
            for code in 0..<model.alphabet.count {
                let base = State(parent: idx, code: UInt8(code), length: s.length + 1, repeated: false,
                                 j: s.j, geo: s.geo, lm: s.lm + p.charWeight * model.charCost(s.ctx, code),
                                 words: s.words, ctx: model.advance(s.ctx, code),
                                 node: s.node.flatMap { model.child($0, code) }, hash: mix(s.hash, code), prev: s.prev)
                let bKey = d.keyOfCode[code]
                if bKey == aKey {
                    // Double letter, or a word starting on the key the previous one ended on.
                    guard !s.repeated else { continue }
                    var r = base
                    r.repeated = true
                    r.geo += p.repeatCost
                    if s.isBoundary {
                        // Expand without closing again at this point (avoids "в в в").
                        committed.append(r)
                        expandLetters(r, idx: Int32(committed.count - 1), fromKey: bKey)
                    } else {
                        expand(r)
                    }
                    continue
                }
                for j32 in passes[bKey] where j32 > s.j {
                    let seg = straightness(Int(s.j), Int(j32))
                    if seg > p.maxSegmentCost { break }
                    var t = base
                    t.j = j32
                    t.geo += seg + passCost[bKey][Int(j32)]
                    push(t)
                }
            }
        }

        mutating func addFinal(_ idx: Int32, total: Float, geo: Float) {
            let text = words(idx).map(\.text).joined(separator: " ")
            if total < finals[text]?.total ?? .infinity { finals[text] = (total, idx, geo) }
            if finals.count > 4 * p.nbest {
                let sorted = finals.sorted { $0.value.total < $1.value.total }
                finals = Dictionary(uniqueKeysWithValues: sorted.prefix(2 * p.nbest).map { ($0.key, $0.value) })
                worstFinal = sorted[2 * p.nbest - 1].value.total
            }
        }

        func currentWord(_ s: State) -> String {
            var codes: [UInt8] = [s.code]
            var i = s.parent
            while i >= 0, committed[Int(i)].code != UInt8(d.space) {
                codes.append(committed[Int(i)].code)
                i = committed[Int(i)].parent
            }
            return String(codes.reversed().map { d.model.alphabet[Int($0)] })
        }

        /// Words of the hypothesis ending at committed[idx], with spans and costs.
        func words(_ idx: Int32) -> [PhraseWord] {
            var chain: [State] = []
            var i = idx
            while i >= 0 { chain.append(committed[Int(i)]); i = committed[Int(i)].parent }
            var out: [PhraseWord] = []
            var letters: [State] = []
            func flush() {
                guard let last = letters.last else { return }
                let raw = String(letters.map { d.model.alphabet[Int($0.code)] })
                let c = closeCost(last)
                out.append(PhraseWord(text: d.model.variants[raw]?.first ?? d.model.preferredSpelling(raw), isKnown: c?.known ?? false,
                                      cost: c?.cost ?? 0, start: letters[0].j, end: last.j))
                letters = []
            }
            for s in chain.reversed() { if s.isBoundary { flush() } else { letters.append(s) } }
            flush()
            return out
        }
    }
}

/// Re-ranks phrase hypotheses with a context model: every word is scored
/// given the text before it. Hypotheses sharing a prefix share model calls.
public enum PhraseRescore {
    public struct Weights: Sendable {
        /// Weight of -ln P(word | text before).
        public var context: Float = 1.0
        /// Weight left on the decoder's own (bigram) cost of dictionary words.
        public var prior: Float = 0.3
        public init() {}
    }

    /// The `top` best hypotheses re-ranked, best first.
    public static func apply(_ hyps: [PhraseHypothesis], scorer: ContextScorer, context: String,
                             top: Int = 10, weights: Weights = Weights()) -> [PhraseHypothesis] {
        let list = Array(hyps.prefix(top))
        guard list.count > 1 else { return list }
        var cache: [String: [String: Float]] = [:]
        var need: [String: Set<String>] = [:]
        func extend(_ ctx: String, _ w: String) -> String {
            ctx.isEmpty || ctx.last == " " || ctx.last == "\n" ? ctx + w : ctx + " " + w
        }
        for h in list {
            var ctx = context
            for w in h.words { need[ctx, default: []].insert(w.text); ctx = extend(ctx, w.text) }
        }
        for (ctx, words) in need {
            let all = Array(words)
            for start in stride(from: 0, to: all.count, by: 16) {
                let part = Array(all[start..<min(start + 16, all.count)])
                for (w, lp) in zip(part, scorer.logProbs(context: ctx, candidates: part)) { cache[ctx, default: [:]][w] = lp ?? -20 }
            }
        }
        let scored = list.map { h -> (PhraseHypothesis, Float) in
            var ctx = context
            var c = h.geo
            for w in h.words {
                let lp = cache[ctx]?[w.text] ?? -20
                c += (w.isKnown ? weights.prior : 1) * w.cost - weights.context * lp
                ctx = extend(ctx, w.text)
            }
            return (h, c)
        }
        return scored.sorted { $0.1 < $1.1 }.map(\.0)
    }
}
