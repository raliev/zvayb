import Foundation

/// Read-only memory-mapped file. Mapped pages are clean and file-backed, so
/// they barely count toward a keyboard extension's memory limit.
final class MappedFile {
    let base: UnsafeRawPointer
    let size: Int

    init(url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw CocoaError(.fileReadUnknown) }
        size = Int(st.st_size)
        guard let p = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), p != MAP_FAILED else {
            throw CocoaError(.fileReadUnknown)
        }
        base = UnsafeRawPointer(p)
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), size) }

    func checkMagic(_ magic: String) throws {
        guard size >= 8, String(decoding: UnsafeRawBufferPointer(start: base, count: 4), as: UTF8.self) == magic else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func u32(at offset: Int) -> UInt32 { base.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
}

/// Everything the decoder knows about a language, built by scripts/build_model.py:
/// the set of all word forms (DAWG), word frequencies, and a character model.
public final class MorphModel: @unchecked Sendable {
    public let language: Language
    public var alphabet: [Character] { language.alphabet }
    /// Code of the word start/end symbol in the character model.
    public let boundary: Int
    let symbols: Int
    /// Swiped key -> spellings, for words the keyboard can't spell directly ("dont" -> "don't").
    public let variants: [String: [String]]

    private let dawgFile: MappedFile
    private let edges: UnsafePointer<UInt32>
    private let freqFile: MappedFile
    private let hashes: UnsafePointer<UInt64>
    private let freqCosts: UnsafePointer<UInt8>
    private let freqCount: Int
    private let lmFile: MappedFile
    private let lm: UnsafePointer<UInt8>

    public init(language: Language, directory: URL) throws {
        self.language = language
        boundary = language.alphabet.count
        symbols = boundary + 1
        codes = Dictionary(uniqueKeysWithValues: language.alphabet.enumerated().map { ($1, $0) })
        let id = language.id
        dawgFile = try MappedFile(url: directory.appendingPathComponent("\(id)_dawg.bin"))
        try dawgFile.checkMagic("DAWG")
        edges = (dawgFile.base + 8).assumingMemoryBound(to: UInt32.self)

        freqFile = try MappedFile(url: directory.appendingPathComponent("\(id)_freq.bin"))
        try freqFile.checkMagic("FREQ")
        freqCount = Int(freqFile.u32(at: 4))
        hashes = (freqFile.base + 8).assumingMemoryBound(to: UInt64.self)
        freqCosts = (freqFile.base + 8 + freqCount * 8).assumingMemoryBound(to: UInt8.self)

        lmFile = try MappedFile(url: directory.appendingPathComponent("\(id)_charlm.bin"))
        try lmFile.checkMagic("CHLM")
        guard Int(lmFile.u32(at: 4)) == symbols else { throw CocoaError(.fileReadCorruptFile) }
        lm = (lmFile.base + 8).assumingMemoryBound(to: UInt8.self)

        var variants: [String: [String]] = [:]
        if let text = try? String(contentsOf: directory.appendingPathComponent("\(id)_variants.txt"), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "\t").map(String.init)
                if parts.count >= 2 { variants[parts[0]] = Array(parts.dropFirst()) }
            }
        }
        self.variants = variants
    }

    public static func bundled(_ language: Language) throws -> MorphModel {
        guard let dir = Language.resourceDirectory else { throw CocoaError(.fileNoSuchFile) }
        return try MorphModel(language: language, directory: dir)
    }

    public static func bundledRussian() throws -> MorphModel { try bundled(.russian) }

    // MARK: DAWG

    /// A DAWG state: index of the node's first edge (or `noChildren`) plus
    /// whether the path so far is a complete word.
    public struct Node: Equatable, Sendable {
        let firstEdge: UInt32
        public let isFinal: Bool
    }
    static let noChildren: UInt32 = 0xFFFFFF

    public var root: Node { Node(firstEdge: 0, isFinal: false) }

    public func child(_ node: Node, _ code: Int) -> Node? {
        guard node.firstEdge != Self.noChildren else { return nil }
        var i = Int(node.firstEdge)
        while true {
            let e = edges[i]
            let label = Int(e & 0x3F)
            if label == code { return Node(firstEdge: e >> 8, isFinal: e & 0x80 != 0) }
            if label > code || e & 0x40 != 0 { return nil }
            i += 1
        }
    }

    public func contains(_ word: String) -> Bool {
        var node = root
        for c in word {
            guard let code = code(c), let next = child(node, code) else { return false }
            node = next
        }
        return node.isFinal
    }

    // MARK: Frequencies

    /// -ln P(word) from the subtitle corpus, or nil for words seen < 2 times.
    public func wordCost(_ word: String) -> Float? {
        let h = Self.fnv1a(word)
        var lo = 0, hi = freqCount
        while lo < hi {
            let mid = (lo + hi) / 2
            if hashes[mid] < h { lo = mid + 1 } else { hi = mid }
        }
        guard lo < freqCount, hashes[lo] == h else { return nil }
        return Float(freqCosts[lo]) / 8
    }

    static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }

    // MARK: Character model

    /// Context of the last three symbols, as an index into the 4-gram table.
    public typealias LMContext = Int
    public var startContext: LMContext { (boundary * symbols + boundary) * symbols + boundary }

    /// -ln P(next | context).
    @inline(__always) public func charCost(_ ctx: LMContext, _ next: Int) -> Float {
        Float(lm[ctx * symbols + next]) / 16
    }

    @inline(__always) public func advance(_ ctx: LMContext, _ next: Int) -> LMContext {
        (ctx % (symbols * symbols)) * symbols + next
    }

    private let codes: [Character: Int]
    public func code(_ c: Character) -> Int? { codes[c] }
}
