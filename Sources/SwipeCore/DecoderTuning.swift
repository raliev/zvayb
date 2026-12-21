import Foundation

/// User-adjustable decoder and context-model knobs, edited in the app and
/// read by the keyboard. Missing fields decode to defaults, so adding a knob
/// never resets the others.
public struct DecoderTuning: Codable, Equatable, Sendable {
    /// How far (key widths) the trajectory may pass from a letter and still spell it.
    public var passRadius: Float = 1.0
    /// How much better a dictionary word's overall shape must fit to replace the
    /// beam's best word (template score units; lower = more forgiving).
    public var leadMargin: Float = 1.0
    /// Extra cost of spellings that are not in the dictionary.
    public var oovPenalty: Float = 8
    /// Weight of word frequency against geometry.
    public var wordWeight: Float = 1.0
    /// Weight of the context model's -ln P(word | text before).
    public var contextWeight: Float = 1.0
    /// Weight of plain word frequency when the context model is on.
    public var contextPrior: Float = 0.3

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DecoderTuning.defaults
        passRadius = try c.decodeIfPresent(Float.self, forKey: .passRadius) ?? d.passRadius
        leadMargin = try c.decodeIfPresent(Float.self, forKey: .leadMargin) ?? d.leadMargin
        oovPenalty = try c.decodeIfPresent(Float.self, forKey: .oovPenalty) ?? d.oovPenalty
        wordWeight = try c.decodeIfPresent(Float.self, forKey: .wordWeight) ?? d.wordWeight
        contextWeight = try c.decodeIfPresent(Float.self, forKey: .contextWeight) ?? d.contextWeight
        contextPrior = try c.decodeIfPresent(Float.self, forKey: .contextPrior) ?? d.contextPrior
    }

    public static let defaults = DecoderTuning()

    public var contextWeights: ContextRerank.Weights {
        var w = ContextRerank.Weights()
        w.context = contextWeight
        w.prior = contextPrior
        return w
    }

    /// Updates the decoder's parameters. Call on the queue that runs decode().
    /// `tempo` scales the language side for one swipe (see `SwipeTempo`).
    public func apply(to decoder: SwipeDecoder, tempo: SwipeTempo.Adjustment = .neutral) {
        if let hybrid = decoder as? HybridDecoder {
            hybrid.params.leadMargin = leadMargin
            hybrid.params.leadDistance = HybridDecoder.Params().leadDistance * tempo.leadDistance
            apply(to: hybrid.beam, tempo: tempo)
        } else if let beam = decoder as? BeamDecoder {
            beam.params.passRadius = passRadius
            beam.params.oovPenalty = oovPenalty * tempo.oovPenalty
            beam.params.wordWeight = wordWeight * tempo.language
            beam.params.charWeight = BeamDecoder.Params().charWeight * tempo.language
        }
    }

    // MARK: Storage

    public static let defaultsKey = "decoderTuning"

    public static func load(from defaults: UserDefaults?) -> DecoderTuning {
        guard let data = defaults?.data(forKey: defaultsKey),
              let t = try? JSONDecoder().decode(DecoderTuning.self, from: data) else { return .defaults }
        return t
    }

    public func save(to defaults: UserDefaults?) {
        defaults?.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }
}
