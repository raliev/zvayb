import Foundation
import SwipeCore
import SwipeLM

// Measures decoder accuracy.
//   swipe-eval                      synthetic swipes (noisy splines through key centres)
//   swipe-eval --words list.txt     synthetic swipes of the given words (e.g. rare forms)
//   swipe-eval --log swipes.jsonl   real swipes recorded by SwipeDemoMac
//   swipe-eval --sentences s.txt --lm DIR   words swiped in sentence context, with/without the
//                                   context model (DIR = folder with ContextLM.mlmodelc)
//   swipe-eval --lm DIR --tokcheck f.tsv    compare the Swift tokenizer with Python ("text<TAB>ids")
//   swipe-eval --retry              swipes the decoder gets wrong, swiped again: the second
//                                   attempt decoded alone vs together with the first (RetryFusion)
// Options: --lang ru|en  --decoder hybrid|beam|geo  --lead 0.45 --margin 1 (hybrid)  --nodict (beam: spell without dictionary)
//          --n 2000  --noise 0.22  --cut 0.3 (corner-cutting)  --seed 1  --sigma/--freq (geo)
//          --set name=value (beam params: passRadius sigmaPass sigmaStraight charWeight
//                            wordWeight unknownWordCost oovPenalty repeatCost)
//          --tempo 0.4             decode as if swiped at this ratio of the typical speed (SwipeTempo)

var args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

struct Rng: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func gauss() -> Float {
        let u1 = max(Float.random(in: 0..<1, using: &self), 1e-7), u2 = Float.random(in: 0..<1, using: &self)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

/// Catmull-Rom spline through jittered key centres: rounded corners like a
/// real finger, plus independent per-key aim error.
/// `cut` pulls each turn towards its neighbours' midpoint (sloppy corner-cutting).
let cut = opt("--cut").flatMap(Float.init) ?? 0

func synthesize(_ keys: [Pt], noise: Float, rng: inout Rng) -> [Pt] {
    var ctrl = keys.map { Pt($0.x + rng.gauss() * noise, $0.y + rng.gauss() * noise) }
    if cut > 0, ctrl.count > 2 {
        let orig = ctrl
        for i in 1..<(orig.count - 1) {
            let mid = (orig[i - 1] + orig[i + 1]) * 0.5
            ctrl[i] = orig[i] + (mid - orig[i]) * cut
        }
    }
    guard ctrl.count >= 2 else { return ctrl }
    let ext = [ctrl[0]] + ctrl + [ctrl[ctrl.count - 1]]
    var out: [Pt] = []
    for i in 1..<(ext.count - 2) {
        let p0 = ext[i - 1], p1 = ext[i], p2 = ext[i + 1], p3 = ext[i + 2]
        for s in 0..<12 {
            let t = Float(s) / 12, t2 = t * t, t3 = t2 * t
            func f(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> Float {
                0.5 * (2 * b + (-a + c) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (-a + 3 * b - 3 * c + d) * t3)
            }
            out.append(Pt(f(p0.x, p1.x, p2.x, p3.x), f(p0.y, p1.y, p2.y, p3.y)))
        }
    }
    out.append(ctrl[ctrl.count - 1])
    return out
}

let t0 = Date()
let language: Language = opt("--lang") == "en" ? .english : .russian
let lexicon = try Lexicon.bundled(language)
print("lexicon: \(lexicon.entries.count) words, loaded in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")

var decoder: SwipeDecoder
if opt("--decoder") == "geo" {
    var params = GeometricDecoder.Params()
    if let s = opt("--sigma").flatMap(Float.init) { params.sigma = s }
    if let f = opt("--freq").flatMap(Float.init) { params.freqWeight = f }
    decoder = GeometricDecoder(lexicon: lexicon, params: params)
    print("decoder: geometric (template matching)")
} else {
    var params = BeamDecoder.Params()
    if args.contains("--nodict") { params.useDictionary = false }
    for (i, a) in args.enumerated() where a == "--set" && i + 1 < args.count {
        let kv = args[i + 1].split(separator: "=")
        guard kv.count == 2, let v = Float(kv[1]) else { continue }
        switch kv[0] {
        case "passRadius": params.passRadius = v
        case "sigmaPass": params.sigmaPass = v
        case "sigmaStraight": params.sigmaStraight = v
        case "charWeight": params.charWeight = v
        case "wordWeight": params.wordWeight = v
        case "unknownWordCost": params.unknownWordCost = v
        case "oovPenalty": params.oovPenalty = v
        case "repeatCost": params.repeatCost = v
        default: print("unknown param \(kv[0])")
        }
    }
    let beam = BeamDecoder(model: try MorphModel.bundled(language), layout: lexicon.layout, params: params)
    if opt("--decoder") == "beam" {
        decoder = beam
        print("decoder: beam\(params.useDictionary ? "" : " (no dictionary)")")
    } else {
        var hp = HybridDecoder.Params()
        if let v = opt("--lead").flatMap(Float.init) { hp.leadDistance = v }
        if let v = opt("--margin").flatMap(Float.init) { hp.leadMargin = v }
        decoder = HybridDecoder(beam: beam, templates: GeometricDecoder(lexicon: lexicon), params: hp)
        print("decoder: hybrid (beam + template rescue)")
    }
}

if let dir = opt("--nn") {
    // Neural encoder layered on top of the classic decoder.
    let encoder = try SwipeEncoderModel(directory: URL(fileURLWithPath: dir))
    var np = NeuralDecoder.Params()
    if let v = opt("--ctc-weight").flatMap(Float.init) { np.ctcWeight = v }
    if let v = opt("--nn-prior").flatMap(Float.init) { np.priorWeight = v }
    if let v = opt("--nn-geo").flatMap(Float.init) { np.geometryWeight = v }
    let beamForGeometry = BeamDecoder(model: try MorphModel.bundled(language), layout: lexicon.layout)
    decoder = NeuralDecoder(base: decoder, beamDecoder: beamForGeometry, encoder: encoder, params: np)
    print("decoder: neural (encoder + dictionary CTC search) over the above")
}

if let r = opt("--tempo").flatMap(Float.init) {
    let adjust = SwipeTempo().adjustment(ratio: r)
    var t = DecoderTuning()
    if let beam = (decoder as? HybridDecoder)?.beam ?? (decoder as? BeamDecoder) {
        t.oovPenalty = beam.params.oovPenalty
        t.wordWeight = beam.params.wordWeight
        t.passRadius = beam.params.passRadius
    }
    if let h = decoder as? HybridDecoder { t.leadMargin = h.params.leadMargin }
    t.apply(to: decoder, tempo: adjust)
    print(String(format: "tempo ratio %.2f: literalness %+.2f, oov ×%.2f, language ×%.2f, lead ×%.2f",
                 r, adjust.literalness, adjust.oovPenalty, adjust.language, adjust.leadDistance))
}

// Personal swipe memory learned from labelled swipes in a file (simulates corrections).
var personal: PersonalSwipes?
if let path = opt("--learn-from") {
    let store = PersonalSwipes(url: nil)
    if let b = opt("--personal-bonus").flatMap(Float.init) { store.maxBonus = b }
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
        if let s = try? JSONDecoder().decode(SwipeSample.self, from: Data(line.utf8)) { store.add(word: s.word, points: s.points) }
    }
    personal = store
    print("personal memory: \(store.count) swipes")
}

let contextLM: ContextLM? = try opt("--lm").map { try ContextLM(directory: URL(fileURLWithPath: $0)) }

if let path = opt("--tokcheck"), let lm = contextLM {
    var ok = 0, total = 0
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
        let parts = line.split(separator: "\t")
        guard parts.count == 2 else { continue }
        let expected = parts[1].split(separator: " ").compactMap { Int32($0) }
        let got = lm.tokenizer.encode(String(parts[0]))
        total += 1
        if got == expected { ok += 1 } else if total - ok <= 5 { print("MISMATCH \(parts[0])\n  py \(expected)\n  sw \(got)") }
    }
    print("tokenizer parity: \(ok)/\(total)")
    exit(0)
}

if let path = opt("--sentences") {
    // Each word of held-out sentences is swiped (synthetically) with the
    // previous words as context: measures what the context model adds.
    let noise = opt("--noise").flatMap(Float.init) ?? 0.22
    let limit = opt("--n").flatMap(Int.init) ?? 500
    var rng = Rng(s: UInt64(opt("--seed").flatMap(Int.init) ?? 1))
    var weights = ContextRerank.Weights()
    if let w = opt("--ctx-weight").flatMap(Float.init) { weights.context = w }
    if let w = opt("--prior-weight").flatMap(Float.init) { weights.prior = w }
    let layout = lexicon.layout
    let alphabet = Set(language.alphabet)
    func norm(_ w: String) -> String { w.lowercased().replacingOccurrences(of: "ё", with: "е") }
    var base = 0, ctx = 0, oracle = 0, n = 0
    var lmTime: Double = 0
    var examples: [String] = []
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").prefix(limit) {
        let words = line.split(separator: " ").map(String.init)
        for (i, raw) in words.enumerated() {
            let w = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?'-"))
            guard w.count >= 2, w.allSatisfy({ alphabet.contains($0) }) else { continue }
            var keys: [Int] = []
            for c in w { if let k = layout.keyIndex(for: c), keys.last != k { keys.append(k) } }
            guard keys.count >= 2 else { continue }
            let pts = synthesize(keys.map { layout.keys[$0].center }, noise: noise, rng: &rng)
            let cands = decoder.decode(pts, limit: 16)
            guard !cands.isEmpty else { continue }
            n += 1
            let target = norm(w)
            if norm(cands[0].word) == target { base += 1 }
            if cands.contains(where: { norm($0.word) == target }) { oracle += 1 }
            var best = cands[0]
            if let lm = contextLM {
                let t = Date()
                let lp = lm.logProbs(context: words[..<i].joined(separator: " "), candidates: cands.map(\.word))
                lmTime += Date().timeIntervalSince(t)
                best = ContextRerank.apply(cands, logProbs: lp, weights: weights)[0]
            }
            if norm(best.word) == target { ctx += 1 }
            if norm(best.word) == target, norm(cands[0].word) != target, examples.count < 8 {
                examples.append("  fixed: …\(words[max(0, i - 3)..<i].joined(separator: " ")) [\(cands[0].word) → \(best.word)]")
            }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "%d words: top-1 without context %.1f%%, with context %.1f%% (correct word among candidates %.1f%%)",
                 n, Double(base) / d * 100, Double(ctx) / d * 100, Double(oracle) / d * 100))
    if contextLM != nil { print(String(format: "context model: %.1f ms per swipe", lmTime / d * 1000)) }
    examples.forEach { print($0) }
    exit(0)
}

if let path = opt("--replay") {
    // Re-decodes each logged swipe of the language, without context and (with
    // --lm) with the logged context, as TSV for scripts/swipe_log_table.py:
    // line index, logged first candidate, replayed first, context-reranked first, reranked list.
    var weights = ContextRerank.Weights()
    if let w = opt("--ctx-weight").flatMap(Float.init) { weights.context = w }
    if let w = opt("--prior-weight").flatMap(Float.init) { weights.prior = w }
    print("idx\tlogged_top\treplay_top\tctx_top\tctx_candidates")
    let dec = SwipeSample.decoder
    for (i, line) in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").enumerated() {
        guard let s = try? dec.decode(SwipeSample.self, from: Data(line.utf8)),
              s.language == nil || s.language == language.id else { continue }
        let wide = decoder.decode(s.points, limit: contextLM == nil ? 8 : 16)
        guard let first = wide.first else { continue }
        var ranked = wide
        if let lm = contextLM, wide.count > 1 {
            let lp = lm.logProbs(context: s.context ?? "", candidates: wide.map(\.word))
            if lp.contains(where: { $0 != nil }) { ranked = ContextRerank.apply(wide, logProbs: lp, weights: weights) }
        }
        let top8 = ranked.prefix(8).map(\.word)
        print("\(i)\t\(s.candidates.first ?? "")\t\(first.word)\t\(top8[0])\t\(top8.joined(separator: " | "))")
    }
    exit(0)
}

struct Case { let word: String; let points: [Pt] }
var cases: [Case] = []

if let path = opt("--log") {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    let dec = SwipeSample.decoder
    for line in text.split(separator: "\n") {
        // Only swipes whose word stayed in the text have a trustworthy label.
        if let s = try? dec.decode(SwipeSample.self, from: Data(line.utf8)), (s.outcome ?? .kept) == .kept,
           s.language == nil || s.language == language.id {
            cases.append(Case(word: s.word, points: s.points))
        }
    }
    print("replaying \(cases.count) recorded swipes")
} else if let path = opt("--words") {
    let noise = opt("--noise").flatMap(Float.init) ?? 0.22
    var rng = Rng(s: UInt64(opt("--seed").flatMap(Int.init) ?? 1))
    let layout = lexicon.layout
    for w in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init) {
        var keys: [Int] = []
        for c in w { if let k = layout.keyIndex(for: c), keys.last != k { keys.append(k) } }
        guard keys.count >= 2 else { continue }
        cases.append(Case(word: w, points: synthesize(keys.map { layout.keys[$0].center }, noise: noise, rng: &rng)))
    }
    print("synthetic: \(cases.count) swipes of words from \(path), aim noise σ=\(noise)")
} else {
    let n = opt("--n").flatMap(Int.init) ?? 2000
    let noise = opt("--noise").flatMap(Float.init) ?? 0.22
    var rng = Rng(s: UInt64(opt("--seed").flatMap(Int.init) ?? 1))
    // Words drawn by corpus frequency (what you actually type), restricted to
    // swipeable ones (≥2 distinct keys).
    let pool = lexicon.entries.filter { $0.keys.count >= 2 }
    let weights = pool.map { exp($0.logFreq) }
    let total = weights.reduce(0, +)
    var cdf: [Float] = []; var acc: Float = 0
    for w in weights { acc += w / total; cdf.append(acc) }
    let centers = lexicon.layout.keys.map(\.center)
    for _ in 0..<n {
        let r = Float.random(in: 0..<1, using: &rng)
        var lo = 0, hi = cdf.count - 1
        while lo < hi { let m = (lo + hi) / 2; if cdf[m] < r { lo = m + 1 } else { hi = m } }
        let e = pool[lo]
        cases.append(Case(word: e.word, points: synthesize(e.keys.map { centers[Int($0)] }, noise: noise, rng: &rng)))
    }
    print("synthetic: \(n) swipes, aim noise σ=\(noise) key widths")
}

if args.contains("--retry"), let beam = (decoder as? HybridDecoder)?.beam ?? (decoder as? BeamDecoder) {
    // Each wrongly decoded swipe is swiped again (new noise); the first word is deleted.
    let noise = opt("--noise").flatMap(Float.init) ?? 0.22
    var rng = Rng(s: UInt64(opt("--seed").flatMap(Int.init) ?? 1) &+ 7)
    let layout = lexicon.layout
    let yo: (String) -> String = { $0.lowercased().replacingOccurrences(of: "ё", with: "е") }
    var failed = 0, alone = 0, aloneSame = 0, fused = 0, fusedTop3 = 0, aloneTop3 = 0, worse = 0
    var examples: [String] = []
    for c in cases {
        let first = decoder.decode(c.points, limit: 16)
        guard let wrong = first.first, yo(wrong.word) != yo(c.word) else { continue }
        failed += 1
        var keys: [Int] = []
        for ch in c.word { if let k = layout.keyIndex(for: ch), keys.last != k { keys.append(k) } }
        let again = synthesize(keys.map { layout.keys[$0].center }, noise: noise, rng: &rng)
        let second = decoder.decode(again, limit: 16)
        let retry = RetryEvidence(attempts: [c.points], rejected: [wrong.word.lowercased()], candidates: Array(first.prefix(8)))
        var rp = RetryFusion.Params()
        if let v = opt("--retry-weight").flatMap(Float.init) { rp.weight = v }
        if let v = opt("--retry-cap").flatMap(Float.init) { rp.cap = v }
        let both = RetryFusion.apply(second, points: again, retry: retry, beam: beam, params: rp)
        let target = yo(c.word)
        let a = second.first.map { yo($0.word) }, f = both.first.map { yo($0.word) }
        if a == target { alone += 1 }
        if a == yo(wrong.word) { aloneSame += 1 }
        if f == target { fused += 1 }
        if a == target && f != target { worse += 1 }
        if second.prefix(3).contains(where: { yo($0.word) == target }) { aloneTop3 += 1 }
        if both.prefix(3).contains(where: { yo($0.word) == target }) { fusedTop3 += 1 }
        if f == target, a != target, examples.count < 10 {
            examples.append("  \(c.word): first «\(wrong.word)», again alone «\(a ?? "∅")» → together «\(both[0].word)»")
        }
    }
    let d = Double(max(failed, 1))
    print("\(failed) of \(cases.count) swipes decoded wrong and retried")
    print(String(format: "second attempt alone:    top-1 %.1f%%  top-3 %.1f%%  (same wrong word again %.1f%%)",
                 Double(alone) / d * 100, Double(aloneTop3) / d * 100, Double(aloneSame) / d * 100))
    print(String(format: "decoded with the first:  top-1 %.1f%%  top-3 %.1f%%  (lost a right answer %.1f%%)",
                 Double(fused) / d * 100, Double(fusedTop3) / d * 100, Double(worse) / d * 100))
    examples.forEach { print($0) }
    exit(0)
}

var top1 = 0, top3 = 0, missing = 0
var errors: [String: Int] = [:]
let start = Date()
for c in cases {
    let res = (personal.map { $0.apply(decoder.decode(c.points, limit: 16), points: c.points) }
               ?? decoder.decode(c.points, limit: 5)).prefix(5).map(\.word)
    // е/ё are not distinguished (datasets such as Yandex Cup write е everywhere).
    let yo: (String) -> String = { $0.lowercased().replacingOccurrences(of: "ё", with: "е") }
    let target = yo(c.word), got = res.map(yo)
    if got.first == target { top1 += 1 } else { errors["\(c.word) → \(res.first ?? "∅")", default: 0] += 1 }
    if got.prefix(3).contains(target) { top3 += 1 }
    if !lexicon.contains(c.word) { missing += 1 }
    if args.contains("--verbose") { print(c.word, "→", res.prefix(3).joined(separator: ", ")) }
    if args.contains("--debug") {
        for cand in decoder.decode(c.points, limit: 30) where cand.word == "плыть" || cand.word == c.word || cand.word == "алфавит" {
            print(String(format: "    %-14@ score %7.2f  cost %7.2f  lang %7.2f  %@", cand.word as NSString, cand.score,
                         cand.distance, cand.logFreq, cand.isKnown ? "" : "(собрано)"))
        }
    }
}
let elapsed = Date().timeIntervalSince(start)
let n = Double(max(cases.count, 1))
print(String(format: "top-1 %.1f%%   top-3 %.1f%%   %.1f ms/swipe", Double(top1) / n * 100, Double(top3) / n * 100, elapsed / n * 1000))
if missing > 0 { print("\(missing) target words are not in the 100k frequency list") }
print("most common errors:")
for (k, v) in errors.sorted(by: { $0.value > $1.value }).prefix(15) { print("  \(v)× \(k)") }
