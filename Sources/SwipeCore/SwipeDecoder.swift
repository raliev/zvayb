import Foundation

public struct SwipeCandidate: Sendable, Equatable {
    public let word: String
    /// Log-probability-like score; higher is better.
    public let score: Float
    /// Geometric cost: how badly the trajectory fits the word (lower is better).
    public let distance: Float
    /// Language part of the score (log-probability-like, higher is better).
    public let logFreq: Float
    /// false for a spelling assembled by the character model, not found in the dictionary.
    public let isKnown: Bool

    public init(word: String, score: Float, distance: Float, logFreq: Float, isKnown: Bool = true) {
        self.word = word
        self.score = score
        self.distance = distance
        self.logFreq = logFreq
        self.isKnown = isKnown
    }
}

/// Turns a trajectory (in layout units) into ranked words. The geometric
/// decoder below is the baseline; a neural one (e.g. FUTO's CTC model) can
/// replace it behind the same protocol.
public protocol SwipeDecoder: Sendable {
    func decode(_ points: [Pt], limit: Int) -> [SwipeCandidate]
}

/// Template matching in the spirit of SHARK2: each dictionary word's ideal
/// path through key centres is compared with the user's trajectory.
///
/// 1. Candidates come only from words whose first/last key is near the
///    trajectory's start/end.
/// 2. A cheap proportional match (point i vs point i) shortlists them.
/// 3. DTW, which tolerates corner-cutting and overshoot, ranks the shortlist.
/// Final score = -d²/(2σ²) + α·log P(word).
public final class GeometricDecoder: SwipeDecoder, @unchecked Sendable {
    public struct Params: Sendable {
        public var samples = 48
        public var endRadius: Float = 1.3
        public var maxEndKeys = 4
        public var shortlist = 150
        public var sigma: Float = 0.25
        public var freqWeight: Float = 0.2
        public var bandFraction: Float = 0.25
        public init() {}
    }

    public let lexicon: Lexicon
    public var params: Params
    private let centers: [Pt]

    public init(lexicon: Lexicon, params: Params = Params()) {
        self.lexicon = lexicon
        self.params = params
        self.centers = lexicon.layout.keys.map(\.center)
    }

    public func decode(_ points: [Pt], limit: Int = 8) -> [SwipeCandidate] {
        guard points.count >= 2 else { return [] }
        let n = params.samples
        let input = Polyline.resample(points, count: n)
        let inputLen = Polyline.length(points)
        let twoSigma2 = 2 * params.sigma * params.sigma

        let starts = nearKeys(points.first!)
        let ends = nearKeys(points.last!)

        // Stage 1: proportional match.
        var short: [(idx: Int32, score: Float)] = []
        var tmpl = [Pt](repeating: Pt(0, 0), count: n)
        for s in starts {
            for e in ends {
                for idx in lexicon.candidates(firstKey: s, lastKey: e) {
                    let entry = lexicon.entries[Int(idx)]
                    let verts = entry.keys.map { centers[Int($0)] }
                    let tLen = Polyline.length(verts)
                    if tLen > inputLen * 1.8 + 1.5 || tLen < inputLen * 0.45 - 1.5 { continue }
                    tmpl = Polyline.resample(verts, count: n)
                    var d: Float = 0
                    for i in 0..<n { d += input[i].dist(tmpl[i]) }
                    d /= Float(n)
                    short.append((idx, -d * d / twoSigma2 + params.freqWeight * entry.logFreq))
                }
            }
        }
        if short.count > params.shortlist {
            short.sort { $0.score > $1.score }
            short.removeLast(short.count - params.shortlist)
        }

        // Stage 2: DTW rerank.
        var out: [SwipeCandidate] = []
        out.reserveCapacity(short.count)
        for (idx, _) in short {
            let entry = lexicon.entries[Int(idx)]
            tmpl = Polyline.resample(entry.keys.map { centers[Int($0)] }, count: n)
            let d = dtw(input, tmpl)
            out.append(SwipeCandidate(word: entry.word,
                                      score: -d * d / twoSigma2 + params.freqWeight * entry.logFreq,
                                      distance: d, logFreq: entry.logFreq))
        }
        out.sort { $0.score > $1.score }
        return Array(out.prefix(limit))
    }

    /// Template score of any word, in or out of the lexicon, given its log-frequency.
    public func score(_ points: [Pt], word: String, logFreq: Float) -> Float? {
        guard let keys = lexicon.layout.swipeKeys(word), points.count >= 2, keys.count >= 2 else { return nil }
        let n = params.samples
        let d = dtw(Polyline.resample(points, count: n), Polyline.resample(keys.map { centers[$0] }, count: n))
        return -d * d / (2 * params.sigma * params.sigma) + params.freqWeight * logFreq
    }

    /// Letter keys within `endRadius` of p, nearest first; always at least one.
    private func nearKeys(_ p: Pt) -> [Int] {
        let r2 = params.endRadius * params.endRadius
        let near = lexicon.layout.letterKeys
            .map { ($0.id, $0.center.dist2(p)) }
            .sorted { $0.1 < $1.1 }
        let within = near.filter { $0.1 <= r2 }.prefix(params.maxEndKeys).map(\.0)
        return within.isEmpty ? [near[0].0] : Array(within)
    }

    /// Banded DTW, mean distance along the warping path.
    private func dtw(_ a: [Pt], _ b: [Pt]) -> Float {
        let n = a.count
        let band = max(2, Int(Float(n) * params.bandFraction))
        let inf = Float.greatestFiniteMagnitude
        var prev = [Float](repeating: inf, count: n)
        var cur = [Float](repeating: inf, count: n)
        var prevLen = [Int32](repeating: 0, count: n)
        var curLen = [Int32](repeating: 0, count: n)
        for i in 0..<n {
            for j in 0..<n { cur[j] = inf }
            let lo = max(0, i - band), hi = min(n - 1, i + band)
            for j in lo...hi {
                let c = a[i].dist(b[j])
                if i == 0 && j == 0 { cur[j] = c; curLen[j] = 1; continue }
                var best = inf, len: Int32 = 0
                if i > 0, prev[j] < best { best = prev[j]; len = prevLen[j] }
                if j > 0, cur[j - 1] < best { best = cur[j - 1]; len = curLen[j - 1] }
                if i > 0, j > 0, prev[j - 1] <= best { best = prev[j - 1]; len = prevLen[j - 1] }
                if best < inf { cur[j] = best + c; curLen[j] = len + 1 }
            }
            swap(&prev, &cur)
            swap(&prevLen, &curLen)
        }
        return prev[n - 1] / Float(max(prevLen[n - 1], 1))
    }
}

/// Scores candidates by how likely they are after the text before the cursor.
public protocol ContextScorer: AnyObject {
    /// ln P(candidate | context) per candidate, nil where it can't score one.
    func logProbs(context: String, candidates: [String]) -> [Float?]
}

/// Combines swipe geometry with a context model's probabilities.
public enum ContextRerank {
    public struct Weights: Sendable {
        /// Weight of -ln P(word | context).
        public var context: Float = 0.7
        /// Weight of the decoder's own language score (word frequency), kept as a prior.
        public var prior: Float = 0.15
        public init() {}
    }

    public static func apply(_ candidates: [SwipeCandidate], logProbs: [Float?],
                             weights: Weights = Weights()) -> [SwipeCandidate] {
        let rescored = zip(candidates, logProbs).map { c, lp -> SwipeCandidate in
            // Without a context score, fall back to the prior at full weight.
            let language = lp.map { weights.context * $0 + weights.prior * c.logFreq } ?? (weights.context + weights.prior) * c.logFreq
            return SwipeCandidate(word: c.word, score: -c.distance + language,
                                  distance: c.distance, logFreq: c.logFreq, isKnown: c.isKnown)
        }
        return rescored.sorted { $0.score > $1.score }
    }
}

/// The beam decoder plus template matching as a safety net. The beam only
/// spells words whose every letter the trajectory passes close by, so a sloppy
/// swipe that cuts a corner ("сколько" without reaching the second к) loses the
/// word entirely and the character model fills the list with made-up spellings.
/// Template matching compares the whole shape and tolerates that, so its best
/// dictionary words are moved up: second, or first when the template matcher
/// clearly prefers them over the beam's best (or the beam's best is made up).
public final class HybridDecoder: SwipeDecoder, @unchecked Sendable {
    public struct Params: Sendable {
        /// How many template matches to move up.
        public var rescue = 2
        /// Max template distance (mean, key widths) for a match to replace a made-up spelling.
        public var leadDistance: Float = 0.45
        /// Template score margin by which a match must beat the beam's best word to replace it.
        public var leadMargin: Float = 1.0
        public init() {}
    }

    public let beam: BeamDecoder
    public let templates: GeometricDecoder
    public var params: Params

    public init(beam: BeamDecoder, templates: GeometricDecoder, params: Params = Params()) {
        self.beam = beam
        self.templates = templates
        self.params = params
    }

    public func decode(_ points: [Pt], limit: Int = 8) -> [SwipeCandidate] {
        var out = beam.decode(points, limit: limit)
        let ranked = templates.decode(points, limit: 40)
        guard let top = ranked.first else { return out }
        var slot = min(1, out.count)
        if let best = out.first, best.word != top.word {
            if !best.isKnown {
                if top.distance <= params.leadDistance { slot = 0 }
            } else if let rival = ranked.first(where: { $0.word == best.word })?.score
                        ?? templates.score(points, word: best.word, logFreq: best.logFreq) {
                if top.score - rival > params.leadMargin { slot = 0 }
            }
        }
        for m in ranked.prefix(params.rescue) {
            if let i = out.firstIndex(where: { $0.word == m.word }) {
                if i <= slot { slot = max(slot, i + 1); continue }
                out.remove(at: i)
            }
            // On the beam's scale, like its own candidates, since context re-ranking
            // recombines -distance and logFreq: the language part is the beam's word
            // cost, the geometry the beam's alignment. A word the beam can't trace
            // (a cut corner) gets the geometry that matches the slot it earned; a
            // fixed penalty there sank these words whenever the context model was on.
            let ref = slot < out.count ? out[slot] : out.last
            let above = slot > 0 ? out[slot - 1].score : (ref?.score ?? 0) + 2
            let below = ref.map { slot < out.count ? $0.score : $0.score - 2 } ?? above - 2
            let score = (above + below) / 2
            let w = m.word.lowercased()
            let cost = beam.model.wordCost(w) ?? beam.model.wordCost(w.filter { $0 != "-" && $0 != "'" })
            let language = -beam.params.wordWeight * (cost ?? beam.params.unknownWordCost)
            let geometry = beam.geometry(points, word: m.word) ?? max(0, language - score)
            out.insert(SwipeCandidate(word: m.word, score: score, distance: geometry,
                                      logFreq: language, isKnown: true), at: slot)
            slot += 1
        }
        return beam.model.preferredSpellings(out, limit: limit)
    }
}
