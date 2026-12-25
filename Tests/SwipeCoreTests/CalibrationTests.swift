import XCTest
@testable import SwipeCore

/// The calibration pipeline of cal.md: word sets, sessions, the trace
/// analyzer, the profile estimator, the profile model and its application.
/// Everything here is pure SwipeCore — the iOS game and the offline
/// `swipe-calibrate` tool are thin shells over these functions.
final class CalibrationTests: XCTestCase {
    let layout = KeyboardLayout.russian

    /// The word's key centres as the ideal path.
    func path(_ word: String) -> [Pt] {
        let l = layout
        return (l.swipeKeys(word) ?? []).map { l.keys[$0].center }
    }

    /// A swipe of `word` at constant `speed` (key widths per second), offset
    /// from the key centres by `offset`, timed in milliseconds like the game
    /// records them.
    func trace(_ word: String, offset: Pt = Pt(0, 0), speed: Float = 10) -> (points: [Pt], times: [TimeInterval]) {
        let raw = Polyline.resample(path(word), count: 60)
        let pts = raw.map { Pt($0.x + offset.x, $0.y + offset.y) }
        let total = Polyline.length(pts)
        let times = (0..<pts.count).map { total > 0 ? Double($0) * Double(total / speed) / Double(pts.count - 1) : 0 }
        return (pts, times)
    }

    func analysis(_ word: String, offset: Pt = Pt(0, 0), speed: Float = 10,
                  top: String? = nil, typical: Float = 9) -> TraceAnalysis {
        let t = trace(word, offset: offset, speed: speed)
        return TraceAnalyzer.analyze(points: t.points, times: t.times, word: word, layout: layout,
                                     topCandidate: top ?? word, typicalSpeed: typical)
    }

    func traced(_ word: String, offset: Pt = Pt(0, 0), speed: Float = 10) -> TracedAttempt {
        TracedAttempt(analysis: analysis(word, offset: offset, speed: speed))
    }

    // MARK: Word sets

    func testWordSetSizes() {
        XCTAssertEqual(CalibrationWords.russian.count, 28)
        XCTAssertEqual(CalibrationWords.english.count, 24)
        XCTAssertEqual(CalibrationWords.words(language: "EN"), CalibrationWords.english)
        XCTAssertEqual(CalibrationWords.words(language: "ru"), CalibrationWords.russian)
    }

    func testEveryCalibrationWordIsSwipeable() {
        // A typo in the word list would make a word unswipeable (cal.md: the
        // sets cover the alphabet, so they must also exist on the keyboard).
        XCTAssertTrue(CalibrationWords.check(layout: layout, words: CalibrationWords.russian).isEmpty)
        XCTAssertTrue(CalibrationWords.check(layout: .english, words: CalibrationWords.english).isEmpty)
    }

    func testWordSetsCoverTheAlphabet() {
        XCTAssertTrue(WordCoverage.of(words: CalibrationWords.russian, layout: layout)
            .missingLetters(layout: layout).isEmpty)
        XCTAssertTrue(WordCoverage.of(words: CalibrationWords.english, layout: .english)
            .missingLetters(layout: .english).isEmpty)
    }

    func testWordCoverageCounts() {
        let ru = WordCoverage.of(words: CalibrationWords.russian, layout: layout)
        XCTAssertEqual(ru.wordCount, 28)
        XCTAssertEqual(ru.longestWord, 10)   // признаться
        XCTAssertFalse(ru.doubles.isEmpty)   // сообщать-класс-расскажешь...
        XCTAssertFalse(ru.turnBuckets.isEmpty)
        let en = WordCoverage.of(words: CalibrationWords.english, layout: .english)
        XCTAssertEqual(en.wordCount, 24)
        XCTAssertTrue(en.doubles.contains("puzzle"))
    }

    // MARK: Sessions

    func testSessionIsDeterministic() {
        let a = CalibrationSession.make(language: "ru", seed: 42)
        let b = CalibrationSession.make(language: "ru", seed: 42)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, CalibrationSession.make(language: "ru", seed: 43))
    }

    func testSessionShape() {
        // cal.md: one round is 28 RU / 24 EN swipes (the progress table counts
        // 28 starts and 28 speed samples per round); the two rounds give every
        // word its two attempts.
        for (lang, count) in [("ru", 28), ("en", 24)] {
            let s = CalibrationSession.make(language: lang, seed: 7)
            XCTAssertEqual(s.rounds.count, 2)
            XCTAssertFalse(s.rounds[0].feedback)   // round 1: blind
            XCTAssertTrue(s.rounds[1].feedback)    // round 2: feedback on
            for round in s.rounds {
                XCTAssertEqual(round.words.count, count)
                XCTAssertEqual(Set(round.words).count, count, "each word exactly once per round")
            }
            XCTAssertEqual(Set(s.rounds[0].words), Set(s.rounds[1].words), "same set, other order")
            XCTAssertNotEqual(s.rounds[0].words, s.rounds[1].words, "orders differ")
            XCTAssertEqual(s.totalAttempts, 2 * count)
        }
    }

    // MARK: TraceAnalyzer

    func testCleanSwipeScoresHigh() {
        let a = analysis("привет", speed: 4)
        XCTAssertTrue(a.score.valid)
        XCTAssertGreaterThan(a.score.accuracy, 90)
        XCTAssertTrue(a.score.recognized)
        // Slow and clean: no speed bonus, no penalties, +20 for recognized.
        XCTAssertEqual(a.score.speedFactor, 1)
        XCTAssertEqual(a.score.penalties, 0)
        XCTAssertGreaterThan(a.score.total, 100)
        XCTAssertLessThanOrEqual(a.score.total, 120)
    }

    func testSpeedBonusOnlyWhenAccurate() {
        // Fast but sloppy: accuracy under 60, so no speed bonus.
        let a = analysis("привет", offset: Pt(1.2, 0.6), speed: 30)
        XCTAssertLessThan(a.score.accuracy, 60)
        XCTAssertEqual(a.score.speedFactor, 1)
        // Fast and accurate: bonus up to 1.5.
        let b = analysis("привет", speed: 30)
        XCTAssertGreaterThan(b.score.accuracy, 60)
        XCTAssertGreaterThan(b.score.speedFactor, 1)
        XCTAssertLessThanOrEqual(b.score.speedFactor, 1.5)
    }

    func testAttemptsTooShortOrFarAreInvalid() {
        // times.count must match points.count for the duration check.
        let short = TraceAnalyzer.analyze(points: path("привет"),
                                          times: [0, 0.02, 0.04, 0.06, 0.08, 0.10],
                                          word: "привет", layout: layout)
        XCTAssertFalse(short.score.valid)
        // The word is nowhere near the trajectory: swiped something else.
        let far = TraceAnalyzer.analyze(points: [Pt(0, 30), Pt(4, 30), Pt(8, 30), Pt(11, 30)],
                                        times: [0, 0.3, 0.6, 0.9], word: "привет", layout: layout)
        XCTAssertFalse(far.score.valid)
        XCTAssertGreaterThan(far.score.meanDistance, 2.5)
    }

    func testSkippedLetterIssue() {
        let a = analysis("привет", offset: Pt(1.6, 0))
        XCTAssertTrue(a.issues.contains { $0.kind == .skippedLetter })
        // Within a key width of the centre: no skip.
        let b = analysis("привет", offset: Pt(0.5, 0))
        XCTAssertFalse(b.issues.contains { $0.kind == .skippedLetter })
    }

    func testDoubledLetterFlag() {
        let a = analysis("класс")
        XCTAssertEqual(a.letters.count, 4)   // к л а с — the "сс" collapses
        XCTAssertFalse(a.letters[0].repeated)
        XCTAssertTrue(a.letters[3].repeated)
        // Loop detection must not fire on a clean trace, even of a word with
        // a doubled letter (a loop there is normal handwriting, cal.md).
        XCTAssertEqual(a.loopCount, 0)
    }

    func testLetterAlignmentIsMonotonic() {
        // "сообщение" collapses "оо": the second о must bind after the first.
        let a = analysis("сообщение")
        XCTAssertEqual(a.letters.count, 8)
        let indices = a.letters.map(\.pointIndex)
        XCTAssertTrue(indices.allSatisfy { $0 >= 0 })
        for i in 1..<indices.count {
            XCTAssertGreaterThan(indices[i], indices[i - 1], "letter \(i) must bind after letter \(i - 1)")
        }
    }

    func testTurnGeometry() {
        // Right then up: a 90° turn, inward points into the corner.
        let (angle, inward) = TraceAnalyzer.turn(at: 1, centers: [Pt(0, 0), Pt(1, 0), Pt(1, 1)])
        XCTAssertEqual(angle, 90, accuracy: 1e-3)
        XCTAssertEqual(inward.x, -0.7071, accuracy: 1e-3)
        XCTAssertEqual(inward.y, 0.7071, accuracy: 1e-3)
        // Ends: no turn, inward along the leg.
        let (first, inFirst) = TraceAnalyzer.turn(at: 0, centers: [Pt(0, 0), Pt(1, 0), Pt(1, 1)])
        XCTAssertEqual(first, 0)
        XCTAssertEqual(inFirst, Pt(1, 0))
        // Straight through: 0° and a defined (perpendicular) inward.
        let (straight, inStraight) = TraceAnalyzer.turn(at: 1, centers: [Pt(0, 0), Pt(1, 0), Pt(2, 0)])
        XCTAssertEqual(straight, 0, accuracy: 1e-3)
        XCTAssertEqual(abs(inStraight.x) + abs(inStraight.y), 1, accuracy: 1e-3)
        // A reversal: 180°, inward points back along the way in.
        let (back, inBack) = TraceAnalyzer.turn(at: 1, centers: [Pt(0, 0), Pt(1, 0), Pt(0, 0)])
        XCTAssertEqual(back, 180, accuracy: 1e-2)
        XCTAssertEqual(inBack.x, -1, accuracy: 1e-2)
    }

    func testNormalizeMergesЁё() {
        XCTAssertEqual(TraceAnalyzer.normalize("ЩЁТКА"), "щетка")
        XCTAssertEqual(TraceAnalyzer.normalize("Подъезд"), "подьезд")
    }

    // MARK: Profile model

    func testFreshProfileShape() {
        let p = HandwritingProfile(language: "en")
        XCTAssertEqual(p.language, "en")
        XCTAssertEqual(p.version, HandwritingProfile.formatVersion)
        XCTAssertEqual(p.aim.count, 3)
        XCTAssertEqual(p.cuts.count, 4)
        XCTAssertEqual(p.cuts.map(\.angle), HandwritingProfile.cutBucketAngles)
    }

    func testShiftRemovesAimOffset() throws {
        var p = HandwritingProfile(language: "ru")
        p.aim[0] = HandwritingProfile.RowAim(row: 0, dx: 0.4, dy: 0.1)
        // Top row (y ≤ 0.75): shifted by the row's offset.
        let moved = try XCTUnwrap(p.shifted([Pt(5, 0.5)]).first)
        XCTAssertEqual(moved.x, 4.6, accuracy: 1e-5)
        XCTAssertEqual(moved.y, 0.4, accuracy: 1e-5)
        // Middle row: untouched.
        XCTAssertEqual(p.shifted([Pt(5, 2.25)]).first, Pt(5, 2.25))
        // A profile without offsets is the identity (and cheap: same array).
        let fresh = HandwritingProfile(language: "ru")
        let pts = [Pt(1, 2), Pt(3, 4)]
        XCTAssertEqual(fresh.shifted(pts), pts)
    }

    func testAimInterpolatesBetweenRows() {
        var p = HandwritingProfile(language: "ru")
        p.aim[0] = HandwritingProfile.RowAim(row: 0, dx: 0)
        p.aim[1] = HandwritingProfile.RowAim(row: 1, dx: 1)
        p.aim[2] = HandwritingProfile.RowAim(row: 2, dx: 2)
        // Row centres 0.75 / 2.25 / 3.75: halfway between rows 0 and 1.
        XCTAssertEqual(p.aimOffset(atY: 1.5).dx, 0.5, accuracy: 1e-4)
        XCTAssertEqual(p.aimOffset(atY: 0.2).dx, 0, accuracy: 1e-4)   // clamped
        XCTAssertEqual(p.aimOffset(atY: 5).dx, 2, accuracy: 1e-4)     // clamped
    }

    func testCutCurveIsMonotoneAndClamped() {
        var p = HandwritingProfile(language: "ru")
        p.cuts[0].cut = 0.1
        p.cuts[1].cut = 0.2
        p.cuts[2].cut = 0.3
        p.cuts[3].cut = 0.6
        XCTAssertEqual(p.cut(atAngle: 0), 0, accuracy: 1e-4)
        XCTAssertEqual(p.cut(atAngle: 22), 0.1, accuracy: 1e-4)
        XCTAssertEqual(p.cut(atAngle: 45), 0.1 + 0.1 * Float(45 - 22) / Float(67 - 22), accuracy: 1e-3)
        XCTAssertEqual(p.cut(atAngle: 112), 0.3, accuracy: 1e-4)
        XCTAssertEqual(p.cut(atAngle: 157), 0.6, accuracy: 1e-4)
        XCTAssertEqual(p.cut(atAngle: 180), 0.6, accuracy: 1e-4)
        var last: Float = -1
        for angle in stride(from: Float(0), through: 180, by: 5) {
            let c = p.cut(atAngle: angle)
            XCTAssertGreaterThanOrEqual(c, last)
            last = c
        }
    }

    func testCutBuckets() {
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 0), 0)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 44), 0)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 45), 1)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 90), 2)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 135), 3)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 180), 3)
        XCTAssertEqual(HandwritingProfile.cutBucket(forAngle: 220), 3)
    }

    func testSpreadScaleIsClamped() {
        XCTAssertEqual(HandwritingProfile(language: "ru").spreadScale, 1, accuracy: 1e-4)
        var tight = HandwritingProfile(language: "ru")
        tight.sigmaAlong = 0.05; tight.sigmaAcross = 0.05
        XCTAssertEqual(tight.spreadScale, 0.7, accuracy: 1e-4)
        var wide = HandwritingProfile(language: "ru")
        wide.sigmaAlong = 1; wide.sigmaAcross = 1
        XCTAssertEqual(wide.spreadScale, 1.5, accuracy: 1e-4)
    }

    func testProfileSaveLoadRoundTrip() throws {
        var p = HandwritingProfile(language: "en")
        p.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)   // whole seconds: iso8601 round-trips
        p.aim[1] = HandwritingProfile.RowAim(row: 1, dx: 0.3, dy: -0.2, n: 12)
        p.cuts[2].cut = 0.4
        p.typicalSpeed = 11.5
        p.applied = ["shift": true, "tolerances": false]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("profile-roundtrip-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try p.save(to: url)
        XCTAssertEqual(HandwritingProfile.load(url: url), p)
    }

    // MARK: Robust statistics

    func testRobustHelpers() {
        XCTAssertEqual(Robust.median([3, 1, 2]), 2)
        XCTAssertEqual(Robust.median([4, 1, 2, 3]), 2.5)
        XCTAssertEqual(Robust.madSpread([1, 2, 3, 4, 5]), 1.4826, accuracy: 1e-4)
        XCTAssertEqual(Robust.huberMean([1, 2, 3]), 2, accuracy: 1e-4)
        // One wild outlier must not drag the mean.
        XCTAssertEqual(Robust.huberMean([0.1, 0.1, 0.1, 5.0]), 0.1, accuracy: 0.05)
        XCTAssertEqual(Robust.se(sigma: 0.3, n: 30), 0.3 / Float(30).squareRoot(), accuracy: 1e-6)
        XCTAssertEqual(Robust.se(sigma: 0.3, n: 0), 0)
    }

    func testShrinkagePullsTowardThePrior() {
        // cal.md: n0 = 10 observations of prior weight.
        XCTAssertEqual(ProfileEstimator.shrink(mean: 0.35, n: 10, prior: 0), 0.175, accuracy: 1e-5)
        XCTAssertEqual(ProfileEstimator.shrink(mean: 0.4, n: 10, prior: 0.1), 0.25, accuracy: 1e-5)
        XCTAssertEqual(ProfileEstimator.shrink(mean: 0.35, n: 1000, prior: 0), 0.35, accuracy: 0.005)
    }

    func testMonotoneCuts() {
        var p = HandwritingProfile(language: "ru")
        p.cuts[0].cut = 0.5; p.cuts[1].cut = 0.1; p.cuts[2].cut = 0.3; p.cuts[3].cut = 0.0
        ProfileEstimator.monotoneCuts(&p)
        XCTAssertEqual(p.cuts.map(\.cut), [0.5, 0.5, 0.5, 0.5])
    }

    // MARK: Estimator

    func testEstimatorRecoversAimOffsetAndSpeed() {
        // Everyone swipes these with the same +0.35 key-width offset straight
        // up at 12 kw/s. The offset must be vertical: a horizontal offset
        // along horizontal segments is invisible to the nearest-point
        // alignment (the shifted path still passes through the centres),
        // while a vertical one lifts every point off its centre.
        let words = ["признаться", "следующий", "информацию", "результаты", "сообщение", "получается"]
        let attempts = words.map { traced($0, offset: Pt(0, 0.35), speed: 12) }
        let p = ProfileEstimator.estimate(attempts: attempts, language: "ru")

        XCTAssertEqual(p.aim.count, 3)
        // Shrinkage pulls toward zero (n0 = 10), so the estimate is a bit
        // under the truth; with 17+ letters per row it stays close. Letters
        // on steep diagonals only partially show the offset, hence the
        // generous band. dx stays near zero: the diagonal residuals of
        // up-left and down-right letters cancel.
        for row in p.aim where (p.stats["aim.row.\(row.row)"]?.n ?? 0) >= 12 {
            XCTAssertGreaterThan(row.dy, 0.1, "row \(row.row) must recover the upward offset")
            XCTAssertLessThan(row.dy, 0.4)
            XCTAssertEqual(row.dx, 0, accuracy: 0.2)
        }
        XCTAssertEqual(p.typicalSpeed, 12, accuracy: 2)
        // Nobody skipped anything: the rate stays near the 5% prior.
        XCTAssertLessThan(p.skipRate, 0.03)
        // Cuts grow with the angle by construction.
        for i in 1..<p.cuts.count {
            XCTAssertGreaterThanOrEqual(p.cuts[i].cut, p.cuts[i - 1].cut - 1e-6)
        }
        // Stats recorded for the progress bar.
        XCTAssertNotNil(p.stats["aim.row.0"])
        XCTAssertNotNil(p.stats["speed"])
        XCTAssertNotNil(p.stats["skip"])
    }

    func testEveryProgressGroupCanFill() {
        // Two rounds of the game must be able to fill every group of the bar:
        // a group nothing ever feeds (the 0–45° cut, the doubled letters)
        // would keep its segment, and «Применить», from ever completing.
        let words = CalibrationWords.russian
        let p = ProfileEstimator.estimate(attempts: (words + words).map { traced($0) }, language: "ru")
        for g in CalibrationProgress.progress(profile: p) {
            XCTAssertGreaterThan(g.n, 0, "\(g.key) gets no observations")
        }
    }

    func testProgressNeedsBothCountAndPrecision() throws {
        var p = HandwritingProfile(language: "ru")
        // A tiny SE does not make up for half the observations.
        p.stats["cut.1"] = HandwritingProfile.GroupStat(n: 6, sigma: 0.05, se: 0.02)
        let g = try XCTUnwrap(CalibrationProgress.progress(profile: p).first { $0.key == "cut.1" })
        XCTAssertEqual(g.progress, 0.5, accuracy: 1e-6)
        // A wide spread with enough data is done: σ is the handwriting, not missing data.
        p.stats["cut.2"] = HandwritingProfile.GroupStat(n: 200, sigma: 0.6, se: 0.04)
        let w = try XCTUnwrap(CalibrationProgress.progress(profile: p).first { $0.key == "cut.2" })
        XCTAssertTrue(w.done)
    }

    func testEstimatorIsDeterministic() {
        let attempts = ["этот", "этим", "хочешь"].map { traced($0, offset: Pt(0.2, 0.1)) }
        var a = ProfileEstimator.estimate(attempts: attempts, language: "ru")
        var b = ProfileEstimator.estimate(attempts: attempts, language: "ru")
        a.updatedAt = b.updatedAt
        XCTAssertEqual(a, b)
    }

    func testEstimatorIgnoresInvalidAttempts() {
        let bad = TracedAttempt(analysis: analysis("привет", offset: Pt(0, 5)), weight: 1)
        XCTAssertFalse(bad.analysis.score.valid)
        let p = ProfileEstimator.estimate(attempts: [bad], language: "ru")
        // No valid data: the fresh default shape, nothing estimated.
        XCTAssertEqual(p.aim.count, 3)
        XCTAssertTrue(p.stats.isEmpty)
        XCTAssertEqual(p.aim.first?.n ?? -1, 0)
    }

    func testJournalWeightHalvesTheObservations() {
        // Journal swipes count half: the same data with weight 0.5 must fill
        // the progress groups at half the rate (cal.md: they were written in
        // a hurry and their spread and cuts come out biased low).
        let words = ["этот", "этим", "хочешь", "этого"]
        let full = ProfileEstimator.estimate(attempts: words.map { traced($0, offset: Pt(0.5, 0)) }, language: "ru")
        let half = ProfileEstimator.estimate(
            attempts: words.map { TracedAttempt(analysis: traced($0, offset: Pt(0.5, 0)).analysis, weight: 0.5, fromJournal: true) },
            language: "ru")
        // Each attempt contributes exactly one speed sample.
        XCTAssertEqual(full.stats["speed"]?.n, 4)
        XCTAssertEqual(half.stats["speed"]?.n, 2)
    }

    // MARK: Progress bar

    func testProgressOnFreshProfile() {
        let p = HandwritingProfile(language: "ru")
        XCTAssertEqual(CalibrationProgress.overall(profile: p), 0)
        let progress = CalibrationProgress.progress(profile: p)
        XCTAssertEqual(progress.count, CalibrationProgress.goals.count)
        XCTAssertTrue(progress.allSatisfy { !$0.done })
    }

    func testProgressGroupsFillUp() throws {
        var p = HandwritingProfile(language: "ru")
        // A group at its goals: n = 36, SE under 0.05, σ under 0.3.
        p.stats["aim.row.0"] = HandwritingProfile.GroupStat(n: 36, sigma: 0.2, se: 0.03)
        let g = try XCTUnwrap(CalibrationProgress.progress(profile: p).first { $0.key == "aim.row.0" })
        XCTAssertEqual(g.progress, 1, accuracy: 1e-6)
        XCTAssertTrue(g.done)
        // Half the data: not done yet.
        p.stats["aim.row.1"] = HandwritingProfile.GroupStat(n: 18, sigma: 0.2, se: 0.04)
        let h = try XCTUnwrap(CalibrationProgress.progress(profile: p).first { $0.key == "aim.row.1" })
        XCTAssertFalse(h.done)
        XCTAssertLessThan(h.progress, 1)
        // Inconsistent groups are never done.
        p.stats["aim.row.2"] = HandwritingProfile.GroupStat(n: 40, sigma: 0.2, se: 0.02, homogeneous: false)
        let m = try XCTUnwrap(CalibrationProgress.progress(profile: p).first { $0.key == "aim.row.2" })
        XCTAssertFalse(m.done)
    }

    // MARK: Attempts log

    func testAttemptJSONLRoundTrip() throws {
        let t = trace("привет")
        let scored = analysis("привет")
        let attempt = CalibrationAttempt(word: "привет", language: "ru", session: "s1", round: 1,
                                         position: 3, feedback: false,
                                         points: zip(t.points, t.times).map {
                                             CalibrationAttempt.TimedPoint(x: $0.0.x, y: $0.0.y, t: $0.1 * 1000)
                                         },
                                         candidates: ["привет", "привет!"], score: scored.score, build: "test")
        let back = try XCTUnwrap(CalibrationAttempt.decodeLine(CalibrationAttempt.line(attempt)))
        XCTAssertEqual(back, attempt)
        // The record can be re-analysed offline.
        let again = back.analyze(layout: layout)
        XCTAssertEqual(again.score.valid, scored.score.valid)
        XCTAssertEqual(again.score.recognized, scored.score.recognized)
    }

    func testAttemptAppendAndReadSkipsBrokenLines() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("attempts-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let t = trace("как")
        func attempt(_ word: String) -> CalibrationAttempt {
            CalibrationAttempt(word: word, language: "ru", session: "s", round: 1, position: 0,
                               feedback: false,
                               points: t.points.map { CalibrationAttempt.TimedPoint(x: $0.x, y: $0.y, t: 0) },
                               candidates: [word], score: analysis(word).score, build: "test")
        }
        try CalibrationAttempt.append(attempt("дела"), to: url)
        try CalibrationAttempt.append(attempt("как"), to: url)
        // A crashed write leaves one half line; the rest must survive.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{broken\n".utf8))
        try handle.close()
        let all = CalibrationAttempt.read(url: url)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.map(\.word), ["дела", "как"])
    }

    // MARK: Application to the decoder

    func testApplyTolerancesScalesAbsolutely() throws {
        let d = BeamDecoder(model: try MorphModel.bundledRussian())
        let base = BeamDecoder.Params()
        var p = HandwritingProfile(language: "ru")
        // σ = 0.6 → spread 1.5 (the cal.md cap).
        p.sigmaAlong = 0.6; p.sigmaAcross = 0.6
        p.applyTolerances(to: d)
        XCTAssertEqual(d.params.passRadius, base.passRadius * 1.5, accuracy: 1e-4)
        XCTAssertEqual(d.params.sigmaPass, base.sigmaPass * 1.5, accuracy: 1e-4)
        XCTAssertEqual(d.params.sigmaStraight, base.sigmaStraight * 1.5, accuracy: 1e-4)
        // The sigmas are set absolutely, so applying twice does not compound
        // (tuning resets passRadius each swipe; the sigmas would otherwise
        // grow without bound).
        p.applyTolerances(to: d)
        XCTAssertEqual(d.params.sigmaPass, base.sigmaPass * 1.5, accuracy: 1e-4)
    }

    func testTempoSeededOnceFromProfile() {
        let tempo = SwipeTempo()
        XCTAssertEqual(tempo.typical, 9)
        var p = HandwritingProfile(language: "ru")
        p.typicalSpeed = 12.3
        p.seed(into: tempo)
        XCTAssertEqual(tempo.typical, 12.3, accuracy: 1e-4)
        // A zero speed says nothing: the seed keeps the previous value.
        var zero = HandwritingProfile(language: "ru")
        zero.typicalSpeed = 0
        zero.seed(into: tempo)
        XCTAssertEqual(tempo.typical, 12.3, accuracy: 1e-4)
    }

    func testRescoreKeepsTheCandidateSet() {
        let candidates = [
            SwipeCandidate(word: "привет", score: 10, distance: 1, logFreq: -1),
            SwipeCandidate(word: "при", score: 8, distance: 2, logFreq: -2),
            SwipeCandidate(word: "а", score: 1, distance: 5, logFreq: -3),   // one letter: untouched
        ]
        let t = trace("привет", offset: Pt(0.3, 0.2))
        var p = HandwritingProfile(language: "ru")
        p.cuts = p.cuts.map { var c = $0; c.cut = 0.5; return c }
        let rescored = p.rescore(candidates, points: t.points, layout: layout)
        XCTAssertEqual(rescored.map(\.word).sorted(), candidates.map(\.word).sorted())
        for i in 1..<rescored.count {
            XCTAssertGreaterThanOrEqual(rescored[i - 1].score, rescored[i].score, "sorted by score")
        }
    }

    func testRescoreShiftsTurnCentresInward() throws {
        // Find any three letters whose ideal path turns sharply (≥ 108°).
        var triple: (Int, Int, Int)?
        outer: for k1 in layout.keys where k1.isLetter {
            for k0 in layout.keys where k0.isLetter {
                for k2 in layout.keys where k2.isLetter {
                    let centers = [k0.center, k1.center, k2.center]
                    let (angle, _) = TraceAnalyzer.turn(at: 1, centers: centers)
                    if angle >= 108 { triple = (k0.id, k1.id, k2.id); break outer }
                }
            }
        }
        let (k0, k1, k2) = try XCTUnwrap(triple, "the layout must contain a sharp turn")
        var p = HandwritingProfile(language: "ru")
        p.cuts[3].cut = 0.6
        let centers = ProfileRescore.centers(of: [k0, k1, k2], layout: layout, profile: p)
        let base = [k0, k1, k2].map { layout.keys[$0].center }
        let (angle, inward) = TraceAnalyzer.turn(at: 1, centers: base)
        // The middle letter moves inward by the profile's cut for that angle…
        let moved = try XCTUnwrap(centers)
        XCTAssertEqual(moved[1].dist(base[1]), p.cut(atAngle: angle), accuracy: 1e-3)
        // …the ends do not move.
        XCTAssertEqual(moved[0], base[0])
        XCTAssertEqual(moved[2], base[2])
        _ = inward
    }

    // MARK: SplitMix64

    func testSplitMix64IsDeterministic() {
        var a = SplitMix64(seed: 1)
        var b = SplitMix64(seed: 1)
        var c = SplitMix64(seed: 2)
        for _ in 0..<10 {
            XCTAssertEqual(a.next(), b.next())
        }
        XCTAssertNotEqual(a.state, c.state)
    }
}