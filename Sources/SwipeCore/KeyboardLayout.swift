import Foundation

public enum KeyboardPage: Sendable, Equatable { case letters, numbers, symbols }

public enum KeyKind: Equatable, Sendable {
    /// Swipeable letter.
    case letter(Character)
    /// Inserted as is: digits, punctuation, symbols.
    case symbol(Character)
    case shift
    case backspace
    case space(String)
    case enter
    /// Switches to another page of the same language ("123", "#+=", "АБВ").
    case page(KeyboardPage, String)
    /// Switches to the next language; the label names it ("EN").
    case nextLanguage(String)
}

public struct Key: Identifiable, Equatable, Sendable {
    public let id: Int
    public let kind: KeyKind
    /// Hit area in layout units, including the visual gap around the key.
    public let frame: Rect
    public var center: Pt { frame.center }

    public var label: String {
        switch kind {
        case .letter(let c), .symbol(let c): return String(c)
        case .shift: return "⇧"
        case .backspace: return "⌫"
        case .space(let s), .page(_, let s), .nextLanguage(let s): return s
        case .enter: return "⏎"
        }
    }

    public var isLetter: Bool { if case .letter = kind { return true }; return false }
}

/// Key geometry shared by the decoder and the UI. Coordinates are in units of
/// a Russian letter key's width; every layout is 11 units wide so the keyboard
/// keeps its height when switching pages or languages, and the view scales
/// uniformly, so distances mean the same on a 390pt iPhone and a Mac window.
public struct KeyboardLayout: Sendable {
    public let keys: [Key]
    public let width: Float
    public let height: Float
    /// Letter that a dictionary character is swiped through (ё -> е, ъ -> ь).
    private let letterKey: [Character: Int]

    public init(rows: [[(KeyKind, Float)]], rowHeight: Float, aliases: [Character: Character] = [:]) {
        var keys: [Key] = []
        var width: Float = 0
        for row in rows { width = max(width, row.reduce(0) { $0 + $1.1 }) }
        for (r, row) in rows.enumerated() {
            let rowWidth = row.reduce(0) { $0 + $1.1 }
            var x = (width - rowWidth) / 2
            for (kind, w) in row {
                keys.append(Key(id: keys.count, kind: kind,
                                frame: Rect(x: x, y: Float(r) * rowHeight, w: w, h: rowHeight)))
                x += w
            }
        }
        var map: [Character: Int] = [:]
        for k in keys { if case .letter(let c) = k.kind { map[c] = k.id } }
        for (alias, target) in aliases { map[alias] = map[target] }

        self.keys = keys
        self.width = width
        self.height = Float(rows.count) * rowHeight
        self.letterKey = map
    }

    /// Key whose centre the swipe should pass for this character, if any.
    public func keyIndex(for c: Character) -> Int? { letterKey[c] }

    /// Keys a swipe of `word` passes through, consecutive repeats collapsed
    /// ("класс" -> к л а с). The hyphen and apostrophe are not swiped
    /// ("почему-то", "don't") and are skipped; nil if another character has no key.
    public func swipeKeys(_ word: String) -> [Int]? {
        var keys: [Int] = []
        for c in word.lowercased() where c != "-" && c != "'" {
            guard let k = letterKey[c] else { return nil }
            if keys.last != k { keys.append(k) }
        }
        return keys
    }

    public func key(at p: Pt) -> Key? {
        if let k = keys.first(where: { $0.frame.contains(p) }) { return k }
        // Edges and gaps snap to the nearest key.
        return keys.min { $0.center.dist2(p) < $1.center.dist2(p) }
    }

    public var letterKeys: [Key] { keys.filter(\.isLetter) }

    // MARK: Layouts

    /// Row pitch 1.5 key widths matches iPhone portrait (≈35pt keys, ≈54pt rows).
    static let rowHeight: Float = 1.5

    private static func letters(_ s: String, width: Float) -> [(KeyKind, Float)] { s.map { (.letter($0), width) } }
    private static func symbols(_ s: String, width: Float) -> [(KeyKind, Float)] { s.map { (.symbol($0), width) } }

    private static func letterBottomRow(next: String, space: String) -> [(KeyKind, Float)] {
        [(.page(.numbers, "123"), 1.5), (.nextLanguage(next), 1.25), (.symbol(","), 1),
         (.space(space), 4.25), (.symbol("."), 1), (.enter, 2)]
    }

    private static func symbolBottomRow(letters: String, next: String, space: String) -> [(KeyKind, Float)] {
        [(.page(.letters, letters), 1.5), (.nextLanguage(next), 1.25), (.space(space), 6.25), (.enter, 2)]
    }

    /// iPhone-style ЙЦУКЕН; the third letter row is offset by the shift key.
    public static let russian = KeyboardLayout(
        rows: [
            letters("йцукенгшщзх", width: 1),
            letters("фывапролджэ", width: 1),
            [(.shift, 1)] + letters("ячсмитьбю", width: 1) + [(.backspace, 1)],
            letterBottomRow(next: "EN", space: "пробел"),
        ],
        rowHeight: rowHeight,
        aliases: ["ё": "е", "ъ": "ь"]   // ъ is the long press of ь
    )

    /// QWERTY with 10 keys per row stretched to the same 11-unit width.
    public static let english = KeyboardLayout(
        rows: [
            letters("qwertyuiop", width: 1.1),
            letters("asdfghjkl", width: 1.1),
            [(.shift, 1.5)] + letters("zxcvbnm", width: 1.1) + [(.backspace, 1.5)],
            letterBottomRow(next: "RU", space: "space"),
        ],
        rowHeight: rowHeight
    )

    public static func numbers(for language: Language) -> KeyboardLayout {
        let ru = language == .russian
        return KeyboardLayout(
            rows: [
                symbols("1234567890", width: 1.1),
                symbols("-/:;()\(language.currency)&@\"", width: 1.1),
                [(.page(.symbols, "#+="), 1.5)] + symbols(".,?!'", width: 1.6) + [(.backspace, 1.5)],
                symbolBottomRow(letters: ru ? "АБВ" : "ABC", next: ru ? "EN" : "RU", space: ru ? "пробел" : "space"),
            ],
            rowHeight: rowHeight
        )
    }

    public static func symbols(for language: Language) -> KeyboardLayout {
        let ru = language == .russian
        return KeyboardLayout(
            rows: [
                symbols("[]{}#%^*+=", width: 1.1),
                symbols("_\\|~<>€£¥•", width: 1.1),
                [(.page(.numbers, "123"), 1.5)] + symbols(".,?!'", width: 1.6) + [(.backspace, 1.5)],
                symbolBottomRow(letters: ru ? "АБВ" : "ABC", next: ru ? "EN" : "RU", space: ru ? "пробел" : "space"),
            ],
            rowHeight: rowHeight
        )
    }
}
