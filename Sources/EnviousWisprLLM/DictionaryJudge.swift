import CoreML
import EnviousWisprCore
import Foundation
import os

/// The one owner of the dictionary model that ships in the app (#5673). One model answers two
/// questions about an edited or heard text: "is this edit a word to learn?" (`judge`) and
/// "was this learned word meant here?" (`decide`). The two scores are two separate judges: they
/// are never compared with each other.
///
/// The first question starts the load and waits for it. The wait ends at once when the calling
/// task is cancelled, so the caller's own time limit stays the only clock. Every failure throws.
/// The sentence and the words never reach a log or an error.
package final class DictionaryJudge: LearnedWordChecking, Sendable {
  package static let revision = "dj-1"
  /// Cutoffs on the raw scores.
  package static let learn: Double = 3.3652
  package static let learnWeakEvidence: Double = 5.5
  package static let meant: Double = 1.3311

  package enum Failure: Error, Equatable, Sendable {
    /// `release()` ran while the question waited for the load.
    case released
    /// The model did not load, or gave no number. The reasons are the output classifier's,
    /// because both load the same way.
    case unavailable(OutputClassifierDisabledReason)
  }

  private typealias Waiter = CheckedContinuation<any DictionaryScoring, any Error>

  private struct Load {
    let id: UUID
    let task: Task<Void, Never>
    var waiters: [UUID: Waiter] = [:]
  }

  private enum State: Sendable {
    case idle
    case loading(Load)
    case ready(any DictionaryScoring)
    /// For this run of the app: a second try would fail the same way.
    case unavailable(OutputClassifierDisabledReason)
  }

  package let armName = "dictionary_judge"
  package var identity: String { Self.revision }
  /// One model and one scale, so two scores can be compared.
  package let scoresAreComparable = true

  private let state = OSAllocatedUnfairLock(initialState: State.idle)
  private let load: @Sendable () async throws -> any DictionaryScoring
  private let onUnavailable: @Sendable (OutputClassifierDisabledReason) -> Void

  /// `resourceURL` is normally `Bundle.main.resourceURL`. `onUnavailable` runs once, off the main
  /// thread, when a load fails: never for a release or a cancel.
  package convenience init(
    resourceURL: URL?,
    onUnavailable: @escaping @Sendable (OutputClassifierDisabledReason) -> Void = { _ in }
  ) {
    self.init(
      load: {
        guard let resourceURL else { throw OutputClassifierError.disabled(.missingFile) }
        return try await DictionaryModel.load(
          resourceURL: resourceURL,
          computeUnits: Self.computeUnits(ProcessInfo.processInfo.operatingSystemVersion))
      }, onUnavailable: onUnavailable)
  }

  init(
    load: @escaping @Sendable () async throws -> any DictionaryScoring,
    onUnavailable: @escaping @Sendable (OutputClassifierDisabledReason) -> Void = { _ in }
  ) {
    self.load = load
    self.onUnavailable = onUnavailable
  }

  /// On macOS 14 a processor-only Core ML model can corrupt memory (#4376, see
  /// `BundledSpeakerModelLoader.fbankComputeUnits`), so macOS 14 may use the Neural Engine too,
  /// as the output classifier does. Never the graphics chip: on an M1 with macOS 26.6.2 its
  /// compiler ends the app on this model's 8-bit weights (#5673). The price of the Neural Engine
  /// is the first load after an update, 6.5 s on that M1, against 0.2 s on the processor.
  static func computeUnits(_ os: OperatingSystemVersion) -> MLComputeUnits {
    os.majorVersion < 15 ? .cpuAndNeuralEngine : .cpuOnly
  }

  // MARK: - Loading

  /// Starts loading in the background. Returns at once. Call it as often as you like.
  package func prepare() {
    state.withLock { state in
      guard case .idle = state else { return }
      // Utility, because the app records while this runs.
      state = .loading(startLoad(priority: .utility))
    }
  }

  /// Drops the model. A load that still runs is dropped when it ends, and the questions that
  /// waited for it fail. A failed load stays failed.
  package func release() {
    // The old state leaves the lock before it is let go.
    let old = state.withLock { state -> State in
      if case .unavailable = state { return .idle }
      let old = state
      state = .idle
      return old
    }
    if case .loading(let load) = old {
      for waiter in load.waiters.values { waiter.resume(throwing: Failure.released) }
    }
  }

  /// Whether the model is in memory now.
  package var isLoaded: Bool {
    state.withLock { state in
      guard case .ready = state else { return false }
      return true
    }
  }

  /// The load that runs now. Tests wait for its end.
  var loading: Task<Void, Never>? {
    state.withLock { state in
      guard case .loading(let load) = state else { return nil }
      return load.task
    }
  }

  /// How many questions wait for the load now. For tests.
  var waiting: Int {
    state.withLock { state in
      guard case .loading(let load) = state else { return 0 }
      return load.waiters.count
    }
  }

  private func startLoad(priority: TaskPriority) -> Load {
    let id = UUID()
    return Load(id: id, task: Task(priority: priority) { await self.finishLoading(id) })
  }

  private func finishLoading(_ id: UUID) async {
    let start = ContinuousClock.now
    let result: State
    do {
      result = .ready(try await load())
    } catch {
      result = .unavailable((error as? OutputClassifierError)?.reason ?? .modelLoadFailed)
    }
    // `nil`: `release()` came first. The result is let go here, off the main thread.
    let waiters = state.withLock { state -> [Waiter]? in
      guard case .loading(let current) = state, current.id == id else { return nil }
      state = result
      return Array(current.waiters.values)
    }
    guard let waiters else { return }
    let outcome: String
    switch result {
    case .ready(let model):
      outcome = "ready"
      for waiter in waiters { waiter.resume(returning: model) }
    case .unavailable(let reason):
      outcome = "unavailable reason=\(reason.rawValue)"
      onUnavailable(reason)
      for waiter in waiters { waiter.resume(throwing: Failure.unavailable(reason)) }
    case .idle, .loading:
      return
    }
    let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
    await AppLogger.shared.log(
      "[DictionaryJudge] \(outcome) load_ms=\(Int(milliseconds))", level: .info, category: "LLM")
  }

  /// The loaded model. Waits for the load, and stops waiting when the task is cancelled.
  private func model() async throws -> any DictionaryScoring {
    let ticket = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (waiter: Waiter) in
        let now = state.withLock { state -> Result<any DictionaryScoring, any Error>? in
          // Read under the lock: a cancel before this line is seen here, a later one finds
          // the waiter.
          if Task.isCancelled { return .failure(CancellationError()) }
          switch state {
          case .ready(let model):
            return .success(model)
          case .unavailable(let reason):
            return .failure(Failure.unavailable(reason))
          case .idle:
            var load = startLoad(priority: .userInitiated)
            load.waiters[ticket] = waiter
            state = .loading(load)
          case .loading(var load):
            load.waiters[ticket] = waiter
            state = .loading(load)
          }
          return nil
        }
        if let now { waiter.resume(with: now) }
      }
    } onCancel: {
      let waiter = state.withLock { state -> Waiter? in
        guard case .loading(var load) = state else { return nil }
        let waiter = load.waiters.removeValue(forKey: ticket)
        state = .loading(load)
        return waiter
      }
      waiter?.resume(throwing: CancellationError())
    }
  }

  // MARK: - Answers

  /// Was each learned word meant at its place? `score` is the sigmoid of the raw score.
  package func decide(_ questions: [LearnedWordCheckQuestion]) async throws
    -> [LearnedWordCheckDecision]
  {
    try await scores(questions).map { id, scores in
      LearnedWordCheckDecision(
        questionID: id, approved: scores.meant >= Self.meant,
        score: Self.probability(scores.meant))
    }
  }

  /// The sigmoid of a raw score, 0 to 1.
  package static func probability(_ score: Double) -> Double { 1 / (1 + exp(-score)) }

  /// The raw "is this a word to learn?" score of each question.
  package func learnScores(_ questions: [LearnedWordCheckQuestion]) async throws -> [Double] {
    try await scores(questions).map { $0.scores.learn }
  }

  private func scores(_ questions: [LearnedWordCheckQuestion]) async throws
    -> [(id: Int, scores: DictionaryScores)]
  {
    guard !questions.isEmpty else { return [] }
    let model = try await model()
    var out: [(id: Int, scores: DictionaryScores)] = []
    for question in questions {
      try Task.checkCancellation()
      out.append((question.id, try await model.scores(question)))
    }
    return out
  }
}

extension DictionaryJudge: CorrectionJudging {
  /// Is each edit a word to learn? The answer uses the `learn` cutoff; the caller holds weak
  /// evidence to `learnWeakEvidence` with the probability.
  package func judge(_ request: CorrectionJudgeRequest) async -> CorrectionJudgeOutcome {
    do {
      let scores = try await learnScores(request.questions)
      let decisions = zip(request.questions, scores).map { question, score in
        CorrectionJudgeDecision(
          id: question.id, isCorrection: score >= Self.learn, probability: Self.probability(score))
      }
      return .validated(decisions, for: request)
    } catch is CancellationError {
      return .bypass(.cancelled)
    } catch {
      return .bypass(.unavailable)
    }
  }
}

/// The two raw scores of one question.
struct DictionaryScores: Equatable, Sendable {
  let learn: Double
  let meant: Double
}

/// What `DictionaryJudge` asks. Tests give it their own, to decide when a load ends.
protocol DictionaryScoring: Sendable {
  func scores(_ question: LearnedWordCheckQuestion) async throws -> DictionaryScores
}

/// The loaded model with its word pieces and word table. An `actor`, so one question runs at a
/// time.
actor DictionaryModel: DictionaryScoring {
  private struct HeavyResources {
    let model: MLModel
    let tokenizer: UnigramTokenizer
    let words: WordTable
  }

  nonisolated(unsafe) private var heavy: HeavyResources?

  private init(model: MLModel, tokenizer: UnigramTokenizer, words: WordTable) {
    heavy = HeavyResources(model: model, tokenizer: tokenizer, words: words)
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
  static func load(resourceURL: URL, computeUnits: MLComputeUnits) async throws -> DictionaryModel {
    let folder = resourceURL.appendingPathComponent("DictionaryJudgeData", isDirectory: true)
    let pieces = folder.appendingPathComponent("pieces.unigram")
    let table = folder.appendingPathComponent("words.bin")
    for file in [pieces, table] where !FileManager.default.fileExists(atPath: file.path) {
      throw OutputClassifierError.disabled(.missingFile)
    }
    let tokenizer: UnigramTokenizer
    let words: WordTable
    do {
      tokenizer = try UnigramTokenizer(data: Data(contentsOf: pieces, options: .alwaysMapped))
      words = try WordTable(url: table)
    } catch {
      throw OutputClassifierError.disabled(.modelLoadFailed)
    }
    let configuration = MLModelConfiguration()
    configuration.computeUnits = computeUnits
    let model = try await CompiledModelCache.bundledModel(
      compiled: resourceURL.appendingPathComponent("DictionaryJudge.mlmodelc", isDirectory: true),
      package: resourceURL.appendingPathComponent("DictionaryJudge.mlpackage", isDirectory: true),
      configuration: configuration)
    try verifyModelIO(model)
    let loaded = DictionaryModel(model: model, tokenizer: tokenizer, words: words)
    try await loaded.selfTest()
    return loaded
  }

  /// The model's input for one question, as `scores` builds it. For the parity test.
  func input(_ question: LearnedWordCheckQuestion) throws -> DictionaryJudgeInput {
    guard let heavy else { throw DictionaryJudge.Failure.unavailable(.inferenceError) }
    return DictionaryJudgeInput(question, tokenizer: heavy.tokenizer, words: heavy.words)
  }

  func scores(_ question: LearnedWordCheckQuestion) throws -> DictionaryScores {
    let input = try input(question)
    guard let heavy else { throw DictionaryJudge.Failure.unavailable(.inferenceError) }
    // Core ML's own error is dropped: it can carry the request, and the request has the words.
    let answer = try? heavy.model.prediction(from: Self.features(input))
    guard let yes = answer?.featureValue(for: "yes")?.multiArrayValue, yes.count == 2,
      case let learn = yes[0].doubleValue, case let meant = yes[1].doubleValue,
      learn.isFinite, meant.isFinite
    else { throw DictionaryJudge.Failure.unavailable(.inferenceError) }
    return DictionaryScores(learn: learn, meant: meant)
  }

  private static func features(_ input: DictionaryJudgeInput) throws -> MLFeatureProvider {
    let positions = 0..<DictionaryJudgeInput.length
    func value<Scalar: MLShapedArrayScalar>(_ scalars: [Scalar]) -> MLFeatureValue {
      MLFeatureValue(shapedArray: MLShapedArray(scalars: scalars, shape: [1, scalars.count]))
    }
    return try MLDictionaryFeatureProvider(dictionary: [
      "ids": value(
        positions.map {
          Int32($0 < input.ids.count ? input.ids[$0] : DictionaryJudgeInput.padding)
        }),
      "mask": value(positions.map { Float($0 < input.ids.count ? 1 : 0) }),
      "place": value(positions.map { Float(input.place.contains($0) ? 1 : 0) }),
      "name": value(positions.map { Float(input.name.contains($0) ? 1 : 0) }),
      "num": value(input.num.map(Float.init)),
    ])
  }

  private static func verifyModelIO(_ model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    let length = DictionaryJudgeInput.length
    let expected: [(name: String, type: MLMultiArrayDataType, count: Int)] = [
      ("ids", .int32, length), ("mask", .float32, length), ("place", .float32, length),
      ("name", .float32, length), ("num", .float32, DictionaryJudgeInput.numberCount),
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

  /// A made-up question whose two scores are far apart, so a model with swapped or broken
  /// outputs never answers.
  private func selfTest() throws {
    let sentence = "M\u{00FC}LLER rief an"
    let end = sentence.index(sentence.startIndex, offsetBy: 6)
    let question = LearnedWordCheckQuestion(
      id: 0, sentence: sentence, range: sentence.startIndex..<end,
      contextRange: sentence.startIndex..<sentence.endIndex, word: "Mueller")
    let found = try? scores(question)
    guard let found, abs(found.learn - 7.4609) < 0.5, abs(found.meant - -1.7012) < 0.5 else {
      throw OutputClassifierError.disabled(.fixtureSelfTestFailed)
    }
  }
}
