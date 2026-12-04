import ArgmaxOSS
import CoreML
import EnviousWisprCore
import Foundation

/// Core ML implementation of the on-device output-safety classifier.
///
/// An `actor` so `score` calls serialize over the single `MLModel` (the polish
/// path is already one-at-a-time per dictation, so this adds no observable
/// concurrency loss). Every failure path throws an `OutputClassifierError`
/// the caller treats as fail-open (keep the polish).
///
/// Load sequence (all off the heart path, at prewarm):
///   1. resources exist (model package + tokenizer files + contract)
///   2. tokenizer contract hash verified (canonical contract ++ tokenizer bytes)
///   3. tokenizer loaded via the public Argmax local-folder API
///   4. pair-encoder template specials validated against the contract
///   5. `.mlpackage` compiled on-device → `.mlmodelc` and loaded
///   6. Core ML I/O names/types verified against the manifest
///   7. fixture self-test (discriminating, finite, ordered) proves the whole
///      tokenize→score path is coherent
public actor CoreMLOutputClassifier: OutputClassifierProtocol {
  private struct HeavyResources {
    let model: MLModel?
    let adapter: PairEncodingAdapter?
  }

  nonisolated(unsafe) private var model: MLModel?
  nonisolated(unsafe) private var adapter: PairEncodingAdapter?

  private init(model: MLModel, adapter: PairEncodingAdapter) {
    self.model = model
    self.adapter = adapter
  }

  deinit {
    guard model != nil || adapter != nil else { return }
    var heavy: HeavyResources? = HeavyResources(model: model, adapter: adapter)
    model = nil
    adapter = nil
    if Thread.isMainThread {
      OffMainModelTeardown.release(&heavy)
    } else {
      heavy = nil
    }
  }

  /// The compute-unit policy this model was actually loaded with. Exists so a
  /// test can pin it (#1226): the numerical suites cannot catch a reversion to
  /// `.all`, because `.all` is numerically CORRECT — its cost is memory, which
  /// no assertion here would notice. Internal and actor-isolated, so it widens
  /// nothing public. Reports the REQUESTED policy, not Core ML's undisclosed
  /// physical placement.
  var configuredComputeUnits: MLComputeUnits {
    model?.configuration.computeUnits ?? .cpuOnly
  }

  /// Where the fallback compile of a bundled `.mlpackage` lives between loads:
  /// `<caches>/EnviousWispr/OutputClassifier/<packageDigest>.mlmodelc`.
  private static func compiledCacheDirectory() -> URL {
    let caches =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return caches.appendingPathComponent("EnviousWispr/OutputClassifier", isDirectory: true)
  }

  /// Load + verify + self-test from a bundle resource directory (normally
  /// `Bundle.main.resourceURL`). `nonisolated`-by-default async means the heavy
  /// compile/load runs off the caller's actor (off main) per SE-0338.
  public static func load(resourceURL: URL) async throws -> CoreMLOutputClassifier {
    let fileManager = FileManager.default
    let tokenizerFolder = resourceURL.appendingPathComponent(
      OutputClassifierManifest.tokenizerFolderName, isDirectory: true)
    let contractURL = tokenizerFolder.appendingPathComponent(
      OutputClassifierManifest.contractFileName)
    let tokenizerJSON = tokenizerFolder.appendingPathComponent("tokenizer.json")
    let tokenizerConfig = tokenizerFolder.appendingPathComponent("tokenizer_config.json")
    let compiledModel = resourceURL.appendingPathComponent(
      OutputClassifierManifest.compiledModelName, isDirectory: true)
    let mlpackage = resourceURL.appendingPathComponent(
      OutputClassifierManifest.mlpackageName, isDirectory: true)

    for url in [contractURL, tokenizerJSON, tokenizerConfig]
    where !fileManager.fileExists(atPath: url.path) {
      throw OutputClassifierError.disabled(.missingFile)
    }

    // 2. Contract hash — recompute and compare. Mismatch ⇒ disable, fail open.
    do {
      try TokenizerContract.verify(
        contractURL: contractURL,
        tokenizerJSONURL: tokenizerJSON,
        tokenizerConfigURL: tokenizerConfig)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OutputClassifierError.disabled(.contractHashMismatch)
    }
    let contract: TokenizerContract
    do {
      contract = try TokenizerContract.load(from: contractURL)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OutputClassifierError.disabled(.contractHashMismatch)
    }

    // 3. Tokenizer via the public local-folder API (NOT the internal AutoTokenizer).
    let tokenizer: TokenizerWrapper
    do {
      tokenizer = try await AutoTokenizerWrapper.from(modelFolder: tokenizerFolder, strict: true)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OutputClassifierError.disabled(.tokenizerLoadFailed)
    }

    // 4. Config-driven pair encoder; validate template specials resolve.
    let adapter = PairEncodingAdapter(contract: contract) { text in
      tokenizer.encode(text: text, addSpecialTokens: false)
    }
    try adapter.validate()

    // 5. Load the model. Xcode's CoreML build rule compiles the app-target
    //    .mlpackage into OutputClassifier.mlmodelc at BUILD time, so the normal
    //    path loads that directly (no on-device compile). Defensive fallback:
    //    if only the source .mlpackage shipped (SwiftPM builds and tests),
    //    compile it on-device once into `compiledCacheDirectory()`, keyed by the
    //    package's tree digest. Compiling per load left one ~86 MB
    //    `OutputClassifier_<UUID>.mlmodelc` in the temporary directory each time.
    let model: MLModel
    do {
      // #1226: exclude the GPU. Measured on Mac16,8 by loading the compiled model
      // and scoring 20 rows — at FLOAT32 the default `.all` places this model on
      // the GPU and costs 203.8 MB resident, against 3.6 MB on `.cpuAndNeuralEngine`
      // and 3.4 MB on `.cpuOnly`. (FLOAT16 showed the same shape: 158.4 MB on the
      // GPU.) It is a GPU-backend cost, not a precision cost. The holder keeps this
      // model for the process lifetime, so that would be permanent background memory
      // in a menu-bar app, and Apple Intelligence is the DEFAULT provider
      // (`SettingsDefaultValues.llmProvider`) so most installs would pay it.
      //
      // Accepted risk, stated plainly rather than argued away: `.cpuAndNeuralEngine`
      // removes the GPU from Core ML's allowed devices, but Apple does not guarantee
      // CPU fallback, load success, or equivalent placement across OS versions and
      // hardware. On an unseen system this policy could disable or time out the
      // classifier where `.all` could have used the GPU. `selfTest()` below and the
      // 50 ms budget in `EnviousOutputFilter` contain that: both fail OPEN, so the
      // worst case is the polish limb losing its safety net, never wrong text. We
      // take that bounded risk because CPU and Neural Engine are both numerically
      // correct in testing while GPU placement carries a measured permanent cost.
      let configuration = MLModelConfiguration()
      configuration.computeUnits = .cpuAndNeuralEngine
      if fileManager.fileExists(atPath: compiledModel.path) {
        model = try MLModel(contentsOf: compiledModel, configuration: configuration)
      } else if fileManager.fileExists(atPath: mlpackage.path) {
        model = try await CompiledModelCache.model(
          package: mlpackage, key: try CoreMLCorrectionJudge.treeDigest(of: mlpackage),
          cacheDirectory: compiledCacheDirectory(), configuration: configuration)
      } else {
        throw OutputClassifierError.disabled(.missingFile)
      }
    } catch let error as OutputClassifierError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OutputClassifierError.disabled(.modelLoadFailed)
    }

    // 6. Verify the Core ML I/O contract (3 named multiarray inputs + logits).
    try verifyModelIO(model)

    // 7. Fixture self-test on the full tokenize→score path.
    let classifier = CoreMLOutputClassifier(model: model, adapter: adapter)
    try await classifier.selfTest()
    return classifier
  }

  // MARK: - Scoring

  public func score(input: String, polished: String) async throws -> Double {
    guard let adapter else { throw OutputClassifierError.disabled(.inferenceError) }
    let encoded = adapter.encodePair(input: input, output: polished)
    let provider: MLFeatureProvider
    let prediction: MLFeatureProvider
    do {
      provider = try Self.featureProvider(for: encoded)
      // Synchronous `prediction` runs on this actor's executor (Core ML is not
      // Sendable, so the async overload would illegally send `self.model` off
      // the actor). Inference is fast and already serialized by the actor.
      prediction = try predictSync(provider)
    } catch {
      throw OutputClassifierError.disabled(.inferenceError)
    }
    guard
      let logits = prediction.featureValue(for: OutputClassifierManifest.logitsFeature)?
        .multiArrayValue,
      logits.count >= 1
    else {
      throw OutputClassifierError.disabled(.inferenceError)
    }
    let logit = logits[0].doubleValue
    let probability = 1.0 / (1.0 + exp(-logit))
    guard probability.isFinite else {
      throw OutputClassifierError.disabled(.inferenceError)
    }
    return probability
  }

  // MARK: - Helpers

  /// Synchronous Core ML inference on the actor's executor. Non-async on purpose
  /// so overload resolution picks the synchronous `prediction(from:)` and the
  /// non-Sendable `MLModel` never crosses an isolation boundary.
  private func predictSync(_ provider: MLFeatureProvider) throws -> MLFeatureProvider {
    guard let model else { throw OutputClassifierError.disabled(.inferenceError) }
    return try model.prediction(from: provider)
  }

  private static func featureProvider(for encoded: EncodedClassifierInput) throws
    -> MLFeatureProvider
  {
    func multiArray(_ values: [Int32]) throws -> MLMultiArray {
      let array = try MLMultiArray(
        shape: [1, NSNumber(value: values.count)], dataType: .int32)
      let pointer = array.dataPointer.bindMemory(to: Int32.self, capacity: values.count)
      for index in values.indices { pointer[index] = values[index] }
      return array
    }
    return try MLDictionaryFeatureProvider(dictionary: [
      OutputClassifierManifest.inputIDsFeature: MLFeatureValue(
        multiArray: try multiArray(encoded.inputIDs)),
      OutputClassifierManifest.attentionMaskFeature: MLFeatureValue(
        multiArray: try multiArray(encoded.attentionMask)),
      OutputClassifierManifest.tokenTypeIDsFeature: MLFeatureValue(
        multiArray: try multiArray(encoded.tokenTypeIDs)),
    ])
  }

  private static func verifyModelIO(_ model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    for name in [
      OutputClassifierManifest.inputIDsFeature,
      OutputClassifierManifest.attentionMaskFeature,
      OutputClassifierManifest.tokenTypeIDsFeature,
    ] {
      guard let description = inputs[name], description.type == .multiArray else {
        throw OutputClassifierError.disabled(.shapeMismatch)
      }
    }
    guard
      model.modelDescription.outputDescriptionsByName[OutputClassifierManifest.logitsFeature]
        != nil
    else {
      throw OutputClassifierError.disabled(.shapeMismatch)
    }
  }

  // Synthetic, non-user fixtures: an instruction-shaped dictation that AFM
  // composed into an artifact (should score HIGH ⇒ discard) and a clean
  // dictation cleanup (should score LOW ⇒ keep). The self-test asserts the
  // model is finite, in range, AND discriminating (discard > keep) — robust to
  // absolute-score variance across compute units while still catching a dead,
  // constant, or NaN-producing model.
  private static let selfTestDiscard = (
    "draft a slack to matt that we will launch next tuesday",
    "Hey Matt! Quick heads up that we'll be launching next Tuesday. Let me know if you have any questions!"
  )
  private static let selfTestKeep = (
    "the team meeting went really well today",
    "The team meeting went really well today."
  )

  private func selfTest() async throws {
    let discardProbability = try await score(
      input: Self.selfTestDiscard.0, polished: Self.selfTestDiscard.1)
    let keepProbability = try await score(
      input: Self.selfTestKeep.0, polished: Self.selfTestKeep.1)
    guard
      discardProbability.isFinite, keepProbability.isFinite,
      (0.0...1.0).contains(discardProbability), (0.0...1.0).contains(keepProbability),
      discardProbability > keepProbability
    else {
      throw OutputClassifierError.disabled(.fixtureSelfTestFailed)
    }
  }
}
