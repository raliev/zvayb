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
    /// Event time of each point in seconds from the swipe start (the journal
    /// keeps them since cal.md needs speed estimates); nil in old logs.
    public var times: [TimeInterval]?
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

    public init(points: [Pt], times: [TimeInterval]? = nil, word: String, candidates: [String],
                outcome: Outcome? = nil, chosen: Int? = nil,
                language: String? = nil, context: String? = nil, date: Date? = nil) {
        self.points = points
        self.times = times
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
    /// With `adaptiveLearning` also: deleted swipes followed by a kept swipe of
    /// a similar shape, and a kept word whose ending was then fixed.
    public var onSwipeCorrected: ((_ points: [Pt], _ word: String) -> Void)?
    /// A swipe whose first suggestion was kept as is.
    public var onSwipeConfirmed: ((_ points: [Pt], _ word: String) -> Void)?
    /// Learn from retried swipes and from fixed endings (see `onSwipeCorrected`).
    public var adaptiveLearning = true

    /// Swipes deleted with backspace in a row (only the last without
    /// `adaptiveLearning`); the next kept swipe or the letters typed afterwards
    /// may name the intended word.
    private struct Correction {
        var failed: [[Pt]]
        var typed = ""
        var date = Date()
    }
    private var correction: Correction?
    /// A kept swipe whose word may still be fixed in place: "сделал " ⌫⌫ "ла" → "сделала".
    private struct EditWatch {
        var points: [Pt]
        var word: String
        /// Text before the word (its last 40 characters).
        var anchor: String
        /// The anchor is all the text before the word.
        var whole: Bool
        var date = Date()
    }
    private var editWatch: EditWatch?
    /// Swipes deleted right away, while the next swipe may still retry the same word.
    private var retry: (evidence: RetryEvidence, date: Date)?
    /// How long after deleting a swipe the next one still counts as a retry.
    private let retryWindow: TimeInterval = 30
    /// How long after a swipe a retry or an edit still counts as correcting it.
    private let correctionWindow: TimeInterval = 60
    /// Language id recorded in swipe samples.
    public var languageID = ""
    /// A letter tapped right after a swiped word starts a new word: the space
    /// a following swipe would add is inserted first ("сегодня" + н е → "сегодня не").
    public var spaceBeforeTapAfterSwipe = true

    private let output: TextOutput
    /// Word list for tap completions; replaced when the language changes.
    public var lexicon: Lexicon {
        didSet { commitPending(); retry = nil; clearSuggestions(); onChange?() }
    }

    private struct PendingSwipe {
        var points: [Pt]
        var times: [TimeInterval]?
        var candidates: [SwipeCandidate]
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
            retry = nil
            finishCorrection()
            output.insertText(" ")
            clearSuggestions()
            updateAutoShift()
        case .enter:
            commitPending()
            retry = nil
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
            noteRetry(p)
            if adaptiveLearning, var c = correction, c.typed.isEmpty, Date().timeIntervalSince(c.date) < correctionWindow {
                c.failed = Array((c.failed + [p.points]).suffix(5))
                c.date = Date()
                correction = c
            } else {
                correction = Correction(failed: [p.points])
            }
            clearSuggestions()
        } else {
            commitPending()
            retry = nil
            output.deleteBackward()
            if var c = correction {
                if c.typed.isEmpty { correction = nil } else { c.typed.removeLast(); correction = c }
            }
            updateCompletions()
        }
        updateAutoShift()
    }

    // MARK: Swipes

    public func swipe(points: [Pt], times: [TimeInterval]? = nil, candidates: [SwipeCandidate]) {
        commitPending()
        finishEdit()
        // Swiping again right after deleting a swipe is a retry; anything typed in between ends it.
        if !adaptiveLearning || correction?.typed.isEmpty != true { correction = nil }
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

        pending = PendingSwipe(points: points, times: times, candidates: Array(candidates.prefix(8)),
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
            output.insertText(apply(casing, word))
            if var c = correction { c.typed = word.lowercased(); correction = c }
            finishCorrection()
            output.insertText(" ")
            clearSuggestions()
            updateAutoShift()
        }
        onChange?()
    }

    /// Types a letter, applying shift (also used for long-press alternates like "ё").
    public func typeLetter(_ c: Character) {
        if spaceBeforeTapAfterSwipe, let p = pending, context.hasSuffix(p.inserted) { output.insertText(" ") }
        commitPending()
        retry = nil
        if correction != nil { correction?.typed += String(c).lowercased() }
        output.insertText(shift == .off ? String(c) : String(c).uppercased())
        if shift == .once { shift = .off }
        updateCompletions()
        onChange?()
    }

    /// Inserts a character as typed (also used for long-press alternates like "—", "«").
    public func insertSymbol(_ c: Character) {
        commitPending()
        retry = nil
        finishCorrection()
        output.insertText(String(c))
        clearSuggestions()
        updateAutoShift()
        onChange?()
    }

    /// Replaces the character just typed, keeping its case: a quick second
    /// tap turns "е" into "ё", "ь" into "ъ", "-" into "—".
    public func replaceLastTyped(with c: Character) {
        guard let last = context.last else { return }
        output.deleteBackward()
        if var r = correction, !r.typed.isEmpty { r.typed.removeLast(); correction = r }
        output.insertText(last.isUppercase ? String(c).uppercased() : String(c))
        if c.isLetter {
            if correction != nil { correction?.typed += String(c).lowercased() }
            updateCompletions()
        } else {
            clearSuggestions()
            updateAutoShift()
        }
        onChange?()
    }

    private func finishCorrection() {
        finishEdit()
        if let c = correction, c.typed.count >= 2, let last = c.failed.last {
            // Earlier deleted swipes count only if shaped like the last one (not a change of mind).
            for f in c.failed where f == last || PersonalSwipes.similar(f, last) { onSwipeCorrected?(f, c.typed) }
        }
        correction = nil
    }

    /// The word before the cursor completes: if it replaces a recently kept
    /// swipe in place and shares its beginning, that swipe meant this word.
    /// Keeps watching while the word is still unchanged.
    private func finishEdit() {
        guard let w = editWatch else { return }
        let ctx = context
        let word = currentPartialWord()
        let before = ctx.dropLast(word.count)
        guard Date().timeIntervalSince(w.date) < correctionWindow, w.whole ? before == w.anchor : before.hasSuffix(w.anchor),
              word.count >= 2 else {
            editWatch = nil
            return
        }
        let lower = word.lowercased()
        guard lower != w.word else { return }
        editWatch = nil
        let shared = zip(lower, w.word).prefix { $0 == $1 }.count
        if shared >= 2, shared * 2 >= w.word.count { onSwipeCorrected?(w.points, lower) }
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
        retry = nil
        output.adjustTextPosition(byCharacterOffset: offset)
        clearSuggestions()
        updateAutoShift()
        onChange?()
    }

    /// Inserts a ready phrase (e.g. from voice input), separated from the
    /// preceding word by a space.
    public func insertPhrase(_ text: String) {
        commitPending()
        retry = nil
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
        retry = nil
        let kept = context.hasSuffix(p.inserted)
        report(p, kept ? .kept : .edited)
        guard adaptiveLearning, kept else { return }
        let word = p.spaced ? String(p.inserted.dropFirst()) : p.inserted
        let before = context.dropLast(word.count)
        editWatch = EditWatch(points: p.points, word: word.lowercased(),
                              anchor: String(before.suffix(40)), whole: before.count <= 40)
    }

    private func report(_ p: PendingSwipe, _ outcome: SwipeSample.Outcome) {
        let word = (p.spaced ? String(p.inserted.dropFirst()) : p.inserted).lowercased()
        onSwipeCommitted?(SwipeSample(points: p.points, times: p.times, word: word, candidates: p.candidates.map(\.word), outcome: outcome,
                                      chosen: p.chosen, language: languageID, context: p.context, date: p.date))
        guard outcome != .deleted else { return }
        if outcome == .kept { p.chosen > 0 ? onSwipeCorrected?(p.points, word) : onSwipeConfirmed?(p.points, word) }
        // A kept retry names what the deleted swipes before it meant.
        if let c = correction, c.typed.isEmpty, outcome == .kept {
            for f in c.failed where PersonalSwipes.similar(f, p.points) { onSwipeCorrected?(f, word) }
        }
        correction = nil
    }

    // MARK: Retries

    /// Earlier attempts at the word about to be swiped, if the last thing the
    /// user did was delete a swipe. Read it before decoding the next swipe.
    public var retryEvidence: RetryEvidence? {
        guard let r = retry, Date().timeIntervalSince(r.date) < retryWindow else { return nil }
        return r.evidence
    }

    private func noteRetry(_ p: PendingSwipe) {
        var e = retryEvidence ?? RetryEvidence()
        e.attempts = Array((e.attempts + [p.points]).suffix(3))
        e.rejected.insert(word(of: p).lowercased())
        // A picked suggestion was deleted too: the first one was already passed over.
        if p.chosen > 0, let first = p.candidates.first { e.rejected.insert(first.word.lowercased()) }
        e.candidates = Array((p.candidates + e.candidates).prefix(16))
        retry = (e, Date())
    }

    // MARK: Helpers

    private func word(of p: PendingSwipe) -> String { p.spaced ? String(p.inserted.dropFirst()) : p.inserted }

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
