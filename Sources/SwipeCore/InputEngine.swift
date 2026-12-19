import Foundation

/// The text field the keyboard types into. Mirrors the parts of iOS's
/// UITextDocumentProxy the engine uses, so the extension's adapter is trivial.
public protocol TextOutput: AnyObject {
    var documentContextBeforeInput: String? { get }
    func insertText(_ text: String)
    func deleteBackward()
}

/// A finished swipe and the word the user kept, for offline tuning.
public struct SwipeSample: Codable, Sendable {
    public var points: [Pt]
    public var word: String
    public var candidates: [String]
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
    public var onSwipeCommitted: ((SwipeSample) -> Void)?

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
            commitPending()
            output.insertText(shift == .off ? String(c) : String(c).uppercased())
            if shift == .once { shift = .off }
            updateCompletions()
        case .symbol(let c):
            commitPending()
            output.insertText(String(c))
            clearSuggestions()
            updateAutoShift()
        case .space:
            commitPending()
            output.insertText(" ")
            clearSuggestions()
            updateAutoShift()
        case .enter:
            commitPending()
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
            clearSuggestions()
        } else {
            commitPending()
            output.deleteBackward()
            updateCompletions()
        }
        updateAutoShift()
    }

    // MARK: Swipes

    public func swipe(points: [Pt], candidates: [SwipeCandidate]) {
        commitPending()
        guard let best = candidates.first else { onChange?(); return }

        let ctx = context
        let spaced = !(ctx.last.map { $0.isWhitespace || "([«\"„".contains($0) } ?? true)
        // "Привет." + swipe: the automatic space starts a new sentence.
        let newSentence = spaced && ctx.last.map { ".!?".contains($0) } == true
        let casing: Casing = shift == .locked ? .upper : (shift == .once || newSentence ? .capitalized : .lower)
        let text = (spaced ? " " : "") + apply(casing, best.word)
        output.insertText(text)
        if shift == .once { shift = .off }

        pending = PendingSwipe(points: points, candidates: candidates.map(\.word),
                               spaced: spaced, inserted: text, casing: casing)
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
        let kept = (p.spaced ? String(p.inserted.dropFirst()) : p.inserted).lowercased()
        if context.hasSuffix(p.inserted) {
            onSwipeCommitted?(SwipeSample(points: p.points, word: kept, candidates: p.candidates))
        }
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
