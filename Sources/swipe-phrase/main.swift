import Foundation
import SwipeCore
import SwipeLM

// Prototype: one continuous swipe for a whole phrase, without lifting the finger
// between words. Measures how well phrases can be recovered.
//
//   swipe-phrase --sentences val.txt [--lm iOS/LM] [--words 1,2,3,5,7] [--n 200]
//                [--oov] [--noise 0.22] [--split 0] [--beam 300] [--nbest 40]
//                [--ctx-weight 1] [--prior-weight 0.3] [--verbose]
//
// --oov: every phrase contains exactly one word missing from the dictionary.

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

/// Same synthetic swipe as swipe-eval: Catmull-Rom spline through jittered key centres.
func synthesize(_ keys: [Pt], noise: Float, rng: inout Rng) -> [Pt] {
    let ctrl = keys.map { Pt($0.x + rng.gauss() * noise, $0.y + rng.gauss() * noise) }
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

// MARK: - Evaluation

let language: Language = opt("--lang") == "en" ? .english : .russian
let model = try MorphModel.bundled(language)
let layout = language.letterLayout
var pp = PhraseDecoder.Params()
pp.maxPoints = 4000
if let v = opt("--split").flatMap(Float.init) { pp.splitPenalty = v }
if let v = opt("--beam").flatMap(Int.init) { pp.beamKnown = v; pp.beamFree = v / 2 }
if let v = opt("--bbeam").flatMap(Int.init) { pp.beamBoundary = v }
if let v = opt("--nbest").flatMap(Int.init) { pp.nbest = v }
if let v = opt("--oov-penalty").flatMap(Float.init) { pp.oovPenalty = v }
if let v = opt("--radius").flatMap(Float.init) { pp.passRadius = v }
// Bundled bigram model unless --nobigram.
let bigram = args.contains("--nobigram") ? nil : BigramModel.bundled(language)
if let l = opt("--lambda").flatMap(Float.init) { bigram?.lambda = l }
print("bigram model: \(bigram == nil ? "off" : "bundled")")
let decoder = PhraseDecoder(model: model, layout: layout, bigram: bigram, params: pp)
let contextLM = try opt("--lm").map { try ContextLM(directory: URL(fileURLWithPath: $0)) }
// Baseline: the same words swiped one by one (finger lifted) with today's decoder.
let pack = try LanguagePack.bundled(language)
let rescoreTop = opt("--rescore").flatMap(Int.init) ?? 40
let ctxWeight = opt("--ctx-weight").flatMap(Float.init) ?? 1.0
let priorWeight = opt("--prior-weight").flatMap(Float.init) ?? 0.3
let noise = opt("--noise").flatMap(Float.init) ?? 0.22
let perLength = opt("--n").flatMap(Int.init) ?? 150
let lengths = (opt("--words") ?? "1,2,3,4,5,7").split(separator: ",").compactMap { Int($0) }
let oovMode = args.contains("--oov")
let verbose = args.contains("--verbose")
var rng = Rng(s: UInt64(opt("--seed").flatMap(Int.init) ?? 1))

func norm(_ w: String) -> String { w.lowercased().replacingOccurrences(of: "ё", with: "е") }
func editDistance(_ a: [String], _ b: [String]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count)
    for i in 1...a.count {
        var cur = [i] + Array(repeating: 0, count: b.count)
        for j in 1...b.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        prev = cur
    }
    return prev[b.count]
}

// Candidate phrases: runs of consecutive words of held-out sentences, letters only.
let alphabet = Set(language.alphabet)
var sentences: [[String]] = []
for line in try String(contentsOfFile: opt("--sentences")!, encoding: .utf8).split(separator: "\n") {
    let words = line.lowercased().split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?:;\"«»()")) }
    // Keep sentences in this language only.
    let ok = words.filter { !$0.isEmpty && $0.allSatisfy { alphabet.contains($0) } }
    if ok.count * 10 >= words.count * 8 { sentences.append(words) }
}
sentences.shuffle(using: &rng)

func phrases(length k: Int, count: Int) -> [[String]] {
    var out: [[String]] = []
    for s in sentences where s.count >= k {
        for start in stride(from: 0, through: s.count - k, by: k) {
            let ph = Array(s[start..<start + k])
            guard ph.allSatisfy({ !$0.isEmpty && $0.allSatisfy { alphabet.contains($0) } }) else { continue }
            let oov = ph.filter { !model.contains($0) }
            if oovMode {
                guard oov.count == 1, oov[0].count >= 4 else { continue }
            } else if !oov.isEmpty { continue }
            var keys: [Int] = []
            for w in ph { for c in w { if let key = layout.keyIndex(for: c), keys.last != key { keys.append(key) } } }
            guard keys.count >= 2 else { continue }
            out.append(ph)
            break
        }
        if out.count >= count { break }
    }
    return out
}

print("language \(language.id), noise σ=\(noise), split penalty \(pp.splitPenalty), beam \(pp.beamKnown)/\(pp.beamFree)/\(pp.beamBoundary)\(oovMode ? ", one OOV word per phrase" : "")")
print("words | phrases | per-word swipes exact (+LM) | phrase exact top-1 | +LM | in N-best | WER | +LM WER | words ok in slot top-3 | ms decode (p50/p90) | ms LM\(oovMode ? " | OOV word exact" : "")")

// Free text: the finger is lifted at punctuation, every chunk between is one swipe.
func rescore(_ hyps: [PhraseHypothesis], left: String) -> PhraseHypothesis? {
    guard let lm = contextLM else { return hyps.first }
    var w = PhraseRescore.Weights()
    w.context = ctxWeight
    w.prior = priorWeight
    return PhraseRescore.apply(hyps, scorer: lm, context: left, top: rescoreTop, weights: w).first
}

func swipe(_ word: String) -> [Pt]? {
    var keys: [Int] = []
    for c in word { if let key = layout.keyIndex(for: c), keys.last != key { keys.append(key) } }
    return keys.count >= 2 ? synthesize(keys.map { layout.keys[$0].center }, noise: noise, rng: &rng) : nil
}

if let path = opt("--text") {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    // Tokens: words (hyphen dropped: "свайп-клавиатуру" is swiped in one go) and separators.
    enum Tok { case word(String), punct(String) }
    var toks: [Tok] = []
    var cur = ""
    for ch in text {
        let c = Character(ch.lowercased())
        if alphabet.contains(c) || (ch == "-" && !cur.isEmpty) { if ch != "-" { cur.append(c) }; continue }
        if !cur.isEmpty { toks.append(.word(cur)); cur = "" }
        if ch == " " || ch == "\n" { continue }
        toks.append(.punct(String(ch)))     // punctuation, or a token typed by hand ("iOS")
    }
    if !cur.isEmpty { toks.append(.word(cur)) }

    var chunks: [[String]] = [[]]
    for t in toks { switch t { case .word(let w): chunks[chunks.count - 1].append(w); case .punct: if !chunks.last!.isEmpty { chunks.append([]) } } }
    chunks = chunks.filter { !$0.isEmpty }

    var phraseOut: [String] = [], wordOut: [String] = []
    var phraseErr = 0, wordErr = 0, total = 0
    var report: [String] = []
    for ch in chunks {
        total += ch.count
        // One swipe for the whole chunk.
        let left = phraseOut.joined(separator: " ")
        var got: [String] = []
        if let pts = swipe(ch.joined()) {
            let t = Date()
            let hyps = decoder.decode(pts, previousWord: phraseOut.last)
            let best = rescore(hyps, left: left)
            got = best?.words.map(\.text) ?? []
            _ = t
        }
        let e = editDistance(got.map(norm), ch.map(norm))
        phraseErr += e
        phraseOut += got
        report.append((e == 0 ? "  ✓ " : "  ✗ ") + ch.joined(separator: " ") + (e == 0 ? "" : "\n      → " + got.joined(separator: " ")))
        // Baseline: one swipe per word, context-reranked.
        for w in ch {
            var top = w   // one-key words ("в") are tapped
            if let pts = swipe(w) {
                let cands = pack.decoder.decode(pts, limit: 16)
                top = cands.first?.word ?? "∅"
                if let lm = contextLM, !cands.isEmpty {
                    let lp = lm.logProbs(context: wordOut.joined(separator: " "), candidates: cands.map(\.word))
                    top = ContextRerank.apply(cands, logProbs: lp).first!.word
                }
            }
            if norm(top) != norm(w) { wordErr += 1; report.append("      (по слову: \(w) → \(top))") }
            wordOut.append(top)
        }
    }
    report.forEach { print($0) }
    print(String(format: "\n%d swipes, %d words: phrase-swipe WER %.1f%% (%d errors), word-by-word WER %.1f%% (%d errors)",
                 chunks.count, total, Double(phraseErr) / Double(total) * 100, phraseErr,
                 Double(wordErr) / Double(total) * 100, wordErr))
    print("\nФразами: " + phraseOut.joined(separator: " "))
    exit(0)
}

for k in lengths {
    let set = phrases(length: k, count: perLength)
    var exact = 0, exactLM = 0, inNbest = 0, errs = 0, errsLM = 0, total = 0, slotOK = 0, oovOK = 0
    var times: [Double] = []
    var lmTime: Double = 0
    var baseExact = 0, baseExactLM = 0
    for ph in set {
        // Baseline: each word its own swipe.
        var allOK = true, allOKLM = true
        for (i, w) in ph.enumerated() {
            var wk: [Int] = []
            for c in w { if let key = layout.keyIndex(for: c), wk.last != key { wk.append(key) } }
            if wk.count < 2 {   // one-key words are tapped
                continue
            }
            let cands = pack.decoder.decode(synthesize(wk.map { layout.keys[$0].center }, noise: noise, rng: &rng), limit: 16)
            if norm(cands.first?.word ?? "") != norm(w) { allOK = false }
            var top = cands.first?.word ?? ""
            if let lm = contextLM, !cands.isEmpty {
                let lp = lm.logProbs(context: ph[..<i].joined(separator: " "), candidates: cands.map(\.word))
                top = ContextRerank.apply(cands, logProbs: lp).first!.word
            }
            if norm(top) != norm(w) { allOKLM = false }
        }
        if allOK { baseExact += 1 }
        if allOKLM { baseExactLM += 1 }

        var keys: [Int] = []
        for w in ph { for c in w { if let key = layout.keyIndex(for: c), keys.last != key { keys.append(key) } } }
        guard keys.count >= 2 else { continue }
        let pts = synthesize(keys.map { layout.keys[$0].center }, noise: noise, rng: &rng)
        let t = Date()
        let hyps = decoder.decode(pts)
        times.append(Date().timeIntervalSince(t) * 1000)
        let target = ph.map(norm)
        total += k
        guard !hyps.isEmpty else { errs += k; errsLM += k; continue }

        let t2 = Date()
        let best = rescore(hyps, left: "") ?? hyps[0]
        lmTime += Date().timeIntervalSince(t2) * 1000
        let got = hyps[0].words.map { norm($0.text) }
        let gotLM = best.words.map { norm($0.text) }
        if got == target { exact += 1 }
        if gotLM == target { exactLM += 1 }
        if hyps.contains(where: { $0.words.map { norm($0.text) } == target }) { inNbest += 1 }
        errs += editDistance(got, target)
        errsLM += editDistance(gotLM, target)
        // Slot alternatives: if the segmentation matches, each word of the best
        // hypothesis can be swapped for words of other hypotheses with the same span.
        if gotLM.count == k {
            for (i, w) in best.words.enumerated() {
                var alts: [String] = []
                for h in hyps { for o in h.words where o.start == w.start && o.end == w.end && !alts.contains(norm(o.text)) { alts.append(norm(o.text)) } }
                if alts.prefix(3).contains(target[i]) { slotOK += 1 }
            }
        }
        if oovMode, let o = ph.first(where: { !model.contains($0) }), gotLM.contains(norm(o)) { oovOK += 1 }
        if verbose && gotLM != target {
            print("  \(ph.joined(separator: " ")) → \(best.text)   [raw: \(hyps[0].text)]")
        }
    }
    times.sort()
    let m = Double(max(set.count, 1))
    let p50 = times.isEmpty ? 0 : times[times.count / 2], p90 = times.isEmpty ? 0 : times[times.count * 9 / 10]
    print(String(format: "%5d | %7d | %13.1f%% (%5.1f%%) | %16.1f%% | %5.1f%% | %8.1f%% | %4.1f%% | %6.1f%% | %21.1f%% | %8.0f / %-6.0f | %5.0f",
                 k, set.count, Double(baseExact) / m * 100, Double(baseExactLM) / m * 100, Double(exact) / m * 100, Double(exactLM) / m * 100, Double(inNbest) / m * 100,
                 Double(errs) / Double(max(total, 1)) * 100, Double(errsLM) / Double(max(total, 1)) * 100,
                 Double(slotOK) / Double(max(total, 1)) * 100, p50, p90, lmTime / m)
          + (oovMode ? String(format: " | %.1f%%", Double(oovOK) / m * 100) : ""))
}
