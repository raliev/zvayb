import Foundation

/// One letter of the swiped word against the trajectory: where it was matched,
/// how far the finger passed from the key centre, and how much of the miss is
/// inside the turn (a cut, the finger falls short) and across the path.
public struct LetterTrace: Equatable, Sendable {
    /// Position in the collapsed key sequence (doubles merged, as swiped).
    public var index: Int
    public var keyIndex: Int
    public var center: Pt
    /// Index into the resampled trajectory; -1 when the key had no pass.
    public var pointIndex: Int
    public var point: Pt
    /// point − center.
    public var residual: Pt
    /// Component of the residual inside the turn (+) or outside (−), key widths.
    public var along: Float
    /// Component across the path, key widths.
    public var across: Float
    /// Turn of the ideal path at this letter, degrees (0 at the ends).
    public var turnAngle: Float
    /// Unit vector pointing into the inside of the turn at this letter.
    public var inward: Pt
    public var distance: Float
    /// The word has this letter doubled ("лл"): a loop here is not a defect.
    public var repeated: Bool

    public init(index: Int, keyIndex: Int, center: Pt, pointIndex: Int, point: Pt, residual: Pt,
                along: Float, across: Float, turnAngle: Float, inward: Pt, distance: Float, repeated: Bool) {
        self.index = index; self.keyIndex = keyIndex; self.center = center; self.pointIndex = pointIndex
        self.point = point; self.residual = residual; self.along = along; self.across = across
        self.turnAngle = turnAngle; self.inward = inward; self.distance = distance; self.repeated = repeated
    }
}

/// A marked problem of one attempt, with its price in points (cal.md, «Разбор
/// попытки»). `target` is the key centre the arrow points at, when relevant.
public struct Issue: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Aligned point further than a key width from the letter.
        case skippedLetter
        /// Turn ≥ 108° with a shortfall inside it beyond half a key.
        case turnCut
        /// Turn ≥ 108° with an overshot outside; harmless until 0.8 keys.
        case overshoot
        /// First or last point further than 0.8 keys from its letter.
        case badStart, badEnd
        /// A trajectory turn > 60° where the ideal path is straight.
        case extraTurn
        /// Self-intersection outside a doubled letter.
        case loop
    }
    public var kind: Kind
    public var letterIndex: Int?
    public var point: Pt
    public var target: Pt?
    public var penalty: Float
    /// Human-readable detail for the review line, e.g. «недолёт 0.9 клавиши».
    public var detail: String

    public init(kind: Kind, letterIndex: Int?, point: Pt, target: Pt?, penalty: Float, detail: String) {
        self.kind = kind; self.letterIndex = letterIndex; self.point = point; self.target = target
        self.penalty = penalty; self.detail = detail
    }
}

/// The attempt's score (cal.md, «Баллы за попытку»).
public struct AttemptScore: Equatable, Sendable {
    /// 100 × exp(−d² / 0.5), d = mean letter distance in key widths.
    public var accuracy: Float
    /// The decoder's first choice was the swiped word.
    public var recognized: Bool
    /// Speed multiplier (1 … 1.5), 1 unless accuracy ≥ 60 and faster than typical.
    public var speedFactor: Float
    /// Penalties subtracted, points.
    public var penalties: Float
    /// accuracy × speedFactor + 20 (recognized) − penalties, 0…120.
    public var total: Float
    public var meanDistance: Float
    /// False for attempts the estimator must ignore (too short, or the word is
    /// nowhere near the trajectory — another word swiped or a slip).
    public var valid: Bool
}

/// Everything one swipe says about the handwriting.
public struct TraceAnalysis: Equatable, Sendable {
    public var letters: [LetterTrace]
    public var issues: [Issue]
    public var score: AttemptScore
    /// The trajectory resampled at 0.25 key widths, as the decoder sees it.
    public var resampled: [Pt]
    public var pathLength: Float
    /// Sum of the ideal leg lengths between the word's key centres.
    public var idealLength: Float
    /// Key widths per second, nil without times.
    public var speed: Float?
    public var loopCount: Int
    /// Speed on turns / speed on straights, nil without enough data.
    public var turnSpeedRatio: Float?
}

/// Turns a swipe of a known word into measurements: monotonic alignment of
/// letters to trajectory points (letter k binds only to points after letter
/// k−1, so the second «м» of «домашнему» is never scored by the first), the
/// residual decomposition into inside-the-turn and across-the-path parts, the
/// marked problems and the score. No state; runs in milliseconds, so the game
/// can update its progress bar after every attempt.
public enum TraceAnalyzer {
    /// Same resampling step as BeamDecoder, so measurements mean the same.
    public static let spacing: Float = 0.25
    /// A pass further than this from a key still counts as its alignment.
    static let passRadius: Float = 1.2
    static let skippedBeyond: Float = 1.0
    static let turnIssueAngle: Float = 108
    static let cutBeyond: Float = 0.5
    static let endSlop: Float = 0.8
    /// Attempts slower than this (seconds) say nothing about handwriting.
    static let minDuration: TimeInterval = 0.15
    /// Mean letter distance above this: the word is not on the trajectory.
    static let maxMeanDistance: Float = 2.5

    public static func analyze(points raw: [Pt], times: [TimeInterval]?, word: String,
                               layout: KeyboardLayout, topCandidate: String? = nil,
                               typicalSpeed: Float = 9) -> TraceAnalysis {
        let keys = layout.swipeKeys(word) ?? []
        let centers = keys.map { layout.keys[$0].center }
        let ideal = idealLength(centers)
        let resampled = resample(raw)
        let pathLength = Polyline.length(resampled)
        let speed = times.flatMap { SwipeTempo.speed(points: raw, times: $0) }

        func invalid() -> TraceAnalysis {
            TraceAnalysis(letters: [], issues: [],
                          score: AttemptScore(accuracy: 0, recognized: false, speedFactor: 1,
                                              penalties: 0, total: 0, meanDistance: 0, valid: false),
                          resampled: resampled, pathLength: pathLength, idealLength: ideal,
                          speed: speed, loopCount: 0, turnSpeedRatio: nil)
        }
        guard keys.count >= 2, resampled.count >= 2 else { return invalid() }

        let repeated = repeatedFlags(word: word, keys: keys, layout: layout)
        let matched = align(points: resampled, keys: keys, centers: centers)
        let letters = keys.indices.map { i in
            letterTrace(i: i, key: keys[i], centers: centers, matched: matched[i],
                        points: resampled, repeated: repeated[i])
        }

        let meanDistance = letters.reduce(0) { $0 + $1.distance } / Float(letters.count)
        let issues = findIssues(letters: letters, points: resampled, repeated: repeated)
        let penaltySum = issues.reduce(0) { $0 + $1.penalty }

        let accuracy = Float(100 * exp(-Double(meanDistance * meanDistance) / 0.5))
        let recognized = normalize(topCandidate ?? "") == normalize(word)
        var speedFactor: Float = 1
        if accuracy >= 60, let speed, typicalSpeed > 0 {
            speedFactor = 1 + 0.5 * min(1, max(0, speed / typicalSpeed - 1))
        }
        let total = min(120, max(0, accuracy * speedFactor + (recognized ? 20 : 0) - penaltySum))

        // Attempt filter (cal.md, «Оценка параметров» 1): too short, or the
        // word is nowhere on the trajectory — the person swiped something else.
        var valid = true
        if let times, times.count == raw.count, let first = times.first, let last = times.last,
           last - first < minDuration { valid = false }
        if meanDistance > maxMeanDistance { valid = false }

        return TraceAnalysis(letters: letters, issues: issues,
                             score: AttemptScore(accuracy: accuracy, recognized: recognized,
                                                 speedFactor: speedFactor, penalties: penaltySum,
                                                 total: total, meanDistance: meanDistance, valid: valid),
                             resampled: resampled, pathLength: pathLength, idealLength: ideal,
                             speed: speed, loopCount: issues.filter { $0.kind == .loop }.count,
                             turnSpeedRatio: turnSpeedRatio(raw: raw, times: times, letters: letters))
    }

    // MARK: Alignment

    /// Monotonic assignment of letters to resampled points: for every key the
    /// candidate points are its local distance minima within `passRadius` (or
    /// the single closest point when there is none), and letter k binds to a
    /// point strictly after letter k−1's. Returns the point index per letter
    /// (-1 = no monotonic chain reaches it).
    static func align(points: [Pt], keys: [Int], centers: [Pt]) -> [Int] {
        let n = points.count
        // Candidates per letter, sorted by trajectory index.
        var candidates: [[Int]] = []
        for center in centers {
            let d2 = (0..<n).map { points[$0].dist2(center) }
            var list: [Int] = []
            for j in 0..<n where d2[j] <= passRadius * passRadius {
                let leftOK = j == 0 || d2[j] <= d2[j - 1]
                let rightOK = j == n - 1 || d2[j] < d2[j + 1]
                if leftOK && rightOK { list.append(j) }
            }
            if list.isEmpty, let nearest = d2.indices.min(by: { d2[$0] < d2[$1] }) { list = [nearest] }
            candidates.append(list)
        }

        // DP over letters: cost = squared distance to the key centre, strictly
        // increasing point index; a running minimum over earlier candidates
        // keeps each letter linear in its candidates.
        var dp: [Float] = candidates[0].map { Float(points[$0].dist2(centers[0])) }
        var from: [[Int]] = []          // from[k][c] = index in candidates[k-1], -1 if none
        for k in 1..<keys.count {
            let center = centers[k]
            var best = [Float](repeating: .infinity, count: candidates[k].count)
            var arg = [Int](repeating: -1, count: candidates[k].count)
            for c in 0..<candidates[k].count {
                var run = Float.infinity
                var runArg = -1
                var p = 0
                while p < candidates[k - 1].count, candidates[k - 1][p] < candidates[k][c] {
                    if dp[p] < run { run = dp[p]; runArg = p }
                    p += 1
                }
                if runArg >= 0 {
                    best[c] = run + Float(points[candidates[k][c]].dist2(center))
                    arg[c] = runArg
                }
            }
            from.append(arg)
            dp = best
            guard dp.contains(where: { $0.isFinite }) else { return [Int](repeating: -1, count: keys.count) }
        }

        // Backtrack the cheapest end.
        var result = [Int](repeating: -1, count: keys.count)
        guard let lastC = dp.indices.min(by: { dp[$0] < dp[$1] }), dp[lastC].isFinite else { return result }
        var c = lastC
        for k in stride(from: keys.count - 1, through: 0, by: -1) {
            guard c >= 0, c < candidates[k].count else { break }
            result[k] = candidates[k][c]
            if k > 0 { c = from[k - 1][c] }
        }
        return result
    }

    private static func letterTrace(i: Int, key: Int, centers: [Pt], matched pointIndex: Int,
                                    points: [Pt], repeated: Bool) -> LetterTrace {
        let center = centers[i]
        let point: Pt
        var pi = pointIndex
        if pi < 0 || pi >= points.count {
            // No monotonic match: measure the closest point of the trajectory.
            pi = points.indices.min(by: { points[$0].dist2(center) < points[$1].dist2(center) }) ?? 0
        }
        point = points[pi]
        let residual = point - center

        let (angle, inward) = TraceAnalyzer.turn(at: i, centers: centers)
        let along = residual.x * inward.x + residual.y * inward.y
        let across = residual.x * (-inward.y) + residual.y * inward.x
        return LetterTrace(index: i, keyIndex: key, center: center, pointIndex: pi,
                           point: point, residual: residual, along: along, across: across,
                           turnAngle: angle, inward: inward, distance: residual.dist(Pt(0, 0)),
                           repeated: repeated)
    }

    // MARK: Issues

    private static func findIssues(letters: [LetterTrace], points: [Pt], repeated: [Bool]) -> [Issue] {
        var issues: [Issue] = []

        for l in letters {
            if l.distance > skippedBeyond {
                issues.append(Issue(kind: .skippedLetter, letterIndex: l.index, point: l.point, target: l.center,
                                    penalty: 15, detail: String(format: "пропуск буквы, %.1f клавиши", l.distance)))
            } else if l.turnAngle >= turnIssueAngle, l.along >= cutBeyond {
                let p = min(10, 5 + 5 * min(1, (l.along - cutBeyond) / 1.0))
                issues.append(Issue(kind: .turnCut, letterIndex: l.index, point: l.point, target: l.center,
                                    penalty: p, detail: String(format: "недолёт на повороте %.1f клавиши", l.along)))
            } else if l.turnAngle >= turnIssueAngle, l.along <= -cutBeyond {
                let p: Float = l.along <= -0.8 ? 3 : 0
                issues.append(Issue(kind: .overshoot, letterIndex: l.index, point: l.point, target: l.center,
                                    penalty: p, detail: String(format: "перелёт через поворот %.1f клавиши", -l.along)))
            }
        }

        if letters.count >= 2, let first = points.first, first.dist(letters[0].center) > endSlop {
            issues.append(Issue(kind: .badStart, letterIndex: 0, point: first, target: letters[0].center,
                                penalty: 10, detail: String(format: "начало мимо первой буквы, %.1f клавиши",
                                                            first.dist(letters[0].center))))
        }
        if letters.count >= 2, let last = points.last {
            let d = last.dist(letters[letters.count - 1].center)
            if d > endSlop {
                issues.append(Issue(kind: .badEnd, letterIndex: letters.count - 1, point: last,
                                    target: letters[letters.count - 1].center, penalty: 10,
                                    detail: String(format: "конец мимо последней буквы, %.1f клавиши", d)))
            }
        }

        // Extra turns: the path bends > 60° where the ideal path is straight.
        if points.count >= 3 {
            var marked = 0
            var i = 1
            while i < points.count - 1, marked < 5 {
                defer { i += 1 }
                let v1 = points[i] - points[i - 1]
                let v2 = points[i + 1] - points[i]
                guard v1.dist(Pt(0, 0)) > 0.05, v2.dist(Pt(0, 0)) > 0.05 else { continue }
                let u1 = unit(v1), u2 = unit(v2)
                let a = acos(min(1, max(-1, u1.x * u2.x + u1.y * u2.y))) * 180 / .pi
                guard a > 60 else { continue }
                // The ideal direction change nearest this point must be small,
                // and not at a doubled letter (where a loop is normal).
                guard let near = letters.min(by: { abs($0.pointIndex - i) < abs($1.pointIndex - i) }),
                      near.turnAngle < 20, !near.repeated else { continue }
                issues.append(Issue(kind: .extraTurn, letterIndex: near.index, point: points[i], target: nil,
                                    penalty: 5, detail: String(format: "лишний поворот %.0f°", a)))
                marked += 1
                i += 4   // one mark per bend, not per point of it
            }
        }

        // Loops: self-intersections of the trajectory outside doubled letters.
        for c in selfIntersections(points, letters: letters) {
            issues.append(Issue(kind: .loop, letterIndex: nil, point: c, target: nil,
                                penalty: 5, detail: "петля траектории"))
        }
        return issues
    }

    /// Intersection points of non-adjacent trajectory segments, ignoring ones
    /// near a doubled letter (a deliberate loop there is normal) and merging
    /// crossings closer than 0.3 keys.
    static func selfIntersections(_ points: [Pt], letters: [LetterTrace]) -> [Pt] {
        guard points.count >= 5 else { return [] }
        let doubles = letters.filter(\.repeated).map(\.center)
        var found: [Pt] = []
        for i in 0..<(points.count - 3) {
            for j in (i + 2)..<(points.count - 1) {
                guard let x = segmentIntersection(points[i], points[i + 1], points[j], points[j + 1]) else { continue }
                if doubles.contains(where: { $0.dist(x) < 0.8 }) { continue }
                if !found.contains(where: { $0.dist(x) < 0.3 }) { found.append(x) }
            }
        }
        return found
    }

    /// Intersection of segments ab and cd, nil if they don't cross.
    static func segmentIntersection(_ a: Pt, _ b: Pt, _ c: Pt, _ d: Pt) -> Pt? {
        let r = b - a, s = d - c
        let denom = r.x * s.y - r.y * s.x
        guard abs(denom) > 1e-6 else { return nil }
        let t = ((c.x - a.x) * s.y - (c.y - a.y) * s.x) / denom
        let u = ((c.x - a.x) * r.y - (c.y - a.y) * r.x) / denom
        guard t > 0.02, t < 0.98, u > 0.02, u < 0.98 else { return nil }
        return Pt(a.x + r.x * t, a.y + r.y * t)
    }

    // MARK: Speed on turns vs straights

    /// Median speed of the raw points around turn letters, over the overall
    /// speed; nil without times or without turns.
    static func turnSpeedRatio(raw: [Pt], times: [TimeInterval]?, letters: [LetterTrace]) -> Float? {
        guard let times, times.count == raw.count, raw.count >= 5,
              let first = times.first, let last = times.last, last - first > 0.05 else { return nil }
        let overall = Polyline.length(raw) / Float(last - first)
        guard overall > 0 else { return nil }
        var ratios: [Float] = []
        for l in letters where l.turnAngle >= turnIssueAngle {
            // Raw point closest to the turn letter.
            guard let i = raw.indices.min(by: { raw[$0].dist2(l.center) < raw[$1].dist2(l.center) }) else { continue }
            let lo = max(0, i - 2), hi = min(raw.count - 1, i + 2)
            guard hi > lo else { continue }
            let len = (lo..<hi).reduce(0) { $0 + raw[$1 + 1].dist(raw[$1]) }
            let dt = times[hi] - times[lo]
            guard dt > 0.01 else { continue }
            ratios.append(len / Float(dt) / overall)
        }
        guard !ratios.isEmpty else { return nil }
        ratios.sort()
        return ratios[ratios.count / 2]
    }

    // MARK: Helpers

    /// Turn angle (degrees) of the ideal path at letter i, and the unit vector
    /// pointing into the inside of the turn. Ends report angle 0 and the
    /// direction along the first/last leg. Shared with the decoder's
    /// profile-aware rescoring, so both see the same geometry.
    public static func turn(at i: Int, centers: [Pt]) -> (angle: Float, inward: Pt) {
        guard !centers.isEmpty else { return (0, Pt(1, 0)) }
        let center = centers[min(i, centers.count - 1)]
        if i == 0 {
            return (0, unit(centers.count > 1 ? centers[1] - centers[0] : Pt(1, 0)))
        } else if i == centers.count - 1 {
            return (0, unit(center - centers[i - 1]))
        }
        let u = unit(center - centers[i - 1])
        let v = unit(centers[i + 1] - center)
        let angle = acos(min(1, max(-1, u.x * v.x + u.y * v.y))) * 180 / .pi
        let mid = (centers[i - 1] + centers[i + 1]) * 0.5
        var inward = unit(mid - center)
        if inward.x == 0, inward.y == 0 {
            // Degenerate (straight-back turn): any perpendicular to the way in.
            inward = Pt(-u.y, u.x)
        }
        return (angle, inward)
    }

    static func resample(_ points: [Pt]) -> [Pt] {
        guard points.count >= 2 else { return points }
        let len = Polyline.length(points)
        let n = max(8, min(240, Int(len / spacing) + 1))
        return Polyline.resample(points, count: n)
    }

    static func idealLength(_ centers: [Pt]) -> Float {
        guard centers.count > 1 else { return 0 }
        var len: Float = 0
        for i in 1..<centers.count { len += centers[i].dist(centers[i - 1]) }
        return len
    }

    /// Whether each collapsed key comes from a doubled letter in the word
    /// ("класс" -> к л а с with the "с" repeated).
    static func repeatedFlags(word: String, keys: [Int], layout: KeyboardLayout) -> [Bool] {
        var chars: [Character] = []
        for c in word.lowercased() where c != "-" && c != "'" { chars.append(c) }
        var flags = [Bool](repeating: false, count: keys.count)
        var ki = 0
        var i = 0
        while i < chars.count, ki < keys.count {
            var j = i
            while j < chars.count, layout.keyIndex(for: chars[j]) == keys[ki] { j += 1 }
            if j - i >= 2 { flags[ki] = true }
            i = j
            ki += 1
        }
        return flags
    }

    /// Unit vector of `v`; (0, 0) for a zero vector. Public because the
    /// offline tools (`swipe-type --profile`) build the same geometry.
    public static func unit(_ v: Pt) -> Pt {
        let l = (v.x * v.x + v.y * v.y).squareRoot()
        guard l > 1e-6 else { return Pt(0, 0) }
        return Pt(v.x / l, v.y / l)
    }

    /// е/ё and ъ/ь are one swipe (the keyboard's aliases), so they must not
    /// count as differences.
    public static func normalize(_ w: String) -> String {
        w.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "ъ", with: "ь")
    }
}
