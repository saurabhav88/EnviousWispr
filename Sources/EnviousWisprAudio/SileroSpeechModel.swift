import Accelerate
import Foundation

/// #1780: the Silero v6.0 speech detector in plain Swift, one stream per object.
///
/// It replaces the Core ML file that crashed the app on macOS 14.0 to 14.3, and it gives the
/// scores of that file, not of the official release. The two differ in one place: the Core ML
/// file computed the spectrum in 16-bit numbers, which drops very quiet detail. See
/// `magnitude`. The layers and weights are the same (`silero-vad-PROVENANCE.md`).
///
/// One owner calls it one call at a time (the detector actor). It uses only Accelerate's matrix
/// product, so nothing here loads Core ML or starts the GPU.
final class SileroSpeechModel: StreamingVad, @unchecked Sendable {
  enum Failure: Error, Equatable {
    case weightsSize(Int)
    case chunkSize(Int)
    case notFinite
  }

  private static let frame = 512
  private static let context = 64
  private static let bins = 129
  private static let state = 128
  /// The convolution layers: channels in, channels out, step.
  private static let layers = [(bins, 128, 1), (128, 64, 2), (64, 64, 2), (64, state, 1)]

  private let basis: [Float]
  private let kernels: [(weight: [Float], bias: [Float])]
  /// Rows in the order input gate, forget gate, new value, output gate.
  private let inputWeight: [Float]
  private let stateWeight: [Float]
  private let gateBias: [Float]
  private let headWeight: [Float]
  private let headBias: Float

  private var past = [Float](repeating: 0, count: context)
  private var hidden = [Float](repeating: 0, count: state)
  private var cell = [Float](repeating: 0, count: state)

  /// `weights` is the flat Float32 file written by `scripts/vad/make-silero-weights.py`.
  init(weights url: URL) throws {
    let data = try Data(contentsOf: url)
    var sizes = [2 * Self.bins * 256]
    for (input, output, _) in Self.layers { sizes += [output * input * 3, output] }
    let gates = 4 * Self.state
    sizes += [gates * Self.state, gates * Self.state, gates, Self.state, 1]
    let total = sizes.reduce(0, +)
    guard data.count == total * MemoryLayout<Float>.stride else {
      throw Failure.weightsSize(data.count)
    }
    var values = [Float](repeating: 0, count: total)
    _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
    var parts: [[Float]] = []
    var start = 0
    for size in sizes {
      parts.append(Array(values[start..<start + size]))
      start += size
    }
    basis = parts[0]
    kernels = (0..<Self.layers.count).map { (parts[1 + 2 * $0], parts[2 + 2 * $0]) }
    inputWeight = parts[9]
    stateWeight = parts[10]
    gateBias = parts[11]
    headWeight = parts[12]
    headBias = parts[13][0]
  }

  /// The chance that at least one of the chunk's eight 32 ms frames holds speech.
  func probability(_ chunk: [Float]) throws -> Float {
    guard chunk.count == SilenceDetector.chunkSize else { throw Failure.chunkSize(chunk.count) }
    // One bad sample would stay in the state for the rest of the take.
    guard chunk.allSatisfy(\.isFinite) else { throw Failure.notFinite }
    var silent: Float = 1
    for start in stride(from: 0, to: chunk.count, by: Self.frame) {
      silent *= 1 - score(chunk[start..<start + Self.frame])
    }
    return 1 - silent
  }

  func reset() {
    past = [Float](repeating: 0, count: Self.context)
    hidden = [Float](repeating: 0, count: Self.state)
    cell = hidden
  }

  /// The speech score of one 512-sample frame.
  private func score(_ samples: ArraySlice<Float>) -> Float {
    var audio = past + samples
    past = Array(samples.suffix(Self.context))
    // Mirror the end, without repeating the last sample.
    audio += audio[(audio.count - 1 - Self.context)..<(audio.count - 1)].reversed()

    var features = magnitude(audio)
    var steps = 4
    for (index, layer) in Self.layers.enumerated() {
      features = convolve(features, steps: steps, layer: layer, kernel: kernels[index])
      steps = (steps - 1) / layer.2 + 1
    }
    return remember(features)
  }

  /// The spectrum of four windows of 256 samples, 128 apart: `bins` rows, 4 columns.
  private func magnitude(_ audio: [Float]) -> [Float] {
    var windows = [Float](repeating: 0, count: 256 * 4)
    for step in 0..<4 {
      for index in 0..<256 { windows[index * 4 + step] = audio[step * 128 + index] }
    }
    let parts = Self.product(basis, windows, rows: 2 * Self.bins, columns: 4, inner: 256)
    // The 16-bit steps ARE the behaviour users have (#1780). Squares under about 3e-8 become
    // zero, so sound that quiet looks like silence. In 32-bit numbers 3.7% of the scores move by
    // more than 0.05, and in a replay of 1,915 saved takes Parakeet lost 29 more words and
    // auto-stop changed. Do not "improve" the precision without repeating that replay.
    let floor: Float16 = 0x1p-24
    let half = Self.bins * 4
    return (0..<half).map { index in
      let real = Float16(parts[index])
      let imaginary = Float16(parts[half + index])
      // The clamp keeps an overloaded input finite; infinity would stay in the state.
      let power = min(real * real + imaginary * imaginary + floor, .greatestFiniteMagnitude)
      return Float(power.squareRoot())
    }
  }

  /// A width-3 convolution with one zero on each side, then `max(0, x)`.
  private func convolve(
    _ input: [Float], steps: Int, layer: (Int, Int, Int), kernel: (weight: [Float], bias: [Float])
  ) -> [Float] {
    let (channels, outputs, stride) = layer
    let columns = (steps - 1) / stride + 1
    var patches = [Float](repeating: 0, count: channels * 3 * columns)
    for channel in 0..<channels {
      for tap in 0..<3 {
        for column in 0..<columns {
          let source = column * stride + tap - 1
          guard source >= 0, source < steps else { continue }
          patches[(channel * 3 + tap) * columns + column] = input[channel * steps + source]
        }
      }
    }
    var result = Self.product(
      kernel.weight, patches, rows: outputs, columns: columns, inner: channels * 3)
    for output in 0..<outputs {
      for column in 0..<columns {
        result[output * columns + column] = max(
          0, result[output * columns + column] + kernel.bias[output])
      }
    }
    return result
  }

  /// One LSTM step, then the output layer.
  private func remember(_ features: [Float]) -> Float {
    let size = Self.state
    let fromInput = Self.product(inputWeight, features, rows: 4 * size, columns: 1, inner: size)
    let fromState = Self.product(stateWeight, hidden, rows: 4 * size, columns: 1, inner: size)
    var logit = headBias
    for index in 0..<size {
      func gate(_ row: Int) -> Float {
        let at = row * size + index
        return fromInput[at] + fromState[at] + gateBias[at]
      }
      cell[index] = Self.sigmoid(gate(1)) * cell[index] + Self.sigmoid(gate(0)) * tanh(gate(2))
      hidden[index] = Self.sigmoid(gate(3)) * tanh(cell[index])
      logit += headWeight[index] * max(0, hidden[index])
    }
    return Self.sigmoid(logit)
  }

  private static func sigmoid(_ value: Float) -> Float { 1 / (1 + exp(-value)) }

  private static func product(
    _ left: [Float], _ right: [Float], rows: Int, columns: Int, inner: Int
  ) -> [Float] {
    var result = [Float](repeating: 0, count: rows * columns)
    vDSP_mmul(
      left, 1, right, 1, &result, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(inner))
    return result
  }
}
