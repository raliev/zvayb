import CoreML
import CryptoKit
import Foundation
import SwipeCore
import SwipeLM

// Types a text with synthetic swipes, word by word, through the keyboard's own
// decoding pipeline (neural decoder for Russian, context model, default
// tuning), assuming every earlier word came out right. Writes per-word results
// for the HTML viewer and for comparing runs before and after a change.
//
//   swipe-type text.txt [more.txt ...] --out runs/before
//
// Writes into --out: run.json (everything, for scripts/swipe_type/viewer.html),
// report.html (the viewer with the run embedded), words.tsv, summary.md.
// Compare two runs: scripts/swipe_type/compare.py runs/before runs/after
//
// Options: --samples 5 (swipes per word, each with its own noise)  --seed 1
//          --profile careful|normal|sloppy (default normal) or --profile profile_ru.json
//          (a personal profile from the calibration game: per-row aim, spread,
//          angle-dependent cut, skips, start/end, speed), or --noise 0.35 --cut 0.2
//          --lm DIR | --no-lm   context model (default iOS/LM)
//          --nn DIR | --no-nn   neural decoder for Russian (default iOS/NN)
//          --ctx-weight 1.0 --prior-weight 0.3 (DecoderTuning defaults)
//          --compute cpu|all    Core ML compute units (cpu: same numbers on every Mac)
//          --base DIR           embed an earlier run in report.html to compare against
//
// Reproducible: each swipe depends only on the seed, the word, its occurrence
// number and the sample number, so editing one sentence doesn't reshuffle the others.

// Swift randomizes Dictionary/Set order per process, and decoders iterate
// them; fixed hashing keeps ties and thus whole runs identical.
if ProcessInfo.processInfo.environment["SWIFT_DETERMINISTIC_HASHING"] == nil, let exe = Bundle.main.executablePath {
    setenv("SWIFT_DETERMINISTIC_HASHING", "1", 1)
    execv(exe, CommandLine.unsafeArgv)
}

var args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

let valued: Set = ["--out", "--seed", "--samples", "--profile", "--noise", "--cut", "--lm", "--nn", "--ctx-weight", "--prior-weight", "--compute", "--base"]
var inputs: [String] = []
var skipNext = false
for a in args {
    if skipNext { skipNext = false; continue }
    if valued.contains(a) { skipNext = true; continue }
    if a.hasPrefix("--") { continue }
    inputs.append(a)
}
guard !inputs.isEmpty else { fail("usage: swipe-type text.txt [more.txt ...] --out DIR [--seed N] [--no-lm] [--no-nn]") }

let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let outDir = URL(fileURLWithPath: opt("--out") ?? "swipe-runs/" + URL(fileURLWithPath: inputs[0]).deletingPathExtension().lastPathComponent)
let seed = UInt64(opt("--seed").flatMap(Int.init) ?? 1)
let samples = max(1, opt("--samples").flatMap(Int.init) ?? 5)
/// Finger sloppiness: aim error (key widths) and corner-cutting.
let profiles: [String: (noise: Float, cut: Float)] = ["careful": (0.22, 0), "normal": (0.35, 0.2), "sloppy": (0.4, 0.3)]
/// A personal profile JSON (from the calibration game) replaces all three
/// numbers with the person's own model: per-row aim, spread, angle-dependent
/// cut, skips, start/end offsets and speed (cal.md, «--profile personal.json»).
let personalPath = opt("--profile").flatMap { profiles[$0] == nil ? $0 : nil }
let personal: HandwritingProfile? = personalPath.map { path in
    guard path.hasSuffix(".json"),
          let prof = HandwritingProfile.load(url: URL(fileURLWithPath: path)) else {
        fail("--profile: expected careful|normal|sloppy or a path to a profile JSON (\(path))")
    }
    return prof
}
let profileName = opt("--noise") != nil || opt("--cut") != nil ? "custom"
    : personal != nil ? "personal(\(URL(fileURLWithPath: personalPath!).lastPathComponent))"
    : opt("--profile") ?? "normal"
guard personal != nil || profileName == "custom" || profiles[profileName] != nil else { fail("profiles: careful, normal, sloppy, or --profile file.json") }
let noise = opt("--noise").flatMap(Float.init) ?? profiles[profileName]?.noise ?? 0
let cut = opt("--cut").flatMap(Float.init) ?? profiles[profileName]?.cut ?? 0
let compute: MLComputeUnits = opt("--compute") == "all" ? .all : .cpuOnly
var tuning = DecoderTuning.defaults
if let w = opt("--ctx-weight").flatMap(Float.init) { tuning.contextWeight = w }
if let w = opt("--prior-weight").flatMap(Float.init) { tuning.contextPrior = w }

func modelDir(_ flag: String, _ off: String, _ fallback: String) -> URL? {
    if args.contains(off) { return nil }
    if let p = opt(flag) { return URL(fileURLWithPath: p) }
    let d = repo.appendingPathComponent(fallback)
    return FileManager.default.fileExists(atPath: d.path) ? d : nil
}
let lmDir = modelDir("--lm", "--no-lm", "iOS/LM")
let nnDir = modelDir("--nn", "--no-nn", "iOS/NN")

// MARK: Synthetic swipes (as in swipe-eval)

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

func fnv1a(_ s: String) -> UInt64 {
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return h
}

/// Catmull-Rom spline through the control points.
func spline(_ ctrl: [Pt]) -> [Pt] {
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

/// Catmull-Rom spline through jittered key centres; `cut` pulls turns towards their neighbours.
func synthesize(_ keys: [Pt], rng: inout Rng) -> [Pt] {
    var ctrl = keys.map { Pt($0.x + rng.gauss() * noise, $0.y + rng.gauss() * noise) }
    if cut > 0, ctrl.count > 2 {
        let orig = ctrl
        for i in 1..<(orig.count - 1) {
            let mid = (orig[i - 1] + orig[i + 1]) * 0.5
            ctrl[i] = orig[i] + (mid - orig[i]) * cut
        }
    }
    return spline(ctrl)
}

/// Synthetic swipes from a personal profile (cal.md): per-row aim offset plus
/// along/across spread, the angle-dependent corner cut, skipped letters, the
/// start/end offsets, and per-point times from the profile's speed. The result
/// is what the person's finger would produce on this keyboard.
func synthesizePersonal(_ keys: [Int], centers: [Pt], layout: KeyboardLayout,
                        prof: HandwritingProfile, rng: inout Rng) -> (points: [Pt], times: [Double]) {
    // Skipped letters: the trajectory misses them (never the first or last).
    var keep: [Int] = []
    for i in centers.indices {
        if i == 0 || i == centers.count - 1 || Float.random(in: 0..<1, using: &rng) >= prof.skipRate {
            keep.append(i)
        }
    }
    if keep.count < 2 { keep = [0, centers.count - 1] }
    var ctrl = keep.map { centers[$0] }

    // Aim: the row offset, then spread along and across the path.
    for i in ctrl.indices {
        let o = prof.aimOffset(atY: ctrl[i].y)
        ctrl[i] = Pt(ctrl[i].x + o.dx, ctrl[i].y + o.dy)
        let dir: Pt
        if i == 0 { dir = TraceAnalyzer.unit(ctrl[1] - ctrl[0]) }
        else if i == ctrl.count - 1 { dir = TraceAnalyzer.unit(ctrl[i] - ctrl[i - 1]) }
        else { dir = TraceAnalyzer.unit(ctrl[i + 1] - ctrl[i - 1]) }
        let across = Pt(-dir.y, dir.x)
        let along = rng.gauss() * prof.sigmaAlong
        let side = rng.gauss() * prof.sigmaAcross
        ctrl[i] = Pt(ctrl[i].x + dir.x * along + across.x * side,
                     ctrl[i].y + dir.y * along + across.y * side)
    }

    // Angle-dependent corner cut: the shortfall inside each turn.
    if ctrl.count > 2 {
        let orig = ctrl
        for i in 1..<(orig.count - 1) {
            let (angle, inward) = TraceAnalyzer.turn(at: i, centers: orig)
            let shortfall = prof.cut(atAngle: angle)
            guard shortfall > 0 else { continue }
            ctrl[i] = orig[i] + inward * min(shortfall, orig[i].dist((orig[i - 1] + orig[i + 1]) * 0.5) * 0.9)
        }
    }

    // Start and end: where the finger lands relative to the first/last letter.
    ctrl[0] = Pt(ctrl[0].x + prof.startDX, ctrl[0].y + prof.startDY)
    ctrl[ctrl.count - 1] = Pt(ctrl[ctrl.count - 1].x + prof.endDX, ctrl[ctrl.count - 1].y + prof.endDY)

    let points = spline(ctrl)

    // Times: speed around the person's typical, slower on turns.
    var speed = max(1, prof.typicalSpeed * (1 + rng.gauss() * prof.speedSpread))
    if prof.turnSpeedRatio > 0, prof.turnSpeedRatio < 1 {
        // Slower through the sharpest turns.
        speed *= 1 + (1 - prof.turnSpeedRatio) * 0.5
    }
    var times: [Double] = [0]
    var cum: Float = 0
    for i in 1..<points.count {
        cum += points[i].dist(points[i - 1])
        times.append(Double(cum / speed) * 1000)
    }
    return (points, times)
}

// MARK: Pipeline (KeyboardModel.decodeSwipe without retries, personal memory and tempo)

struct Pipeline {
    let pack: LanguagePack
    let decoder: SwipeDecoder
    let morph: MorphModel
    /// Personal handwriting model, applied like the keyboard does: tolerances
    /// scaled once, aim offset shifted per swipe, candidates re-scored.
    let profile: HandwritingProfile?

    init(_ language: Language, profile: HandwritingProfile? = nil) throws {
        pack = try LanguagePack.bundled(language)
        guard let beam = (pack.decoder as? HybridDecoder)?.beam else { fail("unexpected decoder") }
        morph = beam.model
        tuning.apply(to: pack.decoder)
        self.profile = profile
        if let profile { profile.applyTolerances(to: pack.decoder) }
        // The app uses the neural decoder for Russian only.
        if language == .russian, let nnDir {
            let encoder = try SwipeEncoderModel(directory: nnDir, computeUnits: compute)
            decoder = NeuralDecoder(base: pack.decoder, beamDecoder: beam, encoder: encoder)
        } else {
            decoder = pack.decoder
        }
    }

    /// Candidates without and with the context model.
    func decode(_ points: [Pt], context: String, lm: ContextLM?) -> (plain: [SwipeCandidate], ranked: [SwipeCandidate]) {
        let pts = profile?.shifted(points) ?? points
        var cands = decoder.decode(pts, limit: lm == nil ? 8 : 16)
        if let profile {
            // ProfileRescore shifts the raw points itself; offline tools apply
            // the full personal model, so the applied flags do not gate it.
            cands = profile.rescore(cands, points: points, layout: pack.layout)
        }
        cands = morph.preferredSpellings(cands)
        var ranked = cands
        if let lm, cands.count > 1 {
            let lp = lm.logProbs(context: context, candidates: cands.map(\.word))
            if lp.contains(where: { $0 != nil }) { ranked = ContextRerank.apply(cands, logProbs: lp, weights: tuning.contextWeights) }
        }
        return (Array(cands.prefix(8)), Array(ranked.prefix(8)))
    }
}

let lm: ContextLM? = try lmDir.map { try ContextLM(directory: $0, computeUnits: compute) }
var pipelines: [String: Pipeline] = [:]
func pipeline(_ l: Language) throws -> Pipeline {
    if let p = pipelines[l.id] { return p }
    let p = try Pipeline(l, profile: personal)
    pipelines[l.id] = p
    return p
}

// MARK: Words

let ruLetters = Set(Language.russian.alphabet)
let enLetters = Set(Language.english.alphabet)

struct Token { let text: String; let start: Int; let end: Int }   // UTF-16 offsets, as in JavaScript

/// Letter runs, with inner hyphens and apostrophes ("почему-то", "don't").
func tokenize(_ text: String) -> [Token] {
    var out: [Token] = []
    let chars = Array(text)
    var offsets: [Int] = [0]
    for c in chars { offsets.append(offsets.last! + c.utf16.count) }
    var i = 0
    while i < chars.count {
        guard chars[i].isLetter else { i += 1; continue }
        var j = i
        while j < chars.count {
            if chars[j].isLetter { j += 1; continue }
            if "-'’".contains(chars[j]), j + 1 < chars.count, chars[j + 1].isLetter, j > i { j += 1; continue }
            break
        }
        out.append(Token(text: String(chars[i..<j]).replacingOccurrences(of: "’", with: "'"), start: offsets[i], end: offsets[j]))
        i = j
    }
    return out
}

func languageOf(_ word: String) -> Language? {
    let letters = word.lowercased().filter { $0 != "-" && $0 != "'" }
    if letters.allSatisfy({ ruLetters.contains($0) }) { return .russian }
    if letters.allSatisfy({ enLetters.contains($0) }) { return .english }
    return nil
}

func norm(_ w: String) -> String { w.lowercased().replacingOccurrences(of: "ё", with: "е") }

/// Same stem, other ending (пришли for пришла, but not колени for коллеги):
/// fixed by editing at most the last three letters of the inserted word.
func sameStem(_ got: String, _ target: String) -> Bool {
    let a = Array(norm(got)), b = Array(norm(target))
    var k = 0
    while k < min(a.count, b.count), a[k] == b[k] { k += 1 }
    return k >= max(2, Int((Double(b.count) * 0.6).rounded(.up))) && a.count - k <= 3 && b.count - k <= 3
}

/// ok: first choice; pick: among the suggestions; form: first choice has the
/// right stem, the ending is fixed by hand; miss: retyped.
func classify(_ target: String, _ cands: [SwipeCandidate]) -> (cls: String, rank: Int?) {
    let t = target.lowercased()
    let words = cands.map { $0.word.lowercased() }
    guard let top = words.first else { return ("miss", nil) }
    if top == t { return ("ok", 0) }
    if let r = words.firstIndex(of: t) { return ("pick", r) }
    if sameStem(top, t) { return ("form", nil) }
    return ("miss", nil)
}

// MARK: Output types

struct Cand: Encodable { let w: String; let s: Float; let d: Float; let f: Float; let k: Bool }
/// One synthetic swipe of a word and what the decoder made of it.
struct Sample: Encodable {
    /// ok / pick / form / miss with the context model; plainCls: without it.
    let cls: String, rank: Int?, plainCls: String
    let points: [[Float]]
    /// Milliseconds from swipe start per point; nil without a personal profile.
    let times: [Float]?
    let cands: [Cand]
    /// Candidates before context re-ranking.
    let plain: [String]
}
struct Word: Encodable {
    let i: Int, doc: Int, start: Int, end: Int, text: String
    let lang: String?
    /// The most common class among the samples (ties go to the worse one);
    /// tap: one key, typed by tapping; skip: not in one keyboard alphabet.
    let cls: String
    let context: String?
    let samples: [Sample]
}
struct KeyBox: Encodable { let label: String; let x: Float; let y: Float; let w: Float; let h: Float; let letter: Bool }
struct Board: Encodable { let width: Float; let height: Float; let keys: [KeyBox] }
struct Doc: Encodable { let name: String; let text: String; let sha256: String }
struct Stats: Encodable {
    var words = 0, ok = 0, pick = 0, form = 0, miss = 0
    /// Mean fix-up effort: 0 ok, 1 pick, 2 ending edited, 3 retyped.
    var effort: Double { words == 0 ? 0 : Double(pick + 2 * form + 3 * miss) / Double(words) }
    mutating func add(_ c: String) {
        words += 1
        switch c { case "ok": ok += 1; case "pick": pick += 1; case "form": form += 1; default: miss += 1 }
    }
    func pct(_ n: Int) -> Double { words == 0 ? 0 : (Double(n) / Double(words) * 1000).rounded() / 10 }
    enum CodingKeys: String, CodingKey { case words, ok, pick, form, miss, okPct, pickPct, formPct, missPct, effort }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: CodingKeys.self)
        try c.encode(words, forKey: .words); try c.encode(ok, forKey: .ok); try c.encode(pick, forKey: .pick)
        try c.encode(form, forKey: .form); try c.encode(miss, forKey: .miss)
        try c.encode(pct(ok), forKey: .okPct); try c.encode(pct(pick), forKey: .pickPct)
        try c.encode(pct(form), forKey: .formPct); try c.encode(pct(miss), forKey: .missPct)
        try c.encode((effort * 1000).rounded() / 1000, forKey: .effort)
    }
    init() {}
}
struct Summary: Encodable {
    var all = Stats(), noContext = Stats()
    var byLang: [String: Stats] = [:]
    var tap = 0, skip = 0
    var contextFixes = 0, contextBreaks = 0
}
struct Meta: Encodable {
    let tool: String, format: Int, date: String
    let git: String, gitDirty: Bool
    let seed: UInt64, samples: Int, profile: String, noise: Float, cut: Float
    let contextModel: String?, neuralDecoder: String?
    let ctxWeight: Float, priorWeight: Float, compute: String
    /// Hashes of the files behind the results, so runs say whether they used the same models.
    let fingerprints: [String: String]
}
struct Run: Encodable { let meta: Meta; let docs: [Doc]; let boards: [String: Board]; let words: [Word]; let summary: Summary }

func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
func sha256(dir: URL) -> String? {
    guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return nil }
    var h = SHA256()
    let files = e.compactMap { ($0 as? URL)?.path }.sorted()
    for p in files {
        guard let d = FileManager.default.contents(atPath: p) else { continue }
        h.update(data: Data(p.dropFirst(dir.path.count).utf8))
        h.update(data: d)
    }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}
func git(_ a: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["-C", repo.path] + a
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

// MARK: Run

var docs: [Doc] = []
var words: [Word] = []
var summary = Summary()
var seen: [String: Int] = [:]
let t0 = Date()

for (d, path) in inputs.enumerated() {
    guard let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) else { fail("can't read \(path)") }
    docs.append(Doc(name: URL(fileURLWithPath: path).lastPathComponent, text: text, sha256: sha256(data)))
    let utf16 = Array(text.utf16)
    for tok in tokenize(text) {
        let i = words.count
        guard let language = languageOf(tok.text) else {
            words.append(Word(i: i, doc: d, start: tok.start, end: tok.end, text: tok.text, lang: nil, cls: "skip", context: nil, samples: []))
            summary.skip += 1
            continue
        }
        let p = try pipeline(language)
        guard let keys = p.pack.layout.swipeKeys(tok.text), keys.count >= 2 else {
            words.append(Word(i: i, doc: d, start: tok.start, end: tok.end, text: tok.text, lang: language.id, cls: "tap", context: nil, samples: []))
            summary.tap += 1
            continue
        }
        let lower = tok.text.lowercased()
        let occurrence = seen[lower, default: 0]
        seen[lower] = occurrence + 1
        // Everything before the word, as if typed correctly (the app passes documentContextBeforeInput).
        let context = String(utf16: Array(utf16[max(0, tok.start - 300)..<tok.start]))
        var list: [Sample] = []
        for k in 0..<samples {
            var rng = Rng(s: fnv1a("\(seed)\u{1}\(lower)\u{1}\(occurrence)\u{1}\(k)"))
            let centers = keys.map { p.pack.layout.keys[$0].center }
            let points: [Pt]
            var times: [Float]?
            if let personal {
                let synth = synthesizePersonal(keys, centers: centers, layout: p.pack.layout,
                                               prof: personal, rng: &rng)
                points = synth.points
                times = synth.times.map { Float(($0 * 1000).rounded() / 1000) }
            } else {
                points = synthesize(centers, rng: &rng)
            }
            let (plain, ranked) = p.decode(points, context: context, lm: lm)
            let (cls, rank) = classify(tok.text, ranked)
            let (plainCls, _) = classify(tok.text, plain)
            summary.all.add(cls)
            summary.noContext.add(plainCls)
            summary.byLang[language.id, default: Stats()].add(cls)
            if cls == "ok", plainCls != "ok" { summary.contextFixes += 1 }
            if plainCls == "ok", cls != "ok" { summary.contextBreaks += 1 }
            func r(_ v: Float) -> Float { (v * 1000).rounded() / 1000 }
            list.append(Sample(cls: cls, rank: rank, plainCls: plainCls, points: points.map { [r($0.x), r($0.y)] },
                               times: times,
                               cands: ranked.map { Cand(w: $0.word, s: r($0.score), d: r($0.distance), f: r($0.logFreq), k: $0.isKnown) },
                               plain: plain.map(\.word)))
        }
        let order = ["ok", "pick", "form", "miss"]
        let counts = Dictionary(grouping: list.map(\.cls), by: { $0 }).mapValues(\.count)
        let cls = order.max { (counts[$0] ?? 0, order.firstIndex(of: $0)!) < (counts[$1] ?? 0, order.firstIndex(of: $1)!) }!
        words.append(Word(i: i, doc: d, start: tok.start, end: tok.end, text: tok.text, lang: language.id, cls: cls,
                          context: String(context.suffix(80)), samples: list))
    }
}

extension String {
    init(utf16 units: [UInt16]) { self = String(decoding: units, as: UTF16.self) }
}

var fingerprints: [String: String] = [:]
if let lmDir { fingerprints["contextModel"] = sha256(dir: lmDir) }
if let nnDir { fingerprints["neuralDecoder"] = sha256(dir: nnDir) }
fingerprints["dictionaries"] = sha256(dir: repo.appendingPathComponent("Sources/SwipeCore/Resources"))

func board(_ layout: KeyboardLayout) -> Board {
    Board(width: layout.width, height: layout.height, keys: layout.keys.map {
        KeyBox(label: $0.label, x: $0.frame.x, y: $0.frame.y, w: $0.frame.w, h: $0.frame.h, letter: $0.isLetter)
    })
}

let iso = ISO8601DateFormatter()
let meta = Meta(tool: "swipe-type", format: 1, date: iso.string(from: Date()),
                git: git(["rev-parse", "--short", "HEAD"]), gitDirty: !git(["status", "--porcelain", "--untracked-files=no"]).isEmpty,
                seed: seed, samples: samples, profile: profileName,
                noise: personal?.sigmaAlong ?? noise, cut: personal?.cuts.first?.cut ?? cut,
                contextModel: lmDir?.path.replacingOccurrences(of: repo.path + "/", with: ""),
                neuralDecoder: nnDir?.path.replacingOccurrences(of: repo.path + "/", with: ""),
                ctxWeight: tuning.contextWeight, priorWeight: tuning.contextPrior,
                compute: compute == .cpuOnly ? "cpu" : "all", fingerprints: fingerprints)
let run = Run(meta: meta, docs: docs, boards: ["ru": board(.russian), "en": board(.english)], words: words, summary: summary)

let enc = JSONEncoder()
enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
let json = try enc.encode(run)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try json.write(to: outDir.appendingPathComponent("run.json"))

// The viewer with the run embedded, so report.html opens by double click.
let viewer = repo.appendingPathComponent("scripts/swipe_type/viewer.html")
if let html = try? String(contentsOf: viewer, encoding: .utf8) {
    let embedded = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
    // An earlier run to compare against, if given (--base DIR or its run.json).
    var baseJSON = "null"
    if let b = opt("--base") {
        let url = URL(fileURLWithPath: b).pathExtension == "json" ? URL(fileURLWithPath: b) : URL(fileURLWithPath: b).appendingPathComponent("run.json")
        guard let d = FileManager.default.contents(atPath: url.path) else { fail("can't read \(url.path)") }
        baseJSON = String(decoding: d, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
    }
    try html.replacingOccurrences(of: "/*RUN_DATA*/null", with: embedded)
        .replacingOccurrences(of: "/*BASE_DATA*/null", with: baseJSON)
        .write(to: outDir.appendingPathComponent("report.html"), atomically: true, encoding: .utf8)
}

// words.tsv: one row per sample, for diffing and for pasting into an LLM.
var tsv = "i\tsample\tlang\tword\tcls\trank\ttop\tno_ctx_cls\tno_ctx_top\tcandidates\tcontext\n"
func clean(_ s: String) -> String { s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: "⏎") }
for w in words {
    for (k, s) in w.samples.enumerated() {
        tsv += "\(w.i)\t\(k)\t\(w.lang ?? "")\t\(w.text)\t\(s.cls)\t\(s.rank.map(String.init) ?? "")\t\(s.cands.first?.w ?? "")\t"
        tsv += "\(s.plainCls)\t\(s.plain.first ?? "")\t\(s.cands.map(\.w).joined(separator: " | "))\t\(clean(String((w.context ?? "").suffix(40))))\n"
    }
}
try tsv.write(to: outDir.appendingPathComponent("words.tsv"), atomically: true, encoding: .utf8)

func row(_ name: String, _ s: Stats) -> String {
    String(format: "| %@ | %d | %.1f%% | %.1f%% | %.1f%% | %.1f%% | %.3f |", name, s.words, s.pct(s.ok), s.pct(s.pick), s.pct(s.form), s.pct(s.miss), s.effort)
}
var md = "# swipe-type run\n\n"
md += "- texts: \(docs.map { "\($0.name) (sha256 \($0.sha256.prefix(12)))" }.joined(separator: ", "))\n"
md += "- code: \(meta.git)\(meta.gitDirty ? " + uncommitted changes" : ""); seed \(seed), \(samples) swipes per word, profile \(profileName) (noise \(noise), cut \(cut))\n"
md += "- context model: \(meta.contextModel ?? "off"); neural decoder (ru): \(meta.neuralDecoder ?? "off"); weights \(tuning.contextWeight)/\(tuning.contextPrior); compute \(meta.compute)\n\n"
md += "Counts are over all swipes (words × samples). ok = first suggestion right; pick = right word among suggestions; form = first suggestion has the right stem, ending fixed by hand; miss = retyped. Effort: 0 ok, 1 pick, 2 form, 3 miss (lower is better).\n\n"
md += "| set | swipes | ok | pick | form | miss | effort |\n|---|---|---|---|---|---|---|\n"
md += row("all", summary.all) + "\n"
for (l, s) in summary.byLang.sorted(by: { $0.key < $1.key }) { md += row(l, s) + "\n" }
md += row("all, no context", summary.noContext) + "\n\n"
md += "Context model: fixes \(summary.contextFixes) words, breaks \(summary.contextBreaks). Not swiped: \(summary.tap) one-letter words, \(summary.skip) other.\n\n"
md += "## Words not always first choice\n\nPer word: class of each swipe (o ok, p pick, f form, m miss), then what came first instead.\n\n"
md += "| # | word | class | swipes | with context got | without context | context |\n|---|---|---|---|---|---|---|\n"
let letter = ["ok": "o", "pick": "p", "form": "f", "miss": "m"]
for w in words where w.samples.contains(where: { $0.cls != "ok" }) {
    let bad = w.samples.filter { $0.cls != "ok" }
    let got = Set(bad.compactMap { $0.cands.first?.w }).sorted().joined(separator: ", ")
    let plain = w.samples.map { letter[$0.plainCls]! }.joined()
    md += "| \(w.i) | \(w.text) | \(w.cls) | \(w.samples.map { letter[$0.cls]! }.joined()) | \(got) | \(plain) | …\(clean(String((w.context ?? "").suffix(30)))) |\n"
}
try md.write(to: outDir.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)

print(row("all", summary.all))
print(row("no context", summary.noContext))
print(String(format: "%d words in %.1fs -> %@", summary.all.words, Date().timeIntervalSince(t0), outDir.path))
