import ArgmaxOSS
import CoreML
import CryptoKit
import EnviousWisprCore
import Foundation

// MARK: - Core ML correction judge (#996 chunk 5h, shipped in phase D)
//
// Runs a LOCKED, EXAMINED edit-judge package. Two callers: production
// (`LearnFromEditsWiring`), which loads the self-contained folder the delivery
// layer admitted (phase D) and publishes the judge only when
// `CorrectionJudgeArmSelection` qualifies its identity; and the Debug UAT door,
// which loads an unshipped candidate's export named by
// `EW_LEARN_FROM_EDITS_JUDGE_EXPORT`. Until phase D this whole file was
// Debug-only; the loader, the identity binding and the judge are now Release
// code, and only the env-var door and the app.log mirror stay under DEBUG.
//
// What it reuses from the shipped classifier stack, and what it does not:
// `TokenizerContract` + `PairEncodingAdapter` + the strict tokenizer loader
// encode the pair exactly as `train_edit_judge.py` did (`Edit: original →
// replacement` / `Sentence: pasted`; the contract adds the prefixes).
// `CoreMLOutputClassifier.load` is NOT used: its file names, one-logit
// sigmoid and safety-classifier self-test belong to another model. This
// model has two logits over `[notCorrection, correction]` and the decision
// rule `vocabulary_correction := p[1] >= detection_threshold; safe_alias :=
// false`, all read from the export's own `training-manifest-shaped.json`
// and checked before the judge is published.

package actor CoreMLCorrectionJudge: CorrectionJudging {

  package enum LoadFailure: Error, Equatable {
    case missingFile(String)
    case manifestInvalid(String)
    case verificationNotClean(String)
    case contractMismatch
    /// The loaded judge is not the one the manifest describes; the check names how.
    case identityMismatch(IdentityCheck)
    case contractUnsupported
    case tokenizerLoadFailed
    case modelLoadFailed
    case modelIOMismatch

    /// A closed, content-free cause for Sentry (#3105). The associated
    /// strings carry paths and messages, so they never leave the log.
    package var causeCode: String {
      switch self {
      case .missingFile: "missing_file"
      case .manifestInvalid: "manifest_invalid"
      case .verificationNotClean: "verification_not_clean"
      case .contractMismatch: "contract_mismatch"
      case .identityMismatch: "identity_mismatch"
      case .contractUnsupported: "contract_unsupported"
      case .tokenizerLoadFailed: "tokenizer_load_failed"
      case .modelLoadFailed: "model_load_failed"
      case .modelIOMismatch: "model_io_mismatch"
      }
    }
  }

  /// Which identity check refused the load (#3342). Closed and content-free, so
  /// it goes to Sentry as `identity_check` beside the one `identity_mismatch` cause.
  package enum IdentityCheck: String, Sendable, CaseIterable {
    case configSHA256 = "config_sha256"
    case decisionConfigCanonical = "decision_config_canonical"
    case verificationExecutionIdentity = "verification_execution_identity"
    case verificationPackageSHA256 = "verification_package_sha256"
    /// The tokenizer folder's bytes on disk.
    case tokenizerTree = "tokenizer_tree"
    /// The `.mlpackage` folder's bytes on disk.
    case packageTree = "package_tree"
    /// The tokenizer's own output, not its bytes (`verifyLeadingMetaspace`).
    case leadingMetaspace = "leading_metaspace"
  }

  /// Why a prediction became `.bypass(.malformed)` (#3105). The caller sees
  /// only the bypass; the cause goes to `malformedObserver`, never the
  /// prediction error itself (its request carries the user's words).
  package enum MalformedCause: String, Sendable, CaseIterable {
    case missingLogits = "missing_logits"
    case predictionThrew = "prediction_threw"
    case invalidProbability = "invalid_probability"
  }

  /// The export's own decision configuration, decoded from
  /// `training-manifest-shaped.json` and validated by `load`.
  package struct DecisionConfig: Equatable, Sendable {
    package let objective: String
    package let classOrder: [String]
    package let decisionRule: String
    package let detectionThreshold: Double
    package let contractSHA256: String
    package let packageSHA256: String
    /// How the edit side of the pair is written; `decision_config.encoding.pair_input`
    /// (inside the config the identity digest binds), `.plain` when absent
    /// (every export before #3105).
    package var pairInputForm: PairInputForm = .plain
  }

  /// The edit text the model was trained on. The export names it, so each
  /// model gets its own form and the app has no table of its own (#3105).
  package enum PairInputForm: String, Equatable, Sendable {
    /// `original → replacement`.
    case plain
    /// `original → replacement | o r i g i n a l → r e p l a c e m e n t`:
    /// both sides again, NFC-normalised, one Unicode scalar per item joined by
    /// a space, exactly Python's `" ".join(unicodedata.normalize("NFC", w))`.
    case spell
  }

  /// What `load` verified, for the receipt and the activation log line.
  package struct Identity: Equatable, Sendable {
    package let exportDirectory: URL
    package let mlpackage: URL
    package let tokenizerFolder: URL
    package let contract: URL
    package let threshold: Double
    package let executionIdentity: [String: String]
    package var pairInputForm: PairInputForm = .plain
  }

  package static let expectedObjective = "detection"
  package static let expectedClassOrder = ["notCorrection", "correction"]
  package static let expectedDecisionRule =
    "vocabulary_correction := p[1] >= detection_threshold; safe_alias := false"
  package static let manifestFileName = "training-manifest-shaped.json"
  package static let verificationFileName = "verification.json"
  package static let contractFileName = "tokenizer-contract.json"
  /// The tokenizer folder's name inside a DELIVERED folder (phase D staging).
  package static let deliveredTokenizerFolderName = "tokenizer"
  package static let inputIDsFeature = "input_ids"
  package static let attentionMaskFeature = "attention_mask"
  package static let logitsFeature = "logits"

  private struct HeavyResources {
    let model: MLModel?
    let adapter: PairEncodingAdapter?
  }

  private enum ClosedError: Error {
    case closed
  }

  package nonisolated let identity: Identity
  nonisolated(unsafe) private var model: MLModel?
  nonisolated(unsafe) private var adapter: PairEncodingAdapter?
  private var isClosed = false
  private var shutDownTask: Task<Void, Never>?
  private let malformedObserver: (@Sendable (MalformedCause) -> Void)?

  /// Synchronous Core ML inference on the actor's executor: non-async on
  /// purpose so overload resolution picks `prediction(from:)` and the
  /// non-Sendable `MLModel` never crosses an isolation boundary (the same
  /// shape `CoreMLOutputClassifier.predictSync` uses).
  private func predictSync(_ provider: MLFeatureProvider) throws -> MLFeatureProvider {
    guard !isClosed, let model else { throw ClosedError.closed }
    return try model.prediction(from: provider)
  }

  private init(
    identity: Identity, model: MLModel, adapter: PairEncodingAdapter,
    malformedObserver: (@Sendable (MalformedCause) -> Void)?
  ) {
    self.identity = identity
    self.model = model
    self.adapter = adapter
    self.malformedObserver = malformedObserver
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

  // MARK: Load

  /// Reads the export directory, validates every claim it makes about itself,
  /// loads the tokenizer and the model, and returns a judge only when all of
  /// it holds. Throws a typed `LoadFailure`; the composition root turns any
  /// throw into "no override", so the watcher reports `model_unavailable`.
  /// Where compiled models live between launches: `<caches>/EnviousWispr/
  /// EditJudge/<runtimeABI>/<packageSHA>.mlmodelc`. Keyed by the package's own
  /// tree digest, so a different package can never be served a stale compile;
  /// recreatable, so deleting it costs one compile; OUTSIDE the delivered
  /// folder, whose admission is exhaustive (phase D grounded review). Removal
  /// deletes it with the delivered bytes (`removeCompiledModels`).
  package static let compiledRuntimeABI = "coreml-edit-judge-v1"

  package static func defaultCompiledCacheDirectory() -> URL {
    let caches =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return caches.appendingPathComponent("EnviousWispr/EditJudge/\(compiledRuntimeABI)", isDirectory: true)
  }

  /// Delete every compiled model this ABI cached. Called before the delivered
  /// bytes are removed; nothing there is success, a failed delete throws so
  /// removal can never report success while a model-sized cache remains.
  package static func removeCompiledModels(cacheDirectory: URL = defaultCompiledCacheDirectory()) throws {
    guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return }
    try FileManager.default.removeItem(at: cacheDirectory)
  }

  package static func load(
    exportDirectory: URL, compiledCacheDirectory: URL = defaultCompiledCacheDirectory(),
    malformedObserver: (@Sendable (MalformedCause) -> Void)? = nil
  ) async throws -> CoreMLCorrectionJudge {
    let fm = FileManager.default
    let manifestURL = exportDirectory.appendingPathComponent(manifestFileName)
    let verificationURL = exportDirectory.appendingPathComponent(verificationFileName)
    for url in [manifestURL, verificationURL] where !fm.fileExists(atPath: url.path) {
      throw LoadFailure.missingFile(url.lastPathComponent)
    }
    let manifest = try readJSONObject(manifestURL)
    let config = try decisionConfig(from: manifest)
    try validate(config)
    // The receipt is parsed once and shared by both of its checks; it is
    // released (nil) right after identity verification.
    var verificationReceipt: [String: Any]? = try readJSONObject(verificationURL)
    try validateVerification(verificationReceipt ?? [:], threshold: config.detectionThreshold)

    // Three layouts, checked in this order. (1) A DELIVERED folder (#996
    // phase D): `scripts/build-edit-judge-delivery-manifest.py` stages the
    // export plus `tokenizer-contract.json` and `tokenizer/` beside it, so a
    // user's installed copy is self-contained and the manifest's absolute
    // training-machine paths are never consulted. (2) The trainer's paths,
    // honoured when they exist on this machine. (3) The trainer's layout,
    // where the run directory is three levels up from `exports/<export>/fp32/`
    // (the Debug UAT door).
    let runDirectory = exportDirectory
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let deliveredContract = exportDirectory.appendingPathComponent(contractFileName)
    let deliveredTokenizer = exportDirectory.appendingPathComponent(
      deliveredTokenizerFolderName, isDirectory: true)
    let contractURL =
      fm.fileExists(atPath: deliveredContract.path)
      ? deliveredContract
      : existingPath(manifest["contract"] as? String)
        ?? runDirectory.appendingPathComponent(contractFileName)
    let tokenizerFolder =
      fm.fileExists(atPath: deliveredTokenizer.appendingPathComponent("tokenizer.json").path)
      ? deliveredTokenizer
      : existingPath(manifest["tokenizer"] as? String)
        ?? runDirectory.appendingPathComponent("checkpoint/tokenizer", isDirectory: true)
    let mlpackage = try firstMLPackage(in: exportDirectory)
    for url in [contractURL, tokenizerFolder.appendingPathComponent("tokenizer.json")]
    where !fm.fileExists(atPath: url.path) {
      throw LoadFailure.missingFile(url.lastPathComponent)
    }

    // Every artifact the judge will run is bound to the manifest by digest
    // BEFORE anything is loaded (review r1): the contract by its bytes, the
    // tokenizer folder and the model package by the trainer's tree digest,
    // the decision configuration by its canonical form, and the verification
    // receipt by the same execution identity. A substituted model, tokenizer
    // or rule keeps neither the manifest identity nor the activation line.
    let contractData = try Data(contentsOf: contractURL)
    guard sha256Hex(contractData) == config.contractSHA256 else { throw LoadFailure.contractMismatch }
    try verifyIdentity(
      manifest: manifest, verification: verificationReceipt ?? [:], config: config,
      mlpackage: mlpackage, tokenizerFolder: tokenizerFolder)
    verificationReceipt = nil
    let contract: TokenizerContract
    do {
      contract = try JSONDecoder().decode(TokenizerContract.self, from: contractData)
    } catch {
      throw LoadFailure.contractUnsupported
    }

    let tokenizer: TokenizerWrapper
    do {
      tokenizer = try await AutoTokenizerWrapper.from(modelFolder: tokenizerFolder, strict: true)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw LoadFailure.tokenizerLoadFailed
    }
    // Review r1 found real drift: this tokenizer's `Metaspace` pre-tokenizer
    // declares `prepend_scheme: "always"`, which the vendored stack does not
    // honour, so "Edit: …" tokenized as `Edit` (4597) where the training
    // pipeline and the parity-checked upstream stack produced `▁Edit`
    // (18438). Prepending one space before encoding restores the leading
    // metaspace. Decided from the tokenizer's own file, then PROVED against
    // its vocabulary before the judge is published: the first id must be the
    // metaspace form, or the load fails rather than judging on wrong inputs.
    let encode: @Sendable (String) -> [Int]
    do {
      // One app-side parse of tokenizer.json, scoped so the dictionary is
      // released before model loading is awaited.
      let tokenizerJSON = try readJSONObject(tokenizerFolder.appendingPathComponent("tokenizer.json"))
      let prepends = metaspacePrependsAlways(tokenizerJSON: tokenizerJSON)
      encode = { text in
        tokenizer.encode(text: prepends ? " " + text : text, addSpecialTokens: false)
      }
      try verifyLeadingMetaspace(tokenizerJSON: tokenizerJSON, contract: contract, encode: encode)
    }
    let adapter = PairEncodingAdapter(contract: contract, encode: encode)
    do {
      try adapter.validate()
    } catch {
      throw LoadFailure.contractUnsupported
    }

    // The export is an uncompiled `.mlpackage`; compiling on device is the
    // normal path for a file that never went through the app's build. CPU
    // and Neural Engine only, the same placement policy as the shipped
    // classifier and the placement `verification.json` measured. The compiled
    // form is cached by package digest (see `defaultCompiledCacheDirectory`);
    // a cached compile that no longer loads is deleted and compiled once more,
    // so a corrupt cache costs one compile and never a stuck judge.
    let configuration = MLModelConfiguration()
    configuration.computeUnits = .cpuAndNeuralEngine
    let model = try await compiledModel(
      package: mlpackage, packageSHA256: config.packageSHA256,
      cacheDirectory: compiledCacheDirectory, configuration: configuration)
    try verifyModelIO(model)

    let executionIdentity =
      (manifest["execution_identity"] as? [String: Any])?
      .compactMapValues { $0 as? String } ?? [:]
    let identity = Identity(
      exportDirectory: exportDirectory, mlpackage: mlpackage, tokenizerFolder: tokenizerFolder,
      contract: contractURL, threshold: config.detectionThreshold,
      executionIdentity: executionIdentity.merging(
        ["arm": "classifier", "package_sha256": config.packageSHA256]
      ) { a, _ in a },
      pairInputForm: config.pairInputForm)
    return CoreMLCorrectionJudge(
      identity: identity, model: model, adapter: adapter, malformedObserver: malformedObserver)
  }

  /// The ONE digest qualification binds (phase D grounded review, Q3c): the
  /// package, the tokenizer and the decision configuration, which the loader
  /// verified independently, folded into one canonical line. A qualification
  /// written from an exam receipt carries this same value, so a package that
  /// passed with one tokenizer or threshold cannot serve with another.
  package static func classifierIdentityDigest(
    packageSHA256: String, tokenizerSHA256: String, configSHA256: String
  ) -> String {
    let material = "package_sha256=\(packageSHA256)\ntokenizer_sha256=\(tokenizerSHA256)\nconfig_sha256=\(configSHA256)\n"
    return sha256Hex(Data(material.utf8))
  }

  /// This loaded judge's `classifierIdentityDigest`, or nil when the manifest
  /// did not carry all three parts (then nothing can qualify it).
  package nonisolated var classifierIdentityDigest: String? {
    let id = identity.executionIdentity
    guard let package = id["package_sha256"], let tokenizer = id["tokenizer_sha256"],
      let config = id["config_sha256"]
    else { return nil }
    return Self.classifierIdentityDigest(
      packageSHA256: package, tokenizerSHA256: tokenizer, configSHA256: config)
  }

  /// Load the compiled model from the cache, or compile the package into the
  /// cache first (`CompiledModelCache`). Delivery's eviction cannot reach
  /// this cache (it lives outside the install directory), so the cache prunes
  /// superseded compiles itself. Any failure but cancellation is
  /// `modelLoadFailed`.
  private static func compiledModel(
    package: URL, packageSHA256: String, cacheDirectory: URL, configuration: MLModelConfiguration
  ) async throws -> MLModel {
    do {
      return try await CompiledModelCache.model(
        package: package, key: packageSHA256, cacheDirectory: cacheDirectory,
        configuration: configuration)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw LoadFailure.modelLoadFailed
    }
  }

  // MARK: Identity

  /// `train_edit_judge.tree_digest`, exactly: every regular file under the
  /// folder, sorted by path components (Python's `PurePath` order, which is
  /// not plain string order once a name contains characters below `/`),
  /// hashing the relative POSIX path bytes then the file bytes.
  package static func treeDigest(of directory: URL) throws -> String {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
      throw LoadFailure.missingFile(directory.lastPathComponent)
    }
    var files: [(components: [[UInt8]], relative: String, url: URL)] = []
    let base = directory.standardizedFileURL.path
    for case let url as URL in enumerator {
      guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
      let full = url.standardizedFileURL.path
      guard full.hasPrefix(base + "/") else { continue }
      let relative = String(full.dropFirst(base.count + 1))
      files.append((relative.split(separator: "/").map { Array($0.utf8) }, relative, url))
    }
    files.sort { a, b in a.components.lexicographicallyPrecedes(b.components) { $0.lexicographicallyPrecedes($1) } }
    var hasher = SHA256()
    for file in files {
      hasher.update(data: Data(file.relative.utf8))
      hasher.update(data: try Data(contentsOf: file.url))
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  package static func verifyIdentity(
    manifest: [String: Any], verification: [String: Any], config: DecisionConfig,
    mlpackage: URL, tokenizerFolder: URL
  ) throws {
    guard let identity = manifest["execution_identity"] as? [String: Any],
      let checkpoint = identity["checkpoint_sha256"] as? String,
      let tokenizerSHA = identity["tokenizer_sha256"] as? String,
      let configSHA = identity["config_sha256"] as? String
    else { throw LoadFailure.manifestInvalid("execution_identity") }
    // The decision configuration: its canonical form hashes to the identity
    // AND decodes to the same object the loader read.
    guard let canonical = manifest["decision_config_canonical"] as? String else {
      throw LoadFailure.manifestInvalid("decision_config_canonical missing")
    }
    guard sha256Hex(Data(canonical.utf8)) == configSHA else { throw LoadFailure.identityMismatch(.configSHA256) }
    guard let canonicalObject = try? JSONSerialization.jsonObject(with: Data(canonical.utf8)) as? [String: Any],
      let decisionObject = manifest["decision_config"] as? [String: Any],
      (canonicalObject as NSDictionary).isEqual(to: decisionObject)
    else { throw LoadFailure.identityMismatch(.decisionConfigCanonical) }
    // The verification receipt describes THIS identity.
    guard let verified = verification["execution_identity"] as? [String: Any],
      verified["checkpoint_sha256"] as? String == checkpoint,
      verified["tokenizer_sha256"] as? String == tokenizerSHA,
      verified["config_sha256"] as? String == configSHA
    else { throw LoadFailure.identityMismatch(.verificationExecutionIdentity) }
    guard verification["package_sha256"] as? String == config.packageSHA256 else {
      throw LoadFailure.identityMismatch(.verificationPackageSHA256)
    }
    // The bytes on disk.
    guard try treeDigest(of: tokenizerFolder) == tokenizerSHA else { throw LoadFailure.identityMismatch(.tokenizerTree) }
    guard try treeDigest(of: mlpackage) == config.packageSHA256 else { throw LoadFailure.identityMismatch(.packageTree) }
  }

  // MARK: Test seams (production type; these helpers are test-only)

  /// The tensors one candidate produces, for parity against the Python path.
  package func encoded(original: String, replacement: String, context: String) -> EncodedClassifierInput {
    guard !isClosed, let adapter else {
      return EncodedClassifierInput(inputIDs: [], attentionMask: [], tokenTypeIDs: [])
    }
    return adapter.encodePair(
      input: Self.pairInput(original: original, replacement: replacement, form: identity.pairInputForm),
      output: context)
  }

  /// The raw logits and `p[1]` for one candidate; nil when inference fails or closed.
  package func score(original: String, replacement: String, context: String) -> (logits: [Double], probability: Double)? {
    guard !isClosed, model != nil, adapter != nil else { return nil }
    let encoded = encoded(original: original, replacement: replacement, context: context)
    guard let provider = try? Self.featureProvider(for: encoded),
      let prediction = try? predictSync(provider),
      let array = prediction.featureValue(for: Self.logitsFeature)?.multiArrayValue
    else { return nil }
    let logits = (0..<array.count).map { array[$0].doubleValue }
    guard let p = Self.positiveProbability(logits: logits) else { return nil }
    return (logits, p)
  }

  // MARK: CorrectionJudging

  package var capabilities: CorrectionJudgeCapabilities {
    CorrectionJudgeCapabilities(
      canRunOnThisMac: true, executionIdentity: identity.executionIdentity)
  }

  /// One prediction per candidate, in id order; the first failure of any kind
  /// answers for the whole request as a typed bypass. Never throws, never
  /// retries, never touches the text.
  /// Shuts down the judge, refuses subsequent scoring/encoding/verdicts, detaches model and
  /// adapter before suspending, and awaits off-main destruction. Concurrent calls join the same
  /// release.
  package func shutDown() async {
    if let shutDownTask {
      await shutDownTask.value
      return
    }
    isClosed = true
    var heavy: HeavyResources? =
      (model != nil || adapter != nil) ? HeavyResources(model: model, adapter: adapter) : nil
    self.model = nil
    self.adapter = nil
    let handle = OffMainModelTeardown.release(&heavy)
    let task = Task<Void, Never> {
      await handle.wait()
    }
    shutDownTask = task
    await task.value
  }

  package func judge(_ request: CorrectionJudgeRequest) async -> CorrectionJudgeOutcome {
    guard !isClosed, let adapter else { return .bypass(.unavailable) }
    var decisions: [CorrectionJudgeDecision] = []
    for candidate in request.candidates {
      if Task.isCancelled { return .bypass(.cancelled) }
      let encoded = adapter.encodePair(
        input: Self.pairInput(
          original: candidate.original, replacement: candidate.replacement,
          form: identity.pairInputForm),
        output: request.context)
      let logits: [Double]
      do {
        let provider = try Self.featureProvider(for: encoded)
        let prediction = try predictSync(provider)
        guard let array = prediction.featureValue(for: Self.logitsFeature)?.multiArrayValue else {
          malformedObserver?(.missingLogits)
          return .bypass(.malformed)
        }
        logits = (0..<array.count).map { array[$0].doubleValue }
      } catch is ClosedError {
        return .bypass(.unavailable)
      } catch {
        malformedObserver?(.predictionThrew)
        return .bypass(.malformed)
      }
      guard let probability = Self.positiveProbability(logits: logits) else {
        malformedObserver?(.invalidProbability)
        return .bypass(.malformed)
      }
      decisions.append(
        CorrectionJudgeDecision(
          id: candidate.id,
          verdict: Self.decide(probability: probability, threshold: identity.threshold),
          probability: probability))
    }
    return .validated(decisions, for: request)
  }

  // MARK: Pure pieces (tested without the artifact)

  /// `Edit: {original} → {replacement}` minus the prefix the contract adds,
  /// followed for `.spell` by both sides spelled out (see `PairInputForm`).
  package static func pairInput(
    original: String, replacement: String, form: PairInputForm = .plain
  ) -> String {
    let plain = "\(original) \u{2192} \(replacement)"
    switch form {
    case .plain: return plain
    case .spell: return "\(plain) | \(spelled(original)) \u{2192} \(spelled(replacement))"
    }
  }

  /// Python iterates a `str` by code point, so this iterates Unicode scalars,
  /// never Swift `Character`s (grapheme clusters): a decomposed accent, a flag
  /// or a ZWJ emoji is several items, as it was in training.
  package static func spelled(_ word: String) -> String {
    word.precomposedStringWithCanonicalMapping.unicodeScalars.map(String.init).joined(separator: " ")
  }

  /// Stable two-class softmax, `p[1]`; nil for anything but two finite logits.
  package static func positiveProbability(logits: [Double]) -> Double? {
    guard logits.count == 2, logits.allSatisfy(\.isFinite) else { return nil }
    let peak = max(logits[0], logits[1])
    let e0 = exp(logits[0] - peak)
    let e1 = exp(logits[1] - peak)
    let p = e1 / (e0 + e1)
    return p.isFinite ? p : nil
  }

  /// The manifest's rule: `p[1] >= threshold` is a vocabulary correction;
  /// safe alias is never granted by this door (advisory only, plan §3.1 step 7).
  package static func decide(probability: Double, threshold: Double) -> CorrectionJudgeClass {
    probability >= threshold ? .correctionButUnsafe : .notCorrection
  }

  package static func decisionConfig(from manifest: [String: Any]) throws -> DecisionConfig {
    guard let config = manifest["decision_config"] as? [String: Any] else {
      throw LoadFailure.manifestInvalid("decision_config missing")
    }
    guard let objective = config["objective"] as? String else {
      throw LoadFailure.manifestInvalid("objective missing")
    }
    guard let classOrder = config["class_order"] as? [String] else {
      throw LoadFailure.manifestInvalid("class_order missing")
    }
    guard let rule = config["decision_rule"] as? String else {
      throw LoadFailure.manifestInvalid("decision_rule missing")
    }
    guard let threshold = config["detection_threshold"] as? Double else {
      throw LoadFailure.manifestInvalid("detection_threshold missing")
    }
    guard let contractSHA = config["contract_sha256"] as? String else {
      throw LoadFailure.manifestInvalid("contract_sha256 missing")
    }
    guard let packageSHA = config["package_sha256"] as? String else {
      throw LoadFailure.manifestInvalid("package_sha256 missing")
    }
    var pairInputForm = PairInputForm.plain
    if let raw = (config["encoding"] as? [String: Any])?["pair_input"] {
      guard let name = raw as? String, let form = PairInputForm(rawValue: name) else {
        throw LoadFailure.manifestInvalid("pair_input \(raw)")
      }
      pairInputForm = form
    }
    return DecisionConfig(
      objective: objective, classOrder: classOrder, decisionRule: rule,
      detectionThreshold: threshold, contractSHA256: contractSHA, packageSHA256: packageSHA,
      pairInputForm: pairInputForm)
  }

  package static func validate(_ config: DecisionConfig) throws {
    guard config.objective == expectedObjective else {
      throw LoadFailure.manifestInvalid("objective \(config.objective)")
    }
    guard config.classOrder == expectedClassOrder else {
      throw LoadFailure.manifestInvalid("class_order \(config.classOrder)")
    }
    guard config.decisionRule == expectedDecisionRule else {
      throw LoadFailure.manifestInvalid("decision_rule \(config.decisionRule)")
    }
    guard config.detectionThreshold > 0, config.detectionThreshold < 1 else {
      throw LoadFailure.manifestInvalid("detection_threshold \(config.detectionThreshold)")
    }
  }

  /// `verification.json` must say the export scored cleanly on every
  /// placement and name the same threshold as the manifest.
  package static func validateVerification(_ verification: [String: Any], threshold: Double) throws {
    guard verification["objective"] as? String == expectedObjective else {
      throw LoadFailure.verificationNotClean("objective")
    }
    guard verification["all_placements_ok"] as? Bool == true else {
      throw LoadFailure.verificationNotClean("all_placements_ok")
    }
    guard (verification["manifest_problems"] as? [Any])?.isEmpty == true else {
      throw LoadFailure.verificationNotClean("manifest_problems")
    }
    guard verification["detection_threshold"] as? Double == threshold else {
      throw LoadFailure.verificationNotClean("detection_threshold")
    }
  }

  // MARK: Tokenizer shape

  /// Whether `tokenizer.json` declares a Metaspace pre-tokenizer that always
  /// prepends the metaspace, the shape whose leading token the vendored
  /// stack drops.
  package static func metaspacePrependsAlways(tokenizerJSON json: [String: Any]) -> Bool {
    guard let pre = json["pre_tokenizer"] as? [String: Any] else { return false }
    return pre["type"] as? String == "Metaspace" && pre["prepend_scheme"] as? String == "always"
  }

  /// The first id of the contract's input prefix must be the vocabulary's
  /// metaspace-prefixed form of its first word (`▁Edit`, not `Edit`).
  package static func verifyLeadingMetaspace(
    tokenizerJSON json: [String: Any], contract: TokenizerContract, encode: (String) -> [Int]
  ) throws {
    guard let model = json["model"] as? [String: Any], let vocab = model["vocab"] as? [String: Any] else {
      throw LoadFailure.tokenizerLoadFailed
    }
    let firstWord = String(contract.inputPrefix.prefix { $0.isLetter })
    guard !firstWord.isEmpty, let expected = vocab["\u{2581}" + firstWord] as? Int else {
      throw LoadFailure.tokenizerLoadFailed
    }
    guard encode(contract.inputPrefix).first == expected else {
      throw LoadFailure.identityMismatch(.leadingMetaspace)
    }
  }

  // MARK: Helpers

  private static func readJSONObject(_ url: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: url)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw LoadFailure.manifestInvalid(url.lastPathComponent)
    }
    return object
  }

  private static func existingPath(_ path: String?) -> URL? {
    guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
    return URL(fileURLWithPath: path)
  }

  private static func firstMLPackage(in directory: URL) throws -> URL {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let packages = entries.filter { $0.hasSuffix(".mlpackage") }.sorted()
    guard packages.count == 1, let name = packages.first else {
      throw LoadFailure.missingFile("exactly one .mlpackage (found \(packages.count))")
    }
    return directory.appendingPathComponent(name, isDirectory: true)
  }

  private static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func verifyModelIO(_ model: MLModel) throws {
    let inputs = model.modelDescription.inputDescriptionsByName
    for name in [inputIDsFeature, attentionMaskFeature] {
      guard let description = inputs[name], description.type == .multiArray else {
        throw LoadFailure.modelIOMismatch
      }
    }
    guard inputs.count == 2 else { throw LoadFailure.modelIOMismatch }
    guard model.modelDescription.outputDescriptionsByName[logitsFeature] != nil else {
      throw LoadFailure.modelIOMismatch
    }
  }

  private static func featureProvider(for encoded: EncodedClassifierInput) throws -> MLFeatureProvider {
    func multiArray(_ values: [Int32]) throws -> MLMultiArray {
      let array = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .int32)
      let pointer = array.dataPointer.bindMemory(to: Int32.self, capacity: values.count)
      for index in values.indices { pointer[index] = values[index] }
      return array
    }
    return try MLDictionaryFeatureProvider(dictionary: [
      inputIDsFeature: MLFeatureValue(multiArray: try multiArray(encoded.inputIDs)),
      attentionMaskFeature: MLFeatureValue(multiArray: try multiArray(encoded.attentionMask)),
    ])
  }
}
