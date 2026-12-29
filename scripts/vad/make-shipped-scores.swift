// Store the scores of the Core ML Silero v6.0 file that shipped until 2.6.5 (#1780). They are the
// expected values of `SileroSpeechModelTests`: one score per 4,096 samples of raw 16 kHz audio.
// Each fixture runs twice, at its own level and 100 times quieter, because the 16-bit rounding of
// the Core ML file only shows in quiet sound.
//
// Usage: swift make-shipped-scores.swift <the .mlmodelc from git revision 232391d36> <repo root>
import CoreML
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[2])
let configuration = MLModelConfiguration()
configuration.computeUnits = .cpuAndNeuralEngine  // as shipped
let model = try MLModel(
  contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]), configuration: configuration)
let fixtures = [
  "Tests/Fixtures/vad-conditioning/fixture-noisy-cabin.wav",
  "Tests/Fixtures/vad-conditioning/fixture-noisy-mild.wav",
  "Tests/Fixtures/speaker-diarization/two-voice-30s.wav",
]

func tensor(_ values: [Float]) throws -> MLMultiArray {
  let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .float32)
  for (index, value) in values.enumerated() { array[index] = NSNumber(value: value) }
  return array
}

var result: [String: [Double]] = [:]
for path in fixtures {
  let data = try Data(contentsOf: root.appendingPathComponent(path))
  let marker = data.range(of: Data("data".utf8))!  // 16-bit mono PCM
  let pcm = data[(marker.upperBound + 4)...]
  let samples = stride(from: pcm.startIndex, to: pcm.endIndex - 1, by: 2).map {
    Float(Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8)) / 32768
  }
  for gain: Float in [1, 0.01] {
    var past = [Float](repeating: 0, count: 64)
    var hidden = try tensor([Float](repeating: 0, count: 128))
    var cell = try tensor([Float](repeating: 0, count: 128))
    var scores: [Double] = []
    for start in stride(from: 0, through: samples.count - 4096, by: 4096) {
      let chunk = samples[start..<start + 4096].map { $0 * gain }
      let output = try model.prediction(
        from: MLDictionaryFeatureProvider(dictionary: [
          "audio_input": tensor(past + chunk), "hidden_state": hidden, "cell_state": cell,
        ]))
      past = Array(chunk.suffix(64))
      hidden = output.featureValue(for: "new_hidden_state")!.multiArrayValue!
      cell = output.featureValue(for: "new_cell_state")!.multiArrayValue!
      let score = output.featureValue(for: "vad_output")!.multiArrayValue![0].doubleValue
      scores.append((score * 1e6).rounded() / 1e6)
    }
    result["\(path)@\(gain)"] = scores
  }
}
let json = try JSONSerialization.data(
  withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
try (json + Data("\n".utf8)).write(
  to: root.appendingPathComponent("Tests/Fixtures/vad-silero/shipped-coreml-scores.json"))
print(result.mapValues(\.count))
