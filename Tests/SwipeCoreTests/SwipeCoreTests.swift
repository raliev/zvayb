import XCTest
@testable import SwipeCore

final class Buffer: TextOutput {
    var text = ""
    var documentContextBeforeInput: String? { text }
    func insertText(_ s: String) { text += s }
    func deleteBackward() { if !text.isEmpty { text.removeLast() } }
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
    }

    func testSuggestionReplacesSwipedWordAndLogsChoice() {
        let buf = Buffer()
        let engine = InputEngine(output: buf, lexicon: Self.lexicon)
        var logged: [String] = []
        engine.onSwipeCommitted = { logged.append($0.word) }
        engine.swipe(points: path("при"), candidates: [
            SwipeCandidate(word: "при", score: 0, distance: 0, logFreq: 0),
            SwipeCandidate(word: "привет", score: -1, distance: 0, logFreq: 0),
        ])
        engine.selectSuggestion(at: 1)
        XCTAssertEqual(buf.text, "Привет")
        engine.tap(KeyboardLayout.russian.keys.first { if case .space = $0.kind { return true }; return false }!)
        XCTAssertEqual(logged, ["привет"])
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
