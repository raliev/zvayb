import Foundation

/// A typing language: alphabet, letter layout and the resources built for it
/// by scripts/build_model.py (`<id>_dawg.bin`, `<id>_freq.bin`, ...).
public struct Language: Sendable, Equatable {
    public let id: String
    /// Letter codes 0..<count in the order the model files use; `count` is the word boundary.
    public let alphabet: [Character]
    /// Short label for the language key ("RU", "EN").
    public let label: String
    /// Name used in LLM instructions.
    public let englishName: String
    public let currency: Character

    public static func == (a: Language, b: Language) -> Bool { a.id == b.id }

    public static let russian = Language(id: "ru", alphabet: Array("абвгдежзийклмнопрстуфхцчшщъыьэюяё"),
                                         label: "RU", englishName: "Russian", currency: "₽")
    public static let english = Language(id: "en", alphabet: Array("abcdefghijklmnopqrstuvwxyz"),
                                         label: "EN", englishName: "English", currency: "$")

    public var letterLayout: KeyboardLayout { id == "en" ? .english : .russian }

    /// Directory holding the bundled resources.
    static var resourceDirectory: URL? {
        Bundle.module.url(forResource: "ru_dawg", withExtension: "bin")?.deletingLastPathComponent()
    }
}

/// Everything needed to type one language: decoder model and tap-completion list.
public struct LanguagePack: @unchecked Sendable {
    public let language: Language
    public let layout: KeyboardLayout
    public let lexicon: Lexicon
    public let decoder: SwipeDecoder

    public init(language: Language, lexicon: Lexicon, decoder: SwipeDecoder) {
        self.language = language
        self.layout = language.letterLayout
        self.lexicon = lexicon
        self.decoder = decoder
    }

    /// Loads the bundled resources: memory-mapped model files plus a parsed
    /// 30k-word list for completions (the slow part, ~100 ms).
    public static func bundled(_ language: Language) throws -> LanguagePack {
        let model = try MorphModel.bundled(language)
        let lexicon = try Lexicon.bundled(language)
        let beam = BeamDecoder(model: model, layout: language.letterLayout)
        return LanguagePack(language: language, lexicon: lexicon,
                            decoder: HybridDecoder(beam: beam, templates: GeometricDecoder(lexicon: lexicon)))
    }
}
