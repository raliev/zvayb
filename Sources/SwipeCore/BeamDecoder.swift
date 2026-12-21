import Foundation

/// Decodes a swipe letter by letter instead of comparing it with every word.
///
/// The trajectory is resampled every `spacing` key widths. For each key we
/// find "passes": points where the finger comes closest to that key. A word
/// hypothesis is a chain of letters, each matched to a pass further along the
/// trajectory. Its geometric cost is
///   - how far each matched pass is from the letter's key, plus
///   - how far the trajectory between two matched passes strays from a
///     straight line (an unexplained corner means a missing letter).
/// Prefixes are also scored by a character 4-gram model, and a beam keeps the
/// best ones. Hypotheses inside the dictionary DAWG end as known words ranked
/// by corpus frequency; the rest end as "Russian-looking" spellings with an
/// extra penalty, so words missing from the dictionary can still be swiped.
public final class BeamDecoder: SwipeDecoder, @unchecked Sendable {
    public struct Params: Sendable {
        public var spacing: Float = 0.25
        public var passRadius: Float = 1.0
        public var sigmaPass: Float = 0.45
        public var sigmaStraight: Float = 0.45
        public var charWeight: Float = 1.0
        public var wordWeight: Float = 1.0
        /// -ln P for dictionary words too rare to have a frequency.
        public var unknownWordCost: Float = 18
        /// Extra cost of a spelling that is not in the dictionary.
        public var oovPenalty: Float = 8
        public var repeatCost: Float = 1.5
        public var beamKnown = 300
        public var beamFree = 150
        public var maxSegmentCost: Float = 25
        public var maxEndCost: Float = 12
        public var maxLetters = 30
        /// false = ignore the dictionary (for testing out-of-vocabulary spelling).
        public var useDictionary = true
        public init() {}
    }

    public let model: MorphModel
    public let layout: KeyboardLayout
    public var params: Params
    private let keyOfCode: [Int]
    private let centers: [Pt]

    public init(model: MorphModel, layout: KeyboardLayout = .russian, params: Params = Params()) {
        self.model = model
        self.layout = layout
        self.params = params
        self.centers = layout.keys.map(\.center)
        self.keyOfCode = model.alphabet.map { layout.keyIndex(for: $0)! }
    }

    private struct State {
        var parent: Int32          // index in `committed`, -1 for the first letter
        var code: UInt8
        var length: UInt8
        var repeated: Bool
        var j: Int32               // trajectory index the last letter is matched to
        var geo: Float
        var lm: Float
        var ctx: MorphModel.LMContext
        var node: MorphModel.Node?
        var hash: UInt64
        var score: Float { geo + lm }
    }

    public func decode(_ raw: [Pt], limit: Int = 8) -> [SwipeCandidate] {
        guard raw.count >= 2 else { return [] }
        var ctx = Search(decoder: self, raw: raw)
        return ctx.run(limit: limit)
    }

    /// Geometric cost of the best alignment of `word` to the trajectory, on the
    /// same scale as `SwipeCandidate.distance` from `decode` (nil if the word
    /// can't be traced). Lets other decoders' candidates be compared fairly.
    public func geometry(_ raw: [Pt], word: String) -> Float? {
        guard raw.count >= 2 else { return nil }
        // Characters without a key (the apostrophe in "don't") are skipped, like in swiping.
        let codes = word.lowercased().compactMap { model.code($0) }
        guard codes.count >= 2 else { return nil }
        return Search(decoder: self, raw: raw).align(codes)
    }

    /// `geometry(_:word:)` for several words, sharing the per-swipe setup.
    public func geometry(_ raw: [Pt], words: [String]) -> [Float?] {
        guard raw.count >= 2 else { return words.map { _ in nil } }
        let search = Search(decoder: self, raw: raw)
        return words.map { w in
            let codes = w.lowercased().compactMap { model.code($0) }
            return codes.count >= 2 ? search.align(codes) : nil
        }
    }

    /// Per-swipe working state.
    private struct Search {
        let d: BeamDecoder
        let p: Params
        let pts: [Pt]
        let n: Int
        /// passes[key] = trajectory indices of local distance minima within passRadius.
        var passes: [[Int32]]
        var passCost: [[Float]]
        /// cumDist[key][i] = Σ_{k<i} |P_k - c|² , for head/tail costs.
        var cumDist: [[Float]]
        var committed: [State] = []
        var buckets: [[State]]
        var known: [String: Float] = [:]
        var free: [String: Float] = [:]
        /// Geometric part of each word's best total, so context models can re-weight the rest.
        var geometry: [String: Float] = [:]

        init(decoder: BeamDecoder, raw: [Pt]) {
            d = decoder
            p = decoder.params
            let len = Polyline.length(raw)
            n = max(4, min(240, Int(len / p.spacing) + 1))
            pts = Polyline.resample(raw, count: n)

            let keyCount = decoder.layout.keys.count
            passes = Array(repeating: [], count: keyCount)
            passCost = Array(repeating: [], count: keyCount)
            cumDist = Array(repeating: [], count: keyCount)
            buckets = Array(repeating: [], count: n)
            let r2 = p.passRadius * p.passRadius
            let inv2sp = 1 / (2 * p.sigmaPass * p.sigmaPass)
            for key in Set(decoder.keyOfCode) {
                let c = decoder.centers[key]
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

        private var straightScale: Float { p.spacing / (2 * p.sigmaStraight * p.sigmaStraight) }

        /// Finger dwelling around the first/last key before/after its matched point.
        func headCost(_ key: Int, _ j: Int) -> Float { cumDist[key][j] * straightScale }
        func tailCost(_ key: Int, _ j: Int) -> Float { (cumDist[key][n] - cumDist[key][j + 1]) * straightScale }

        /// Deviation of points strictly between a and b from the chord P_a P_b.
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

        /// Exact best alignment of a fixed letter sequence, with the same costs as the beam.
        func align(_ codes: [Int]) -> Float? {
            var key = d.keyOfCode[codes[0]]
            var states: [Int: Float] = [:]          // trajectory index -> best cost so far
            for j32 in passes[key] {
                let j = Int(j32)
                let head = headCost(key, j)
                if head > p.maxEndCost { break }
                states[j] = min(states[j] ?? .infinity, passCost[key][j] + head)
            }
            for code in codes.dropFirst() {
                let next = d.keyOfCode[code]
                var out: [Int: Float] = [:]
                if next == key {
                    for (j, c) in states { out[j] = c + p.repeatCost }
                } else {
                    for (j, c) in states {
                        for j32 in passes[next] where Int(j32) > j {
                            let seg = straightness(j, Int(j32))
                            if seg > p.maxSegmentCost { break }
                            let t = c + seg + passCost[next][Int(j32)]
                            if t < out[Int(j32)] ?? .infinity { out[Int(j32)] = t }
                        }
                    }
                }
                guard !out.isEmpty else { return nil }
                states = out
                key = next
            }
            var best: Float?
            for (j, c) in states {
                let tail = tailCost(key, j)
                guard tail <= p.maxEndCost else { continue }
                best = min(best ?? .infinity, c + tail)
            }
            return best
        }

        mutating func run(limit: Int) -> [SwipeCandidate] {
            let model = d.model
            for code in 0..<model.alphabet.count {
                let key = d.keyOfCode[code]
                for j32 in passes[key] {
                    let j = Int(j32)
                    let head = headCost(key, j)
                    if head > p.maxEndCost { break }
                    let node = p.useDictionary ? model.child(model.root, code) : nil
                    buckets[j].append(State(
                        parent: -1, code: UInt8(code), length: 1, repeated: false, j: j32,
                        geo: passCost[key][j] + head,
                        lm: p.charWeight * model.charCost(model.startContext, code),
                        ctx: model.advance(model.startContext, code),
                        node: node, hash: mix(0xcbf29ce484222325, code)))
                }
            }

            for j in 0..<n {
                let kept = prune(buckets[j])
                buckets[j] = []
                for s in kept { expandCommitted(s) }
            }

            var out: [SwipeCandidate] = []
            // distance = geometric cost; logFreq = -(language cost): word frequency for
            // dictionary words, character model + out-of-vocabulary penalty otherwise.
            for (w, c) in known {
                let g = geometry[w] ?? c
                out.append(SwipeCandidate(word: w, score: -c, distance: g, logFreq: g - c, isKnown: true))
            }
            // A key like "почемуто" is offered by its real spellings, never as made up.
            for (w, c) in free where known[w] == nil && d.model.variants[w] == nil {
                let g = geometry[w] ?? c
                out.append(SwipeCandidate(word: w, score: -c, distance: g, logFreq: g - c, isKnown: false))
            }
            out.sort { $0.score > $1.score }
            // Keep at most two made-up spellings so dictionary words stay visible.
            // "елка" and "ёлка" are one swipe, offered once by the proper spelling;
            // twins merged that way leave room, so collect spares.
            var result: [SwipeCandidate] = []
            var freeCount = 0
            for c in out where result.count < 2 * limit {
                if !c.isKnown { if freeCount == 2 { continue }; freeCount += 1 }
                result.append(c)
            }
            return d.model.preferredSpellings(result, limit: limit)
        }

        func mix(_ h: UInt64, _ code: Int) -> UInt64 { (h ^ UInt64(code + 1)) &* 0x100000001b3 }

        /// Best states of a bucket, deduplicated by prefix, split into
        /// dictionary prefixes and free spellings so neither crowds out the other.
        func prune(_ bucket: [State]) -> [State] {
            guard !bucket.isEmpty else { return [] }
            let sorted = bucket.sorted { $0.score < $1.score }
            var seen = Set<UInt64>()
            var out: [State] = []
            var nKnown = 0, nFree = 0
            for s in sorted {
                if s.node != nil { if nKnown >= p.beamKnown { continue } } else if nFree >= p.beamFree { continue }
                if !seen.insert(s.hash).inserted { continue }
                if s.node != nil { nKnown += 1 } else { nFree += 1 }
                out.append(s)
                if nKnown >= p.beamKnown && nFree >= p.beamFree { break }
            }
            return out
        }

        mutating func push(_ s: State) {
            let j = Int(s.j)
            buckets[j].append(s)
            if buckets[j].count > 6 * (p.beamKnown + p.beamFree) { buckets[j] = prune(buckets[j]) }
        }

        mutating func expandCommitted(_ s: State) {
            committed.append(s)
            let idx = Int32(committed.count - 1)
            finish(s, idx)
            guard Int(s.length) < p.maxLetters else { return }

            let model = d.model
            let aKey = d.keyOfCode[Int(s.code)]
            for code in 0..<model.alphabet.count {
                let node = s.node.flatMap { model.child($0, code) }
                let lm = s.lm + p.charWeight * model.charCost(s.ctx, code)
                let base = State(parent: idx, code: UInt8(code), length: s.length + 1, repeated: false,
                                 j: s.j, geo: s.geo, lm: lm, ctx: model.advance(s.ctx, code),
                                 node: node, hash: mix(s.hash, code))
                let bKey = d.keyOfCode[code]
                if bKey == aKey {
                    // Double letter ("класс"): no movement, one repeat at most.
                    guard !s.repeated else { continue }
                    var r = base
                    r.repeated = true
                    r.geo += p.repeatCost
                    expandCommitted(r)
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

        /// Records the hypothesis as a finished word if the trajectory ends here.
        mutating func finish(_ s: State, _ idx: Int32) {
            guard s.length >= 2 else { return }
            let key = d.keyOfCode[Int(s.code)]
            let tail = tailCost(key, Int(s.j))
            guard tail <= p.maxEndCost else { return }
            let geo = s.geo + tail

            if let node = s.node, node.isFinal {
                let key = word(idx)
                // "dont" is how "don't" is swiped; emit the real spellings.
                for w in d.model.variants[key] ?? [key] {
                    let wc = d.model.wordCost(w.lowercased()) ?? d.model.wordCost(key) ?? p.unknownWordCost
                    let total = geo + p.wordWeight * wc
                    if total < known[w] ?? .infinity { known[w] = total; geometry[w] = geo }
                }
            } else {
                let total = geo + s.lm + p.charWeight * d.model.charCost(s.ctx, d.model.boundary) + p.oovPenalty
                // Cheap pre-check before building the string.
                if free.count >= 8, let worst = free.values.max(), total >= worst { return }
                let w = word(idx)
                if total < free[w] ?? .infinity {
                    free[w] = total
                    geometry[w] = geo
                    if free.count > 8, let (wk, _) = free.max(by: { $0.value < $1.value }) { free[wk] = nil }
                }
            }
        }

        func word(_ idx: Int32) -> String {
            var codes: [UInt8] = []
            var i = idx
            while i >= 0 { codes.append(committed[Int(i)].code); i = committed[Int(i)].parent }
            return String(codes.reversed().map { d.model.alphabet[Int($0)] })
        }
    }
}
