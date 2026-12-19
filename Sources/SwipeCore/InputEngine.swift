import Foundation

/// The text field the keyboard types into. Mirrors the parts of iOS's
/// UITextDocumentProxy the engine uses, so the extension's adapter is trivial.
public protocol TextOutput: AnyObject {
    var documentContextBeforeInput: String? { get }
    func insertText(_ text: String)
    func deleteBackward()
    /// Moves the cursor by characters (negative = left).
    func adjustTextPosition(byCharacterOffset offset: Int)
}

/// A finished swipe and what became of it, for offline tuning and training.
/// Fields after `candidates` are optional so older logs still decode.
public struct SwipeSample: Codable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// The word (possibly picked from the suggestions) stayed in the text.
        case kept
        /// Backspace removed the swiped word right away.
        case deleted
        /// The text changed some other way (cursor moved, word edited).
        case edited
    }

    public var points: [Pt]
    /// Word in the text when the swipe was resolved, lowercased.
    public var word: String
    public var candidates: [String]
    public var outcome: Outcome?
    /// Index in `candidates` of `word`; 0 = the decoder's first choice.
    public var chosen: Int?
    public var language: String?
    /// End of the text before the swipe.
    public var context: String?
    public var date: Date?

    public init(points: [Pt], word: String, candidates: [String], outcome: Outcome? = nil, chosen: Int? = nil,
                language: String? = nil, context: String? = nil, date: Date? = nil) {
        self.points = points
        self.word = word
        self.candidates = candidates
        self.outcome = outcome
        self.chosen = chosen
        self.language = language
        self.context = context
        self.date = date
    }

    /// JSONL coding used by the swipe logs (ISO 8601 dates, for Python tools).
    public static var encoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
    public static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

/// Keyboard behaviour independent of UI and platform: taps, swipes, shift,
/// automatic spaces, suggestion bar, backspace-deletes-swiped-word.
public final class InputEngine {
    public enum Shift { case off, once, locked }

    public private(set) var shift: Shift = .once
    public private(set) var suggestions: [String] = []
    /// Index in `suggestions` of the word currently in the text, if any.
    public private(set) var activeSuggestion: Int?

    public var onChange: (() -> Void)?
    /// Every swipe once its fate is known (kept, deleted or edited).
    public var onSwipeCommitted: ((SwipeSample) -> Void)?
    /// A swipe and the word the user actually meant: a lower suggestion was
    /// picked, or the swiped word was deleted and the word typed by taps.
    public var onSwipeCorrected: ((_ points: [Pt], _ word: String) -> Void)?
    /// Swipe deleted with backspace; letters typed afterwards may name the intended word.
    private var correction: (points: [Pt], typed: String)?
    /// Language id recorded in swipe samples.
    public var languageID = ""

    private let output: TextOutput
    /// Word list for tap completions; replaced when the language changes.
    public var lexicon: Lexicon {
        didSet { commitPending(); clearSuggestions(); onChange?() }
    }

    private struct PendingSwipe {
        var points: [Pt]
        var candidates: [String]
        var spaced: Bool
        var inserted: String
        var casing: Casing
        var chosen = 0
        var context: String
        var date = Date()
    }
    private var pending: PendingSwipe?

    private enum Casing { case lower, capitalized, upper }

    public init(output: TextOutput, lexicon: Lexicon) {
        self.output = output
        self.lexicon = lexicon
        updateAutoShift()
    }

    private var context: String { output.documentContextBeforeInput ?? "" }
    /// Text before the cursor, as context for language models.
    public var contextBeforeCursor: String { context }

    // MARK: Taps

    public func tap(_ key: Key) {
        switch key.kind {
        case .letter(let c):
            typeLetter(c)
        case .symbol(let c):
            insertSymbol(c)
        case .space:
            commitPending()
            finishCorrection()
            output.insertText(" ")
            clearSuggestions()
            updateAutoShift()
        case .enter:
            commitPending()
            finishCorrection()
            output.insertText("\n")
            clearSuggestions()
            updateAutoShift()
        case .shift:
            switch shift {
            case .off: shift = .once
            case .once: shift = .locked
            case .locked: shift = .off
            }
        case .backspace:
            backspace()
        case .page, .nextLanguage:
            return   // handled by the UI layer
        }
        onChange?()
    }

    private func backspace() {
        if let p = pending, context.hasSuffix(p.inserted) {
            // Backspace right after a swipe removes the whole word, like Gboard.
            for _ in 0..<p.inserted.count { output.deleteBackward() }
            pending = nil
            report(p, .deleted)
            correction = (p.points, "")
            clearSuggestions()
        } else {
            commitPending()
            output.deleteBackward()
            if let c = correction { correction = c.typed.isEmpty ? nil : (c.points, String(c.typed.dropLast())) }
            updateCompletions()
        }
        updateAutoShift()
    }

    // MARK: Swipes

    public func swipe(points: [Pt], candidates: [SwipeCandidate]) {
        commitPending()
        correction = nil
        guard let best = candidates.first else { onChange?(); return }

        let ctx = context
        // "почему-" + swipe "то": a hyphen joined to a word continues it.
        let joined = ctx.hasSuffix("-") && ctx.dropLast().last?.isLetter == true
        let spaced = !joined && !(ctx.last.map { $0.isWhitespace || "([«\"„".contains($0) } ?? true)
        // "Привет." + swipe: the automatic space starts a new sentence.
        let newSentence = spaced && ctx.last.map { ".!?".contains($0) } == true
        let casing: Casing = shift == .locked ? .upper : (shift == .once || newSentence ? .capitalized : .lower)
        let text = (spaced ? " " : "") + apply(casing, best.word)
        output.insertText(text)
        if shift == .once { shift = .off }

        pending = PendingSwipe(points: points, candidates: candidates.map(\.word),
                               spaced: spaced, inserted: text, casing: casing, context: String(ctx.suffix(80)))
        suggestions = Array(candidates.prefix(5).map(\.word))
        activeSuggestion = 0
        onChange?()
    }

    public func selectSuggestion(at index: Int) {
        guard suggestions.indices.contains(index) else { return }
        let word = suggestions[index]
        if var p = pending, context.hasSuffix(p.inserted) {
            for _ in 0..<p.inserted.count { output.deleteBackward() }
            let text = (p.spaced ? " " : "") + apply(p.casing, word)
            output.insertText(text)
            p.inserted = text
            p.chosen = index
            pending = p
            activeSuggestion = index
        } else {
            // Completion of a word being tapped.
            let partial = currentPartialWord()
            for _ in 0..<partial.count { output.deleteBackward() }
            let casing: Casing = partial.first?.isUppercase == true ? .capitalized : .lower
            output.insertText(apply(casing, word) + " ")
            clearSuggestions()
            updateAutoShift()
        }
        onChange?()
    }

    /// Types a letter, applying shift (also used for long-press alternates like "ё").
    public func typeLetter(_ c: Character) {
        commitPending()
        if let corr = correction { correction = (corr.points, corr.typed + String(c).lowercased()) }
        output.insertText(shift == .off ? String(c) : String(c).uppercased())
        if shift == .once { shift = .off }
        updateCompletions()
        onChange?()
    }

    /// Inserts a character as typed (also used for long-press alternates like "—", "«").
    public func insertSymbol(_ c: Character) {
        commitPending()
        finishCorrection()
        output.insertText(String(c))
        clearSuggestions()
        updateAutoShift()
        onChange?()
    }

    private func finishCorrection() {
        if let c = correction, c.typed.count >= 2 { onSwipeCorrected?(c.points, c.typed) }
        correction = nil
    }

    /// Sets the shift state directly, e.g. for shift held together with a letter.
    public func setShift(_ s: Shift) {
        guard shift != s else { return }
        shift = s
        onChange?()
    }

    /// Moves the cursor (space-bar trackpad). Ends any pending swipe first.
    public func moveCursor(by offset: Int) {
        guard offset != 0 else { return }
        commitPending()
        correction = nil
        output.adjustTextPosition(byCharacterOffset: offset)
        clearSuggestions()
        updateAutoShift()
        onChange?()
    }

    /// Inserts a ready phrase (e.g. from voice input), separated from the
    /// preceding word by a space.
    public func insertPhrase(_ text: String) {
        commitPending()
        let ctx = context
        let needsSpace = !(ctx.last.map { $0.isWhitespace || "([«\"„".contains($0) } ?? true)
        output.insertText((needsSpace ? " " : "") + text)
        clearSuggestions()
        updateAutoShift()
        onChange?()
    }

    /// Word the user kept for the last swipe becomes final once they move on.
    public func commitPending() {
        guard let p = pending else { return }
        pending = nil
        report(p, context.hasSuffix(p.inserted) ? .kept : .edited)
    }

    private func report(_ p: PendingSwipe, _ outcome: SwipeSample.Outcome) {
        let word = (p.spaced ? String(p.inserted.dropFirst()) : p.inserted).lowercased()
        onSwipeCommitted?(SwipeSample(points: p.points, word: word, candidates: p.candidates, outcome: outcome,
                                      chosen: p.chosen, language: languageID, context: p.context, date: p.date))
        if outcome == .kept, p.chosen > 0 { onSwipeCorrected?(p.points, word) }
    }

    // MARK: Helpers

    private func apply(_ casing: Casing, _ w: String) -> String {
        switch casing {
        case .lower: return w   // keeps built-in capitals ("I'm")
        case .upper: return w.uppercased()
        case .capitalized: return w.prefix(1).uppercased() + w.dropFirst()
        }
    }

    private func currentPartialWord() -> String {
        String(context.reversed().prefix { $0.isLetter }.reversed())
    }

    private func updateCompletions() {
        let partial = currentPartialWord().lowercased()
        suggestions = partial.isEmpty ? [] : lexicon.completions(prefix: partial, limit: 3)
        activeSuggestion = nil
    }

    private func clearSuggestions() {
        suggestions = []
        activeSuggestion = nil
    }

    private func updateAutoShift() {
        guard shift != .locked else { return }
        let ctx = context
        let trimmed = ctx.reversed().drop { $0 == " " }
        let atStart: Bool
        if let last = trimmed.first {
            atStart = last == "\n" || (".!?".contains(last) && ctx.last == " ")
        } else {
            atStart = true
        }
        shift = atStart ? .once : .off
    }
}
