// `internal import`: MLX appears in no public signature here, so modules that import this one
// never need MLX's C modules (Cmlx, _NumericsShims) on their own search paths.
internal import ArgmaxCore
import EnviousWisprCore
import Foundation
internal import MLX
internal import MLXLLM
internal import MLXLMCommon
internal import MLXNN
import os

/// The loaded Kev checkpoint (#3242): Qwen3.5-0.8B with its LoRA merged and the backbone
/// quantized, read through mlx-swift-lm's Qwen3.5 implementation, plus Kev's pointer head.
///
/// An actor because MLX evaluation must not interleave on one model; every question of a take is
/// answered in one batched pass, so a take costs one actor hop, not sixteen.
public actor KevWordCheckModel {
  public let contract: KevContract
  /// Every MLX buffer the model owns, in ONE releasable place (#3289). A Swift deinit body runs
  /// before stored properties are destroyed. Drop the MLX-bearing weights before clearing the cache
  /// so their buffers are eligible for cleanup (#3289).
  private struct Weights {
    let model: Qwen35Model
    let head: (qWeight: MLXArray, qBias: MLXArray, kWeight: MLXArray, kBias: MLXArray)
  }
  private struct HeavyResources {
    // periphery:ignore - holds the MLX buffers alive until the release path drops them (#3289)
    let weights: Weights?
    // periphery:ignore - held with the weights so both are released together (#3289)
    let tokenizer: ArgmaxKevTokenizer?
  }

  private struct AdmittedResources {
    let weights: Weights
    let tokenizer: ArgmaxKevTokenizer
    let temperature: Float
    let padID: Int
  }

  /// `nonisolated(unsafe)` only so `deinit` can drop them off-main: a plain actor deinit is
  /// nonisolated, and Swift 6 refuses a non-Sendable stored property there, while `isolated deinit`
  /// needs macOS 15.4 (the app supports 14). Safe because a deinit has the only reference; every
  /// other access is on the actor.
  nonisolated(unsafe) private var weights: Weights?
  nonisolated(unsafe) private var tokenizer: ArgmaxKevTokenizer?
  private let temperature: Float
  private let padID: Int
  private var scoringFailed = false
  /// Called from deinit after the cache is cleared, with MLX's active bytes before the weights were
  /// dropped and active and cache bytes after. Production passes nil; tests watch the release.
  private let onRelease: (@Sendable (_ activeBefore: Int, _ activeAfter: Int, _ cacheAfter: Int) -> Void)?

  /// MLX keeps freed GPU buffers for reuse; a take's buffers differ in shape, so an unbounded
  /// cache grows with every new length. Kev bounds it the same way for serving (1 GB for its 4B);
  /// the 0.8B's working set is far smaller.
  static let cacheLimitBytes = 128 << 20

  /// Set once, just before this process's first MLX call (#3987). Until then MLX holds no memory,
  /// and a cache clear would be MLX's first use: at quit, that built MLX's allocator while `exit()`
  /// was destroying the static map the allocator reads (ENVIOUSWISPR-7W). It means "a tracked MLX
  /// entry has begun", not "MLX finished initializing" and not "exit is safe": a load that starts
  /// as the app quits can still race `exit()` (#3939). Kev is the only MLX user in the app.
  private static let mlxUsed = OSAllocatedUnfairLock(initialState: false)

  /// Every entry that can be this process's first MLX call marks it first (#3987).
  private static func beginMLXUse() { mlxUsed.withLock { $0 = true } }

  private static let gate = QuitDrainGate()

  /// Reserves a scoped quit cleanup ticket before `drainForTermination` starts. Returns nil once
  /// a successful drain has sealed admission.
  package static func reserveQuitCleanupTicket() -> QuitDrainGate.Ticket? {
    gate.enterTicket(duringQuit: true)
  }

  /// Quit (#3939): refuse every new MLX entry, then wait a bounded time for the ones running (a
  /// take's evaluation, a load's reads, a cache clear) so `exit()` does not finalize MLX under
  /// them. Blocks the calling thread: call it last in `applicationWillTerminate`. False means the
  /// wait ran out; the process then exits as it did before this drain.
  public static func drainForTermination(timeout: TimeInterval) -> Bool {
    gate.drain(timeout: timeout)
  }

  public enum ScoringError: Error, Equatable {
    case mlxEvaluation
  }

  public enum LoadError: Error, Equatable {
    case quantizationMissing
    case headTensorMissing(String)
    case headShapeMismatch
    case padTokenMissing
    /// Asked a question after its weights were released (only reachable from deinit's own actor).
    case released
    /// The app is quitting; MLX takes no new work (#3939).
    case terminating
  }

  /// Loads the admitted folder. Throws rather than returning a half-built model: selection turns
  /// a failed load into "no checker", never into a checker that answers wrongly.
  public init(
    folder: URL,
    onRelease: (@Sendable (_ activeBefore: Int, _ activeAfter: Int, _ cacheAfter: Int) -> Void)? = nil
  ) async throws {
    let loadedContract = try KevContract.load(from: folder)
    let configData = try Data(contentsOf: folder.appendingPathComponent("config.json"))
    let configuration = try JSONDecoder().decode(Qwen35Configuration.self, from: configData)
    // Per-layer widths: kev-wc-2 keeps the token embedding at 4 bits and the layers at 5
    // (`"quantization": {"bits": 5, ..., "language_model.model.embed_tokens": {"bits": 4, ...}}`).
    // Reading only the top-level width would dequantize the embedding at the wrong width.
    guard
      try JSONDecoder().decode(BaseConfiguration.self, from: configData).perLayerQuantization
        != nil
    else { throw LoadError.quantizationMissing }
    // Admit the load before its first MLX call and release that load ticket as soon as init
    // finishes so idle checker references never stall quit drain (#3939, #4927). On admitted init
    // failure, unwind local MLX resources inside `loadAdmittedResources`, clear the cache once
    // off-main, then release the ticket.
    guard let ticket = Self.gate.enterTicket() else { throw LoadError.terminating }
    Self.beginMLXUse()
    do {
      let loaded = try await Self.loadAdmittedResources(
        folder: folder, contract: loadedContract, configuration: configuration, configData: configData
      )
      self.contract = loadedContract
      self.weights = loaded.weights
      self.tokenizer = loaded.tokenizer
      self.temperature = loaded.temperature
      self.padID = loaded.padID
      self.onRelease = onRelease
      ticket.finish()
    } catch {
      await OffMainModelTeardown.enqueue {
        Memory.clearCache()
      }.wait()
      ticket.finish()
      throw error
    }
  }

  private static func loadAdmittedResources(
    folder: URL,
    contract loadedContract: KevContract,
    configuration: Qwen35Configuration,
    configData: Data
  ) async throws -> sending AdmittedResources {
    guard
      let quantization = try JSONDecoder().decode(BaseConfiguration.self, from: configData)
        .perLayerQuantization
    else { throw LoadError.quantizationMissing }
    Memory.cacheLimit = Self.cacheLimitBytes
    let model = Qwen35Model(configuration)
    try await loadWeights(modelDirectory: folder, model: model, perLayerQuantization: quantization)
    // MLXNN modules start in training mode, and Qwen3.5's Gated DeltaNet takes its Metal kernel
    // only when not training: measured 242 ms per question with it on, 16.7 ms off (M5 Max).
    model.train(false)

    let tensors = try loadArrays(url: folder.appendingPathComponent("head.safetensors"))
    let head = (
      qWeight: try Self.tensor("q.weight", in: tensors),
      qBias: try Self.tensor("q.bias", in: tensors),
      kWeight: try Self.tensor("k.weight", in: tensors),
      kBias: try Self.tensor("k.bias", in: tensors)
    )
    guard head.qWeight.dim(0) == loadedContract.headDim,
      head.kWeight.dim(0) == loadedContract.headDim
    else { throw LoadError.headShapeMismatch }
    let temperature = try Self.tensor("temperature", in: tensors).item(Float.self)

    let tokenizer = ArgmaxKevTokenizer(
      try await AutoTokenizerWrapper.from(modelFolder: folder, strict: false))
    guard let padID = tokenizer.id(ofToken: "<|endoftext|>") else {
      throw LoadError.padTokenMissing
    }
    return AdmittedResources(
      weights: Weights(model: model, head: head), tokenizer: tokenizer, temperature: temperature,
      padID: padID)
  }

  /// A plain deinit, not `isolated deinit`: the isolated form needs macOS 15.4 and the app supports
  /// macOS 14 (#3289, found by the Release build). Extracts heavy fields off `@MainActor` via
  /// `OffMainModelTeardown` when dropped on main, destroying weights BEFORE clearing the cache.
  /// Reserves a `QuitDrainGate` cleanup ticket before dispatch and skips MLX calls if a
  /// successful quit drain has already sealed admission.
  deinit {
    let onRelease = self.onRelease
    var heavy: HeavyResources? =
      (weights != nil || tokenizer != nil)
      ? HeavyResources(weights: weights, tokenizer: tokenizer)
      : nil
    weights = nil
    tokenizer = nil
    guard let ticket = Self.gate.enterTicket(duringQuit: true) else {
      if Thread.isMainThread {
        OffMainModelTeardown.release(&heavy)
      } else {
        heavy = nil
      }
      return
    }
    let cleanup: @Sendable (_ drop: () -> Void) -> Void = { drop in
      let before = Memory.snapshot()
      drop()
      Memory.clearCache()
      let after = Memory.snapshot()
      onRelease?(before.activeMemory, after.activeMemory, after.cacheMemory)
      #if DEBUG
        let line =
          "word check model released mlx_active_before=\(before.activeMemory) mlx_cache_before=\(before.cacheMemory) mlx_active_after=\(after.activeMemory) mlx_cache_after=\(after.cacheMemory)"
        Task { await AppLogger.shared.log(line, category: "WordCheck") }
      #endif
      ticket.finish()
    }
    if Thread.isMainThread {
      if heavy != nil {
        OffMainModelTeardown.release(&heavy, duringDrop: cleanup)
      } else {
        OffMainModelTeardown.enqueue { cleanup {} }
      }
    } else {
      cleanup { heavy = nil }
    }
  }

  /// A load that throws after reading weights never produces an instance, so no deinit runs; its
  /// arrays are freed as the initializer unwinds and their buffers wait in MLX's cache. The runtime
  /// calls this in its load failure path (#3289) and at quit (#3853).
  ///
  /// Returns false, without calling MLX, while no MLX entry has begun in this process or when
  /// quit drain has already sealed admission (#3987).
  @discardableResult
  public static func releaseCachedBuffers() -> Bool {
    guard mlxUsed.withLock({ $0 }) else { return false }
    guard gate.enter(duringQuit: true) else { return false }
    defer { gate.leave() }
    Memory.clearCache()
    return true
  }

  /// Clears MLX's cache when running under an existing quit reservation ticket without opening
  /// a second gate entry. Skips MLX if MLX has never been initialized in this process (#3987).
  @discardableResult
  package static func releaseCachedBuffersUnderExistingReservation() -> Bool {
    guard mlxUsed.withLock({ $0 }) else { return false }
    Memory.clearCache()
    return true
  }

  /// MLX's active and cached bytes, or `nil` when quit admission is closed/sealed.
  public static func memorySnapshotIfPermitted() -> (active: Int, cache: Int)? {
    guard gate.enter() else { return nil }
    defer { gate.leave() }
    beginMLXUse()  // reading MLX's memory builds its allocator (#3987)
    let snapshot = Memory.snapshot()
    return (snapshot.activeMemory, snapshot.cacheMemory)
  }

  /// MLX's active and cached bytes, numbers only, for DEBUG log lines.
  public static func memorySnapshotForLog() -> (active: Int, cache: Int) {
    memorySnapshotIfPermitted() ?? (0, 0)
  }

  private static func tensor(_ name: String, in tensors: [String: MLXArray]) throws -> MLXArray {
    guard let value = tensors[name] else { throw LoadError.headTensorMissing(name) }
    return value
  }

  /// One throwaway question. MLX compiles its Metal kernels on first use; measured live, the
  /// first real take after a load spent 1.2 s there and ran out the step's answer deadline,
  /// while the next take answered in 32 ms (#3242). Run before the model is handed to a take.
  public func warmUp() throws {
    _ = try probabilities(forStates: [
      KevEncoding.stateText(
        listedWord: "Tuist", asWritten: "Run twist generate first.",
        withListedWord: "Run Tuist generate first.", changedFrom: "twist")
    ])
  }

  static func checkedRead(_ makeProbabilities: () -> MLXArray) throws -> [Float] {
    do {
      return try withError { error in
        let probabilities = makeProbabilities()
        try error.check()
        eval(probabilities)
        try error.check()
        return probabilities.asArray(Float.self)
      }
    } catch is MLXError {
      throw ScoringError.mlxEvaluation
    }
  }

  /// p(the speaker said the listed word) for each state, in order. One right-padded batch: pads
  /// sit after every real token and both layer kinds are causal, so no real token sees a pad.
  public func probabilities(forStates states: [String]) throws -> [Double] {
    guard !states.isEmpty else { return [] }
    guard Self.gate.enter() else { throw LoadError.terminating }
    defer { Self.gate.leave() }
    guard !scoringFailed else { throw ScoringError.mlxEvaluation }
    guard let weights, let tokenizer else { throw LoadError.released }
    let model = weights.model
    let head = weights.head
    let encoded = try states.map {
      try KevEncoding.encode(
        state: $0, question: contract.question, tokens: contract.specialTokens,
        tokenizer: tokenizer)
    }
    let length = encoded.map(\.ids.count).max() ?? 0
    let flat = encoded.flatMap { $0.ids + Array(repeating: padID, count: length - $0.ids.count) }
    let batch = MLXArray(flat.map { Int32($0) }, [encoded.count, length])
    let hidden = model.languageModel.model(batch, cache: nil).asType(.float32)  // [B, L, d]
    let scale = 1 / Float(Double(contract.headDim).squareRoot())
    var result: [Double] = []
    result.reserveCapacity(encoded.count)
    for (row, question) in encoded.enumerated() {
      let rowHidden = hidden[row]
      let decide = rowHidden[question.decide]
      let options = rowHidden[MLXArray(question.options.map { Int32($0) })]
      let q = matmul(decide, head.qWeight.T) + head.qBias
      let k = matmul(options, head.kWeight.T) + head.kBias
      let logits = matmul(k, q) * scale / temperature
      let p: [Float]
      do {
        p = try Self.checkedRead { softmax(logits) }
      } catch let error as ScoringError {
        scoringFailed = true
        throw error
      }
      result.append(Double(p[1]))  // options are [no, yes]
    }
    return result
  }
}

/// Qwen's tokenizer through ArgmaxCore's public wrapper.
struct ArgmaxKevTokenizer: KevTokenizing {
  let wrapper: TokenizerWrapper

  init(_ wrapper: TokenizerWrapper) { self.wrapper = wrapper }

  func ids(for text: String) -> [Int] { wrapper.encode(text: text, addSpecialTokens: false) }
  func id(ofToken token: String) -> Int? { wrapper.convertTokenToId(token) }
}
