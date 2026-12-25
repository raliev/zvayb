import Foundation

/// One person's handwriting model: the nine parameters of cal.md, estimated
/// from calibration-game attempts and swipe-log swipes. One JSON per language
/// (`profile_ru.json`, `profile_en.json`) in the App Group; the keyboard and
/// `swipe-type --profile` read it, the app writes it. All distances are in
/// letter-key widths, angles in degrees of the path's turn at a letter.
///
/// Missing fields decode to defaults, so adding a parameter never breaks an
/// old profile (same rule as DecoderTuning).
public struct HandwritingProfile: Codable, Equatable, Sendable {
    public static let formatVersion = 1

    public var version: Int = HandwritingProfile.formatVersion
    /// "ru" or "en".
    public var language: String = "ru"
    /// The profile is tied to the keyboard it was measured on: layout width
    /// in key units (11) and the orientation ("portrait" for now).
    public var keyboardWidth: Float = 11
    public var orientation: String = "portrait"
    public var updatedAt: Date = Date()

    // MARK: 1. Aim offset per row (dx, dy in key widths; the finger aims here
    // relative to the key centres). Measured on letter rows 0..2.
    public struct RowAim: Codable, Equatable, Sendable {
        public var row: Int
        public var dx: Float
        public var dy: Float
        public var n: Int
        public init(row: Int, dx: Float = 0, dy: Float = 0, n: Int = 0) {
            self.row = row; self.dx = dx; self.dy = dy; self.n = n
        }
    }
    public var aim: [RowAim] = []

    // MARK: 2. Random aim spread: along the path and across it (key widths).
    public var sigmaAlong: Float = 0.3
    public var sigmaAcross: Float = 0.3

    // MARK: 3. Corner cut: how far (key widths) the finger falls short of a
    // turn's vertex, per angle bucket 0–45–90–135–180°. Bucket 0 is the
    // midpoint 22°, bucket 3 the midpoint 157°; `cut` grows with the angle
    // (monotone by construction, see ProfileEstimator).
    public struct AngleCut: Codable, Equatable, Sendable {
        public var bucket: Int
        /// Midpoint angle of the bucket in degrees.
        public var angle: Float
        /// Mean shortfall inside the turn, key widths.
        public var cut: Float
        public var n: Int
        public init(bucket: Int, angle: Float, cut: Float = 0, n: Int = 0) {
            self.bucket = bucket; self.angle = angle; self.cut = cut; self.n = n
        }
    }
    public var cuts: [AngleCut] = []

    // MARK: 4. Start and end: where the finger lands relative to the centres
    // of the first and last letters (key widths, including overshots).
    public var startDX: Float = 0, startDY: Float = 0
    public var endDX: Float = 0, endDY: Float = 0

    // MARK: 5. Letter skip: share of letters the trajectory misses by more
    // than a key width.
    public var skipRate: Float = 0.05

    // MARK: 6. Speed: key widths per second, its relative spread, and the
    // speed on turns relative to straights.
    public var typicalSpeed: Float = 9
    public var speedSpread: Float = 0.2
    public var turnSpeedRatio: Float = 1

    // MARK: 7. Loops and tremor: trajectory length / ideal path length, and
    // self-intersections per swipe.
    public var pathRatio: Float = 1.05
    public var loopRate: Float = 0.1

    // MARK: 9. Doubled letters: extra trajectory length around a double
    // ("лл", "сс"), key widths.
    public var repeatExtra: Float = 0

    /// Observations and standard error per group, for the progress bar and
    /// the consistency check. Keys like "aim.row.1", "cut.3", "speed".
    public struct GroupStat: Codable, Equatable, Sendable {
        public var n: Int
        /// Robust spread estimate of the group (1.4826×MAD), key widths.
        public var sigma: Float
        public var se: Float
        /// Attempts used to estimate this group agree with each other
        /// (even/odd split within two SE); nil = not checked yet.
        public var homogeneous: Bool?
        public init(n: Int = 0, sigma: Float = 0, se: Float = 0, homogeneous: Bool? = nil) {
            self.n = n; self.sigma = sigma; self.se = se; self.homogeneous = homogeneous
        }
    }
    public var stats: [String: GroupStat] = [:]

    /// Which parts have been applied to the decoder ("shift", "tolerances",
    /// "tempo"); the app sets them after the replay check.
    public var applied: [String: Bool] = [:]

    public init() {}

    public static let cutBucketAngles: [Float] = [22, 67, 112, 157]
    public static let cutBucketEdges: [Float] = [0, 45, 90, 135, 180]

    /// Cuts for a fresh language: everything at the default, no data yet.
    public init(language: String) {
        self.language = language
        aim = (0..<3).map { RowAim(row: $0) }
        cuts = HandwritingProfile.cutBucketAngles.enumerated().map { AngleCut(bucket: $0.offset, angle: $0.element) }
    }

    // MARK: Derived values

    /// Index of the letter row a y coordinate belongs to (letter rows only,
    /// clamped), using the layout's 1.5 row pitch.
    public static func row(forY y: Float) -> Int {
        min(2, max(0, Int((y / 1.5).rounded(.down))))
    }

    /// The aim offset of a point at height y: the row's offset, linearly
    /// interpolated between row centres (0.75, 2.25, 3.75) and clamped at the
    /// ends, so points between rows get a sensible offset too.
    public func aimOffset(atY y: Float) -> (dx: Float, dy: Float) {
        let centres: [Float] = [0.75, 2.25, 3.75]
        func value(_ row: Int) -> (Float, Float) {
            if let a = aim.first(where: { $0.row == row }) { return (a.dx, a.dy) }
            return (0, 0)
        }
        if y <= centres[0] { return value(0) }
        if y >= centres[2] { return value(2) }
        let lo = y < centres[1] ? 0 : 1
        let t = (y - centres[lo]) / (centres[lo + 1] - centres[lo])
        let a = value(lo), b = value(lo + 1)
        return (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t)
    }

    /// Removes the systematic aim offset from raw touch points, before any
    /// decoder sees them. Works for every decoder, including one trained on
    /// other people's swipes; the journal keeps the raw points.
    public func shifted(_ points: [Pt]) -> [Pt] {
        guard aim.contains(where: { $0.dx != 0 || $0.dy != 0 }) else { return points }
        return points.map { p in
            let o = aimOffset(atY: p.y)
            return Pt(p.x - o.dx, p.y - o.dy)
        }
    }

    /// Multiplier for the decoder's pass tolerances: the personal spread over
    /// the default, limited to 0.7–1.5 as cal.md requires.
    public var spreadScale: Float {
        let s = (sigmaAlong + sigmaAcross) / 2 / 0.3
        return min(1.5, max(0.7, s))
    }

    /// The expected corner cut for a turn of `angle` degrees, interpolated
    /// between the bucket midpoints (0° = no cut, 180° = the last bucket).
    public func cut(atAngle angle: Float) -> Float {
        guard !cuts.isEmpty else { return 0 }
        let a = HandwritingProfile.cutBucketAngles
        if angle <= a[0] { return cuts[0].cut * max(0, angle) / a[0] }
        if angle >= a[a.count - 1] { return cuts[a.count - 1].cut }
        for i in 1..<a.count where angle < a[i] {
            let t = (angle - a[i - 1]) / (a[i] - a[i - 1])
            return cuts[i - 1].cut + (cuts[i].cut - cuts[i - 1].cut) * t
        }
        return cuts[a.count - 1].cut
    }

    /// Bucket of a turn angle for the cut curve: 0–45, 45–90, 90–135, 135–180.
    public static func cutBucket(forAngle angle: Float) -> Int {
        let e = HandwritingProfile.cutBucketEdges
        for i in 1..<e.count where angle < e[i] { return i - 1 }
        return e.count - 2
    }

    // MARK: Storage

    public static func load(url: URL) -> HandwritingProfile? {
        // Dates are stored as ISO 8601 strings (save), so the decoder must
        // match; the default strategy expects a Double and would fail.
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(HandwritingProfile.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try e.encode(self).write(to: url, options: .atomic)
    }
}
