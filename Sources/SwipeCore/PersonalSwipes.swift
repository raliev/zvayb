import Foundation

/// Remembers how this user swipes words the decoder got wrong, and boosts a
/// word when a new swipe looks like a remembered one.
///
/// Learned from corrections only (a swiped word deleted and retyped, or a
/// lower suggestion picked), so the decoder's own mistakes are never
/// reinforced. In the author's swipe log, two swipes of the same word differ
/// by 0.42 key widths on average (90% under 0.70), different words by more
/// than 1.2 in 99% of pairs — hence the 0.9 threshold.
public final class PersonalSwipes: @unchecked Sendable {
    struct Entry: Codable {
        var word: String
        var points: [Pt]
        var date: Date
    }

    public static let samples = 32
    public var threshold: Float = 0.9
    /// Bonus (log-probability units) for an exact match, fading to 0 at the threshold.
    public var maxBonus: Float = 16
    public var capacity = 2000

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

    public func add(word: String, points: [Pt]) {
        let w = word.lowercased()
        guard points.count >= 2, w.count >= 2 else { return }
        lock.lock()
        entries.append(Entry(word: w, points: Polyline.resample(points, count: Self.samples), date: Date()))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        let snapshot = entries
        lock.unlock()
        guard let url else { return }
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }

    public func clear() {
        lock.lock(); entries = []; lock.unlock()
        if let url { try? FileManager.default.removeItem(at: url) }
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
            // Cheap reject: start and end must be close.
            guard e.points[0].dist(q[0]) < 1.5, e.points[Self.samples - 1].dist(q[Self.samples - 1]) < 1.5 else { continue }
            var d: Float = 0
            for i in 0..<Self.samples { d += e.points[i].dist(q[i]) }
            d /= Float(Self.samples)
            if d < threshold, d < best[e.word] ?? .infinity { best[e.word] = d }
        }
        return best.mapValues { maxBonus * (1 - $0 / threshold) }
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
}
