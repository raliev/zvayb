import Foundation

/// Applies a HandwritingProfile to the decoder (cal.md, «Применение
/// параметров»). Three parts:
///
/// 1. **Coordinate shift** — `profile.shifted(points)` removes the per-row aim
///    offset before any decode. The journal keeps the raw points.
/// 2. **Tolerances** — the decoder's pass tolerances (`passRadius`,
///    `sigmaPass`, `sigmaStraight`) are scaled by the personal spread over
///    the default, limited to 0.7–1.5.
/// 3. **Angle-dependent turn tolerance** — the beam scores each letter by its
///    distance to the key centre, but a person who cuts turns passes sharply
///    inside them (the «домашнему»/ш case). `ProfileRescore` re-scores the
///    candidates with the template centres shifted inward by the expected cut
///    for every turn of 108° and more, so those swipes stop being punished.
///
/// Plus the game's speed estimate seeds `SwipeTempo` once.
public extension HandwritingProfile {
    /// Scales the decoder's pass tolerances by the personal spread (0.7–1.5).
    /// Call after DecoderTuning.apply, on the decode queue: tuning resets
    /// `passRadius` to the user's value every swipe, so scaling it here is
    /// safe; the sigmas are not reset by tuning, so they are set to the
    /// scaled default absolutely instead of compounding swipe after swipe.
    func applyTolerances(to decoder: SwipeDecoder) {
        let scale = spreadScale
        let base = BeamDecoder.Params()
        func apply(_ params: inout BeamDecoder.Params) {
            params.passRadius *= scale
            params.sigmaPass = base.sigmaPass * scale
            params.sigmaStraight = base.sigmaStraight * scale
        }
        if let hybrid = decoder as? HybridDecoder {
            apply(&hybrid.beam.params)
        } else if let beam = decoder as? BeamDecoder {
            apply(&beam.params)
        }
    }

    /// Seeds the tempo from the calibrated typical speed (once per launch).
    func seed(into tempo: SwipeTempo) {
        if typicalSpeed > 0 { tempo.setTypical(typicalSpeed) }
    }

    /// Re-scores the candidates with the personal turn model (part 3).
    /// `points` are the raw touch points; the shift is applied inside.
    func rescore(_ candidates: [SwipeCandidate], points: [Pt], layout: KeyboardLayout) -> [SwipeCandidate] {
        ProfileRescore.apply(candidates, points: points, profile: self, layout: layout)
    }
}

/// The angle-dependent part of the profile application, as a post-decode
/// re-score. For every candidate word it aligns the (shifted) trajectory to
/// the word's key centres — monotonic, like TraceAnalyzer — and adds the
/// negative log-likelihood of the residuals under the personal model:
/// Gaussian around the expected pass point (the centre shifted inward by the
/// expected cut for big turns), plus a skip cost for letters passed further
/// than a key width. The bonus is small next to the beam's own geometry cost
/// (weight 0.3), so it only breaks ties between near-equal words.
public enum ProfileRescore {
    /// Weight of the profile fit against the beam geometry (template cost units).
    public static let weight: Float = 0.3
    /// Turns at and above this angle get the inward centre shift.
    public static let turnAngle: Float = 108
    /// Letters further than this from the expected point pay the skip cost.
    public static let skipBeyond: Float = 1.0

    public static func apply(_ candidates: [SwipeCandidate], points raw: [Pt],
                             profile: HandwritingProfile, layout: KeyboardLayout) -> [SwipeCandidate] {
        let points = profile.shifted(raw)
        let resampled = TraceAnalyzer.resample(points)
        guard resampled.count >= 2 else { return candidates }
        let sigma = max(0.2, 0.45 * profile.spreadScale)
        let inv2s2 = 1 / (2 * sigma * sigma)

        var out: [SwipeCandidate] = []
        out.reserveCapacity(candidates.count)
        for c in candidates {
            guard let keys = layout.swipeKeys(c.word), keys.count >= 2,
                  let centers = Self.centers(of: keys, layout: layout, profile: profile) else {
                out.append(c); continue
            }
            let matched = TraceAnalyzer.align(points: resampled, keys: keys, centers: centers)
            var cost: Float = 0
            for (i, center) in centers.enumerated() {
                let pi = matched[i]
                let point: Pt
                if pi >= 0, pi < resampled.count {
                    point = resampled[pi]
                } else {
                    point = resampled.min(by: { $0.dist2(center) < $1.dist2(center) }) ?? center
                }
                let d = point.dist(center)
                cost += d * d * inv2s2
                // Skipping a letter is rare but decisive; price it like the
                // profile says it is, not like the decoder's uniform radius.
                if d > skipBeyond {
                    let p = max(profile.skipRate, 0.005)
                    cost += -Float(log(Double(p))) * min(1, (d - skipBeyond) + 0.5)
                }
            }
            // Start and end: where the finger lands relative to the first and
            // last letters, including the profile's systematic offsets.
            if let first = resampled.first, let last = resampled.last {
                let s = first.dist(Pt(centers[0].x + profile.startDX, centers[0].y + profile.startDY))
                let e = last.dist(Pt(centers[centers.count - 1].x + profile.endDX,
                                     centers[centers.count - 1].y + profile.endDY))
                cost += (s * s + e * e) * inv2s2
            }
            // Per letter, so long words are not punished for their length.
            let bonus = -weight * cost / Float(keys.count)
            out.append(SwipeCandidate(word: c.word, score: c.score + bonus,
                                      distance: c.distance, logFreq: c.logFreq, isKnown: c.isKnown))
        }
        return out.sorted { $0.score > $1.score }
    }

    /// The word's key centres with the expected corner cut applied: every
    /// letter of a turn of `turnAngle` degrees or more moves inward by the
    /// profile's cut for that angle (cal.md: centers shifted inward).
    static func centers(of keys: [Int], layout: KeyboardLayout, profile: HandwritingProfile) -> [Pt]? {
        let base = keys.map { layout.keys[$0].center }
        guard base.count >= 2 else { return nil }
        return base.enumerated().map { i, center in
            guard i > 0, i < base.count - 1 else { return center }
            let (angle, inward) = TraceAnalyzer.turn(at: i, centers: base)
            guard angle >= turnAngle else { return center }
            return center + inward * profile.cut(atAngle: angle)
        }
    }
}
