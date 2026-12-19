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
    /// Current trajectory in layout units, for drawing the trail.
    @Published public private(set) var trail: [Pt] = []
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
            queue.async { decoders.forEach(t.apply) }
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

    /// How this user swipes words the decoder got wrong (learned from corrections), per language.
    /// Set by the host; nil disables learning.
    public var personalSwipes: [String: PersonalSwipes] = [:]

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
        self.engine = InputEngine(output: output, lexicon: packs[index].lexicon)
        engine.languageID = packs[index].language.id
        engine.onChange = { [weak self] in self?.sync() }
        engine.onSwipeCorrected = { [weak self] points, word in
            guard let self, let store = self.personalSwipes[self.language.id] else { return }
            store.add(word: word, points: points)
            self.onDiagnostics?("learned swipe for «\(word)» (\(store.count) remembered)")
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

    private enum TouchMode { case pending, swipe, cursor, longPress(Character), shift, backspace, done }
    private struct Touch {
        var points: [Pt]
        let key: Key
        var mode: TouchMode
        var began = Date()
        var cursorX: Float = 0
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

    /// Alternate shown while a key is long-pressed (UI bubble), keyed by key id.
    @Published public private(set) var longPress: (keyID: Int, text: String)?
    /// True while the space bar works as a trackpad.
    @Published public private(set) var cursorMode = false

    public func touchBegan(id: Int, at p: Pt) {
        guard let key = layout.key(at: p) else { return }
        // Rollover: a waiting tap is committed as soon as the next finger lands.
        for (other, t) in touches {
            if case .pending = t.mode, other != id {
                commitTap(t)
                touches[other]?.mode = .done
            }
        }
        var touch = Touch(points: [p], key: key, mode: .pending)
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
            if alternate(for: key) != nil || isSpace(key) {
                DispatchQueue.main.asyncAfter(deadline: .now() + longPressDelay) { [weak self] in
                    self?.longPressFired(id: id)
                }
            }
        }
        touches[id] = touch
    }

    public func touchMoved(id: Int, to p: Pt) {
        guard var t = touches[id] else { return }
        t.points.append(p)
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
                trail = t.points
            }
        case .swipe:
            trail.append(p)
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

    public func touchEnded(id: Int, at p: Pt) {
        guard var t = touches.removeValue(forKey: id) else { return }
        if t.points.last != p { t.points.append(p) }
        switch t.mode {
        case .pending:
            if page == .letters, t.key.isLetter, Polyline.length(t.points) >= swipeStart * 2,
               t.points.last!.dist(t.points[0]) >= swipeStart {
                decodeSwipe(t.points)       // quick flick that never reported a move
            } else {
                commitTap(t)
            }
        case .swipe:
            trail = []
            decodeSwipe(t.points)
        case .cursor:
            cursorMode = false
        case .longPress(let c):
            longPress = nil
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
        tap(key)
    }

    private func longPressFired(id: Int) {
        guard var t = touches[id], case .pending = t.mode,
              (t.points.last ?? t.points[0]).dist(t.points[0]) < cursorStart else { return }
        if isSpace(t.key) {
            t.mode = .cursor
            t.cursorX = t.points.last!.x
            cursorMode = true
        } else if let alt = alternate(for: t.key) {
            t.mode = .longPress(alt)
            let shown = t.key.isLetter && shift != .off ? String(alt).uppercased() : String(alt)
            longPress = (t.key.id, shown)
        }
        touches[id] = t
    }

    /// Long-press alternates: em dash for the hyphen, guillemets for the quote
    /// (opening after a space or at the start, closing otherwise).
    private func alternate(for key: Key) -> Character? {
        if case .letter("е") = key.kind { return "ё" }
        guard case .symbol(let c) = key.kind else { return nil }
        switch c {
        case "-": return "—"
        case "\"":
            let last = engine.contextBeforeCursor.last
            return last == nil || last!.isWhitespace || "([—".contains(last!) ? "«" : "»"
        default: return nil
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

    private func decodeSwipe(_ points: [Pt]) {
        let index = languageIndex
        let decoder = decoderOverrides[packs[index].language.id] ?? packs[index].decoder
        let overridden = decoderOverrides[packs[index].language.id] != nil
        let scorer = contextScorer
        let personal = personalSwipes[packs[index].language.id]
        let weights = contextWeights
        let context = scorer == nil ? "" : engine.contextBeforeCursor
        queue.async { [weak self] in
            let t = Date()
            var candidates = decoder.decode(points, limit: scorer == nil && personal == nil ? 8 : 16)
            if let personal { candidates = personal.apply(candidates, points: points) }
            let ms = Date().timeIntervalSince(t) * 1000
            var lmMs: Double = 0
            if let scorer, candidates.count > 1 {
                let t2 = Date()
                let lp = scorer.logProbs(context: context, candidates: candidates.map(\.word))
                lmMs = Date().timeIntervalSince(t2) * 1000
                if lp.contains(where: { $0 != nil }) {
                    candidates = ContextRerank.apply(candidates, logProbs: lp, weights: weights)
                }
            }
            candidates = Array(candidates.prefix(8))
            DispatchQueue.main.async {
                guard let self, self.languageIndex == index else { return }
                self.lastCandidates = candidates
                self.lastDecodeMs = ms
                if overridden { self.noteDecodeTiming(ms) }
                if scorer != nil { self.noteContextTiming(lmMs) }
                self.engine.swipe(points: points, candidates: candidates)
            }
        }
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
