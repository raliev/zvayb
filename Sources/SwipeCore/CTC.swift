import Foundation

/// Per-frame letter log-probabilities from a neural swipe encoder (CTC).
public struct CTCEmissions: Sendable {
    public let frames: Int
    /// Letter codes 0..<blank, then the blank.
    public let outputs: Int
    /// Row-major [frames × outputs].
    public let logProbs: [Float]
    public var blank: Int { outputs - 1 }

    public init(frames: Int, outputs: Int, logProbs: [Float]) {
        self.frames = frames
        self.outputs = outputs
        self.logProbs = logProbs
    }

    @inline(__always) public subscript(t: Int, k: Int) -> Float { logProbs[t * outputs + k] }
}

/// A neural model that turns a trajectory (layout units) into CTC emissions.
public protocol SwipeEmissionModel: AnyObject {
    func emissions(for points: [Pt]) -> CTCEmissions?
}

public enum CTC {
    @inline(__always) static func lse(_ a: Float, _ b: Float) -> Float {
        if a == -.infinity { return b }
        if b == -.infinity { return a }
        let m = max(a, b)
        return m + logf(expf(a - m) + expf(b - m))
    }

    /// ln P(codes | emissions): the CTC forward algorithm.
    public static func logProb(_ e: CTCEmissions, codes: [Int]) -> Float {
        guard !codes.isEmpty, e.frames > 0 else { return -.infinity }
        let S = 2 * codes.count + 1
        let label: [Int] = (0..<S).map { $0 % 2 == 0 ? e.blank : codes[$0 / 2] }
        var a = [Float](repeating: -.infinity, count: S)
        a[0] = e[0, e.blank]
        a[1] = e[0, codes[0]]
        var b = a
        for t in 1..<e.frames {
            for s in 0..<S {
                var v = a[s]
                if s >= 1 { v = lse(v, a[s - 1]) }
                if s >= 2, label[s] != e.blank, label[s] != label[s - 2] { v = lse(v, a[s - 2]) }
                b[s] = v == -.infinity ? v : v + e[t, label[s]]
            }
            swap(&a, &b)
        }
        return lse(a[S - 1], a[S - 2])
    }

    public struct Hit: Sendable {
        public let codes: [Int]
        public let logProb: Float
    }

    /// CTC prefix beam search constrained to the dictionary DAWG: finds the
    /// words that best explain the emissions. Letters sharing a key (ё on е,
    /// ъ on ь) are read from that key's emission.
    public static func search(_ e: CTCEmissions, model: MorphModel, beam: Int = 32, perFrame: Int = 6,
                              limit: Int = 16) -> [Hit] {
        struct Beam { var blank: Float; var nonBlank: Float; var node: MorphModel.Node
            var total: Float { CTC.lse(blank, nonBlank) } }
        var beams: [[Int]: Beam] = [[]: Beam(blank: 0, nonBlank: -.infinity, node: model.root)]
        let letters = e.outputs - 1

        for t in 0..<e.frames {
            // Letters worth expanding at this frame.
            var top: [(Int, Float)] = []
            for k in 0..<letters where model.keyCode[k] == k { top.append((k, e[t, k])) }
            top.sort { $0.1 > $1.1 }
            let chars = top.prefix(perFrame).filter { $0.1 > -12 }

            var next: [[Int]: Beam] = [:]
            func add(_ p: [Int], node: MorphModel.Node, blank: Float = -.infinity, nonBlank: Float = -.infinity) {
                var b = next[p] ?? Beam(blank: -.infinity, nonBlank: -.infinity, node: node)
                b.blank = lse(b.blank, blank)
                b.nonBlank = lse(b.nonBlank, nonBlank)
                next[p] = b
            }
            let pBlank = e[t, e.blank]
            for (prefix, b) in beams {
                add(prefix, node: b.node, blank: b.total + pBlank)
                let lastKey = prefix.last.map { model.keyCode[$0] }
                if let lastKey {   // stay on the same letter
                    add(prefix, node: b.node, nonBlank: b.nonBlank + e[t, lastKey])
                }
                for (k, lp) in chars {
                    for c in [k] + (model.twins[k] ?? []) {
                        guard let child = model.child(b.node, c) else { continue }
                        let extended = prefix + [c]
                        if k == lastKey {
                            add(extended, node: child, nonBlank: b.blank + lp)   // double letter needs a blank between
                        } else {
                            add(extended, node: child, nonBlank: b.total + lp)
                        }
                    }
                }
            }
            if next.count > beam {
                beams = Dictionary(uniqueKeysWithValues: next.sorted { $0.value.total > $1.value.total }.prefix(beam).map { ($0.key, $0.value) })
            } else {
                beams = next
            }
        }
        return beams.filter { $0.value.node.isFinal && $0.key.count >= 2 }
            .map { Hit(codes: $0.key, logProb: $0.value.total) }
            .sorted { $0.logProb > $1.logProb }
            .prefix(limit).map { $0 }
    }
}

/// Neural decoding layered on a classic decoder: candidates come from both
/// the base decoder and a dictionary-constrained search over the encoder's
/// emissions; all are scored by CTC probability plus word frequency.
public final class NeuralDecoder: SwipeDecoder, @unchecked Sendable {
    public struct Params: Sendable {
        public var ctcWeight: Float = 1.0
        public var priorWeight: Float = 0.7
        /// Weight of the beam decoder's exact geometric cost (0 = neural only).
        public var geometryWeight: Float = 0.1
        public var beam = 32
        public var unknownWordCost: Float = 18
        /// Extra prior cost for spellings that aren't dictionary words.
        public var outOfVocabularyCost: Float = 6
        public init() {}
    }

    public let base: SwipeDecoder
    public let beamDecoder: BeamDecoder
    public let encoder: SwipeEmissionModel
    public var params: Params

    public init(base: SwipeDecoder, beamDecoder: BeamDecoder, encoder: SwipeEmissionModel, params: Params = Params()) {
        self.base = base
        self.beamDecoder = beamDecoder
        self.encoder = encoder
        self.params = params
    }

    public func decode(_ points: [Pt], limit: Int = 8) -> [SwipeCandidate] {
        let baseCands = base.decode(points, limit: 16)
        guard let e = encoder.emissions(for: points) else { return Array(baseCands.prefix(limit)) }
        let model = beamDecoder.model

        var known: [String: Bool] = [:]
        for c in baseCands { known[c.word] = c.isKnown }
        for hit in CTC.search(e, model: model, beam: params.beam) {
            // "почемуто" is how "почему-то" is swiped; take the real spellings.
            let key = String(hit.codes.map { model.alphabet[$0] })
            for w in model.variants[key] ?? [key] { known[w] = true }
        }

        var out: [SwipeCandidate] = []
        for (word, isKnown) in known {
            // The encoder never learned ё and ъ apart from the keys they're typed on.
            let codes = word.lowercased().compactMap { model.code($0) }.map { model.keyCode[$0] }
            guard codes.count >= 2 else { continue }
            let ctc = CTC.logProb(e, codes: codes)
            guard ctc > -.infinity else { continue }
            var prior = model.wordCost(word.lowercased()) ?? params.unknownWordCost
            if !isKnown { prior += params.outOfVocabularyCost }
            var cost = -params.ctcWeight * ctc
            if params.geometryWeight > 0 {
                cost += params.geometryWeight * (beamDecoder.geometry(points, word: word) ?? 30)
            }
            let language = -params.priorWeight * prior
            out.append(SwipeCandidate(word: word, score: -cost + language, distance: cost, logFreq: language, isKnown: isKnown))
        }
        out.sort { $0.score > $1.score }
        return model.preferredSpellings(out, limit: limit)
    }
}
