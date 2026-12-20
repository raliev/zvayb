import Foundation
import SwipeCore
import SwipeLM

// Mines pairs of lexically distinct words whose swipe curves on the keyboard
// are identical or nearly identical, classifies the geometric mechanism behind
// each collision, and automatically verifies whether Swibe's decoders (Beam,
// Hybrid, and Core ML Neural CTC) can actually distinguish them.
//
// Usage:
//   swipe-twins [--lang ru|en] [--top 45000] [--min-len 4] [--max-dtw 0.25]
//               [--per-pattern 2] [--verify-limit 180] [--trials 16]
//               [--noise 0.18] [--cut 0.12] [--nn iOS/NN] [--lm iOS/LM]
//               [--real-logs f1.jsonl,f2.jsonl] [--out benchmarks/twins_ru.jsonl]
//               [--bench benchmarks/twins_ru.jsonl] [--include-related]

let args = Array(CommandLine.arguments.dropFirst())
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
        let u1 = max(Float.random(in: 0..<1, using: &self), 1e-7)
        let u2 = Float.random(in: 0..<1, using: &self)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

func synthesize(_ keys: [Pt], noise: Float, cut: Float, rng: inout Rng) -> [Pt] {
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
    out.reserveCapacity((ctrl.count - 1) * 12 + 1)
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

/// Banded mean DTW matching GeometricDecoder.
func bandedDTW(_ a: [Pt], _ b: [Pt], bandFraction: Float = 0.25) -> Float {
    let n = a.count
    let band = max(2, Int(Float(n) * bandFraction))
    let inf = Float.greatestFiniteMagnitude
    var prev = [Float](repeating: inf, count: n)
    var cur = [Float](repeating: inf, count: n)
    var prevLen = [Int32](repeating: 0, count: n)
    var curLen = [Int32](repeating: 0, count: n)
    for i in 0..<n {
        for j in 0..<n { cur[j] = inf }
        let lo = max(0, i - band), hi = min(n - 1, i + band)
        for j in lo...hi {
            let c = a[i].dist(b[j])
            if i == 0 && j == 0 { cur[j] = c; curLen[j] = 1; continue }
            var best = inf, len: Int32 = 0
            if i > 0, prev[j] < best { best = prev[j]; len = prevLen[j] }
            if j > 0, cur[j - 1] < best { best = cur[j - 1]; len = curLen[j - 1] }
            if i > 0, j > 0, prev[j - 1] <= best { best = prev[j - 1]; len = prevLen[j - 1] }
            if best < inf { cur[j] = best + c; curLen[j] = len + 1 }
        }
        swap(&prev, &cur)
        swap(&prevLen, &curLen)
    }
    return prev[n - 1] / Float(max(prevLen[n - 1], 1))
}

// MARK: - Lexical & Geometric Classification

enum Mechanism: String, Codable, CaseIterable {
    case exactSameKeys = "exact-keys"         // identical collapsed key sequence (doubles, ъ/х)
    case transitRight = "transit-right"       // collinear left->right transit (пост / прост)
    case transitLeft = "transit-left"         // collinear right->left reverse transit
    case transitVert = "transit-vert"         // vertical cross-row transit (г-[о]-т, к-[а]-с)
    case transitDiag = "transit-diag"         // diagonal cross-row transit (е-[р]-т, ш-[о]-и)
    case hairpinFold = "hairpin-fold"         // tight fold / micro-backtrack along stroke
    case shiftedBothEnds = "shifted-2-ends"   // both start & end keys differ (алфавит / плыть)
    case shiftedOneEnd = "shifted-1-end"      // start OR end key differs (далеко / жалко)
    case parallelInterior = "parallel-inner"  // same ends, distinct neighboring interior keys

    var titleRU: String {
        switch self {
        case .exactSameKeys: return "Совпадение клавиш (удвоения / ъ↔х)"
        case .transitRight: return "Транзит вправо по ряду"
        case .transitLeft: return "Обратный транзит влево по ряду"
        case .transitVert: return "Вертикальный прострел через ряд"
        case .transitDiag: return "Диагональный прострел между рядами"
        case .hairpinFold: return "Складка / возвратная микро-петля"
        case .shiftedBothEnds: return "Разные и старт, и финиш (параллельный контур)"
        case .shiftedOneEnd: return "Сдвиг старта или финиша на соседнюю клавишу"
        case .parallelInterior: return "Соседние внутренние вершины"
        }
    }
}

func normYo(_ s: String) -> String {
    s.lowercased().replacingOccurrences(of: "ё", with: "е")
}

func isLikelySubtitleProperName(_ w: String, cost: Float, lang: Language) -> Bool {
    guard lang.id == "ru" else { return false }
    let s = normYo(w)
    let foreignClusters = ["дж", "фф", "кк", "дд", "тт", "мэ", "пэ", "оа", "аа", "йо", "уо", "лло", "рри", "нни", "лли", "сси"]
    for c in foreignClusters where s.contains(c) {
        if ["россии", "россия", "миссии", "миссия", "миллион", "коллектив"].contains(s) { continue }
        return true
    }
    if s.count <= 4 && cost > 11.6 { return true }
    if s.count == 5 && cost > 12.4 { return true }
    return false
}

let ruPrefixes = ["пере", "пред", "про", "при", "под", "над", "раз", "рас", "без", "бес", "воз", "вос",
                  "по", "за", "на", "вы", "об", "от", "до", "не", "со", "во", "из", "ис",
                  "с", "у", "о", "в", "к"]

func isMorphologicallyRelated(_ aRaw: String, _ bRaw: String, lang: Language) -> Bool {
    let a = Array(normYo(aRaw)), b = Array(normYo(bRaw))
    if a == b { return true }
    let nA = a.count, nB = b.count
    let minL = min(nA, nB), maxL = max(nA, nB)

    // Common prefix & suffix length
    var cp = 0
    while cp < minL && a[cp] == b[cp] { cp += 1 }
    var cs = 0
    while cs < (minL - cp) && a[nA - 1 - cs] == b[nB - 1 - cs] { cs += 1 }

    // Same-stem inflections (e.g. человека/человеку, мертва/мертвы, пост/поста)
    if cp >= 4 && maxL - cp <= 3 { return true }
    if minL <= 5 && cp >= 3 && maxL - cp <= 2 { return true }
    if cp >= 3 && cp + cs >= minL && abs(nA - nB) <= 2 { return true }

    // Collapsed double-letter spelling variants of same word (рассеяно/рассеянно, каса/касса if same stem)
    func collapseChars(_ chars: [Character]) -> [Character] {
        var res: [Character] = []
        for c in chars where res.last != c { res.append(c) }
        return res
    }
    if cp >= 2 && collapseChars(a) == collapseChars(b) { return true }

    if lang.id == "ru" {
        let sA = String(a), sB = String(b)
        let (shortW, longW) = nA <= nB ? (sA, sB) : (sB, sA)
        // Simple prefix + base word (читать / считать, работать / поработать)
        if shortW.count >= 4 {
            for p in ruPrefixes where longW == p + shortW { return true }
        }
        // Two prefixes on the same stem >= 3 chars (по+верить / про+верить, в+ходит / вы+ходит)
        // Note: keeps пост / прост because stem "ст" is only 2 chars!
        for p1 in ruPrefixes where sA.hasPrefix(p1) {
            let stem = sA.dropFirst(p1.count)
            guard stem.count >= 3 else { continue }
            for p2 in ruPrefixes where p1 != p2 && sB == p2 + stem { return true }
        }
    } else {
        let sA = String(a), sB = String(b)
        for suf in ["s", "es", "ed", "ing", "er", "ly", "d"] {
            if sA + suf == sB || sB + suf == sA { return true }
        }
    }
    return false
}

func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
    let m = a.count, n = b.count
    if m == 0 { return n }
    if n == 0 { return m }
    var prev = Array(0...n)
    var cur = [Int](repeating: 0, count: n + 1)
    for i in 1...m {
        cur[0] = i
        for j in 1...n {
            let cost = a[i - 1] == b[j - 1] ? 0 : 1
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
        }
        swap(&prev, &cur)
    }
    return prev[n]
}

func longestCommonSubstring(_ a: [Character], _ b: [Character]) -> Int {
    var best = 0
    var prev = [Int](repeating: 0, count: b.count + 1)
    var cur = [Int](repeating: 0, count: b.count + 1)
    for i in 1...a.count {
        for j in 1...b.count {
            if a[i - 1] == b[j - 1] {
                cur[j] = prev[j - 1] + 1
                if cur[j] > best { best = cur[j] }
            } else {
                cur[j] = 0
            }
        }
        swap(&prev, &cur)
    }
    return best
}

func lexicalDissimilarity(_ wA: String, _ wB: String) -> Float {
    let a = Array(normYo(wA)), b = Array(normYo(wB))
    let lev = Float(levenshtein(a, b)) / Float(max(a.count, b.count))
    let lcs = longestCommonSubstring(a, b)
    var score = lev
    if a.first != b.first { score += 0.25 }
    if a.last != b.last { score += 0.20 }
    if lcs <= 2 { score += 0.25 } else if lcs == 3 { score += 0.10 }
    return score
}

/// Checks if `sub` is a subsequence of `full`; if so, returns each omitted key along with its flanking keys in `full`.
func subsequenceGaps(sub: [Int], full: [Int]) -> [(prev: Int, mid: Int, next: Int)]? {
    guard sub.count < full.count else { return nil }
    var matchedFullIndices: [Int] = []
    var si = 0
    for (fi, fk) in full.enumerated() {
        if si < sub.count && fk == sub[si] {
            matchedFullIndices.append(fi)
            si += 1
        }
    }
    guard si == sub.count else { return nil }
    let matchedSet = Set(matchedFullIndices)
    var gaps: [(Int, Int, Int)] = []
    for fi in 0..<full.count where !matchedSet.contains(fi) {
        let prevIdx = matchedFullIndices.last(where: { $0 < fi }) ?? max(0, fi - 1)
        let nextIdx = matchedFullIndices.first(where: { $0 > fi }) ?? min(full.count - 1, fi + 1)
        gaps.append((full[prevIdx], full[fi], full[nextIdx]))
    }
    return gaps
}

func classifyCollision(keysA: [Int], keysB: [Int], layout: KeyboardLayout) -> (mechanism: Mechanism, signature: String, detail: String) {
    let labels = layout.keys.map(\.label)
    let centers = layout.keys.map(\.center)

    if keysA == keysB {
        let seq = keysA.map { labels[$0] }.joined()
        return (.exactSameKeys, "exact:\(seq.prefix(4))", "одинаковые клавиши «\(seq)»")
    }

    let (shortK, longK) = keysA.count <= keysB.count ? (keysA, keysB) : (keysB, keysA)
    if let gaps = subsequenceGaps(sub: shortK, full: longK), !gaps.isEmpty {
        // Inspect the primary inserted key(s)
        var hasDiag = false, hasVert = false, hasLeft = false, hasRight = false, hasFold = false
        var sigParts: [String] = []
        var descParts: [String] = []

        for (kp, km, kn) in gaps {
            let A = centers[kp], M = centers[km], B = centers[kn]
            let ab = B - A
            let len2 = ab.x * ab.x + ab.y * ab.y
            let sym = "\(labels[kp])→[\(labels[km])]→\(labels[kn])"
            if len2 < 1e-4 || kp == kn {
                hasFold = true
                sigParts.append("fold:\(labels[kp])-\(labels[km])")
                descParts.append("возврат \(sym)")
                continue
            }
            let am = M - A
            let t = (am.x * ab.x + am.y * ab.y) / len2
            let tClamped = min(1, max(0, t))
            let perp = M.dist(A + ab * tClamped)
            if t >= 0.05 && t <= 0.95 && perp <= 0.28 {
                if abs(ab.y) < 0.1 {
                    if ab.x > 0 {
                        hasRight = true
                        sigParts.append("R:\(labels[kp])[\(labels[km])]\(labels[kn])")
                    } else {
                        hasLeft = true
                        sigParts.append("L:\(labels[kp])[\(labels[km])]\(labels[kn])")
                    }
                } else if abs(ab.x) < 0.1 {
                    hasVert = true
                    sigParts.append("V:\(labels[kp])[\(labels[km])]\(labels[kn])")
                } else {
                    hasDiag = true
                    sigParts.append("D:\(labels[kp])[\(labels[km])]\(labels[kn])")
                }
                descParts.append(sym)
            } else {
                hasFold = true
                sigParts.append("fold:\(labels[kp])[\(labels[km])]\(labels[kn])")
                descParts.append("петля \(sym)")
            }
        }
        let mech: Mechanism
        if hasDiag { mech = .transitDiag }
        else if hasVert { mech = .transitVert }
        else if hasLeft { mech = .transitLeft }
        else if hasFold && !hasRight { mech = .hairpinFold }
        else { mech = .transitRight }
        return (mech, sigParts.sorted().joined(separator: "+"), descParts.joined(separator: ", "))
    }

    let fA = keysA.first!, fB = keysB.first!, lA = keysA.last!, lB = keysB.last!
    let pairEnds = [
        "\(labels[min(fA, fB)])/\(labels[max(fA, fB)])",
        "\(labels[min(lA, lB)])/\(labels[max(lA, lB)])"
    ].joined(separator: "..")

    if fA != fB && lA != lB {
        return (.shiftedBothEnds, "ends2:\(pairEnds)", "старт \(labels[fA])/\(labels[fB]), конец \(labels[lA])/\(labels[lB])")
    } else if fA != fB {
        return (.shiftedOneEnd, "start1:\(labels[min(fA, fB)])-\(labels[max(fA, fB)])", "старт \(labels[fA])↔\(labels[fB]), конец \(labels[lA])")
    } else if lA != lB {
        return (.shiftedOneEnd, "end1:\(labels[min(lA, lB)])-\(labels[max(lA, lB)])", "старт \(labels[fA]), конец \(labels[lA])↔\(labels[lB])")
    } else {
        // Find first differing internal key
        var diffDesc = "внутр. обход"
        var sig = "inner:\(labels[fA])..\(labels[lA])"
        for idx in 1..<min(keysA.count, keysB.count) where keysA[idx] != keysB[idx] {
            let k1 = min(keysA[idx], keysB[idx]), k2 = max(keysA[idx], keysB[idx])
            sig = "inner:\(labels[k1])-\(labels[k2])"
            diffDesc = "развилка \(labels[keysA[idx]])↔\(labels[keysB[idx]])"
            break
        }
        return (.parallelInterior, sig, diffDesc)
    }
}

// MARK: - Benchmark Record

struct TwinBenchmarkEntry: Codable {
    var wordA: String
    var wordB: String
    var costA: Float
    var costB: Float
    var dtw48: Float
    var dissimilarity: Float
    var mechanism: Mechanism
    var signature: String
    var detail: String

    // Automatic verification metrics
    var trialsPerWord: Int
    var beamAccA: Float
    var beamAccB: Float
    var hybridAccA: Float
    var hybridAccB: Float
    var hybridHijackAtoB: Float   // swiped A, Hybrid output B
    var hybridHijackBtoA: Float   // swiped B, Hybrid output A
    var geoEqualPriorErr: Float   // 0.50 = geometry completely blind

    var neuralAccA: Float?
    var neuralAccB: Float?
    var neuralHijackAtoB: Float?
    var neuralHijackBtoA: Float?
    var ctcEqualPriorErr: Float?  // 0.50 = CTC emissions completely blind

    // Real human swipe verification (if found in holdout/valid logs)
    var realSwipesA: Int
    var realSwipesB: Int
    var realHybridAccA: Float?
    var realHybridAccB: Float?
    var realNeuralAccA: Float?
    var realNeuralAccB: Float?

    var verdict: String
}

// MARK: - Setup Models & Vocabulary

let tStart = Date()
let language: Language = opt("--lang") == "en" ? .english : .russian
let morph = try MorphModel.bundled(language)
let lexicon = try Lexicon.bundled(language)
let layout = language.letterLayout
let centers = layout.keys.map(\.center)

let beam = BeamDecoder(model: morph, layout: layout)
let templates = GeometricDecoder(lexicon: lexicon)
let hybrid = HybridDecoder(beam: beam, templates: templates)

var encoderModel: SwipeEncoderModel?
var neuralDecoder: NeuralDecoder?
let nnDir = opt("--nn") ?? (FileManager.default.fileExists(atPath: "iOS/NN/SwipeEncoder.mlmodelc") ? "iOS/NN" : nil)
if let nnDir {
    if let enc = try? SwipeEncoderModel(directory: URL(fileURLWithPath: nnDir)) {
        encoderModel = enc
        neuralDecoder = NeuralDecoder(base: hybrid, beamDecoder: beam, encoder: enc)
    }
}

let trials = opt("--trials").flatMap(Int.init) ?? 16
let noise = opt("--noise").flatMap(Float.init) ?? 0.18
let cut = opt("--cut").flatMap(Float.init) ?? 0.12

// Load real human swipes if available
var realSwipesByWord: [String: [[Pt]]] = [:]
let defaultLogs = ["scripts/swipe_nn/nn_data/holdout.jsonl", "scripts/swipe_nn/nn_data/valid_ours.jsonl", "scripts/swipe_nn/nn_data/tune2k.jsonl"]
let logPaths: [String] = opt("--real-logs").map { $0.split(separator: ",").map(String.init) }
    ?? defaultLogs.filter { FileManager.default.fileExists(atPath: $0) }

var totalRealLoaded = 0
for path in logPaths {
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
    for line in content.split(separator: "\n") {
        if let s = try? SwipeSample.decoder.decode(SwipeSample.self, from: Data(line.utf8)),
           (s.outcome ?? .kept) == .kept {
            realSwipesByWord[normYo(s.word), default: []].append(s.points)
            totalRealLoaded += 1
        }
    }
}

// MARK: - Verification Engine

func verifyPair(
    wordA: String, costA: Float, keysA: [Int],
    wordB: String, costB: Float, keysB: [Int],
    dtw48: Float, dissim: Float,
    mech: Mechanism, sig: String, detail: String,
    seed: UInt64
) -> TwinBenchmarkEntry {
    var rng = Rng(s: seed)
    let ptsA = keysA.map { centers[$0] }
    let ptsB = keysB.map { centers[$0] }
    let nA = normYo(wordA), nB = normYo(wordB)
    let codesA = wordA.lowercased().compactMap { morph.code($0) }
    let codesB = wordB.lowercased().compactMap { morph.code($0) }

    var bHitA = 0, bHitB = 0
    var hHitA = 0, hHitB = 0, hHijackAB = 0, hHijackBA = 0
    var nHitA = 0, nHitB = 0, nHijackAB = 0, nHijackBA = 0
    var geoErrCount = 0, geoTotal = 0
    var ctcErrCount = 0, ctcTotal = 0

    for side in 0..<2 {
        let targetNorm = side == 0 ? nA : nB
        let rivalNorm = side == 0 ? nB : nA
        let srcVerts = side == 0 ? ptsA : ptsB

        for t in 0..<trials {
            let curNoise = t == 0 ? 0.0 : noise
            let swipe = synthesize(srcVerts, noise: curNoise, cut: cut, rng: &rng)

            let bTop = beam.decode(swipe, limit: 3).first.map { normYo($0.word) } ?? ""
            let hTop = hybrid.decode(swipe, limit: 3).first.map { normYo($0.word) } ?? ""
            if side == 0 {
                if bTop == targetNorm { bHitA += 1 }
                if hTop == targetNorm { hHitA += 1 }
                if hTop == rivalNorm { hHijackAB += 1 }
            } else {
                if bTop == targetNorm { bHitB += 1 }
                if hTop == targetNorm { hHitB += 1 }
                if hTop == rivalNorm { hHijackBA += 1 }
            }

            // Equal-prior pure geometry test (ties count as 0.5 error -> handled via 2x counter)
            let gA = beam.geometry(swipe, word: wordA) ?? (bandedDTW(Polyline.resample(swipe, count: 32), Polyline.resample(ptsA, count: 32)) * 20)
            let gB = beam.geometry(swipe, word: wordB) ?? (bandedDTW(Polyline.resample(swipe, count: 32), Polyline.resample(ptsB, count: 32)) * 20)
            geoTotal += 2
            if abs(gA - gB) < 0.05 {
                geoErrCount += 1
            } else if (side == 0 && gB < gA) || (side == 1 && gA < gB) {
                geoErrCount += 2
            }

            // Neural CTC test
            if let nd = neuralDecoder, let enc = encoderModel {
                let nTop = nd.decode(swipe, limit: 3).first.map { normYo($0.word) } ?? ""
                if side == 0 {
                    if nTop == targetNorm { nHitA += 1 }
                    if nTop == rivalNorm { nHijackAB += 1 }
                } else {
                    if nTop == targetNorm { nHitB += 1 }
                    if nTop == rivalNorm { nHijackBA += 1 }
                }
                if let em = enc.emissions(for: swipe) {
                    let lpA = CTC.logProb(em, codes: codesA)
                    let lpB = CTC.logProb(em, codes: codesB)
                    ctcTotal += 2
                    if abs(lpA - lpB) < 0.05 {
                        ctcErrCount += 1
                    } else if (side == 0 && lpB > lpA) || (side == 1 && lpA > lpB) {
                        ctcErrCount += 2
                    }
                }
            }
        }
    }

    let denom = Float(max(trials, 1))
    let bAccA = Float(bHitA) / denom, bAccB = Float(bHitB) / denom
    let hAccA = Float(hHitA) / denom, hAccB = Float(hHitB) / denom
    let geoErr = Float(geoErrCount) / Float(max(geoTotal, 1))

    let nnAccA = neuralDecoder != nil ? Float(nHitA) / denom : nil
    let nnAccB = neuralDecoder != nil ? Float(nHitB) / denom : nil
    let ctcErr = ctcTotal > 0 ? Float(ctcErrCount) / Float(ctcTotal) : nil

    // Real human swipes evaluation (if present in logs)
    let realA = realSwipesByWord[nA] ?? []
    let realB = realSwipesByWord[nB] ?? []
    func evalReal(_ samples: [[Pt]], target: String, dec: SwipeDecoder) -> Float? {
        guard !samples.isEmpty else { return nil }
        var ok = 0
        for pts in samples.prefix(25) {
            if let top = dec.decode(pts, limit: 1).first, normYo(top.word) == target { ok += 1 }
        }
        return Float(ok) / Float(min(samples.count, 25))
    }
    let rHybA = evalReal(realA, target: nA, dec: hybrid)
    let rHybB = evalReal(realB, target: nB, dec: hybrid)
    let rNnA = neuralDecoder.flatMap { evalReal(realA, target: nA, dec: $0) }
    let rNnB = neuralDecoder.flatMap { evalReal(realB, target: nB, dec: $0) }

    // Diagnostic verdict
    let hWorstErr = max(1 - hAccA, 1 - hAccB)
    let nWorstErr = (nnAccA != nil && nnAccB != nil) ? max(1 - nnAccA!, 1 - nnAccB!) : hWorstErr
    let verdict: String
    if hWorstErr >= 0.65 && nWorstErr >= 0.65 {
        if let ce = ctcErr, ce < 0.22 {
            verdict = "TUNABLE_CTC"     // CTC emissions CAN tell them apart, but word frequency prior overrides!
        } else if geoErr < 0.22 {
            verdict = "TUNABLE_GEO"     // Exact pass geometry CAN tell them apart, but template/prior overrides!
        } else {
            verdict = "BLIND_BOTH"      // Fundamentally indistinguishable curve without context / speed!
        }
    } else if hWorstErr >= 0.60 && nWorstErr <= 0.35 {
        verdict = "NEURAL_SOLVES"
    } else if nWorstErr >= 0.60 && hWorstErr <= 0.35 {
        verdict = "CLASSIC_SOLVES"
    } else if hWorstErr >= 0.40 || nWorstErr >= 0.40 {
        verdict = "PARTIAL_CONFUSION"
    } else {
        verdict = "SEPARABLE"
    }

    return TwinBenchmarkEntry(
        wordA: wordA, wordB: wordB, costA: costA, costB: costB,
        dtw48: dtw48, dissimilarity: dissim,
        mechanism: mech, signature: sig, detail: detail,
        trialsPerWord: trials,
        beamAccA: bAccA, beamAccB: bAccB,
        hybridAccA: hAccA, hybridAccB: hAccB,
        hybridHijackAtoB: Float(hHijackAB) / denom,
        hybridHijackBtoA: Float(hHijackBA) / denom,
        geoEqualPriorErr: geoErr,
        neuralAccA: nnAccA, neuralAccB: nnAccB,
        neuralHijackAtoB: neuralDecoder != nil ? Float(nHijackAB) / denom : nil,
        neuralHijackBtoA: neuralDecoder != nil ? Float(nHijackBA) / denom : nil,
        ctcEqualPriorErr: ctcErr,
        realSwipesA: realA.count, realSwipesB: realB.count,
        realHybridAccA: rHybA, realHybridAccB: rHybB,
        realNeuralAccA: rNnA, realNeuralAccB: rNnB,
        verdict: verdict
    )
}

// MARK: - Re-run Existing Benchmark Mode (--bench FILE)

if let benchPath = opt("--bench") {
    let content = try String(contentsOfFile: benchPath, encoding: .utf8)
    let dec = JSONDecoder()
    var entries: [TwinBenchmarkEntry] = []
    for (idx, line) in content.split(separator: "\n").enumerated() {
        let old = try dec.decode(TwinBenchmarkEntry.self, from: Data(line.utf8))
        guard let kA = layout.swipeKeys(old.wordA), let kB = layout.swipeKeys(old.wordB) else { continue }
        let updated = verifyPair(
            wordA: old.wordA, costA: old.costA, keysA: kA,
            wordB: old.wordB, costB: old.costB, keysB: kB,
            dtw48: old.dtw48, dissim: old.dissimilarity,
            mech: old.mechanism, sig: old.signature, detail: old.detail,
            seed: UInt64(1000 + idx)
        )
        entries.append(updated)
    }
    let blindBoth = entries.filter { $0.verdict == "BLIND_BOTH" }.count
    let tunable = entries.filter { $0.verdict.hasPrefix("TUNABLE") }.count
    let nnSolves = entries.filter { $0.verdict == "NEURAL_SOLVES" }.count
    let clSolves = entries.filter { $0.verdict == "CLASSIC_SOLVES" }.count
    let sep = entries.filter { $0.verdict == "SEPARABLE" }.count
    let avgHybAcc = entries.map { ($0.hybridAccA + $0.hybridAccB) * 0.5 }.reduce(0, +) / Float(max(entries.count, 1))
    let avgNnAcc = entries.compactMap { e -> Float? in
        guard let a = e.neuralAccA, let b = e.neuralAccB else { return nil }
        return (a + b) * 0.5
    }.reduce(0, +) / Float(max(entries.count, 1))
    print(String(format: "Benchmark %@ (%d twin pairs): Hybrid mean acc %.1f%% | Neural mean acc %.1f%%",
                 benchPath, entries.count, avgHybAcc * 100, avgNnAcc * 100))
    print("Verdicts: BLIND_BOTH=\(blindBoth) TUNABLE=\(tunable) NEURAL_SOLVES=\(nnSolves) CLASSIC_SOLVES=\(clSolves) SEPARABLE=\(sep)")
    exit(0)
}

// MARK: - Phase 1: Walk DAWG + Frequency Table to Build Vocabulary Pool

let topLimit = opt("--top").flatMap(Int.init) ?? 45000
let minLen = opt("--min-len").flatMap(Int.init) ?? 4
let maxDTW = opt("--max-dtw").flatMap(Float.init) ?? 0.25
let perPattern = opt("--per-pattern").flatMap(Int.init) ?? 2
let verifyLimit = opt("--verify-limit").flatMap(Int.init) ?? 180
let includeRelated = args.contains("--include-related")
let includeNames = args.contains("--all-subtitles")

struct VocabWord {
    let word: String
    let cost: Float       // -ln P(word), lower = more frequent
    let keys: [Int]
    let pts16: [Pt]
    let pts48: [Pt]
    let start: Pt
    let end: Pt
    let arcLen: Float
    let minX: Float, maxX: Float, minY: Float, maxY: Float
    let centroid: Pt
}

var rawWords: [(word: String, cost: Float)] = []
rawWords.reserveCapacity(120_000)

func walkDAWG(_ node: MorphModel.Node, buffer: inout [Character]) {
    if node.isFinal && buffer.count >= minLen {
        let w = String(buffer)
        if let c = morph.wordCost(w), c <= 14.3 {
            rawWords.append((w, c))
        }
    }
    guard buffer.count < 18 else { return }
    for (code, ch) in morph.alphabet.enumerated() {
        if let next = morph.child(node, code) {
            buffer.append(ch)
            walkDAWG(next, buffer: &buffer)
            buffer.removeLast()
        }
    }
}
var charBuf: [Character] = []
walkDAWG(morph.root, buffer: &charBuf)
rawWords.sort { $0.cost != $1.cost ? $0.cost < $1.cost : $0.word < $1.word }

// Deduplicate yo/ye equivalents keeping the more frequent form
var seenNorm = Set<String>()
var vocab: [VocabWord] = []
vocab.reserveCapacity(min(topLimit, rawWords.count))

for item in rawWords {
    if vocab.count >= topLimit { break }
    if !includeNames && isLikelySubtitleProperName(item.word, cost: item.cost, lang: language) { continue }
    let nw = normYo(item.word)
    guard seenNorm.insert(nw).inserted else { continue }
    guard let ks = layout.swipeKeys(item.word), ks.count >= 3 else { continue }
    let verts = ks.map { centers[$0] }
    let len = Polyline.length(verts)
    guard len >= 2.5 else { continue }
    let p16 = Polyline.resample(verts, count: 16)
    let p48 = Polyline.resample(verts, count: 48)
    var minX: Float = 99, maxX: Float = -99, minY: Float = 99, maxY: Float = -99
    var cx: Float = 0, cy: Float = 0
    for q in p16 {
        if q.x < minX { minX = q.x }; if q.x > maxX { maxX = q.x }
        if q.y < minY { minY = q.y }; if q.y > maxY { maxY = q.y }
        cx += q.x; cy += q.y
    }
    vocab.append(VocabWord(
        word: item.word, cost: item.cost, keys: ks, pts16: p16, pts48: p48,
        start: verts.first!, end: verts.last!, arcLen: len,
        minX: minX, maxX: maxX, minY: minY, maxY: maxY,
        centroid: Pt(cx / 16, cy / 16)
    ))
}

print(String(format: "Loaded %d frequent words from DAWG (cost ≤ %.2f) in %.2fs | real log swipes: %d",
             vocab.count, vocab.last?.cost ?? 0, Date().timeIntervalSince(tStart), totalRealLoaded))

// Spatial index by quantized (startX, startY, endX, endY) in 1.5-unit cells
struct CellKey: Hashable { let sx, sy, ex, ey: Int }
var grid: [CellKey: [Int]] = [:]
for (idx, w) in vocab.enumerated() {
    let ck = CellKey(sx: Int(floor(w.start.x / 1.4)), sy: Int(floor(w.start.y / 1.6)),
                     ex: Int(floor(w.end.x / 1.4)), ey: Int(floor(w.end.y / 1.6)))
    grid[ck, default: []].append(idx)
}

struct MinedCandidate {
    let i: Int
    let j: Int
    let dtw: Float
    let dissim: Float
    let mech: Mechanism
    let sig: String
    let detail: String
    let interestScore: Float
}

let tMine = Date()
var mined: [MinedCandidate] = []

for i in 0..<vocab.count {
    let a = vocab[i]
    let baseCK = CellKey(sx: Int(floor(a.start.x / 1.4)), sy: Int(floor(a.start.y / 1.6)),
                         ex: Int(floor(a.end.x / 1.4)), ey: Int(floor(a.end.y / 1.6)))
    for dsx in -1...1 {
        for dsy in -1...1 {
            for dex in -1...1 {
                for dey in -1...1 {
                    let nk = CellKey(sx: baseCK.sx + dsx, sy: baseCK.sy + dsy, ex: baseCK.ex + dex, ey: baseCK.ey + dey)
                    guard let bucket = grid[nk] else { continue }
                    for j in bucket where j > i {
                        let b = vocab[j]
                        if a.start.dist2(b.start) > 1.85 || a.end.dist2(b.end) > 1.85 { continue }
                        if a.centroid.dist2(b.centroid) > 0.36 { continue }
                        if abs(a.minX - b.minX) > 1.25 || abs(a.maxX - b.maxX) > 1.25 { continue }
                        if abs(a.minY - b.minY) > 1.55 || abs(a.maxY - b.maxY) > 1.55 { continue }
                        let minArc = min(a.arcLen, b.arcLen), maxArc = max(a.arcLen, b.arcLen)
                        if maxArc > minArc * 1.42 + 1.4 { continue }

                        // Coarse 16-pt DTW filter
                        let d16 = bandedDTW(a.pts16, b.pts16)
                        if d16 > maxDTW + 0.09 { continue }

                        if !includeRelated && isMorphologicallyRelated(a.word, b.word, lang: language) { continue }

                        // Exact 48-pt DTW matching GeometricDecoder
                        let d48 = bandedDTW(a.pts48, b.pts48)
                        guard d48 <= maxDTW else { continue }

                        let dissim = lexicalDissimilarity(a.word, b.word)
                        guard dissim >= 0.38 else { continue }

                        let cls = classifyCollision(keysA: a.keys, keysB: b.keys, layout: layout)
                        // Rank by closeness of curve + lexical contrast + everyday word frequency
                        let familiarity = max(0, 14.0 - max(a.cost, b.cost)) * 0.22 + max(0, 12.5 - (a.cost + b.cost) * 0.5) * 0.12
                        let closeness = (maxDTW - d48) * 3.8
                        let mechBonus: Float = {
                            switch cls.mechanism {
                            case .shiftedBothEnds: return 0.55
                            case .transitDiag, .transitVert: return 0.45
                            case .transitLeft, .hairpinFold: return 0.35
                            case .parallelInterior, .shiftedOneEnd: return 0.30
                            case .exactSameKeys: return 0.25
                            case .transitRight: return 0.15
                            }
                        }()
                        let interest = closeness + dissim * 0.95 + familiarity + mechBonus
                        mined.append(MinedCandidate(i: i, j: j, dtw: d48, dissim: dissim,
                                                    mech: cls.mechanism, sig: cls.signature,
                                                    detail: cls.detail, interestScore: interest))
                    }
                }
            }
        }
    }
}

mined.sort { $0.interestScore > $1.interestScore }
print(String(format: "Mined %d unrelated twin pairs (DTW ≤ %.2f) in %.2fs",
             mined.count, maxDTW, Date().timeIntervalSince(tMine)))

// Count raw totals per mechanism before diversity cap
var rawCountsByMech: [Mechanism: Int] = [:]
for m in mined { rawCountsByMech[m.mech, default: 0] += 1 }
print("\nRaw mined pairs by geometric mechanism:")
for mech in Mechanism.allCases {
    let c = rawCountsByMech[mech] ?? 0
    if c > 0 { print(String(format: "  %-16@ %5d  (%@)", mech.rawValue as NSString, c, mech.titleRU)) }
}

// Select a balanced, diverse verification set across ALL mechanisms and collision signatures!
var sigCounts: [String: Int] = [:]
var wordUsage: [String: Int] = [:]
var selected: [MinedCandidate] = []

// First pass: guarantee up to `quota` top diverse pairs from EACH mechanism so no category is starved
let perMechQuota = max(18, verifyLimit / Mechanism.allCases.count)
for mech in Mechanism.allCases {
    var picked = 0
    for m in mined where m.mech == mech {
        if picked >= perMechQuota || selected.count >= verifyLimit { break }
        let wA = vocab[m.i].word, wB = vocab[m.j].word
        if (sigCounts[m.sig] ?? 0) >= perPattern { continue }
        if (wordUsage[wA] ?? 0) >= 2 || (wordUsage[wB] ?? 0) >= 2 { continue }
        sigCounts[m.sig, default: 0] += 1
        wordUsage[wA, default: 0] += 1
        wordUsage[wB, default: 0] += 1
        selected.append(m)
        picked += 1
    }
}
// Second pass: fill remaining capacity up to verifyLimit by interestScore
if selected.count < verifyLimit {
    let chosenPairs = Set(selected.map { "\($0.i)-\($0.j)" })
    for m in mined where !chosenPairs.contains("\(m.i)-\(m.j)") {
        if selected.count >= verifyLimit { break }
        let wA = vocab[m.i].word, wB = vocab[m.j].word
        if (sigCounts[m.sig] ?? 0) >= perPattern { continue }
        if (wordUsage[wA] ?? 0) >= 2 || (wordUsage[wB] ?? 0) >= 2 { continue }
        sigCounts[m.sig, default: 0] += 1
        wordUsage[wA, default: 0] += 1
        wordUsage[wB, default: 0] += 1
        selected.append(m)
    }
}

// MARK: - Phase 2: Automatic Empirical Verification

print("\nVerifying \(selected.count) diverse twin pairs (\(trials)×2 swipes/pair, noise=\(noise), cut=\(cut)\(neuralDecoder != nil ? ", +CoreML CTC" : ""))...")
let tVer = Date()
var verified: [TwinBenchmarkEntry] = []
verified.reserveCapacity(selected.count)

for (idx, m) in selected.enumerated() {
    let a = vocab[m.i], b = vocab[m.j]
    // Order pair so wordA is the more frequent word (costA <= costB)
    let (first, second) = a.cost <= b.cost ? (a, b) : (b, a)
    let entry = verifyPair(
        wordA: first.word, costA: first.cost, keysA: first.keys,
        wordB: second.word, costB: second.cost, keysB: second.keys,
        dtw48: m.dtw, dissim: m.dissim,
        mech: m.mech, sig: m.sig, detail: m.detail,
        seed: UInt64(4200 + idx)
    )
    verified.append(entry)
}

print(String(format: "Verification finished in %.2fs", Date().timeIntervalSince(tVer)))

// MARK: - Phase 3: Summary Report & Insights

var byVerdict: [String: [TwinBenchmarkEntry]] = [:]
for e in verified { byVerdict[e.verdict, default: []].append(e) }

print("\n=== AUTOMATIC VERIFICATION SUMMARY (\(verified.count) DIVERSE PAIRS) ===")
for v in ["BLIND_BOTH", "TUNABLE_CTC", "TUNABLE_GEO", "NEURAL_SOLVES", "CLASSIC_SOLVES", "PARTIAL_CONFUSION", "SEPARABLE"] {
    let list = byVerdict[v] ?? []
    print(String(format: "  %-18@ : %3d pairs (%4.1f%%)",
                 v as NSString, list.count, Float(list.count) / Float(max(verified.count, 1)) * 100))
}

func formatEntry(_ e: TwinBenchmarkEntry) -> String {
    let nnPart: String
    if let na = e.neuralAccA, let nb = e.neuralAccB, let ce = e.ctcEqualPriorErr {
        nnPart = String(format: " | CTC acc %3.0f%%/%3.0f%% (eqErr %2.0f%%)", na * 100, nb * 100, ce * 100)
    } else {
        nnPart = ""
    }
    var realPart = ""
    if e.realSwipesA + e.realSwipesB > 0 {
        let ra = e.realNeuralAccA ?? e.realHybridAccA
        let rb = e.realNeuralAccB ?? e.realHybridAccB
        let sA = ra.map { String(format: "%.0f%%(%d)", $0 * 100, e.realSwipesA) } ?? "—"
        let sB = rb.map { String(format: "%.0f%%(%d)", $0 * 100, e.realSwipesB) } ?? "—"
        realPart = " | real: \(sA)/\(sB)"
    }
    return String(
        format: "  %-13@ ↔ %-13@  DTW %.3f | Hyb %3.0f%%/%3.0f%% (geoEq %2.0f%%)%@ | [%@] %@%@",
        e.wordA as NSString, e.wordB as NSString, e.dtw48,
        e.hybridAccA * 100, e.hybridAccB * 100, e.geoEqualPriorErr * 100,
        nnPart as NSString, e.verdict as NSString, e.detail as NSString, realPart as NSString
    )
}

for mech in Mechanism.allCases {
    let items = verified
        .filter { $0.mechanism == mech && $0.verdict != "SEPARABLE" }
        .sorted { ($0.dtw48 - $0.dissimilarity * 0.12) < ($1.dtw48 - $1.dissimilarity * 0.12) }
    guard !items.isEmpty else { continue }
    print("\n--- \(mech.titleRU) [\(mech.rawValue)] ---")
    for e in items.prefix(12) {
        print(formatEntry(e))
    }
}

let interestingTunable = (byVerdict["TUNABLE_CTC"] ?? []) + (byVerdict["TUNABLE_GEO"] ?? [])
    + (byVerdict["NEURAL_SOLVES"] ?? []) + (byVerdict["CLASSIC_SOLVES"] ?? [])
if !interestingTunable.isEmpty {
    print("\n=== ACTIONABLE DIAGNOSTIC CASES (WHERE ONE SIGNAL CAN SEPARATE THEM!) ===")
    for e in interestingTunable.prefix(20) {
        print(formatEntry(e))
    }
}

if let outPath = opt("--out") {
    let url = URL(fileURLWithPath: outPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    var lines: [String] = []
    for e in verified {
        if let d = try? enc.encode(e), let s = String(data: d, encoding: .utf8) {
            lines.append(s)
        }
    }
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    print("\nSaved \(lines.count) verified benchmark pairs to \(outPath)")
}
