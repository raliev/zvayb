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
        queue.async { [weak self] in
            let t = Date()
            let candidates = decoder.decode(points, limit: 8)
            let ms = Date().timeIntervalSince(t) * 1000
            DispatchQueue.main.async {
                guard let self, self.languageIndex == index else { return }
                self.lastCandidates = candidates
                self.lastDecodeMs = ms
                self.engine.swipe(points: points, candidates: candidates)
            }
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
