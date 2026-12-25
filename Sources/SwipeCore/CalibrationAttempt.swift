import Foundation

/// One line of `calibration_attempts.jsonl` (cal.md, «Журнал попыток»): the
/// raw swipe with times, the word, the session/round it belonged to, the
/// decoder's candidates at the time, the score and the environment. The file
/// lives in the App Group next to the profiles; the estimator can replay it
/// offline (`swipe-calibrate`) without the game.
public struct CalibrationAttempt: Codable, Equatable, Sendable {
    /// One timed point: x, y in key widths, t in milliseconds from swipe start.
    public struct TimedPoint: Codable, Equatable, Sendable {
        public var x: Float
        public var y: Float
        public var t: Double
        public init(x: Float, y: Float, t: Double) { self.x = x; self.y = y; self.t = t }
        public var pt: Pt { Pt(x, y) }
    }

    public var word: String
    public var language: String
    public var session: String
    public var round: Int
    /// Index of the word inside the round's sequence.
    public var position: Int
    /// False for round 1 (blind), true for round 2 (feedback shown).
    public var feedback: Bool
    public var points: [TimedPoint]
    /// The decoder's suggestions when the swipe was resolved, best first.
    public var candidates: [String]
    public var score: AttemptScoreRecord
    /// App build and keyboard size, so profiles from another keyboard are
    /// never mixed in (cal.md: the profile is tied to its keyboard).
    public var build: String
    public var keyboardWidth: Float
    public var orientation: String
    public var date: Date

    public struct AttemptScoreRecord: Codable, Equatable, Sendable {
        public var accuracy: Float
        public var recognized: Bool
        public var speedFactor: Float
        public var penalties: Float
        public var total: Float
        public var meanDistance: Float
        public var valid: Bool
        public init(_ s: AttemptScore) {
            accuracy = s.accuracy; recognized = s.recognized; speedFactor = s.speedFactor
            penalties = s.penalties; total = s.total; meanDistance = s.meanDistance; valid = s.valid
        }
    }

    public init(word: String, language: String, session: String, round: Int, position: Int,
                feedback: Bool, points: [TimedPoint], candidates: [String], score: AttemptScore,
                build: String, keyboardWidth: Float = 11, orientation: String = "portrait",
                date: Date = Date()) {
        self.word = word; self.language = language; self.session = session; self.round = round
        self.position = position; self.feedback = feedback; self.points = points
        self.candidates = candidates; self.score = AttemptScoreRecord(score)
        self.build = build; self.keyboardWidth = keyboardWidth; self.orientation = orientation
        self.date = date
    }

    /// The analysis the game shows, reconstructed from the record.
    public func analyze(layout: KeyboardLayout) -> TraceAnalysis {
        TraceAnalyzer.analyze(points: points.map(\.pt),
                              times: points.map { $0.t / 1000 },
                              word: word, layout: layout,
                              topCandidate: candidates.first,
                              typicalSpeed: 9)
    }

    // MARK: JSONL

    public static func line(_ attempt: CalibrationAttempt) throws -> Data {
        var data = try JSONEncoder().encode(attempt)
        data.append(0x0A)
        return data
    }

    public static func decodeLine(_ data: Data) -> CalibrationAttempt? {
        try? JSONDecoder().decode(CalibrationAttempt.self, from: data)
    }

    /// Reads the file at `url`, skipping broken lines (a crashed write leaves
    /// one half line; the rest is still usable).
    public static func read(url: URL) -> [CalibrationAttempt] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            decodeLine(Data(line.utf8))
        }
    }

    /// Appends one attempt; creates the file if needed. The caller decides
    /// where the file lives (App Group on iOS, a path on the Mac).
    public static func append(_ attempt: CalibrationAttempt, to url: URL) throws {
        let data = try line(attempt)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
    }
}
