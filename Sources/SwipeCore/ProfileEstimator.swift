import Foundation

/// One traced swipe with its provenance: game attempts count fully (weight 1),
/// journal swipes only half (weight 0.5) — they were written in a hurry and
/// their spread and cuts come out biased low (cal.md, «Оценка параметров» 3).
public struct TracedAttempt: Sendable {
    public var analysis: TraceAnalysis
    public var weight: Float
    public var fromJournal: Bool
    /// Session the attempt came from, for the homogeneity split.
    public var session: String
    public init(analysis: TraceAnalysis, weight: Float = 1, fromJournal: Bool = false, session: String = "") {
        self.analysis = analysis; self.weight = weight; self.fromJournal = fromJournal; self.session = session
    }
}

/// Robust statistics helpers: Huber mean and 1.4826×MAD spread (cal.md,
/// «Оценка параметров»). Weights multiply the Huber weights; the MAD uses the
/// unweighted median (simplification, noted in ASSUMPTIONS.md).
public enum Robust {
    public static func huberMean(_ values: [Float], weights: [Float]? = nil, delta: Float = 1.345) -> Float {
        guard !values.isEmpty else { return 0 }
        let w = weights ?? [Float](repeating: 1, count: values.count)
        // Start from the median: with a zero MAD the weighted mean would sit
        // between the inliers and the outlier and never get back.
        var mean = median(values)
        let scale = max(madSpread(values), 1e-6)
        for _ in 0..<3 {
            var num: Float = 0, den: Float = 0
            for i in values.indices {
                let r = abs(values[i] - mean)
                let weight = w[i] * min(1, delta * scale / max(r, 1e-9))
                num += weight * values[i]
                den += weight
            }
            guard den > 0 else { break }
            mean = num / den
        }
        return mean
    }

    static func weightedMean(_ values: [Float], _ w: [Float]) -> Float {
        var num: Float = 0, den: Float = 0
        for i in values.indices { num += w[i] * values[i]; den += w[i] }
        return den > 0 ? num / den : 0
    }

    /// 1.4826 × median(|x − median(x)|): the MAD turned into a σ estimate for
    /// a normal, so it can be compared with the defaults.
    public static func madSpread(_ values: [Float]) -> Float {
        guard values.count >= 3 else { return 0 }
        let med = median(values)
        let devs = values.map { abs($0 - med) }
        return 1.4826 * median(devs)
    }

    static func spread(_ values: [Float], _ w: [Float]) -> Float { madSpread(values) }

    public static func median(_ values: [Float]) -> Float {
        let s = values.sorted()
        let n = s.count
        guard n > 0 else { return 0 }
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// Standard error of a mean given a σ estimate and an effective n.
    public static func se(sigma: Float, n: Float) -> Float {
        n > 0 ? sigma / n.squareRoot() : 0
    }
}

/// Builds a HandwritingProfile from traced attempts (cal.md, «Оценка
/// параметров»). Pure function: the same attempts always give the same
/// profile, so the estimator can be tested and replayed offline.
public enum ProfileEstimator {
    /// Shrinkage prior strength: a group is pulled toward its prior with the
    /// weight of n0 observations (cal.md: n0 = 10).
    public static let priorN: Float = 10
    /// Smallest turn that counts toward the cut curve (bucket 0–45°).
    static let minCutAngle: Float = 15

    public static func estimate(attempts: [TracedAttempt], language: String = "ru") -> HandwritingProfile {
        var profile = HandwritingProfile(language: language)
        let valid = attempts.filter { $0.analysis.score.valid && !$0.analysis.letters.isEmpty }
        guard !valid.isEmpty else { return profile }

        // Collect the samples per group: value + weight.
        var aim: [Int: [(Float, Float, Float)]] = [:]      // row -> [(dx, dy, weight)]
        var along: [Float] = [], across: [Float] = []
        var cuts: [Int: [(Float, Float)]] = [:]            // bucket -> [(cut, weight)]
        var starts: [(Float, Float, Float)] = []           // (dx, dy, weight)
        var ends: [(Float, Float, Float)] = []
        var speeds: [(Float, Float)] = []                  // (speed, weight)
        var turnRatios: [(Float, Float)] = []
        var pathRatios: [(Float, Float)] = []
        var loopSwipes: Float = 0, loopTotal: Float = 0
        var skipped: Float = 0, totalLetters: Float = 0
        var edgeL: [(Float, Float, Float)] = [], edgeR: [(Float, Float, Float)] = []

        for a in valid {
            let t = a.analysis
            for l in t.letters {
                let row = HandwritingProfile.row(forY: l.center.y)
                aim[row, default: []].append((l.residual.x, l.residual.y, a.weight))
                totalLetters += a.weight
                if l.distance > TraceAnalyzer.skippedBeyond { skipped += a.weight }
                // Random spread: only from letters without a big turn, where
                // the systematic cut does not pollute the residual.
                if l.turnAngle < 45 {
                    along.append(l.along)
                    across.append(l.across)
                }
                // From 15°: below it the bisector (and so the inside of the
                // turn) is not defined well enough to tell a cut from noise.
                if l.turnAngle >= minCutAngle, l.distance <= TraceAnalyzer.skippedBeyond {
                    let bucket = HandwritingProfile.cutBucket(forAngle: l.turnAngle)
                    // The cut is the shortfall inside the turn; a negative
                    // along (overshoot) says nothing about the cut.
                    cuts[bucket, default: []].append((max(0, l.along), a.weight))
                }
                if l.center.x < 1 { edgeL.append((l.residual.x, l.residual.y, a.weight)) }
                if l.center.x > 10 { edgeR.append((l.residual.x, l.residual.y, a.weight)) }
            }
            if let first = t.resampled.first {
                starts.append((first.x - t.letters[0].center.x, first.y - t.letters[0].center.y, a.weight))
            }
            if let last = t.resampled.last {
                ends.append((last.x - t.letters[t.letters.count - 1].center.x,
                             last.y - t.letters[t.letters.count - 1].center.y, a.weight))
            }
            if let s = t.speed, s > 0 { speeds.append((s, a.weight)) }
            if let r = t.turnSpeedRatio { turnRatios.append((r, a.weight)) }
            if t.idealLength > 0 { pathRatios.append((t.pathLength / t.idealLength, a.weight)) }
            loopTotal += a.weight
            if t.loopCount > 0 { loopSwipes += a.weight }
        }

        // 1. Aim offset per row: Huber mean, shrunk to zero.
        profile.aim = (0..<3).map { row -> HandwritingProfile.RowAim in
            let samples = aim[row] ?? []
            let neff = effN(samples)
            let dx = shrink(mean: Robust.huberMean(samples.map { $0.0 }, weights: samples.map { $0.2 }),
                            n: Float(neff), prior: 0)
            let dy = shrink(mean: Robust.huberMean(samples.map { $0.1 }, weights: samples.map { $0.2 }),
                            n: Float(neff), prior: 0)
            record(&profile, "aim.row.\(row)", n: neff,
                   sigma: Robust.madSpread(samples.map { $0.0 }),
                   se: Robust.se(sigma: Robust.madSpread(samples.map { $0.0 }), n: Float(neff)),
                   samples: samples.map { $0.0 })
            return HandwritingProfile.RowAim(row: row, dx: dx, dy: dy, n: neff)
        }

        // 2. Random aim spread.
        profile.sigmaAlong = max(0.1, Robust.madSpread(along))
        profile.sigmaAcross = max(0.1, Robust.madSpread(across))
        record(&profile, "spread", n: along.count,
               sigma: (profile.sigmaAlong + profile.sigmaAcross) / 2,
               se: Robust.se(sigma: (profile.sigmaAlong + profile.sigmaAcross) / 2, n: Float(along.count)),
               samples: along)

        // 3. Turn cut per angle bucket, shrunk to zero, monotone.
        for bucket in 0..<4 {
            let samples = cuts[bucket] ?? []
            let neff = effN2(samples)
            let mean = Robust.huberMean(samples.map { $0.0 }, weights: samples.map { $0.1 })
            let cut = shrink(mean: mean, n: Float(neff), prior: 0)
            profile.cuts[bucket].cut = cut
            profile.cuts[bucket].n = neff
            record(&profile, "cut.\(bucket)", n: neff,
                   sigma: Robust.madSpread(samples.map { $0.0 }),
                   se: Robust.se(sigma: Robust.madSpread(samples.map { $0.0 }), n: Float(neff)),
                   samples: samples.map { $0.0 })
        }
        monotoneCuts(&profile)

        // 4. Start and end.
        let startNe = effN(starts), endNe = effN(ends)
        let startMean = (Robust.huberMean(starts.map { $0.0 }, weights: starts.map { $0.2 }),
                         Robust.huberMean(starts.map { $0.1 }, weights: starts.map { $0.2 }))
        profile.startDX = shrink(mean: startMean.0, n: Float(startNe), prior: 0)
        profile.startDY = shrink(mean: startMean.1, n: Float(startNe), prior: 0)
        let endMean = (Robust.huberMean(ends.map { $0.0 }, weights: ends.map { $0.2 }),
                       Robust.huberMean(ends.map { $0.1 }, weights: ends.map { $0.2 }))
        profile.endDX = shrink(mean: endMean.0, n: Float(endNe), prior: 0)
        profile.endDY = shrink(mean: endMean.1, n: Float(endNe), prior: 0)
        record(&profile, "start", n: startNe,
               sigma: Robust.madSpread(starts.map { $0.0 }),
               se: Robust.se(sigma: Robust.madSpread(starts.map { $0.0 }), n: Float(startNe)),
               samples: starts.map { $0.0 })
        record(&profile, "end", n: endNe,
               sigma: Robust.madSpread(ends.map { $0.0 }),
               se: Robust.se(sigma: Robust.madSpread(ends.map { $0.0 }), n: Float(endNe)),
               samples: ends.map { $0.0 })

        // 5. Skip rate: binomial over letters, shrunk to the 5% prior.
        // Letters of journal swipes count half, like everything else.
        profile.skipRate = (skipped + priorN * 0.05) / (totalLetters + priorN)
        record(&profile, "skip", n: Int(totalLetters.rounded()),
               sigma: 0.05,
               se: (profile.skipRate * (1 - profile.skipRate) / Float(max(totalLetters, 1))).squareRoot(),
               samples: [])

        // 6. Speed and its spread.
        let speedNe = effN2(speeds)
        let speedMean = Robust.huberMean(speeds.map { $0.0 }, weights: speeds.map { $0.1 })
        if speedMean > 0 {
            profile.typicalSpeed = speedMean
            profile.speedSpread = min(1, Robust.madSpread(speeds.map { $0.0 }) / speedMean)
        }
        if !turnRatios.isEmpty {
            profile.turnSpeedRatio = Robust.median(turnRatios.map { $0.0 })
        }
        record(&profile, "speed", n: speedNe,
               sigma: Robust.madSpread(speeds.map { $0.0 }),
               se: Robust.se(sigma: Robust.madSpread(speeds.map { $0.0 }), n: Float(speedNe)),
               samples: speeds.map { $0.0 })

        // 7. Path ratio and loops.
        let pathNe = effN2(pathRatios)
        profile.pathRatio = Robust.huberMean(pathRatios.map { $0.0 }, weights: pathRatios.map { $0.1 })
        if loopTotal > 0 {
            profile.loopRate = (loopSwipes + priorN * 0.1) / (loopTotal + priorN)
        }
        record(&profile, "path", n: pathNe,
               sigma: Robust.madSpread(pathRatios.map { $0.0 }),
               se: Robust.se(sigma: Robust.madSpread(pathRatios.map { $0.0 }), n: Float(pathNe)),
               samples: pathRatios.map { $0.0 })

        // Edges of the keyboard: their own aim groups.
        for (name, samples) in [("edge.left", edgeL), ("edge.right", edgeR)] {
            record(&profile, "aim.\(name)", n: effN(samples),
                   sigma: Robust.madSpread(samples.map { $0.0 }),
                   se: Robust.se(sigma: Robust.madSpread(samples.map { $0.0 }), n: Float(effN(samples))),
                   samples: samples.map { $0.0 })
        }

        profile.updatedAt = Date()
        return profile
    }

    // MARK: Shrinkage and monotonicity

    /// Effective number of observations: journal swipes count half (cal.md:
    /// their spread and cuts come out biased low), so weights sum into n.
    static func effN(_ samples: [(Float, Float, Float)]) -> Int {
        Int(samples.reduce(Float(0)) { $0 + $1.2 }.rounded())
    }
    static func effN2(_ samples: [(Float, Float)]) -> Int {
        Int(samples.reduce(Float(0)) { $0 + $1.1 }.rounded())
    }

    /// Pulls a group mean toward the prior with the weight of `priorN`
    /// observations (cal.md: n0 = 10 per group).
    static func shrink(mean: Float, n: Float, prior: Float) -> Float {
        (n * mean + priorN * prior) / (n + priorN)
    }

    /// Cuts grow with the angle by construction: each bucket is at least the
    /// previous one (cal.md: monotone smoothing of the 0–45–90–135–180 curve).
    static func monotoneCuts(_ profile: inout HandwritingProfile) {
        for i in 1..<profile.cuts.count where profile.cuts[i].cut < profile.cuts[i - 1].cut {
            profile.cuts[i].cut = profile.cuts[i - 1].cut
        }
    }

    // MARK: Group stats

    static func record(_ profile: inout HandwritingProfile, _ key: String, n: Int, sigma: Float, se: Float,
                       samples: [Float]) {
        var stat = HandwritingProfile.GroupStat(n: n, sigma: sigma, se: se)
        if n >= 8 {
            // Consistency (cal.md): the even and odd attempts of a group must
            // agree within two SE, otherwise the group mixes two handwritings.
            var even: [Float] = [], odd: [Float] = []
            for (i, s) in samples.enumerated() { if i % 2 == 0 { even.append(s) } else { odd.append(s) } }
            if even.count >= 4, odd.count >= 4 {
                let me = Robust.huberMean(even), mo = Robust.huberMean(odd)
                let see = Robust.se(sigma: Robust.madSpread(even), n: Float(even.count))
                let seo = Robust.se(sigma: Robust.madSpread(odd), n: Float(odd.count))
                let combined = (see * see + seo * seo).squareRoot()
                stat.homogeneous = abs(me - mo) <= 2 * combined
            }
        }
        profile.stats[key] = stat
    }
}

/// The progress bar (cal.md, «Прогресс-бар»): per group the goal σ, SE and n,
/// and how close the estimate is. The bar fills with min(n/goalN, goalSE/SE);
/// a group is "done" when the bar is full, σ is under its goal and the group
/// is consistent.
public struct GroupProgress: Equatable, Sendable {
    public var key: String
    public var n: Int
    public var goalN: Int
    public var se: Float
    public var goalSE: Float
    public var goalSigma: Float
    public var sigma: Float
    public var progress: Float
    public var homogeneous: Bool?

    /// Enough data: n and SE at their goals, and the halves agree. A σ above
    /// the assumed one is the person's handwriting, not missing data: it only
    /// means more observations are needed to reach the SE goal.
    public var done: Bool {
        progress >= 1 && (homogeneous ?? true)
    }
}

public enum CalibrationProgress {
    /// Per-group goals from cal.md: (σ, SE, n).
    public static let goals: [String: (sigma: Float, se: Float, n: Int)] = [
        "aim.row.0": (0.3, 0.05, 36),
        "aim.row.1": (0.3, 0.05, 36),
        "aim.row.2": (0.3, 0.05, 36),
        "spread": (0.3, 0.03, 50),           // SE = 10% of σ
        "cut.0": (0.35, 0.1, 12),
        "cut.1": (0.35, 0.1, 12),
        "cut.2": (0.35, 0.1, 12),
        "cut.3": (0.35, 0.1, 12),
        "start": (0.35, 0.1, 12),
        "end": (0.35, 0.1, 12),
        "speed": (1.8, 0.45, 16),            // σ = 20%, SE = 5% of typical speed
        "skip": (0.05, 0.02, 120),           // binomial at p = 0.05
        "aim.edge.left": (0.3, 0.1, 10),
        "aim.edge.right": (0.3, 0.1, 10),
        "path": (0.1, 0.03, 20),
    ]

    public static func progress(profile: HandwritingProfile) -> [GroupProgress] {
        goals.map { key, goal in
            let stat = profile.stats[key] ?? HandwritingProfile.GroupStat()
            // cal.md: the speed SE goal is 5% of the person's own speed.
            let goalSE = key == "speed" ? max(goal.se, 0.05 * profile.typicalSpeed) : goal.se
            let nProgress = goal.n > 0 ? Float(stat.n) / Float(goal.n) : 1
            let seProgress = stat.se > 0 ? goalSE / stat.se : 1
            return GroupProgress(key: key, n: stat.n, goalN: goal.n, se: stat.se, goalSE: goalSE,
                                 goalSigma: goal.sigma, sigma: stat.sigma,
                                 // Both goals must be met: a small SE does not
                                 // make up for too few observations.
                                 progress: min(1, nProgress, seProgress),
                                 homogeneous: stat.homogeneous)
        }
        .sorted { $0.key < $1.key }
    }

    /// Overall progress: the mean of the groups that have data, 0…1.
    public static func overall(profile: HandwritingProfile) -> Float {
        let entries = progress(profile: profile).filter { $0.n > 0 }
        guard !entries.isEmpty else { return 0 }
        return entries.reduce(0) { $0 + $1.progress } / Float(entries.count)
    }
}
