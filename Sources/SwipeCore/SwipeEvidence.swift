import Foundation

/// Earlier attempts at the word being swiped now: swipes deleted with
/// backspace right away, with nothing typed in between.
public struct RetryEvidence: Sendable {
    public var attempts: [[Pt]]
    /// Words the attempts put into the text (or showed first), lowercased: all wrong.
    public var rejected: Set<String>
    /// What the attempts proposed, for words this swipe alone doesn't find.
    public var candidates: [SwipeCandidate]

    public init(attempts: [[Pt]] = [], rejected: Set<String> = [], candidates: [SwipeCandidate] = []) {
        self.attempts = attempts
        self.rejected = rejected
        self.candidates = candidates
    }
}

/// Decodes a retried swipe together with the attempts before it. Two swipes
/// of one word are two noisy observations of it, so their geometric costs add
/// up (one language cost, as in P(w | x₁, x₂) ∝ P(x₁|w) P(x₂|w) P(w)), and the
/// words already deleted are known to be wrong.
public enum RetryFusion {
    public struct Params: Sendable {
        /// Weight of an earlier attempt's geometry (it failed, so it may have been sloppier).
        public var weight: Float = 0.5
        /// Cap on what one earlier attempt can add, above its best-fitting word:
        /// a sloppy attempt that can't trace the right word mustn't bury it.
        public var cap: Float = 8
        /// Most made-up spellings in the result, as in BeamDecoder.
        public var maxFree = 2
        public init() {}
    }

    public static func apply(_ candidates: [SwipeCandidate], points: [Pt], retry: RetryEvidence,
                             beam: BeamDecoder, params: Params = Params()) -> [SwipeCandidate] {
        // A swipe of another shape is a change of mind, not a retry.
        let earlier = retry.attempts.filter { PersonalSwipes.similar($0, points) }
        guard !earlier.isEmpty, !candidates.isEmpty else { return candidates }

        var pool = candidates
        var seen = Set(candidates.map { $0.word.lowercased() })
        let missing = retry.candidates.filter { seen.insert($0.word.lowercased()).inserted }
        if !missing.isEmpty {
            let geo = beam.geometry(points, words: missing.map(\.word))
            let worst = candidates.map(\.distance).max() ?? 0
            for (c, g) in zip(missing, geo) {
                let d = g ?? worst + params.cap
                pool.append(SwipeCandidate(word: c.word, score: -d + c.logFreq, distance: d,
                                           logFreq: c.logFreq, isKnown: c.isKnown))
            }
        }

        var extra = [Float](repeating: 0, count: pool.count)
        let words = pool.map(\.word)
        for attempt in earlier {
            let geo = beam.geometry(attempt, words: words)
            guard let best = geo.compactMap({ $0 }).min() else { continue }
            for i in pool.indices {
                extra[i] += params.weight * min((geo[i] ?? .infinity) - best, params.cap)
            }
        }

        let fused = zip(pool, extra).map { c, e in
            SwipeCandidate(word: c.word, score: c.score - e, distance: c.distance + e, logFreq: c.logFreq, isKnown: c.isKnown)
        }.sorted { $0.score > $1.score }

        var out: [SwipeCandidate] = []
        var rejected: [SwipeCandidate] = []
        var free = 0
        for c in fused {
            if retry.rejected.contains(c.word.lowercased()) { rejected.append(c); continue }
            if !c.isKnown { if free == params.maxFree { continue }; free += 1 }
            out.append(c)
        }
        // Still reachable further down, in case the deletion was a slip.
        return out + rejected
    }
}

/// Swipe speed as a "literal ↔ dictionary" knob. A slow, careful swipe is
/// taken more literally (made-up spellings such as surnames get through), a
/// fast one leans on the dictionary harder. Speed is measured against the
/// user's own typical speed, so it adapts to how each person swipes.
public final class SwipeTempo: @unchecked Sendable {
    public struct Params: Sendable {
        /// Speed ratio (to typical) at and below which a swipe is fully literal.
        public var slowRatio: Float = 0.5
        /// Ratios in [neutralLow, neutralHigh] change nothing.
        public var neutralLow: Float = 0.8
        public var neutralHigh: Float = 1.3
        /// Ratio at and above which the dictionary is fully reinforced.
        public var fastRatio: Float = 1.9
        /// Multipliers at full literalness (+1) and full reinforcement (-1).
        public var oovLiteral: Float = 0.25
        public var oovFast: Float = 1.5
        public var languageLiteral: Float = 0.6
        public var languageFast: Float = 1.2
        /// Hybrid decoder: how close a template match must be to replace a
        /// made-up spelling, scaled down for literal swipes.
        public var leadLiteral: Float = 0.4
        /// Swipes shorter than this (key widths) don't say much about speed.
        public var minLength: Float = 3
        public init() {}
    }

    /// Multipliers for one swipe; `neutral` changes nothing.
    public struct Adjustment: Equatable, Sendable {
        /// -1 (fast: trust the dictionary) … 0 … +1 (slow: take it literally).
        public var literalness: Float
        public var oovPenalty: Float
        public var language: Float
        public var leadDistance: Float
        public static let neutral = Adjustment(literalness: 0, oovPenalty: 1, language: 1, leadDistance: 1)
    }

    public var params: Params
    /// Typical speed in key widths per second (running geometric mean).
    public private(set) var typical: Float
    private let defaults: UserDefaults?
    private static let typicalKey = "swipeTempo.typical"
    private let lock = NSLock()

    public init(defaults: UserDefaults? = nil, params: Params = Params()) {
        self.params = params
        self.defaults = defaults
        let saved = defaults?.object(forKey: Self.typicalKey) as? Double
        typical = saved.map(Float.init) ?? 9
    }

    /// Key widths per second while the finger moves; nil if too short or untimed.
    public static func speed(points: [Pt], times: [TimeInterval], minLength: Float = 3) -> Float? {
        guard points.count == times.count, points.count >= 2 else { return nil }
        let len = Polyline.length(points)
        guard len >= minLength else { return nil }
        // Resting on the first key before moving is not part of the gesture.
        let start = points.firstIndex { $0.dist(points[0]) > 0.15 } ?? 0
        let duration = times[times.count - 1] - times[max(0, start - 1)]
        guard duration > 0.05 else { return nil }
        return len / Float(duration)
    }

    /// The adjustment for a swipe of this speed; also updates the typical speed.
    public func adjustment(points: [Pt], times: [TimeInterval]) -> Adjustment {
        guard let v = Self.speed(points: points, times: times, minLength: params.minLength) else { return .neutral }
        lock.lock()
        let ratio = v / typical
        // Geometric mean over roughly the last 30 swipes; outliers count less.
        let clamped = min(max(ratio, 0.33), 3)
        typical *= pow(clamped, 1.0 / 30)
        let t = typical
        lock.unlock()
        defaults?.set(Double(t), forKey: Self.typicalKey)
        return adjustment(ratio: ratio)
    }

    /// Seeds the typical speed from a calibrated profile (cal.md: the game's
    /// speed estimate replaces the running mean once, so a new install starts
    /// from the person's real speed instead of the 9 kw/s default).
    public func setTypical(_ v: Float) {
        guard v > 0 else { return }
        lock.lock()
        typical = v
        defaults?.set(Double(v), forKey: Self.typicalKey)
        lock.unlock()
    }

    public func adjustment(ratio: Float) -> Adjustment {
        let p = params
        let l: Float
        if ratio < p.neutralLow {
            l = min(1, (p.neutralLow - ratio) / (p.neutralLow - p.slowRatio))
        } else if ratio > p.neutralHigh {
            l = -min(1, (ratio - p.neutralHigh) / (p.fastRatio - p.neutralHigh))
        } else {
            l = 0
        }
        func mix(_ literal: Float, _ fast: Float) -> Float { l >= 0 ? 1 + (literal - 1) * l : 1 + (fast - 1) * -l }
        return Adjustment(literalness: l, oovPenalty: mix(p.oovLiteral, p.oovFast),
                          language: mix(p.languageLiteral, p.languageFast),
                          leadDistance: l > 0 ? 1 + (p.leadLiteral - 1) * l : 1)
    }
}
