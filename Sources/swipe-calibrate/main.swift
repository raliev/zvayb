import Foundation
import SwipeCore

// Builds a handwriting profile from calibration-game attempts (and optionally
// from the swipe journal), the offline twin of the app's calibration game
// (cal.md, «Оценка параметров»). Same estimator, same input format: replay
// `calibration_attempts.jsonl` without the game, or fold in real swipes.
//
//   swipe-calibrate --attempts calibration_attempts.jsonl --layout ru --out profile_ru.json
//   swipe-calibrate --attempts a.jsonl --journal swipes.jsonl --check
//   swipe-calibrate --coverage --layout en
//
// Options: --attempts PATH (default ./calibration_attempts.jsonl)
//          --journal PATH   swipes.jsonl; its swipes count as half-weight
//          --layout ru|en   (default ru)
//          --out PATH       write the estimated profile JSON here
//          --check          print the progress-bar table (σ / SE / n per group)
//          --coverage       word-set coverage report instead of estimation

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(Data("swipe-calibrate: \(s)\n".utf8))
    exit(1)
}

func opt(_ name: String) -> String? {
    if let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count {
        return CommandLine.arguments[i + 1]
    }
    return nil
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? s : s + String(repeating: " ", count: n - s.count)
}

let layoutName = opt("--layout") ?? "ru"
guard layoutName == "ru" || layoutName == "en" else { fail("--layout: ru or en") }
let layout = layoutName == "en" ? KeyboardLayout.english : KeyboardLayout.russian

if CommandLine.arguments.contains("--coverage") {
    let words = CalibrationWords.words(language: layoutName)
    let coverage = WordCoverage.of(words: words, layout: layout)
    let broken = CalibrationWords.check(layout: layout, words: words)
    print("words: \(words.count), longest \(coverage.longestWord) letters")
    print("letters: \(coverage.letters.count)")
    if !broken.isEmpty { print("NOT swipeable: \(broken.joined(separator: ", "))") }
    let missing = coverage.missingLetters(layout: layout)
    print("missing letters: \(missing.isEmpty ? "none" : missing.map { String($0) }.joined(separator: " "))")
    print("turn buckets: \(coverage.turnBuckets.sorted().map { "\($0)" }.joined(separator: ", "))")
    print("doubled letters: \(coverage.doubles.count) words")
    print("edge letters: \(coverage.edgeLetters.sorted().map { String($0) }.joined(separator: " "))")
    exit(0)
}

let attemptsURL = URL(fileURLWithPath: opt("--attempts") ?? "calibration_attempts.jsonl")
guard FileManager.default.fileExists(atPath: attemptsURL.path) else {
    fail("no attempts file at \(attemptsURL.path)")
}
let attempts = CalibrationAttempt.read(url: attemptsURL)
guard !attempts.isEmpty else { fail("no attempts in \(attemptsURL.path)") }

// Only this layout's attempts on this keyboard width: a profile is tied to
// the keyboard it was measured on (cal.md).
let mine = attempts.filter {
    $0.language == layoutName && abs($0.keyboardWidth - layout.width) < 0.01
}
guard !mine.isEmpty else { fail("no \(layoutName) attempts in \(attemptsURL.path) (\(attempts.count) total)") }

var traced: [TracedAttempt] = []
for a in mine {
    let analysis = a.analyze(layout: layout)
    guard analysis.score.valid, !analysis.letters.isEmpty else { continue }
    traced.append(TracedAttempt(analysis: analysis, weight: 1, fromJournal: false, session: a.session))
}

// Journal swipes of calibration words: real handwriting, written in a hurry,
// so half weight (cal.md, «Оценка параметров» 3).
if let journalPath = opt("--journal") {
    let url = URL(fileURLWithPath: journalPath)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { fail("cannot read \(journalPath)") }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var added = 0
    for line in text.split(separator: "\n") {
        guard let sample = try? decoder.decode(SwipeSample.self, from: Data(line.utf8)),
              sample.language == nil || sample.language == layoutName,
              layout.swipeKeys(sample.word) != nil else { continue }
        let analysis = TraceAnalyzer.analyze(points: sample.points, times: sample.times,
                                             word: sample.word, layout: layout,
                                             topCandidate: sample.candidates.first)
        guard analysis.score.valid, !analysis.letters.isEmpty else { continue }
        traced.append(TracedAttempt(analysis: analysis, weight: 0.5, fromJournal: true, session: "journal"))
        added += 1
    }
    print("journal: \(added) swipes of calibration words folded in (weight 0.5)")
}

guard !traced.isEmpty else { fail("no valid attempts to estimate from") }
let profile = ProfileEstimator.estimate(attempts: traced, language: layoutName)

if let out = opt("--out") {
    do {
        try profile.save(to: URL(fileURLWithPath: out))
        print("wrote \(out)")
    } catch {
        fail("cannot write \(out): \(error.localizedDescription)")
    }
}

let aimText = profile.aim.map { String(format: "(%.2f,%.2f)", $0.dx, $0.dy) }.joined(separator: " ")
let cutText = profile.cuts.map { String(format: "%.0f°:%.2f", $0.angle, $0.cut) }.joined(separator: " ")
print("profile \(layoutName):")
print("  aim rows   \(aimText)")
print("  spread     along/across \(String(format: "%.2f/%.2f", profile.sigmaAlong, profile.sigmaAcross))")
print("  cuts       \(cutText)")
print("  start/end  (\(String(format: "%.2f,%.2f", profile.startDX, profile.startDY))) / (\(String(format: "%.2f,%.2f", profile.endDX, profile.endDY)))")
print("  skip       \(String(format: "%.1f%%", profile.skipRate * 100))")
print("  speed      \(String(format: "%.1f±%.2f", profile.typicalSpeed, profile.speedSpread)) kw/s")

if CommandLine.arguments.contains("--check") {
    print("")
    print("\(pad("group", 16))\(pad("n", 6))\(pad("goalN", 7))\(pad("σ", 7))\(pad("goalσ", 7))\(pad("SE", 7))\(pad("goalSE", 8))done")
    for g in CalibrationProgress.progress(profile: profile) {
        let mark = g.done ? "✓" : (g.homogeneous == false ? "mixed" : "")
        print("\(pad(g.key, 16))\(pad("\(g.n)", 6))\(pad("\(g.goalN)", 7))\(pad(String(format: "%.3f", g.sigma), 7))\(pad(String(format: "%.3f", g.goalSigma), 7))\(pad(String(format: "%.3f", g.se), 7))\(pad(String(format: "%.3f", g.goalSE), 8))\(mark)")
    }
    print(String(format: "overall: %.0f%%", CalibrationProgress.overall(profile: profile) * 100))
}
