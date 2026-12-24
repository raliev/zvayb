import XCTest
@testable import SwipeCore
@testable import SwipeKeyboardUI

final class CursorBuffer: TextOutput {
    var text = ""
    var cursor = 0
    var documentContextBeforeInput: String? { String(text.prefix(cursor)) }
    func insertText(_ s: String) {
        text.insert(contentsOf: s, at: text.index(text.startIndex, offsetBy: cursor)); cursor += s.count
    }
    func deleteBackward() {
        guard cursor > 0 else { return }
        text.remove(at: text.index(text.startIndex, offsetBy: cursor - 1)); cursor -= 1
    }
    func adjustTextPosition(byCharacterOffset o: Int) { cursor = max(0, min(text.count, cursor + o)) }
}

final class TouchTests: XCTestCase {
    static let packs = [try! LanguagePack.bundled(.russian)]
    var buf: CursorBuffer!
    var model: KeyboardModel!

    override func setUp() {
        buf = CursorBuffer()
        model = KeyboardModel(output: buf, packs: Self.packs)
        model.engine.setShift(.off)
    }

    func center(_ label: String) -> Pt {
        model.layout.keys.first { $0.label == label }!.center
    }
    func key(_ match: (KeyKind) -> Bool) -> Pt { model.layout.keys.first { match($0.kind) }!.center }

    func testRolloverTypingCommitsEveryLetter() {
        // а down, л down (а still held), а up, ф down, л up, ф up ...
        let word = "алфавит"
        var down: [Int: Pt] = [:]
        for (i, c) in word.enumerated() {
            let p = center(String(c))
            model.touchBegan(id: i, at: p)
            down[i] = p
            if i >= 1, let prev = down.removeValue(forKey: i - 1) { model.touchEnded(id: i - 1, at: prev) }
        }
        for (i, p) in down { model.touchEnded(id: i, at: p) }
        XCTAssertEqual(buf.text, word)
    }

    func testMicroSlideIsATap() {
        let p = center("т")
        model.touchBegan(id: 1, at: p)
        model.touchMoved(id: 1, to: Pt(p.x + 0.3, p.y + 0.2))
        model.touchMoved(id: 1, to: Pt(p.x + 0.55, p.y + 0.3))
        model.touchEnded(id: 1, at: Pt(p.x + 0.6, p.y + 0.3))
        XCTAssertEqual(buf.text, "т")
    }

    func testShiftHeldWithLetter() {
        let shift = key { $0 == .shift }
        model.touchBegan(id: 1, at: shift)
        model.touchBegan(id: 2, at: center("д")); model.touchEnded(id: 2, at: center("д"))
        model.touchBegan(id: 3, at: center("а")); model.touchEnded(id: 3, at: center("а"))
        model.touchEnded(id: 1, at: shift)
        model.touchBegan(id: 4, at: center("р")); model.touchEnded(id: 4, at: center("р"))
        XCTAssertEqual(buf.text, "ДАр")
    }

    func testSpaceDragMovesCursor() {
        buf.insertText("привет мир")
        let space = key { if case .space = $0 { return true }; return false }
        model.touchBegan(id: 1, at: space)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))   // hold first
        model.touchMoved(id: 1, to: Pt(space.x - 0.5, space.y))    // enters cursor mode here
        model.touchMoved(id: 1, to: Pt(space.x - 1.9, space.y))    // 1.4 more = 3 steps
        model.touchEnded(id: 1, at: Pt(space.x - 1.9, space.y))
        XCTAssertEqual(buf.cursor, "привет мир".count - 3)
        XCTAssertEqual(buf.text, "привет мир")   // no space inserted
    }

    func testSloppySpaceTapInsertsSpace() {
        buf.insertText("привет")
        let space = key { if case .space = $0 { return true }; return false }
        model.touchBegan(id: 1, at: space)
        model.touchMoved(id: 1, to: Pt(space.x + 0.5, space.y))
        model.touchMoved(id: 1, to: Pt(space.x + 0.9, space.y + 0.1))
        model.touchEnded(id: 1, at: Pt(space.x + 0.9, space.y + 0.1))
        XCTAssertEqual(buf.text, "привет ")
        XCTAssertEqual(buf.cursor, buf.text.count)
    }

    func testLongPressAlternates() {
        model.tap(model.layout.keys.first { if case .page(.numbers, _) = $0.kind { return true }; return false }!)
        for (label, expected) in [("-", "—"), ("\"", "«")] {
            let p = center(label)
            model.touchBegan(id: 9, at: p)
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            model.touchEnded(id: 9, at: p)
            XCTAssertEqual(String(buf.text.last!), expected)
        }
        // After a word, the quote closes.
        buf.insertText("слово")
        let q = center("\"")
        model.touchBegan(id: 9, at: q)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        model.touchEnded(id: 9, at: q)
        XCTAssertEqual(buf.text.last, "»")
    }

    func testLongPressYo() {
        let e = center("е")
        model.touchBegan(id: 1, at: e)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        model.touchEnded(id: 1, at: e)
        model.touchBegan(id: 2, at: e); model.touchEnded(id: 2, at: e)   // a quick tap stays е
        model.engine.setShift(.once)
        model.touchBegan(id: 3, at: e)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        model.touchEnded(id: 3, at: e)
        XCTAssertEqual(buf.text, "ёеЁ")
    }

    func testDoubleTapAlternatesExceptYo() {
        // "сильнее": two quick taps on е stay "ее"; ь still turns into ъ.
        for label in ["е", "е", "ь", "ь"] {
            let p = center(label)
            model.touchBegan(id: 1, at: p); model.touchEnded(id: 1, at: p)
        }
        XCTAssertEqual(buf.text, "ееъ")
    }

    func testRealSwipeStillDecodes() {
        let pts = "привет".map { center(String($0)) }
        model.touchBegan(id: 1, at: pts[0])
        for p in pts.dropFirst() { model.touchMoved(id: 1, to: p) }
        model.touchEnded(id: 1, at: pts.last!)
        let done = expectation(description: "decoded")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { DispatchQueue.main.async { done.fulfill() } }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(buf.text.lowercased(), "привет")
    }
}
