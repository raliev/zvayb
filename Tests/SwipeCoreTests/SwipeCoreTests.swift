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
        XCTAssertEqual(l.keyIndex(for: "ъ"), l.keyIndex(for: "ь"))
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

    func testDeletedSwipeBecomesRetryEvidence() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        engine.swipe(points: path("пока"), candidates: [cand("пока"), cand("привет")])
        engine.selectSuggestion(at: 1)
        XCTAssertNil(engine.retryEvidence)
        engine.tap(key(.backspace))
        let e = engine.retryEvidence
        XCTAssertEqual(e?.attempts.count, 1)
        XCTAssertEqual(e?.rejected, ["пока", "привет"])
        engine.swipe(points: path("пока"), candidates: [cand("как")])
        engine.tap(key(.backspace))
        XCTAssertEqual(engine.retryEvidence?.attempts.count, 2)
        XCTAssertEqual(engine.retryEvidence?.rejected, ["пока", "привет", "как"])
        // Typing anything else ends the retry; so does keeping a swipe.
        engine.tap(key(.letter("п")))
        XCTAssertNil(engine.retryEvidence)
        engine.tap(space)
        engine.swipe(points: path("пока"), candidates: [cand("пока")])
        engine.tap(key(.backspace))
        engine.swipe(points: path("пока"), candidates: [cand("дела")])
        engine.tap(space)
        XCTAssertNil(engine.retryEvidence)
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
        XCTAssertEqual(Self.decoder.decode(path("сложносочиненное"), limit: 3).first?.word, "сложносочинённое")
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

    func testSharedKeySpellings() {
        // ё is swiped through е and ъ through ь; the proper spelling is offered once.
        for (swiped, word) in [("елка", "ёлка"), ("еще", "ещё"), ("сьедать", "съедать"), ("подьезд", "подъезд")] {
            let res = Self.decoder.decode(path(swiped), limit: 5).map(\.word)
            XCTAssertEqual(res.first, word)
            XCTAssertFalse(res.contains(swiped))
        }
        // A plain spelling that is a word of its own stays next to its twin.
        let res = Self.decoder.decode(path("все"), limit: 5).map(\.word)
        XCTAssertTrue(res.contains("все") && res.contains("всё"))
        XCTAssertEqual(Self.decoder.model.preferredSpelling("небо"), "небо")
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

final class RetryAndTempoTests: XCTestCase {
    static var decoder: BeamDecoder { BeamDecoderTests.decoder }

    func path(_ word: String) -> [Pt] {
        let l = KeyboardLayout.russian
        return word.compactMap { l.keyIndex(for: $0) }.map { l.keys[$0].center }
    }

    func testRetryDropsRejectedWordAndPrefersWordFittingBoth() {
        let d = Self.decoder
        let pts = path("привет")
        let alone = d.decode(pts, limit: 8)
        XCTAssertEqual(alone.first?.word, "привет")
        let retry = RetryEvidence(attempts: [pts], rejected: ["привет"], candidates: alone)
        let fused = RetryFusion.apply(alone, points: pts, retry: retry, beam: d)
        XCTAssertNotEqual(fused.first?.word, "привет")
        XCTAssertEqual(fused.last?.word, "привет")   // still reachable

        // A swipe of another shape is not a retry: nothing changes.
        let other = d.decode(path("дела"), limit: 8)
        XCTAssertEqual(RetryFusion.apply(other, points: path("дела"), retry: retry, beam: d).map(\.word), other.map(\.word))
    }

    func testRetryAddsWordsOnlyEarlierAttemptsFound() {
        let d = Self.decoder
        let extra = SwipeCandidate(word: "превет", score: -30, distance: 1, logFreq: -29, isKnown: false)
        let current = d.decode(path("привет"), limit: 4)
        let retry = RetryEvidence(attempts: [path("привет")], rejected: [], candidates: [extra])
        XCTAssertTrue(RetryFusion.apply(current, points: path("привет"), retry: retry, beam: d).contains { $0.word == "превет" })
    }

    func testBatchGeometryMatchesSingle() {
        let d = Self.decoder, pts = path("привет")
        let words = ["привет", "пока", "прилет"]
        let batch = d.geometry(pts, words: words)
        for (w, g) in zip(words, batch) { XCTAssertEqual(g, d.geometry(pts, word: w)) }
    }

    func testTempoRatioMapsToLiteralness() {
        let tempo = SwipeTempo()
        XCTAssertEqual(tempo.adjustment(ratio: 1), .neutral)
        let slow = tempo.adjustment(ratio: 0.4), fast = tempo.adjustment(ratio: 2.5)
        XCTAssertEqual(slow.literalness, 1)
        XCTAssertEqual(fast.literalness, -1)
        XCTAssertLessThan(slow.oovPenalty, 1)
        XCTAssertLessThan(slow.language, 1)
        XCTAssertGreaterThan(fast.oovPenalty, 1)
        XCTAssertGreaterThan(fast.language, 1)
        let mid = tempo.adjustment(ratio: 0.65)
        XCTAssertTrue(mid.literalness > 0 && mid.literalness < 1)
    }

    func testTempoMeasuresSpeedAndLearnsTypical() {
        let pts = path("привет")
        let len = Polyline.length(pts)
        // Resting on the first key for a second doesn't make the swipe slow.
        let times: [TimeInterval] = [0] + (0..<pts.count).map { 1 + Double($0) * 0.1 }
        let v = SwipeTempo.speed(points: [pts[0]] + pts, times: times)
        XCTAssertEqual(v ?? 0, len / Float(0.1 * Double(pts.count - 1)), accuracy: 0.5)

        let tempo = SwipeTempo()
        let before = tempo.typical
        let slowTimes = (0..<pts.count).map { Double($0) * 1.0 }
        XCTAssertGreaterThan(tempo.adjustment(points: pts, times: slowTimes).literalness, 0)
        XCTAssertLessThan(tempo.typical, before)
        XCTAssertEqual(tempo.adjustment(points: [pts[0], pts[1]], times: [0, 5]), .neutral)   // too short to judge
    }

    func testSlowSwipeFavorsMadeUpSpelling() {
        // "шерементьев" isn't in the dictionary; "шереметьев" is.
        let d = BeamDecoder(model: Self.decoder.model)
        let pts = path("шерементьев")
        func gap(_ ratio: Float) -> Float? {
            DecoderTuning().apply(to: d, tempo: SwipeTempo().adjustment(ratio: ratio))
            let res = d.decode(pts, limit: 8)
            guard let top = res.first, let free = res.first(where: { $0.word == "шерементьев" }) else { return nil }
            return top.score - free.score
        }
        let normal = gap(1), slow = gap(0.3), fast = gap(2.5)
        XCTAssertNotNil(slow)
        XCTAssertLessThan(slow!, normal ?? .infinity)
        if let fast, let normal { XCTAssertGreaterThan(fast, normal) }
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
