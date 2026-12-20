import Foundation

/// Remembers how this user swipes words the decoder got wrong, and boosts a
/// word when a new swipe looks like a remembered one.
///
/// Learned from corrections only (a swiped word deleted and retyped or
/// swiped again, a lower suggestion picked, the word's ending fixed), so the
/// decoder's own mistakes are never reinforced. Each remembered swipe has a
/// weight: it grows when the user keeps the word it suggested and halves when
/// they end up with another word for the same swipe, so a curve can be
/// unlearned and learned again. In the author's swipe log, two swipes of the
/// same word differ by 0.42 key widths on average (90% under 0.70), different
/// words by more than 1.2 in 99% of pairs — hence the 0.9 threshold.
public final class PersonalSwipes: @unchecked Sendable {
    struct Entry: Codable {
        var word: String
        var points: [Pt]
        var date: Date
        /// Trust in this swipe: 1 when learned, up to `maxWeight` when confirmed; the bonus scales with min(weight, 1).
        var weight: Float?
    }

    public static let samples = 32
    public var threshold: Float = 0.9
    /// Bonus (log-probability units) for an exact match, fading to 0 at the threshold.
    public var maxBonus: Float = 16
    public var capacity = 2000
    /// A new swipe this close to a remembered one of the same word merges into it.
    public var mergeDistance: Float = 0.35
    public var maxWeight: Float = 2
    /// Entries weaker than this are forgotten.
    public var minWeight: Float = 0.2

    private var entries: [Entry] = []
    private let url: URL?
    private let lock = NSLock()

    public init(url: URL?) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
        }
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }

    /// Remembers a swipe as this word, unconditionally (one new entry).
    public func add(word: String, points: [Pt]) {
        let w = word.lowercased()
        guard points.count >= 2, w.count >= 2 else { return }
        let q = Polyline.resample(points, count: Self.samples)
        mutate { $0.append(Entry(word: w, points: q, date: Date(), weight: 1)) }
    }

    /// The user meant `word` for this swipe. Merges with a close remembered
    /// swipe of the word (or adds one), and weakens other words the memory
    /// matched for it: they were wrong.
    public func learn(word: String, points: [Pt]) {
        let w = word.lowercased()
        guard points.count >= 2, w.count >= 2 else { return }
        let q = Polyline.resample(points, count: Self.samples)
        mutate { entries in
            weaken(&entries, q, except: w)
            if let (i, d) = nearest(entries, q, word: w), d < mergeDistance {
                Self.blend(&entries[i], q)
                entries[i].weight = min(maxWeight, max(1, (entries[i].weight ?? 1) + 0.5))
            } else {
                entries.append(Entry(word: w, points: q, date: Date(), weight: 1))
            }
        }
    }

    /// The user kept `word` for this swipe without correcting it: if the memory
    /// suggested it, trust that remembered swipe more. Learns nothing new.
    public func confirm(word: String, points: [Pt]) {
        let w = word.lowercased()
        guard points.count >= 2 else { return }
        let q = Polyline.resample(points, count: Self.samples)
        lock.lock()
        let hit = nearest(entries, q, word: w)
        lock.unlock()
        guard let (_, d) = hit, d < threshold else { return }
        mutate { entries in
            guard let (i, d) = nearest(entries, q, word: w), d < threshold else { return }
            entries[i].weight = min(maxWeight, (entries[i].weight ?? 1) + 0.5)
            entries[i].date = Date()
        }
    }

    public func clear() {
        lock.lock(); entries = []; lock.unlock()
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    /// Whether two swipes plausibly aim at the same word (a retry, not a different word).
    public static func similar(_ a: [Pt], _ b: [Pt]) -> Bool {
        guard a.count >= 2, b.count >= 2 else { return false }
        let p = Polyline.resample(a, count: samples), q = Polyline.resample(b, count: samples)
        guard p[0].dist(q[0]) < 1.5, p[samples - 1].dist(q[samples - 1]) < 1.5 else { return false }
        return meanDistance(p, q) < 1.6
    }

    /// Words whose remembered swipes resemble this one, with their bonus.
    public func matches(_ points: [Pt]) -> [String: Float] {
        guard points.count >= 2 else { return [:] }
        let q = Polyline.resample(points, count: Self.samples)
        lock.lock()
        let all = entries
        lock.unlock()
        var best: [String: Float] = [:]
        for e in all {
            guard let d = distance(e, q), d < threshold else { continue }
            let b = maxBonus * (1 - d / threshold) * min(1, e.weight ?? 1)
            if b > best[e.word] ?? 0 { best[e.word] = b }
        }
        return best
    }

    /// Applies the bonuses: matched candidates move up; a matched word the
    /// decoder didn't propose is added just below the top. The bonus lowers
    /// `distance`, so context re-ranking keeps it.
    public func apply(_ candidates: [SwipeCandidate], points: [Pt]) -> [SwipeCandidate] {
        let found = matches(points)
        guard !found.isEmpty, let top = candidates.first else { return candidates }
        var out = candidates.map { c -> SwipeCandidate in
            guard let b = found[c.word.lowercased()] else { return c }
            return SwipeCandidate(word: c.word, score: c.score + b, distance: c.distance - b, logFreq: c.logFreq, isKnown: true)
        }
        for (w, b) in found where !candidates.contains(where: { $0.word.lowercased() == w }) {
            out.append(SwipeCandidate(word: w, score: top.score - 3 + b, distance: top.distance + 3 - b,
                                      logFreq: top.logFreq, isKnown: true))
        }
        return out.sorted { $0.score > $1.score }
    }

    // MARK: Internals

    private func mutate(_ change: (inout [Entry]) -> Void) {
        lock.lock()
        change(&entries)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        let snapshot = entries
        lock.unlock()
        guard let url else { return }
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Mean distance in key widths, or nil if start or end are far apart (cheap reject).
    private func distance(_ e: Entry, _ q: [Pt]) -> Float? {
        guard e.points[0].dist(q[0]) < 1.5, e.points[Self.samples - 1].dist(q[Self.samples - 1]) < 1.5 else { return nil }
        return Self.meanDistance(e.points, q)
    }

    private static func meanDistance(_ p: [Pt], _ q: [Pt]) -> Float {
        var d: Float = 0
        for i in 0..<samples { d += p[i].dist(q[i]) }
        return d / Float(samples)
    }

    private func nearest(_ entries: [Entry], _ q: [Pt], word: String) -> (Int, Float)? {
        var best: (Int, Float)?
        for (i, e) in entries.enumerated() where e.word == word {
            if let d = distance(e, q), d < best?.1 ?? .infinity { best = (i, d) }
        }
        return best
    }

    /// Halves the weight of other words' swipes that match `q`; drops the faint ones.
    private func weaken(_ entries: inout [Entry], _ q: [Pt], except word: String) {
        for i in entries.indices where entries[i].word != word {
            if let d = distance(entries[i], q), d < threshold { entries[i].weight = (entries[i].weight ?? 1) * 0.5 }
        }
        entries.removeAll { ($0.weight ?? 1) < minWeight }
    }

    /// Moves a remembered swipe a third of the way towards a new one of the same word.
    private static func blend(_ e: inout Entry, _ q: [Pt]) {
        for i in 0..<samples {
            e.points[i] = Pt(e.points[i].x + (q[i].x - e.points[i].x) / 3, e.points[i].y + (q[i].y - e.points[i].y) / 3)
        }
        e.date = Date()
    }
}
