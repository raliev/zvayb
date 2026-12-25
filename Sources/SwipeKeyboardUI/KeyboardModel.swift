import Foundation
import SwipeCore

/// What the suggestion bar shows while voice input is in progress.
public enum VoiceUIState: Equatable {
    case idle
    /// Waiting for the app to pick up the request; the hint appears if it takes long.
    case starting(hint: String?)
    case recording(partial: String)
    case processing
    case error(String)
}

public struct TrailPoint: Equatable {
    public var p: Pt
    public var time: TimeInterval
    /// Seconds a trail point stays visible.
    public static let lifetime: TimeInterval = 0.25
}

/// Glue between the SwiftUI view and InputEngine: languages, pages, gestures.
/// Decoding runs off the main thread so a slow swipe never blocks the UI.
public final class KeyboardModel: ObservableObject {
    public let packs: [LanguagePack]
    public let engine: InputEngine

    @Published public private(set) var languageIndex: Int
    @Published public private(set) var page: KeyboardPage = .letters
    @Published public private(set) var layout: KeyboardLayout

    @Published public private(set) var shift: InputEngine.Shift = .once
    @Published public private(set) var suggestions: [String] = []
    @Published public private(set) var activeSuggestion: Int?
    /// Recent part of the current trajectory (layout units, time), for drawing a
    /// short fading trail: it only shows that a swipe is going on.
    @Published public private(set) var trail: [TrailPoint] = []
    /// Last decode result with scores, for debug views.
    @Published public private(set) var lastCandidates: [SwipeCandidate] = []
    @Published public private(set) var lastDecodeMs: Double = 0

    // MARK: Voice (wired up by the iOS extension; absent on the Mac demo)

    @Published public var voiceState: VoiceUIState = .idle
    /// Start dictation; the flag asks to attach the latest screenshot.
    public var onVoiceStart: ((_ withScreenshot: Bool) -> Void)?
    public var onVoiceStop: (() -> Void)?
    public var onVoiceCancel: (() -> Void)?
    /// The app still holds the microphone, so the next dictation starts instantly.
    @Published public var micArmed = false
    public var onVoiceRelease: (() -> Void)?
    public var voiceEnabled: Bool { onVoiceStart != nil }

    // MARK: Experimental context model

    /// Re-ranks swipe candidates by the preceding text. Set by the host only
    /// when the user enabled it; any failure or slowness switches it off for
    /// the session, so the keyboard keeps working on the plain decoder.
    public var contextScorer: ContextScorer? {
        didSet { slowCalls = 0 }
    }
    public var contextWeights = ContextRerank.Weights()

    /// Decoder and context-model knobs; applied before the next swipe.
    public var tuning = DecoderTuning.defaults {
        didSet {
            guard tuning != oldValue else { return }
            contextWeights = tuning.contextWeights
            let t = tuning, decoders = packs.map(\.decoder)
            // Decoders are only touched on the decode queue.
            queue.async { decoders.forEach { t.apply(to: $0) } }
        }
    }
    @Published public private(set) var lastContextMs: Double = 0
    /// Diagnostics for the host's log.
    public var onDiagnostics: ((String) -> Void)?
    private var slowCalls = 0
    private static let slowThresholdMs = 150.0

    /// Replaces a language's decoder (e.g. the experimental neural one), keyed by language id.
    /// Dropped automatically if decoding is repeatedly slow.
    public var decoderOverrides: [String: SwipeDecoder] = [:] {
        didSet { slowDecodes = 0 }
    }
    private var slowDecodes = 0
    private static let slowDecodeMs = 250.0

    // MARK: Experimental phrase mode

    /// One swipe spells several words; the finger isn't lifted between them.
    @Published public var phraseMode: Bool {
        didSet { UserDefaults.standard.set(phraseMode, forKey: Self.phraseModeDefaultsKey) }
    }
    /// Phrase decoders per language id, created on first use. Only touched on the decode queue.
    private var phraseDecoders: [String: PhraseDecoder] = [:]
    /// The last swipe was decoded as a phrase: corrections of it don't teach single-word swipes.
    private var lastSwipeWasPhrase = false
    private static let phraseModeDefaultsKey = "keyboard.phraseMode"

    // MARK: Retries and speed

    /// A swipe right after deleting a swiped word is decoded together with the
    /// deleted attempts, and the deleted words go to the end of the list.
    public var retryFusion = true
    /// Slow swipes are taken more literally, fast ones lean on the dictionary.
    public var tempoAdaptation = true
    /// Learns the user's typical swipe speed. Only touched on the decode queue.
    private let tempo = SwipeTempo(defaults: .standard)

    /// How this user swipes words the decoder got wrong (learned from corrections), per language.
    /// Set by the host; nil disables learning.
    public var personalSwipes: [String: PersonalSwipes] = [:]

    // MARK: Handwriting profile (calibration game)

    /// Personal handwriting models per language id (`profile_ru.json`,
    /// `profile_en.json` in the App Group). When set, every swipe is shifted
    /// by the per-row aim offset, pass tolerances are scaled by the personal
    /// spread, candidates are re-scored with the personal turn model, and the
    /// tempo is seeded from the calibrated speed once. Set by the host.
    public var profiles: [String: HandwritingProfile] = [:]
    /// The tempo was seeded from a profile already (once per model lifetime).
    private var tempoSeeded = false
    /// Every decoded swipe with its raw points, times (seconds, from the
    /// touch clock) and final candidates, before the engine inserts the top
    /// one. The calibration game listens here, so it scores exactly what this
    /// keyboard sees and decodes.
    public var onSwipeDecoded: ((_ points: [Pt], _ times: [TimeInterval], _ candidates: [SwipeCandidate]) -> Void)?
    /// The finger lifted off a swipe and decoding started (main thread).
    public var onSwipeEnded: (() -> Void)?

    private let queue = DispatchQueue(label: "swipe.decode", qos: .userInteractive)
    /// Drags shorter than this (key widths) are taps.
    private let tapSlop: Float = 0.45
    private static let languageDefaultsKey = "keyboard.language"

    public var language: Language { packs[languageIndex].language }

    public init(output: TextOutput, packs: [LanguagePack]) {
        precondition(!packs.isEmpty)
        self.packs = packs
        let saved = UserDefaults.standard.string(forKey: Self.languageDefaultsKey)
        let index = packs.firstIndex { $0.language.id == saved } ?? 0
        self.languageIndex = index
        self.layout = packs[index].layout
        self.phraseMode = UserDefaults.standard.bool(forKey: Self.phraseModeDefaultsKey)
        self.engine = InputEngine(output: output, lexicon: packs[index].lexicon)
        engine.languageID = packs[index].language.id
        engine.onChange = { [weak self] in self?.sync() }
        engine.onSwipeCorrected = { [weak self] points, word in
            guard let self, !self.lastSwipeWasPhrase, let store = self.personalSwipes[self.language.id] else { return }
            if self.engine.adaptiveLearning { store.learn(word: word, points: points) } else { store.add(word: word, points: points) }
            self.onDiagnostics?("learned swipe for «\(word)» (\(store.count) remembered)")
        }
        engine.onSwipeConfirmed = { [weak self] points, word in
            guard let self, self.engine.adaptiveLearning, !self.lastSwipeWasPhrase,
                  let store = self.personalSwipes[self.language.id] else { return }
            store.confirm(word: word, points: points)
        }
        sync()
    }

    // MARK: Gesture input (layout units)

    // MARK: Touches (layout units)
    //
    // Every finger is tracked separately, so fast typing can overlap: a new
    // touch commits the previous finger's tap right away (rollover), and
    // shift can be held together with a letter. A touch becomes a swipe only
    // after moving `swipeStart` away from where it landed.

    private enum TouchMode { case pending, swipe, cursor, longPress([Character]), shift, backspace, done }
    private struct Touch {
        var points: [Pt]
        /// Event time of each point (seconds, any monotonic clock).
        var times: [TimeInterval]
        let key: Key
        var mode: TouchMode
        var began = Date()
        var cursorX: Float = 0
        /// Where the finger was when the long-press popup opened.
        var popupX: Float = 0
        /// A finger that may still become a tap.
        var isActiveTap: Bool { if case .pending = mode { return true }; return false }
    }
    private var touches: [Int: Touch] = [:]
    private var shiftHeldUsed = false
    private var repeatTimer: Timer?

    /// Distance from the landing point (key widths) at which a touch turns into a swipe.
    private let swipeStart: Float = 0.75
    /// Horizontal travel on the space bar that starts cursor movement, and per-character step.
    private let cursorStart: Float = 0.4
    /// The space bar must be held this long before sliding moves the cursor,
    /// so a sloppy tap on space doesn't; a wide deliberate slide works at once.
    private let cursorHold: TimeInterval = 0.3
    private let cursorFlick: Float = 1.5
    private let cursorStep: Float = 0.45
    private let longPressDelay = 0.45
    /// Taps on the same key closer than this pick its alternates in turn.
    private let multiTapWindow = 0.35

    /// Alternates shown while a key is long-pressed: the first one sits above
    /// the key, the rest follow to the right (to the left near the right edge).
    public struct LongPressPopup: Equatable {
        public let keyID: Int
        public let options: [String]
        public var selected: Int
        public let leftward: Bool
    }
    @Published public private(set) var longPress: LongPressPopup?

    /// The run of quick taps on one key: the second tap swaps the typed
    /// character for the first alternate, the third for the second.
    private struct TapRun {
        let kind: KeyKind
        let alternates: [Character]
        var count: Int
        var typed: Character
        var date: Date
    }
    private var tapRun: TapRun?
    /// True while the space bar works as a trackpad.
    @Published public private(set) var cursorMode = false

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// `time` is the event's timestamp (UITouch.timestamp); now if omitted.
    public func touchBegan(id: Int, at p: Pt, time: TimeInterval? = nil) {
        guard let key = layout.key(at: p) else { return }
        // Rollover: a waiting tap is committed as soon as the next finger lands.
        for (other, t) in touches {
            if case .pending = t.mode, other != id {
                commitTap(t)
                touches[other]?.mode = .done
            }
        }
        var touch = Touch(points: [p], times: [time ?? Self.now], key: key, mode: .pending)
        switch key.kind {
        case .shift:
            tap(key)              // toggles on press, like iOS
            touch.mode = .shift
            shiftHeldUsed = false
        case .backspace:
            tap(key)
            touch.mode = .backspace
            startRepeat(key)
        default:
            if !alternates(for: key).isEmpty || isSpace(key) {
                DispatchQueue.main.asyncAfter(deadline: .now() + longPressDelay) { [weak self] in
                    self?.longPressFired(id: id)
                }
            }
        }
        touches[id] = touch
    }

    public func touchMoved(id: Int, to p: Pt, time: TimeInterval? = nil) {
        guard var t = touches[id] else { return }
        t.points.append(p)
        t.times.append(time ?? Self.now)
        let start = t.points[0]
        switch t.mode {
        case .pending:
            let dx = abs(p.x - start.x)
            let held = Date().timeIntervalSince(t.began) >= cursorHold
            if isSpace(t.key), (held && dx >= cursorStart) || dx >= cursorFlick {
                t.mode = .cursor
                t.cursorX = p.x   // count from here: the slack before entering doesn't move the cursor
                cursorMode = true
            } else if page == .letters, t.key.isLetter, p.dist(start) >= swipeStart,
                      !touches.contains(where: { $0.key != id && $0.value.isActiveTap }) {
                t.mode = .swipe
                let now = Date().timeIntervalSinceReferenceDate
                trail = t.points.map { TrailPoint(p: $0, time: now) }
            }
        case .longPress(let alts):
            if var popup = longPress, alts.count > 1 {
                let step = (p.x - t.popupX) / Float(t.key.frame.w) * (popup.leftward ? -1 : 1)
                popup.selected = min(max(Int((step + 0.5).rounded(.down)), 0), alts.count - 1)
                if popup != longPress { longPress = popup }
            }
        case .swipe:
            let now = Date().timeIntervalSinceReferenceDate
            trail.append(TrailPoint(p: p, time: now))
            if let i = trail.firstIndex(where: { now - $0.time < TrailPoint.lifetime }), i > 1 {
                trail.removeFirst(i - 1)   // keep one older point so the tail starts smoothly
            }
        default:
            break
        }
        if case .cursor = t.mode {
            let steps = Int((p.x - t.cursorX) / cursorStep)
            if steps != 0 {
                engine.moveCursor(by: steps)
                t.cursorX += Float(steps) * cursorStep
            }
        }
        touches[id] = t
    }

    public func touchEnded(id: Int, at p: Pt, time: TimeInterval? = nil) {
        guard var t = touches.removeValue(forKey: id) else { return }
        if t.points.last != p { t.points.append(p); t.times.append(time ?? Self.now) }
        switch t.mode {
        case .pending:
            if page == .letters, t.key.isLetter, Polyline.length(t.points) >= swipeStart * 2,
               t.points.last!.dist(t.points[0]) >= swipeStart {
                decodeSwipe(t.points, times: t.times)       // quick flick that never reported a move
            } else {
                commitTap(t)
            }
        case .swipe:
            trail = []
            decodeSwipe(t.points, times: t.times)
        case .cursor:
            cursorMode = false
        case .longPress(let alts):
            let c = alts[longPress?.selected ?? 0]
            longPress = nil
            tapRun = nil
            if t.key.isLetter {
                if touches.values.contains(where: { if case .shift = $0.mode { return true }; return false }) {
                    shiftHeldUsed = true
                    if engine.shift == .off { engine.setShift(.once) }
                }
                engine.typeLetter(c)
            } else {
                engine.insertSymbol(c)
            }
        case .shift:
            // Shift held while typing letters: release it with the finger.
            if shiftHeldUsed { engine.setShift(.off) }
        case .backspace:
            repeatTimer?.invalidate()
            repeatTimer = nil
        case .done:
            break
        }
    }

    public func touchCancelled(id: Int) {
        guard let t = touches.removeValue(forKey: id) else { return }
        if case .swipe = t.mode { trail = [] }
        if case .cursor = t.mode { cursorMode = false }
        if case .longPress = t.mode { longPress = nil }
        if case .backspace = t.mode { repeatTimer?.invalidate(); repeatTimer = nil }
    }

    /// Single-pointer convenience (Mac demo): one touch with id 0.
    public func touchMoved(_ p: Pt) {
        if touches[0] == nil { touchBegan(id: 0, at: p) } else { touchMoved(id: 0, to: p) }
    }
    public func touchEnded() {
        if let last = touches[0]?.points.last { touchEnded(id: 0, at: last) }
    }

    private func commitTap(_ t: Touch) {
        // On symbol pages a slide ends where the finger lifts, like iOS.
        let key = page == .letters ? t.key : (layout.key(at: t.points.last!) ?? t.key)
        if key.isLetter, touches.values.contains(where: { if case .shift = $0.mode { return true }; return false }) {
            shiftHeldUsed = true
            if engine.shift == .off { engine.setShift(.once) }
        }
        let now = Date()
        if var run = tapRun, run.kind == key.kind, now.timeIntervalSince(run.date) < multiTapWindow,
           run.count <= run.alternates.count, engine.contextBeforeCursor.last == run.typed {
            engine.replaceLastTyped(with: run.alternates[run.count - 1])
            run.count += 1
            run.date = now
            run.typed = engine.contextBeforeCursor.last ?? " "
            tapRun = run
            return
        }
        // Computed before the tap: the quote's alternates depend on what precedes it.
        // Not for е: "ее", "сильнее" have two in a row; ё stays on the long press.
        let alts = key.kind == .letter("е") ? [] : alternates(for: key)
        tap(key)
        if !alts.isEmpty, let typed = engine.contextBeforeCursor.last {
            tapRun = TapRun(kind: key.kind, alternates: alts, count: 1, typed: typed, date: now)
        } else {
            tapRun = nil
        }
    }

    private func longPressFired(id: Int) {
        guard var t = touches[id], case .pending = t.mode,
              (t.points.last ?? t.points[0]).dist(t.points[0]) < cursorStart else { return }
        if isSpace(t.key) {
            t.mode = .cursor
            t.cursorX = t.points.last!.x
            cursorMode = true
        } else if case let alts = alternates(for: t.key), !alts.isEmpty {
            t.mode = .longPress(alts)
            t.popupX = t.points.last!.x
            let shown = alts.map { t.key.isLetter && shift != .off ? String($0).uppercased() : String($0) }
            let leftward = t.key.frame.x + Float(alts.count) * t.key.frame.w > layout.width
            longPress = LongPressPopup(keyID: t.key.id, options: shown, selected: 0, leftward: leftward)
        }
        touches[id] = t
    }

    /// Long-press alternates, also picked by double and triple taps (except ё): ё, ъ,
    /// dashes for the hyphen, guillemets for the quote (the opening one first
    /// after a space or at the start, the closing one first otherwise).
    public func alternates(for key: Key) -> [Character] {
        switch key.kind {
        case .letter("е"): return ["ё"]
        case .letter("ь"): return ["ъ"]
        case .symbol("-"): return ["—", "–"]
        case .symbol("\""):
            let last = engine.contextBeforeCursor.last
            return last == nil || last!.isWhitespace || "([—".contains(last!) ? ["«", "»"] : ["»", "«"]
        default: return []
        }
    }

    private func isSpace(_ key: Key) -> Bool { if case .space = key.kind { return true }; return false }

    private func startRepeat(_ key: Key) {
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                self?.tap(key)
            }
        }
    }

    private func decodeSwipe(_ points: [Pt], times: [TimeInterval]) {
        onSwipeEnded?()
        if phraseMode { decodePhrase(points, times: times); return }
        lastSwipeWasPhrase = false
        let index = languageIndex
        let pack = packs[index]
        let decoder = decoderOverrides[pack.language.id] ?? pack.decoder
        let overridden = decoderOverrides[pack.language.id] != nil
        let scorer = contextScorer
        let personal = personalSwipes[pack.language.id]
        var weights = contextWeights
        let context = scorer == nil ? "" : engine.contextBeforeCursor
        let retry = retryFusion ? engine.retryEvidence : nil
        let tuning = tuning, tempo = tempoAdaptation ? tempo : nil
        let profile = profiles[pack.language.id]
        let tempoModel = tempo
        queue.async { [weak self] in
            let t = Date()
            let adjust = tempo?.adjustment(points: points, times: times) ?? .neutral
            tuning.apply(to: pack.decoder, tempo: adjust)
            // Personal model (cal.md, «Применение»): the profile file only
            // exists once the game saved it, so it applies by default; the
            // applied flags can switch individual parts off after a replay
            // check. The journal keeps the raw points; only the decode sees
            // the shifted ones.
            var decodePoints = points
            if let profile {
                if self?.tempoSeeded != true, profile.applied["tempo"] != false, let tempoModel {
                    profile.seed(into: tempoModel)
                    self?.tempoSeeded = true
                }
                if profile.applied["shift"] != false { decodePoints = profile.shifted(points) }
                if profile.applied["tolerances"] != false { profile.applyTolerances(to: pack.decoder) }
            }
            weights.context *= adjust.language
            weights.prior *= adjust.language
            let wide = scorer != nil || personal != nil || retry != nil
            var candidates = decoder.decode(decodePoints, limit: wide ? 16 : 8)
            if let personal { candidates = personal.apply(candidates, points: points) }
            if let profile, profile.applied["tolerances"] != false {
                // ProfileRescore shifts the raw points itself.
                candidates = profile.rescore(candidates, points: points, layout: pack.layout)
            }
            if let retry, let beam = Self.beam(of: pack.decoder) {
                candidates = RetryFusion.apply(candidates, points: points, retry: retry, beam: beam)
            }
            // Learned or retried words can bring back "еще" next to "ещё".
            if let model = Self.beam(of: pack.decoder)?.model { candidates = model.preferredSpellings(candidates) }
            let ms = Date().timeIntervalSince(t) * 1000
            var lmMs: Double = 0
            if let scorer, candidates.count > 1 {
                let t2 = Date()
                let lp = scorer.logProbs(context: context, candidates: candidates.map(\.word))
                lmMs = Date().timeIntervalSince(t2) * 1000
                if lp.contains(where: { $0 != nil }) {
                    candidates = ContextRerank.apply(candidates, logProbs: lp, weights: weights)
                    // Context ranking must not bring a deleted word back to the top.
                    if let retry { candidates = Self.demote(retry.rejected, in: candidates) }
                }
            }
            candidates = Array(candidates.prefix(8))
            DispatchQueue.main.async {
                guard let self, self.languageIndex == index else { return }
                if adjust != .neutral || retry != nil {
                    let speed = SwipeTempo.speed(points: points, times: times) ?? 0
                    self.onDiagnostics?(String(format: "swipe %.1f kw/s (typical %.1f), literal %+.2f%@", speed,
                                               tempo?.typical ?? 0, adjust.literalness,
                                               retry.map { " · retry of \($0.attempts.count), not \($0.rejected.sorted())" } ?? ""))
                }
                self.lastCandidates = candidates
                self.lastDecodeMs = ms
                if overridden { self.noteDecodeTiming(ms) }
                if scorer != nil { self.noteContextTiming(lmMs) }
                self.onSwipeDecoded?(points, times, candidates)
                self.engine.swipe(points: points, times: times, candidates: candidates)
            }
        }
    }

    private func decodePhrase(_ points: [Pt], times: [TimeInterval]) {
        let index = languageIndex
        let pack = packs[index]
        let scorer = contextScorer
        let context = engine.contextBeforeCursor
        let tuning = tuning
        queue.async { [weak self] in
            tuning.apply(to: pack.decoder)   // undo a previous swipe's speed adjustment
            guard let self, let decoder = self.phraseDecoder(for: pack) else { return }
            let t = Date()
            var hyps = decoder.decode(points, previousWord: PhraseDecoder.previousWord(in: context))
            let ms = Date().timeIntervalSince(t) * 1000
            var lmMs: Double = 0
            if let scorer, hyps.count > 1 {
                let t2 = Date()
                hyps = PhraseRescore.apply(hyps, scorer: scorer, context: context, top: 10)
                lmMs = Date().timeIntervalSince(t2) * 1000
            }
            // The engine inserts a phrase like a word; backspace removes it whole.
            let candidates = hyps.prefix(8).enumerated().map { i, h in
                SwipeCandidate(word: h.text, score: -Float(i), distance: h.geo, logFreq: 0,
                               isKnown: h.words.allSatisfy(\.isKnown))
            }
            let words = hyps.first?.words.count ?? 0
            DispatchQueue.main.async {
                guard self.languageIndex == index else { return }
                self.onDiagnostics?(String(format: "phrase: %d words, decode %.0f ms, context %.0f ms", words, ms, lmMs))
                self.lastCandidates = candidates
                self.lastDecodeMs = ms
                self.lastSwipeWasPhrase = true
                self.onSwipeDecoded?(points, times, candidates)
                self.engine.swipe(points: points, times: times, candidates: candidates)
            }
        }
    }

    private static func beam(of decoder: SwipeDecoder) -> BeamDecoder? {
        (decoder as? HybridDecoder)?.beam ?? (decoder as? BeamDecoder)
    }

    private static func demote(_ rejected: Set<String>, in candidates: [SwipeCandidate]) -> [SwipeCandidate] {
        candidates.filter { !rejected.contains($0.word.lowercased()) } + candidates.filter { rejected.contains($0.word.lowercased()) }
    }

    /// Call on the decode queue only.
    private func phraseDecoder(for pack: LanguagePack) -> PhraseDecoder? {
        guard let beam = Self.beam(of: pack.decoder) else { return nil }
        let decoder = phraseDecoders[pack.language.id] ?? {
            var p = PhraseDecoder.Params()
            // Fits a keyboard extension's memory: ~20 words per swipe at most.
            p.beamKnown = 200
            p.beamFree = 100
            p.maxPoints = 800
            let d = PhraseDecoder(model: beam.model, layout: pack.layout,
                                  bigram: BigramModel.bundled(pack.language), params: p)
            phraseDecoders[pack.language.id] = d
            return d
        }()
        // Follow the user's tuning of the word decoder.
        decoder.params.passRadius = beam.params.passRadius
        decoder.params.oovPenalty = beam.params.oovPenalty
        return decoder
    }

    private func noteDecodeTiming(_ ms: Double) {
        if ms > Self.slowDecodeMs { slowDecodes += 1 } else { slowDecodes = 0 }
        if slowDecodes == 1 { onDiagnostics?(String(format: "neural decoder %.0f ms", ms)) }
        if slowDecodes >= 3 {
            onDiagnostics?("neural decoder too slow, disabled for this session")
            decoderOverrides = [:]
        }
    }

    private func noteContextTiming(_ ms: Double) {
        lastContextMs = ms
        if ms > Self.slowThresholdMs { slowCalls += 1 } else { slowCalls = 0 }
        if slowCalls == 1 || ms > Self.slowThresholdMs { onDiagnostics?(String(format: "context model %.0f ms", ms)) }
        if slowCalls >= 3 {
            onDiagnostics?("context model too slow, disabled for this session")
            contextScorer = nil
        }
    }

    public func tap(_ key: Key) {
        switch key.kind {
        case .page(let p, _):
            setPage(p)
        case .nextLanguage:
            switchLanguage()
        default:
            engine.tap(key)
        }
    }

    public func selectSuggestion(at i: Int) { engine.selectSuggestion(at: i) }

    /// Spellings assembled by the character model rather than found in the dictionary.
    public func isGuessed(_ word: String) -> Bool {
        lastCandidates.contains { !$0.isKnown && $0.word == word.lowercased() }
    }

    public func switchLanguage() {
        languageIndex = (languageIndex + 1) % packs.count
        UserDefaults.standard.set(language.id, forKey: Self.languageDefaultsKey)
        engine.lexicon = packs[languageIndex].lexicon
        engine.languageID = language.id
        lastCandidates = []
        setPage(.letters)
    }

    private func setPage(_ p: KeyboardPage) {
        page = p
        switch p {
        case .letters: layout = packs[languageIndex].layout
        case .numbers: layout = .numbers(for: language)
        case .symbols: layout = .symbols(for: language)
        }
    }

    /// Call when the host text changed outside the keyboard (cursor moved, etc).
    public func refresh() { sync() }

    private func sync() {
        shift = engine.shift
        suggestions = engine.suggestions
        activeSuggestion = engine.activeSuggestion
    }
}
