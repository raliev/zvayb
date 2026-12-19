import CoreML
import Foundation
import SwipeCore

/// Small on-device transformer (trained by scripts/lm) that scores swipe
/// candidates by how likely they are after the text before the cursor.
///
/// The Core ML model has a fixed shape for the Neural Engine: 16 rows of 48
/// tokens, each row = context + one candidate, right-aligned; it returns
/// log-probabilities for the last 8 positions.
public final class ContextLM: ContextScorer {
    static let batch = 16
    static let context = 48
    static let positions = 8

    private let model: MLModel
    public let tokenizer: BPETokenizer
    /// Tokens that can start the next word: "▁..." or punctuation. P(word ends) = Σ over them.
    private let boundary: [Int]
    private let vocabSize: Int

    /// Loads ContextLM.mlmodelc, lm_vocab.txt and lm_merges.txt from `directory`.
    public init(directory: URL, computeUnits: MLComputeUnits = .all) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: directory.appendingPathComponent("ContextLM.mlmodelc"), configuration: config)
        tokenizer = try BPETokenizer(vocabURL: directory.appendingPathComponent("lm_vocab.txt"),
                                     mergesURL: directory.appendingPathComponent("lm_merges.txt"))
        vocabSize = tokenizer.tokens.count
        boundary = tokenizer.tokens.enumerated().compactMap { i, t in
            guard let f = t.first else { return nil }
            return (f == "▁" || ".,!?".contains(f) || t == "<s>") ? i : nil
        }
    }

    /// Directory with the model files, or nil if they aren't installed.
    public static func locate(in bundle: Bundle) -> URL? {
        let url = bundle.url(forResource: "ContextLM", withExtension: "mlmodelc", subdirectory: "LM")
            ?? bundle.url(forResource: "ContextLM", withExtension: "mlmodelc")
        return url?.deletingLastPathComponent()
    }

    public func logProbs(context: String, candidates: [String]) -> [Float?] {
        // Only the current paragraph matters.
        let paragraph = context.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let ctx = [tokenizer.bos] + tokenizer.encode(paragraph)

        var rows: [[Int32]] = []
        var lengths: [Int] = []
        var rowOf: [Int?] = []
        for word in candidates {
            let norm = BPETokenizer.normalize(word)
            let toks = norm.isEmpty || norm.contains(" ") ? [] : tokenizer.encodeWord(norm)
            guard !toks.isEmpty, toks.count < Self.positions, rows.count < Self.batch else { rowOf.append(nil); continue }
            let room = Self.context - toks.count
            var row = Array(ctx.suffix(room))
            if row.count < room { row = Array(repeating: tokenizer.bos, count: room - row.count) + row }
            rowOf.append(rows.count)
            rows.append(row + toks)
            lengths.append(toks.count)
        }
        guard !rows.isEmpty, let out = run(rows) else { return candidates.map { _ in nil } }

        return rowOf.map { r -> Float? in
            guard let r else { return nil }
            let row = rows[r], n = lengths[r]
            var lp: Float = 0
            for k in 0..<n {
                // Token at sequence position (T - n + k) is predicted by output position (P - n + k - 1).
                lp += out(r, Self.positions - n + k - 1, Int(row[Self.context - n + k]))
            }
            // The word must end here: next token starts a new word or punctuation.
            var m: Float = -.infinity
            for id in boundary { m = max(m, out(r, Self.positions - 1, id)) }
            var sum: Float = 0
            for id in boundary { sum += expf(out(r, Self.positions - 1, id) - m) }
            return lp + m + logf(sum)
        }
    }

    /// Runs the model; returns an accessor out(row, position, token) -> log-prob.
    private func run(_ rows: [[Int32]]) -> ((Int, Int, Int) -> Float)? {
        guard let ids = try? MLMultiArray(shape: [NSNumber(value: Self.batch), NSNumber(value: Self.context)], dataType: .int32)
        else { return nil }
        let p = ids.dataPointer.assumingMemoryBound(to: Int32.self)
        for b in 0..<Self.batch {
            let row = rows[min(b, rows.count - 1)]   // unused rows repeat the last one
            for t in 0..<Self.context { p[b * Self.context + t] = row[t] }
        }
        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["ids": MLFeatureValue(multiArray: ids)]),
              let result = try? model.prediction(from: input),
              let lp = result.featureValue(for: "logprobs")?.multiArrayValue else { return nil }

        let s = lp.strides.map(\.intValue)
        // Copy to Float once; the model's output is fp16.
        let count = lp.count
        var values = [Float](repeating: 0, count: count)
        if lp.dataType == .float16 {
            #if arch(arm64)
            let src = lp.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<count { values[i] = Float(src[i]) }
            #else
            for i in 0..<count { values[i] = lp[i].floatValue }
            #endif
        } else {
            let src = lp.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { values[i] = src[i] }
        }
        return { b, pos, tok in values[b * s[0] + pos * s[1] + tok * s[2]] }
    }
}
