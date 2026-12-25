import Foundation

/// The calibration word sets (cal.md, «Слова»). Chosen to cover the alphabet,
/// turn angles, doubled letters, long words and edge keys of each layout.
/// RU: 28 words, EN: 24 words.
public enum CalibrationWords {
    public static let russian: [String] = [
        "признаться", "получается", "закончится", "специально", "нескольких", "результаты",
        "здравствуй", "следующий", "информацию", "девчонка", "выглядишь", "помощью",
        "бывший", "любимый", "сообщение", "сообщить", "расскажешь", "хочешь",
        "жираф", "хорошего", "этого", "похоже", "каждого", "офицер",
        "этот", "этим", "подъезд", "щётка",
    ]

    public static let english: [String] = [
        "previously", "background", "wonderful", "everything", "frightened", "absolutely",
        "carefully", "complex", "friendship", "confession", "impressive", "bedroom",
        "attractive", "miserable", "jacket", "quickly", "awkward", "answers",
        "puzzle", "amazing", "quiz", "next", "excuse", "exactly",
    ]

    public static func words(language: String) -> [String] {
        language.lowercased() == "en" ? english : russian
    }

    /// Every word must exist on its layout (a typo here would make the word
    /// unswipeable); used by the tests and by `swipe-calibrate --coverage`.
    public static func check(layout: KeyboardLayout, words: [String]) -> [String] {
        words.filter { layout.swipeKeys($0) == nil || ($0.count < 2) }
    }
}

/// Deterministic session generator (cal.md, «Раунды»): the seed is fixed per
/// session, so a session can be repeated or compared. Round 1 is blind (the
/// person does not see the score), round 2 shows the feedback of the previous
/// attempt. Every word appears once per round — the two rounds of a session
/// give it two attempts in different orders, which is what measures the
/// person's own spread without the difference between words (cal.md: «Раунд
/// 2 ... даёт вторую попытку каждого слова»; the progress-bar table counts
/// one round as 28 RU / 24 EN swipes).
public struct CalibrationSession: Equatable, Sendable {
    public var seed: UInt64
    public var language: String
    /// One round: the word sequence to swipe, in order.
    public struct Round: Equatable, Sendable {
        public var index: Int
        /// Round 2 shows per-attempt feedback.
        public var feedback: Bool
        public var words: [String]
    }
    public var rounds: [Round]

    public static func make(language: String, seed: UInt64) -> CalibrationSession {
        let words = CalibrationWords.words(language: language)
        var rng = SplitMix64(seed: seed)
        func shuffled() -> [String] {
            var list = words
            for i in stride(from: list.count - 1, to: 0, by: -1) {
                let j = Int(rng.next() % UInt64(i + 1))
                list.swapAt(i, j)
            }
            return list
        }
        // One round: every word once, in a seed-fixed random order. The two
        // rounds of the session give each word its two attempts.
        let r1 = shuffled()
        var r2 = shuffled()
        // Round 2 must not start with the same word as round 1 (boring repeat).
        if let first = r1.first, r2.first == first, r2.count > 1 { r2.swapAt(0, 1) }
        return CalibrationSession(seed: seed, language: language,
                                  rounds: [Round(index: 1, feedback: false, words: r1),
                                           Round(index: 2, feedback: true, words: r2)])
    }

    /// Total swipes of the session (both rounds).
    public var totalAttempts: Int { rounds.reduce(0) { $0 + $1.words.count } }
}

/// Small deterministic RNG (SplitMix64): same seed, same session, on every
/// device — no dependency on the system RNG's state.
public struct SplitMix64: RandomNumberGenerator {
    public var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// What a word set (or a session so far) covers: letters, turn angle buckets,
/// doubled letters, edge keys. The app shows the missing pieces so the person
/// knows what to swipe more (cal.md, «Покрытие»).
public struct WordCoverage: Equatable, Sendable {
    public var letters: Set<Character> = []
    /// Turn angle buckets 0–45–90–135–180 hit by the words' turns.
    public var turnBuckets: Set<Int> = []
    /// Words that contain a doubled letter.
    public var doubles: Set<String> = []
    /// Letters in the first and last keyboard column.
    public var edgeLetters: Set<Character> = []
    public var wordCount = 0
    public var longestWord = 0

    public static func of(words: [String], layout: KeyboardLayout = .russian) -> WordCoverage {
        var c = WordCoverage()
        c.wordCount = words.count
        for word in words {
            c.longestWord = max(c.longestWord, word.count)
            // ё is swiped as е, so it must not count as a missing letter.
            let lower = TraceAnalyzer.normalize(word)
            let chars: [Character] = lower.filter { $0 != "-" && $0 != "'" }
            c.letters.formUnion(chars)
            let keys = layout.swipeKeys(lower) ?? []
            guard keys.count >= 2 else { continue }
            if keys.count >= 2 {
                let centers = keys.map { layout.keys[$0].center }
                for i in 1..<(centers.count - 1) {
                    let u = TraceAnalyzer.unit(centers[i] - centers[i - 1])
                    let v = TraceAnalyzer.unit(centers[i + 1] - centers[i])
                    let angle = acos(min(1, max(-1, u.x * v.x + u.y * v.y))) * 180 / .pi
                    c.turnBuckets.insert(HandwritingProfile.cutBucket(forAngle: angle))
                }
            }
            // Doubled letters: two consecutive characters on one key.
            for i in 1..<chars.count where layout.keyIndex(for: chars[i]) == layout.keyIndex(for: chars[i - 1]) {
                c.doubles.insert(word)
            }
            // Edge columns: first and last letter of the word.
            if let f = chars.first {
                let k = layout.keyIndex(for: f).flatMap { layout.keys[$0] }
                if let k, k.center.x < 1 || k.center.x > Float(layout.width) - 2 { c.edgeLetters.insert(f) }
            }
            if let l = chars.last {
                let k = layout.keyIndex(for: l).flatMap { layout.keys[$0] }
                if let k, k.center.x < 1 || k.center.x > Float(layout.width) - 2 { c.edgeLetters.insert(l) }
            }
        }
        return c
    }

    /// Letters of the layout missing from the set (aliases like ё count as
    /// their key letter).
    public func missingLetters(layout: KeyboardLayout = .russian) -> [Character] {
        var all: Set<Character> = []
        for key in layout.keys {
            if case .letter(let c) = key.kind { all.insert(c) }
        }
        return all.subtracting(letters).sorted()
    }
}
