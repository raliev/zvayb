import XCTest
@testable import SwipeCore

final class Buffer: TextOutput {
    var text = ""
    var documentContextBeforeInput: String? { text }
    func insertText(_ s: String) { text += s }
    func deleteBackward() { if !text.isEmpty { text.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}

final class SwipeCoreTests: XCTestCase {
    static let lexicon = Lexicon(words: [("привет", 100), ("пока", 80), ("как", 90), ("дела", 70), ("при", 60)],
                                 layout: .russian)

    func path(_ word: String) -> [Pt] {
        let l = KeyboardLayout.russian
        return word.compactMap { l.keyIndex(for: $0) }.map { l.keys[$0].center }
    }

    func testResampleKeepsEndpoints() {
        let r = Polyline.resample([Pt(0, 0), Pt(3, 0), Pt(3, 4)], count: 8)
        XCTAssertEqual(r.count, 8)
        XCTAssertEqual(r.first, Pt(0, 0))
        XCTAssertEqual(r.last!.x, 3, accuracy: 1e-4)
        XCTAssertEqual(r.last!.y, 4, accuracy: 1e-4)
    }

    func testAliasesShareKeys() {
        let l = KeyboardLayout.russian
        XCTAssertEqual(l.keyIndex(for: "ё"), l.keyIndex(for: "е"))
        XCTAssertEqual(l.keyIndex(for: "ъ"), l.keyIndex(for: "х"))
    }

    func testPhraseDecoderSplitsOneSwipeIntoWords() throws {
        let d = PhraseDecoder(model: try MorphModel.bundledRussian(), layout: .russian, bigram: BigramModel.bundled(.russian))
        XCTAssertEqual(d.decode(path("можетнабратьнапример")).first?.text, "может набрать например")
        XCTAssertEqual(PhraseDecoder.previousWord(in: "Привет, как "), "как")
        XCTAssertNil(PhraseDecoder.previousWord(in: "Привет. "))
    }

    func testDecodesExactPath() {
        let d = GeometricDecoder(lexicon: Self.lexicon)
        XCTAssertEqual(d.decode(path("привет"), limit: 3).first?.word, "привет")
        XCTAssertEqual(d.decode(path("дела"), limit: 3).first?.word, "дела")
    }

    func testSwipeSpacingCapitalizationAndBackspace() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        let d = GeometricDecoder(lexicon: Self.lexicon)
        let swipe = { (w: String) in let p = self.path(w); engine.swipe(points: p, candidates: d.decode(p, limit: 3)) }

        swipe("привет")
        XCTAssertEqual(buf.text, "Привет")
        swipe("как")
        XCTAssertEqual(buf.text, "Привет как")
        engine.tap(KeyboardLayout.russian.keys.first { $0.kind == .backspace }!)
        XCTAssertEqual(buf.text, "Привет")
        engine.tap(KeyboardLayout.russian.keys.first { $0.kind == .symbol(".") }!)
        swipe("пока")
        XCTAssertEqual(buf.text, "Привет. Пока")
        engine.tap(KeyboardLayout.numbers(for: .russian).keys.first { $0.kind == .symbol("-") }!)
        swipe("как")
        XCTAssertEqual(buf.text, "Привет. Пока-как")
        engine.typeLetter("н")
        engine.typeLetter("е")
        XCTAssertEqual(buf.text, "Привет. Пока-как не")
        engine.spaceBeforeTapAfterSwipe = false
        swipe("дела")
        engine.typeLetter("х")
        XCTAssertEqual(buf.text, "Привет. Пока-как не делах")
    }

    func testSuggestionReplacesSwipedWordAndLogsChoice() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        var logged: [String] = []
        var samples: [SwipeSample] = []
        engine.onSwipeCommitted = { logged.append($0.word); samples.append($0) }
        engine.swipe(points: path("при"), candidates: [
            SwipeCandidate(word: "при", score: 0, distance: 0, logFreq: 0),
            SwipeCandidate(word: "привет", score: -1, distance: 0, logFreq: 0),
        ])
        engine.selectSuggestion(at: 1)
        XCTAssertEqual(buf.text, "Привет")
        engine.tap(KeyboardLayout.russian.keys.first { if case .space = $0.kind { return true }; return false }!)
        XCTAssertEqual(logged, ["привет"])
        XCTAssertEqual(samples.first?.outcome, .kept)
        XCTAssertEqual(samples.first?.chosen, 1)
    }

    func testBackspaceLogsDeletedSwipe() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        engine.languageID = "ru"
        var samples: [SwipeSample] = []
        engine.onSwipeCommitted = { samples.append($0) }
        engine.swipe(points: path("как"), candidates: [SwipeCandidate(word: "как", score: 0, distance: 0, logFreq: 0)])
        engine.tap(KeyboardLayout.russian.keys.first { $0.kind == .backspace }!)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.outcome, .deleted)
        XCTAssertEqual(samples.first?.language, "ru")
        let line = try! SwipeSample.encoder.encode(samples[0])
        XCTAssertEqual(try SwipeSample.decoder.decode(SwipeSample.self, from: line).word, "как")
    }

    func testTuningKeepsDefaultsForMissingFields() throws {
        let t = try JSONDecoder().decode(DecoderTuning.self, from: Data(#"{"passRadius":1.5}"#.utf8))
        XCTAssertEqual(t.passRadius, 1.5)
        XCTAssertEqual(t.leadMargin, DecoderTuning.defaults.leadMargin)
        XCTAssertEqual(t.contextPrior, DecoderTuning.defaults.contextPrior)
    }

    private func key(_ kind: KeyKind) -> Key { KeyboardLayout.russian.keys.first { $0.kind == kind }! }
    private var space: Key { KeyboardLayout.russian.keys.first { if case .space = $0.kind { return true }; return false }! }
    private func cand(_ w: String) -> SwipeCandidate { SwipeCandidate(word: w, score: 0, distance: 0, logFreq: 0) }
    /// The word's ideal path, wobbled sideways (a sloppy swipe of it).
    private func sloppy(_ word: String, _ amp: Float) -> [Pt] {
        Polyline.resample(path(word), count: 32).enumerated().map { i, p in Pt(p.x, p.y + amp * sin(Float(i) / 2)) }
    }

    func testRetriedSwipesTeachTheKeptWord() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        var learned: [(Int, String)] = []
        let tries = [sloppy("привет", 0.5), sloppy("привет", 0.4), sloppy("привет", 0.1)]
        engine.onSwipeCorrected = { pts, w in learned.append((tries.firstIndex(of: pts) ?? -1, w)) }
        engine.swipe(points: tries[0], candidates: [cand("пока")])
        engine.tap(key(.backspace))
        engine.swipe(points: tries[1], candidates: [cand("при")])
        engine.tap(key(.backspace))
        engine.swipe(points: tries[2], candidates: [cand("привет")])
        engine.tap(space)
        XCTAssertEqual(learned.map(\.0), [0, 1])
        XCTAssertEqual(Set(learned.map(\.1)), ["привет"])

        // A different word after a deletion is a change of mind, not a retry.
        learned = []
        engine.swipe(points: path("пока"), candidates: [cand("пока")])
        engine.tap(key(.backspace))
        engine.swipe(points: path("как"), candidates: [cand("как")])
        engine.tap(space)
        XCTAssertTrue(learned.isEmpty)

        // Switched off: retries teach nothing.
        engine.adaptiveLearning = false
        engine.swipe(points: tries[0], candidates: [cand("пока")])
        engine.tap(key(.backspace))
        engine.swipe(points: tries[2], candidates: [cand("привет")])
        engine.tap(space)
        XCTAssertTrue(learned.isEmpty)
    }

    func testFixedEndingTeachesTheFixedWord() {
        let buf = Buffer()
        buf.text = "Я "
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        var learned: [String] = []
        engine.onSwipeCorrected = { _, w in learned.append(w) }
        engine.swipe(points: path("дела"), candidates: [cand("дела")])
        engine.tap(space)
        engine.tap(key(.backspace))
        engine.tap(key(.backspace))
        engine.typeLetter("о")
        engine.tap(space)
        XCTAssertEqual(buf.text, "Я дело ")
        XCTAssertEqual(learned, ["дело"])

        // The next word sharing a beginning is not an edit of this one.
        learned = []
        engine.swipe(points: path("при"), candidates: [cand("при")])
        engine.tap(space)
        for c in "привет" { engine.typeLetter(c) }
        engine.tap(space)
        XCTAssertTrue(learned.isEmpty)
    }

    func testPersonalSwipesUnlearnAndRelearn() {
        let store = PersonalSwipes(url: nil)
        let swipe = sloppy("привет", 0.3)
        store.learn(word: "привет", points: swipe)
        store.learn(word: "привет", points: sloppy("привет", 0.35))
        XCTAssertEqual(store.count, 1, "a close swipe of the same word merges")
        let full = store.matches(swipe)["привет"]!
        store.learn(word: "пока", points: swipe)
        let weak = store.matches(swipe)["привет"]!
        XCTAssertLessThan(weak, full, "another word chosen for the swipe weakens the old one")
        store.confirm(word: "привет", points: swipe)
        XCTAssertGreaterThan(store.matches(swipe)["привет"]!, weak, "keeping it again restores trust")
        for _ in 0..<4 { store.learn(word: "пока", points: swipe) }
        XCTAssertNil(store.matches(swipe)["привет"], "rejected repeatedly, it is forgotten")
        XCTAssertNotNil(store.matches(swipe)["пока"])
    }

    func testCompletions() {
        XCTAssertEqual(Self.lexicon.completions(prefix: "пр", limit: 3), ["привет", "при"])
    }
}

final class BeamDecoderTests: XCTestCase {
    static let decoder = try! BeamDecoder(model: MorphModel.bundledRussian())

    func path(_ word: String) -> [Pt] {
        let l = KeyboardLayout.russian
        return word.compactMap { l.keyIndex(for: $0) }.map { l.keys[$0].center }
    }

    func testDawgMembership() throws {
        let m = try MorphModel.bundledRussian()
        XCTAssertTrue(m.contains("сложносочинённое"))
        XCTAssertTrue(m.contains("сложносочиненное"))
        XCTAssertFalse(m.contains("сложносочинённоеее"))
        XCTAssertNotNil(m.wordCost("привет"))
    }

    func testRareDictionaryWord() {
        XCTAssertEqual(Self.decoder.decode(path("сложносочиненное"), limit: 3).first?.word, "сложносочиненное")
    }

    func testCommonWord() {
        XCTAssertEqual(Self.decoder.decode(path("привет"), limit: 3).first?.word, "привет")
    }

    func testHyphenatedWord() {
        for w in ["почему-то", "все-таки", "кто-нибудь", "по-моему"] {
            let res = Self.decoder.decode(path(w), limit: 3).map(\.word)
            XCTAssertEqual(res.first, w)
            XCTAssertFalse(res.contains(w.replacingOccurrences(of: "-", with: "")))
        }
    }

    func testSpellsWithoutDictionary() {
        var p = BeamDecoder.Params()
        p.useDictionary = false
        let d = BeamDecoder(model: Self.decoder.model, params: p)
        let res = d.decode(path("переподготовка"), limit: 3)
        XCTAssertEqual(res.first?.word, "переподготовка")
        XCTAssertEqual(res.first?.isKnown, false)
    }
}

final class EnglishTests: XCTestCase {
    static let decoder = try! BeamDecoder(model: MorphModel.bundled(.english), layout: .english)

    func path(_ word: String) -> [Pt] {
        let l = KeyboardLayout.english
        return word.compactMap { l.keyIndex(for: $0) }.map { l.keys[$0].center }
    }

    func testCommonWords() {
        XCTAssertEqual(Self.decoder.decode(path("hello"), limit: 3).first?.word, "hello")
        XCTAssertEqual(Self.decoder.decode(path("keyboard"), limit: 3).first?.word, "keyboard")
    }

    func testContraction() {
        XCTAssertEqual(Self.decoder.decode(path("dont"), limit: 3).first?.word, "don't")
        XCTAssertTrue(Self.decoder.decode(path("im"), limit: 3).map(\.word).contains("I'm"))
    }

    func testAllLayoutsShareProportions() {
        for l in [KeyboardLayout.russian, .english, .numbers(for: .russian), .symbols(for: .english)] {
            XCTAssertEqual(l.width, 11, accuracy: 1e-4)
            XCTAssertEqual(l.height, 6, accuracy: 1e-4)
        }
    }
}

final class GeometryAlignmentTests: XCTestCase {
    func testAlignmentMatchesDecoderGeometry() throws {
        let d = try BeamDecoder(model: MorphModel.bundledRussian())
        let l = KeyboardLayout.russian
        // A slightly wobbly trace so costs are non-zero.
        var pts: [Pt] = []
        for (i, c) in "привет".enumerated() {
            let p = l.keys[l.keyIndex(for: c)!].center
            pts.append(Pt(p.x + (i % 2 == 0 ? 0.15 : -0.1), p.y + 0.1))
        }
        for c in d.decode(pts, limit: 5) where c.isKnown {
            let g = try XCTUnwrap(d.geometry(pts, word: c.word))
            // The beam may prune, so its geometry is never better than the exact alignment.
            XCTAssertLessThanOrEqual(g, c.distance + 1e-3, c.word)
        }
        XCTAssertEqual(d.geometry(pts, word: "привет")!, d.decode(pts, limit: 1)[0].distance, accuracy: 1e-3)
        XCTAssertNil(d.geometry(pts, word: "ъ"))
    }
}

final class CTCTests: XCTestCase {
    /// Emissions that spell `word` frame by frame (each letter twice, blanks between).
    func emissions(_ word: String, model: MorphModel) -> CTCEmissions {
        let K = model.alphabet.count + 1
        var frames: [[Float]] = []
        func frame(_ k: Int) -> [Float] { (0..<K).map { $0 == k ? logf(0.9) : logf(0.1 / Float(K - 1)) } }
        for c in word { let k = model.code(c)!; frames += [frame(k), frame(k), frame(K - 1)] }
        return CTCEmissions(frames: frames.count, outputs: K, logProbs: frames.flatMap { $0 })
    }

    func testForwardPrefersSpelledWord() throws {
        let m = try MorphModel.bundledRussian()
        let e = emissions("класс", model: m)
        let good = CTC.logProb(e, codes: "класс".map { m.code($0)! })
        let bad = CTC.logProb(e, codes: "клас".map { m.code($0)! })
        XCTAssertGreaterThan(good, bad)
    }

    func testDictionarySearchFindsWord() throws {
        let m = try MorphModel.bundledRussian()
        let hits = CTC.search(emissions("привет", model: m), model: m)
        XCTAssertEqual(hits.first.map { String($0.codes.map { m.alphabet[$0] }) }, "привет")
    }
}
