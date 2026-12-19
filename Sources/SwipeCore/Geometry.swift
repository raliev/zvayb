import Foundation

/// A point in layout units: 1.0 == one letter-key width, on both axes.
public struct Pt: Equatable, Codable, Sendable {
    public var x: Float
    public var y: Float
    public init(_ x: Float, _ y: Float) { self.x = x; self.y = y }

    @inline(__always) public static func - (a: Pt, b: Pt) -> Pt { Pt(a.x - b.x, a.y - b.y) }
    @inline(__always) public static func + (a: Pt, b: Pt) -> Pt { Pt(a.x + b.x, a.y + b.y) }
    @inline(__always) public static func * (a: Pt, s: Float) -> Pt { Pt(a.x * s, a.y * s) }
    @inline(__always) public func dist2(_ o: Pt) -> Float { let dx = x - o.x, dy = y - o.y; return dx * dx + dy * dy }
    @inline(__always) public func dist(_ o: Pt) -> Float { dist2(o).squareRoot() }
}

public struct Rect: Equatable, Sendable {
    public var x, y, w, h: Float
    public init(x: Float, y: Float, w: Float, h: Float) { self.x = x; self.y = y; self.w = w; self.h = h }
    public var center: Pt { Pt(x + w / 2, y + h / 2) }
    public func contains(_ p: Pt) -> Bool { p.x >= x && p.x < x + w && p.y >= y && p.y < y + h }
}

public enum Polyline {
    public static func length(_ pts: [Pt]) -> Float {
        guard pts.count > 1 else { return 0 }
        var len: Float = 0
        for i in 1..<pts.count { len += pts[i].dist(pts[i - 1]) }
        return len
    }

    /// Resamples a polyline to `n` points evenly spaced along its arc length.
    /// Spacing by distance (not time) makes the result independent of finger
    /// speed and of uneven touch-event delivery.
    public static func resample(_ pts: [Pt], count n: Int) -> [Pt] {
        precondition(n >= 2)
        guard let first = pts.first else { return [] }
        let total = length(pts)
        if pts.count == 1 || total <= 1e-6 { return Array(repeating: first, count: n) }

        let step = total / Float(n - 1)
        var out = [Pt](); out.reserveCapacity(n)
        out.append(first)
        var prev = first
        var acc: Float = 0
        var i = 1
        while i < pts.count && out.count < n - 1 {
            let cur = pts[i]
            let d = prev.dist(cur)
            if d > 0 && acc + d >= step {
                let t = (step - acc) / d
                let q = prev + (cur - prev) * t
                out.append(q)
                prev = q
                acc = 0
            } else {
                acc += d
                prev = cur
                i += 1
            }
        }
        while out.count < n { out.append(pts[pts.count - 1]) }
        return out
    }

    /// Centroid-centred, scaled so the larger bounding-box side is 1.
    public static func normalizedShape(_ pts: [Pt]) -> [Pt] {
        guard !pts.isEmpty else { return pts }
        var minX = Float.greatestFiniteMagnitude, minY = minX, maxX = -minX, maxY = -minX
        var cx: Float = 0, cy: Float = 0
        for p in pts {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
            cx += p.x; cy += p.y
        }
        let n = Float(pts.count)
        let c = Pt(cx / n, cy / n)
        let s = max(maxX - minX, maxY - minY, 1e-3)
        return pts.map { ($0 - c) * (1 / s) }
    }
}
