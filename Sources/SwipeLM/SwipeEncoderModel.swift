import CoreML
import Foundation
import SwipeCore

/// Core ML swipe encoder trained by scripts/swipe_nn: trajectory -> CTC emissions.
/// Resampling must match scripts/swipe_nn/common.py.
public final class SwipeEncoderModel: SwipeEmissionModel {
    static let maxFrames = 160
    static let spacing: Float = 0.2

    private let model: MLModel

    public init(directory: URL, computeUnits: MLComputeUnits = .all) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: directory.appendingPathComponent("SwipeEncoder.mlmodelc"), configuration: config)
    }

    public static func locate(in bundle: Bundle) -> URL? {
        let url = bundle.url(forResource: "SwipeEncoder", withExtension: "mlmodelc", subdirectory: "NN")
            ?? bundle.url(forResource: "SwipeEncoder", withExtension: "mlmodelc")
        return url?.deletingLastPathComponent()
    }

    public func emissions(for points: [Pt]) -> CTCEmissions? {
        guard points.count >= 2 else { return nil }
        let n = max(4, min(Self.maxFrames, Int(Polyline.length(points) / Self.spacing) + 1))
        let r = Polyline.resample(points, count: n)
        guard let input = try? MLMultiArray(shape: [1, NSNumber(value: Self.maxFrames), 2], dataType: .float32) else { return nil }
        let p = input.dataPointer.assumingMemoryBound(to: Float.self)
        for t in 0..<Self.maxFrames {
            let q = r[min(t, n - 1)]
            p[t * 2] = q.x
            p[t * 2 + 1] = q.y
        }
        guard let features = try? MLDictionaryFeatureProvider(dictionary: ["points": MLFeatureValue(multiArray: input)]),
              let result = try? model.prediction(from: features),
              let out = result.featureValue(for: "logprobs")?.multiArrayValue else { return nil }
        let outputs = out.shape[2].intValue
        let s = out.strides.map(\.intValue)
        var values = [Float](repeating: 0, count: n * outputs)
        #if arch(arm64)
        if out.dataType == .float16 {
            let src = out.dataPointer.assumingMemoryBound(to: Float16.self)
            for t in 0..<n { for k in 0..<outputs { values[t * outputs + k] = Float(src[t * s[1] + k * s[2]]) } }
            return CTCEmissions(frames: n, outputs: outputs, logProbs: values)
        }
        #endif
        for t in 0..<n { for k in 0..<outputs { values[t * outputs + k] = out[[0, NSNumber(value: t), NSNumber(value: k)]].floatValue } }
        return CTCEmissions(frames: n, outputs: outputs, logProbs: values)
    }
}
