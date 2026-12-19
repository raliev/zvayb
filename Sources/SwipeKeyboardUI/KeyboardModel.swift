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
        sync()
    }

    // MARK: Gesture input (layout units)

    public func touchMoved(_ p: Pt) {
        trail.append(p)
    }

    public func touchEnded() {
        let points = trail
        trail = []
        guard let first = points.first, let startKey = layout.key(at: first) else { return }

        if page != .letters || !startKey.isLetter || Polyline.length(points) < tapSlop {
            // On symbol pages a slide ends where the finger lifts, like iOS.
            let key = page == .letters ? startKey : (layout.key(at: points.last!) ?? startKey)
            tap(key)
            return
        }

        let index = languageIndex
        let decoder = packs[index].decoder
        let scorer = contextScorer
        let weights = contextWeights
        let context = scorer == nil ? "" : engine.contextBeforeCursor
        queue.async { [weak self] in
            let t = Date()
            var candidates = decoder.decode(points, limit: scorer == nil ? 8 : 16)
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
                if scorer != nil { self.noteContextTiming(lmMs) }
                self.engine.swipe(points: points, candidates: candidates)
            }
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
