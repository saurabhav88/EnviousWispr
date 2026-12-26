import CoreML
import EnviousWisprCore
import Foundation
import os

/// Why a small model in the app gave no answer (#5556).
package enum SmallModelFailure: Error, Equatable, Sendable {
  /// `prepare()` was not called, or its load has not ended.
  case notReady
  /// The model did not load, or gave no number. The reasons are the output classifier's,
  /// because both load the same way.
  case unavailable(OutputClassifierDisabledReason)
}

/// Loads a model in the background, once, without anybody waiting for it.
final class BackgroundModel<Model: Sendable>: Sendable {
  private enum State: Sendable {
    case idle
    case loading(id: UUID, task: Task<Void, Never>)
    case ready(Model)
    /// For this run of the app: a second try would fail the same way.
    case unavailable(OutputClassifierDisabledReason)
  }

  private let state = OSAllocatedUnfairLock(initialState: State.idle)
  private let name: String
  private let load: @Sendable () async throws -> Model

  /// `name` stands in front of the log line.
  init(name: String, load: @escaping @Sendable () async throws -> Model) {
    self.name = name
    self.load = load
  }

  /// Starts loading in the background, once. Returns at once. Call it as often as you like.
  func prepare() {
    state.withLock { state in
      guard case .idle = state else { return }
      let id = UUID()
      // Utility, because the app records while this runs.
      state = .loading(id: id, task: Task(priority: .utility) { await self.finishLoading(id: id) })
    }
  }

  /// Drops the loaded model or cancels an in-flight load, returning to `.idle` so a later
  /// `prepare()` loads again. A failed load stays unavailable.
  @discardableResult
  package func release() -> Bool {
    let old = state.withLock { state -> State in
      switch state {
      case .ready, .loading:
        let previous = state
        state = .idle
        return previous
      case .idle, .unavailable:
        return .idle
      }
    }
    switch old {
    case .loading(_, let task):
      task.cancel()
      return true
    case .ready:
      return true
    case .idle, .unavailable:
      return false
    }
  }

  /// The load that runs now. Tests wait for its end; a question never does.
  var loading: Task<Void, Never>? {
    state.withLock { state in
      guard case .loading(_, let task) = state else { return nil }
      return task
    }
  }

  /// Throws at once when the model is not ready or did not load; never waits for a load.
  var loaded: Model {
    get throws {
      try state.withLock { state in
        switch state {
        case .ready(let model): return model
        case .idle, .loading: throw SmallModelFailure.notReady
        case .unavailable(let reason): throw SmallModelFailure.unavailable(reason)
        }
      }
    }
  }

  private func finishLoading(id: UUID) async {
    let start = ContinuousClock.now
    let result: State
    let outcome: String
    do {
      result = .ready(try await load())
      outcome = "ready"
    } catch {
      let reason = (error as? OutputClassifierError)?.reason ?? .modelLoadFailed
      result = .unavailable(reason)
      outcome = "unavailable reason=\(reason.rawValue)"
    }
    let applied = state.withLock { state -> Bool in
      guard case .loading(let currentID, _) = state, currentID == id else { return false }
      state = result
      return true
    }
    guard applied else { return }
    let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
    await AppLogger.shared.log(
      "[\(name)] \(outcome) load_ms=\(Int(milliseconds))", level: .info, category: "LLM")
  }
}

/// A loaded small model with its word pieces. An `actor`, so one question runs at a time.
actor SmallModel {
  private struct HeavyResources {
    let model: MLModel
    let pieces: SmallModelPieces
  }

  nonisolated(unsafe) private var heavy: HeavyResources?
  /// How many pieces the model reads.
  private let length: Int

  private init(model: MLModel, pieces: SmallModelPieces, length: Int) {
    heavy = HeavyResources(model: model, pieces: pieces)
    self.length = length
  }

  deinit {
    if Thread.isMainThread {
      OffMainModelTeardown.release(&heavy)
    } else {
      heavy = nil
    }
  }

  /// Load the model `name` and check its inputs and output.
  /// Throws `OutputClassifierError` with a closed reason.
  static func load(
    name: String, resourceURL: URL, pieces: SmallModelPieces, length: Int, numbers: Int
  ) async throws -> SmallModel {
    guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion > 14 else {
      throw OutputClassifierError.disabled(.unsupportedFamily)
    }
    let configuration = MLModelConfiguration()
    // Processor only. On macOS 14 a processor-only Core ML model can corrupt memory (#4376),
    // and on the graphics chip the run can stop the whole app, so macOS 14 gets no small
    // model (#5556).
    configuration.computeUnits = .cpuOnly
    let model = try await CompiledModelCache.bundledModel(
      compiled: resourceURL.appendingPathComponent("\(name).mlmodelc", isDirectory: true),
      package: resourceURL.appendingPathComponent("\(name).mlpackage", isDirectory: true),
      configuration: configuration)
    try verifyModelIO(model, length: length, numbers: numbers)
    return SmallModel(model: model, pieces: pieces, length: length)
  }

  /// The model's score, 0 to 1, for the question that `read` makes. A question that does not fit
  /// (`nil`) gets 0.
  func score(_ read: @Sendable (SmallModelPieces) -> SmallModelInput?) throws -> Double {
    guard let heavy else { throw SmallModelFailure.unavailable(.inferenceError) }
    guard let input = read(heavy.pieces) else { return 0 }
    // Core ML's own error is dropped: it can carry the request, and the request has the words.
    let answer = try? heavy.model.prediction(
      from: features(input, padding: heavy.pieces.padding))
    guard let yes = answer?.featureValue(for: "yes")?.multiArrayValue, yes.count == 1,
      case let score = yes[0].doubleValue, score.isFinite
    else { throw SmallModelFailure.unavailable(.inferenceError) }
    return score
  }

  private func features(_ input: SmallModelInput, padding: Int) throws -> MLFeatureProvider {
    let positions = 0..<length
    func value<Scalar: MLShapedArrayScalar>(_ scalars: [Scalar]) -> MLFeatureValue {
      MLFeatureValue(shapedArray: MLShapedArray(scalars: scalars, shape: [1, scalars.count]))
    }
    return try MLDictionaryFeatureProvider(dictionary: [
      "ids": value(
        positions.map { Int32($0 < input.ids.count ? input.ids[$0] : padding) }),
      "mask": value(positions.map { Int32($0 < input.ids.count ? 1 : 0) }),
      "place": value(positions.map { Float(input.place.contains($0) ? 1 : 0) }),
      "name": value(positions.map { Float(input.name.contains($0) ? 1 : 0) }),
      "num": value(input.num.map(Float.init)),
    ])
  }

  private static func verifyModelIO(_ model: MLModel, length: Int, numbers: Int) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    let expected: [(name: String, type: MLMultiArrayDataType, count: Int)] = [
      ("ids", .int32, length), ("mask", .int32, length), ("place", .float32, length),
      ("name", .float32, length), ("num", .float32, numbers),
    ]
    for input in expected {
      guard let array = inputs[input.name]?.multiArrayConstraint, array.dataType == input.type,
        array.shape.map(\.intValue) == [1, input.count]
      else { throw OutputClassifierError.disabled(.shapeMismatch) }
    }
    guard inputs.count == expected.count,
      model.modelDescription.outputDescriptionsByName["yes"]?.type == .multiArray
    else { throw OutputClassifierError.disabled(.shapeMismatch) }
  }
}
