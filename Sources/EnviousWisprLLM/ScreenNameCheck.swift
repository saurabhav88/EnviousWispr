import CoreML
import EnviousWisprCore
import Foundation
import os

/// Answers "was this visible name meant here?" for the names on screen (#5556), with a small
/// model that ships in the app. It loads in the background, stays in memory, and answers one
/// question at a time.
///
/// Every failure throws. The caller then keeps the text it has, so a missing or broken model
/// never stops a dictation. The sentence and the two words never reach a log or an error.
package final class ScreenNameCheck: LearnedWordChecking {
  /// How alike two words sound: `ScreenNameSound.compare` from PostProcessing. LLM does not
  /// depend on that module.
  package typealias Sound =
    @Sendable (_ heard: String, _ shown: String) -> (
      likeness: Double, heard: String, shown: String, sameConsonants: Bool
    )

  package enum Failure: Error, Equatable, Sendable {
    /// `prepare()` was not called, or its load has not ended.
    case notReady
    /// The model did not load, or gave no number. The reasons are the output classifier's,
    /// because both load the same way.
    case unavailable(OutputClassifierDisabledReason)
  }

  private enum State: Sendable {
    case idle
    case loading(Task<Void, Never>)
    case ready(ScreenNameModel)
    /// For this run of the app: a second try would fail the same way.
    case unavailable(OutputClassifierDisabledReason)
  }

  package let armName = "screen-name-check"
  /// One model and one scale, so two scores can be compared.
  package let scoresAreComparable = true

  private let state = OSAllocatedUnfairLock(initialState: State.idle)
  private let load: @Sendable () async throws -> ScreenNameModel
  private let sound: Sound

  /// `resourceURL` is normally `Bundle.main.resourceURL`.
  package convenience init(resourceURL: URL?, sound: @escaping Sound) {
    self.init(
      load: {
        guard let resourceURL else { throw OutputClassifierError.disabled(.missingFile) }
        return try await ScreenNameModel.load(
          resourceURL: resourceURL,
          computeUnits: Self.computeUnits(ProcessInfo.processInfo.operatingSystemVersion))
      }, sound: sound)
  }

  init(load: @escaping @Sendable () async throws -> ScreenNameModel, sound: @escaping Sound) {
    self.load = load
    self.sound = sound
  }

  /// #4376: on macOS 14 a processor-only Core ML model can corrupt memory (see
  /// `BundledSpeakerModelLoader.fbankComputeUnits`), so macOS 14 may use the graphics chip too.
  /// The price there is memory: about 350 MB after the first questions, against less than 30 MB
  /// on the processor (M5 Max). The answers of 6,998 questions were at most 0.04 apart.
  static func computeUnits(_ os: OperatingSystemVersion) -> MLComputeUnits {
    os.majorVersion < 15 ? .cpuAndGPU : .cpuOnly
  }

  // MARK: - Loading

  /// Starts loading in the background, once. Returns at once. Call it as often as you like.
  package func prepare() {
    state.withLock { state in
      guard case .idle = state else { return }
      // Utility, because the app records while this runs.
      state = .loading(Task(priority: .utility) { await self.finishLoading() })
    }
  }

  /// The load that runs now. Tests wait for its end; `decide` never does.
  var loading: Task<Void, Never>? {
    state.withLock { state in
      guard case .loading(let task) = state else { return nil }
      return task
    }
  }

  private func finishLoading() async {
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
    state.withLock { $0 = result }
    let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
    await AppLogger.shared.log(
      "[ScreenNameCheck] \(outcome) load_ms=\(Int(milliseconds))", level: .info, category: "LLM")
  }

  // MARK: - Answers

  /// Throws at once when the model is not ready or did not load; never waits for a load.
  package func decide(_ questions: [LearnedWordCheckQuestion]) async throws
    -> [LearnedWordCheckDecision]
  {
    let model = try state.withLock { state in
      switch state {
      case .ready(let model): return model
      case .idle, .loading: throw Failure.notReady
      case .unavailable(let reason): throw Failure.unavailable(reason)
      }
    }
    var decisions: [LearnedWordCheckDecision] = []
    for question in questions {
      try Task.checkCancellation()
      let score = try await model.score(
        question, sound: sound(String(question.sentence[question.range]), question.word))
      decisions.append(
        LearnedWordCheckDecision(questionID: question.id, approved: score >= 0.5, score: score))
    }
    return decisions
  }
}

/// The loaded model with its word pieces. An `actor`, so one question runs at a time.
actor ScreenNameModel {
  private struct HeavyResources {
    let model: MLModel
    let pieces: ScreenNamePieces
  }

  nonisolated(unsafe) private var heavy: HeavyResources?

  private init(model: MLModel, pieces: ScreenNamePieces) {
    heavy = HeavyResources(model: model, pieces: pieces)
  }

  deinit {
    if Thread.isMainThread {
      OffMainModelTeardown.release(&heavy)
    } else {
      heavy = nil
    }
  }

  /// Load, check the model's inputs and output, and ask it one known question.
  /// Throws `OutputClassifierError` with a closed reason.
  static func load(resourceURL: URL, computeUnits: MLComputeUnits) async throws -> ScreenNameModel {
    let (tokenizer, contract) = try await CoreMLOutputClassifier.loadTokenizer(
      resourceURL: resourceURL)
    let pieces = try ScreenNamePieces(contract: contract) { text in
      tokenizer.encode(text: text, addSpecialTokens: false)
    }
    let configuration = MLModelConfiguration()
    configuration.computeUnits = computeUnits
    let model = try await CompiledModelCache.bundledModel(
      compiled: resourceURL.appendingPathComponent("ScreenNameCheck.mlmodelc", isDirectory: true),
      package: resourceURL.appendingPathComponent("ScreenNameCheck.mlpackage", isDirectory: true),
      configuration: configuration)
    try verifyModelIO(model)
    let loaded = ScreenNameModel(model: model, pieces: pieces)
    try await loaded.selfTest()
    return loaded
  }

  /// How likely it is that the name was meant here, 0 to 1. A question that does not fit gets 0.
  func score(
    _ question: LearnedWordCheckQuestion,
    sound: (likeness: Double, heard: String, shown: String, sameConsonants: Bool)
  ) throws -> Double {
    guard let heavy else { throw ScreenNameCheck.Failure.unavailable(.inferenceError) }
    guard let input = ScreenNameCheckInput(question, sound: sound, pieces: heavy.pieces) else {
      return 0
    }
    // Core ML's own error is dropped: it can carry the request, and the request has the words.
    let answer = try? heavy.model.prediction(
      from: Self.features(input, padding: heavy.pieces.padding))
    guard let yes = answer?.featureValue(for: "yes")?.multiArrayValue, yes.count == 1,
      case let score = yes[0].doubleValue, score.isFinite
    else { throw ScreenNameCheck.Failure.unavailable(.inferenceError) }
    return score
  }

  private static func features(_ input: ScreenNameCheckInput, padding: Int) throws
    -> MLFeatureProvider
  {
    let positions = 0..<ScreenNameCheckInput.length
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

  private static func verifyModelIO(_ model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    let length = ScreenNameCheckInput.length
    let expected: [(name: String, type: MLMultiArrayDataType, count: Int)] = [
      ("ids", .int32, length), ("mask", .int32, length), ("place", .float32, length),
      ("name", .float32, length), ("num", .float32, 8),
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

  /// A made-up question. The trial copy answers 0.892; a broken model or no number is far off.
  private func selfTest() throws {
    let sentence = "Hi Sersha, Xiomara and Hygien."
    let heard = sentence.index(sentence.startIndex, offsetBy: 3)
    let question = LearnedWordCheckQuestion(
      id: 0, sentence: sentence, range: heard..<sentence.index(heard, offsetBy: 6),
      contextRange: sentence.startIndex..<sentence.endIndex, word: "Saoirse")
    let score = try? score(question, sound: (0.931, "serSa", "sErSa", true))
    guard let score, abs(score - 0.892) < 0.1 else {
      throw OutputClassifierError.disabled(.fixtureSelfTestFailed)
    }
  }
}
