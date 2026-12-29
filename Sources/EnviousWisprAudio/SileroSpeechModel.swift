import Accelerate
import Foundation
import simd

/// #1780: the Silero v6.0 speech detector in plain Swift, one stream per object.
///
/// It replaces the Core ML file that crashed the app on macOS 14.0 to 14.3, and it gives the
/// scores of that file, not of the official release. The weights are the same
/// (`silero-vad-PROVENANCE.md`), but the Core ML file computed in 16-bit numbers and rounded after
/// every single addition. That rounding decides what the detector hears in quiet sound.
///
/// So the 16-bit type, the order of the additions and the bias added last ARE the behaviour users
/// have. Each layer was compared with the Core ML file and gave the same bits. With more precise
/// numbers 3.7% of the scores moved by more than 0.05 and Parakeet lost words. Do not reorder,
/// widen or hand these sums to a matrix library without repeating the replay in #1780.
///
/// One owner calls it one call at a time (the detector actor). Nothing here loads Core ML or
/// starts the GPU.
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
  /// The Core ML file cut every layer's output at this value.
  private static let ceiling: Float16 = 10_000
  /// Far above real audio. It keeps an overloaded input from becoming infinite in 16 bits, which
  /// would stay in the state for the rest of the take.
  private static let loudest: Float = 64

  private let basis: RunningSum
  private let kernels: [(sum: RunningSum, bias: [Float16])]
  /// Rows in the order input gate, forget gate, new value, output gate.
  private let inputWeight: [Float]
  private let stateWeight: [Float]
  private let gateBias: [Float]
  private let headWeight: [Float16]
  private let headBias: Float16

  private var past = [Float16](repeating: 0, count: context)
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
    basis = RunningSum(rows: 2 * Self.bins, weights: parts[0])
    kernels = Self.layers.enumerated().map { index, layer in
      (
        RunningSum(rows: layer.1, weights: parts[1 + 2 * index]),
        parts[2 + 2 * index].map { Float16($0) }
      )
    }
    inputWeight = parts[9]
    stateWeight = parts[10]
    gateBias = parts[11]
    headWeight = parts[12].map { Float16($0) }
    headBias = Float16(parts[13][0])
  }

  /// The chance that at least one of the chunk's eight 32 ms frames holds speech.
  func probability(_ chunk: [Float]) throws -> Float {
    guard chunk.count == SilenceDetector.chunkSize else { throw Failure.chunkSize(chunk.count) }
    // One bad sample would stay in the state for the rest of the take.
    guard chunk.allSatisfy(\.isFinite) else { throw Failure.notFinite }
    let audio = chunk.map { Float16(max(-Self.loudest, min(Self.loudest, $0))) }
    var silent: Float16 = 1
    for start in stride(from: 0, to: audio.count, by: Self.frame) {
      silent *= 1 - score(audio[start..<start + Self.frame])
    }
    return Float(1 - silent)
  }

  func reset() {
    past = [Float16](repeating: 0, count: Self.context)
    hidden = [Float](repeating: 0, count: Self.state)
    cell = hidden
  }

  /// The speech score of one 512-sample frame.
  private func score(_ samples: ArraySlice<Float16>) -> Float16 {
    var audio = past + samples
    past = Array(samples.suffix(Self.context))
    // Mirror the end, without repeating the last sample.
    audio += audio[(audio.count - 1 - Self.context)..<(audio.count - 1)].reversed()

    var columns = magnitude(audio)
    for (index, layer) in Self.layers.enumerated() {
      columns = convolve(columns, step: layer.2, kernel: kernels[index])
    }
    return remember(columns[0].map { Float($0) })
  }

  /// The spectrum of four windows of 256 samples, 128 apart: 4 columns of `bins` values.
  private func magnitude(_ audio: [Float16]) -> [[Float16]] {
    let floor: Float16 = 0x1p-24
    return (0..<4).map { step in
      let parts = basis.apply(Array(audio[(step * 128)..<(step * 128 + 256)]))
      return (0..<Self.bins).map { bin in
        // Two roundings, so no fused multiply-add here. The cut keeps an overload finite.
        let real = parts[bin] * parts[bin]
        let imaginary = parts[Self.bins + bin] * parts[Self.bins + bin]
        let power: Float16 = real + imaginary
        return min(power + floor, .greatestFiniteMagnitude).squareRoot()
      }
    }
  }

  /// A width-3 convolution with one zero on each side, then a cut to 0...`ceiling`.
  private func convolve(
    _ input: [[Float16]], step: Int, kernel: (sum: RunningSum, bias: [Float16])
  ) -> [[Float16]] {
    let channels = input[0].count
    return stride(from: 0, to: input.count, by: step).map { column in
      // Channel by channel, and the three neighbours inside each channel.
      var patch = [Float16](repeating: 0, count: channels * 3)
      for tap in 0..<3 where input.indices.contains(column + tap - 1) {
        let source = input[column + tap - 1]
        for channel in 0..<channels { patch[channel * 3 + tap] = source[channel] }
      }
      return zip(kernel.sum.apply(patch), kernel.bias).map {
        max(0, min(Self.ceiling, $0 + $1))
      }
    }
  }

  /// One LSTM step in 32-bit numbers with a 16-bit state, then the output layer.
  private func remember(_ features: [Float]) -> Float16 {
    let size = Self.state
    let fromInput = Self.product(inputWeight, features)
    let fromState = Self.product(stateWeight, hidden)
    var logit: Float16 = 0
    for index in 0..<size {
      func gate(_ row: Int) -> Float {
        let at = row * size + index
        return fromInput[at] + fromState[at] + gateBias[at]
      }
      let next = Self.sigmoid(gate(1)) * cell[index] + Self.sigmoid(gate(0)) * tanh(gate(2))
      let shown = Float16(Self.sigmoid(gate(3)) * tanh(next))
      cell[index] = Float(Float16(next))
      hidden[index] = Float(shown)
      logit.addProduct(headWeight[index], max(0, shown))
    }
    return Float16(Self.sigmoid(Float(logit + headBias)))
  }

  private static func sigmoid(_ value: Float) -> Float { 1 / (1 + exp(-value)) }

  /// `weights` (four gates by `state`) times `vector`.
  private static func product(_ weights: [Float], _ vector: [Float]) -> [Float] {
    var result = [Float](repeating: 0, count: 4 * state)
    vDSP_mmul(weights, 1, vector, 1, &result, 1, vDSP_Length(4 * state), 1, vDSP_Length(state))
    return result
  }

  /// Weights times a vector in 16-bit numbers: one running sum per row, rounded after each term.
  private struct RunningSum {
    private let rows: Int
    private let lanes: Int
    /// `lanes` groups of eight rows for the first term, then for the second, and so on.
    private let terms: [SIMD8<Float16>]

    /// `weights` holds the terms of the first row, then of the second, and so on.
    init(rows: Int, weights: [Float]) {
      self.rows = rows
      lanes = (rows + 7) / 8
      let count = weights.count / rows
      var terms = [SIMD8<Float16>](repeating: .zero, count: lanes * count)
      for row in 0..<rows {
        for term in 0..<count {
          terms[term * lanes + row / 8][row % 8] = Float16(weights[row * count + term])
        }
      }
      self.terms = terms
    }

    /// `simd_muladd` rounds once per term, as the Core ML file did. Swift's own `addProduct` gives
    /// the same bits, but it is ten times slower in an unoptimized build.
    func apply(_ vector: [Float16]) -> [Float16] {
      var sums = [SIMD8<Float16>](repeating: .zero, count: lanes)
      sums.withUnsafeMutableBufferPointer { sums in
        terms.withUnsafeBufferPointer { terms in
          guard let sum = sums.baseAddress, var weight = terms.baseAddress else { return }
          for value in vector {
            // Adding zero changes nothing, and many values are zero after a layer's cut.
            if value != 0 {
              let scale = simd_half8(repeating: value)
              var lane = 0
              while lane < lanes {
                sum[lane] = simd_muladd(weight[lane], scale, sum[lane])
                lane += 1
              }
            }
            weight += lanes
          }
        }
      }
      return (0..<rows).map { sums[$0 / 8][$0 % 8] }
    }
  }
}
