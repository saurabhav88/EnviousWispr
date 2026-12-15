import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
import EnviousWisprServices
import Security

// MARK: - The setup facts every polish policy reads (#3438)
//
// Three policies answer three different questions about the same provider state:
// `ProviderStatusMapping` (what word does the chip show), `FileImportPolishGate` (may an import
// start) and `PolishSetupReadiness` (is the chosen model's setup unfinished, so a warning is
// due). They disagree on real states on purpose: a saved cloud key that was never validated
// reads "Key saved", is admitted by the import, and is not a setup problem. What they must
// NOT disagree on is the facts, so the facts are one value, captured once per render and
// handed to all three.

/// What the Keychain said about one provider's stored key. Three states, never two: `nil`
/// means "not read yet, or the read failed", and collapsing that into "absent" is how a locked
/// Keychain becomes a false "needs a key".
enum SavedKeyState: Equatable {
  case present
  case absent
  case unknown

  /// From a per-provider `Bool?` (`ProviderSetupModel`).
  static func from(_ saved: Bool?) -> SavedKeyState {
    switch saved {
    case .some(true): return .present
    case .some(false): return .absent
    case nil: return .unknown
    }
  }

  static func fromRead(_ result: Result<String?, any Error>) -> SavedKeyState {
    switch result {
    case .success(let value): return value?.isEmpty == false ? .present : .absent
    case .failure(KeyStoreError.retrieveFailed(let status)) where status == errSecItemNotFound:
      return .absent
    case .failure: return .unknown
    }
  }

  /// One provider's saved-key fact read straight from the Keychain, for a caller with no
  /// editor on screen (the DEBUG import door). Key-less engines answer `.absent`; empty or
  /// `errSecItemNotFound` is absent; any other failure is unknown. Synchronous like the
  /// editor's reads; never call it from a view body.
  static func read(_ provider: LLMProvider, keychain: KeychainManager) -> SavedKeyState {
    let id: String
    switch provider {
    case .openAI: id = KeychainManager.openAIKeyID
    case .gemini: id = KeychainManager.geminiKeyID
    case .claude: id = KeychainManager.claudeKeyID
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return .absent
    }
    do {
      return try keychain.retrieve(key: id).isEmpty ? .absent : .present
    } catch KeyStoreError.retrieveFailed(let status) where status == errSecItemNotFound {
      return .absent
    } catch {
      return .unknown
    }
  }

  /// Back to the `Bool?` the facts store, for a caller that read one provider's key itself.
  var asSavedFlag: Bool? {
    switch self {
    case .present: return true
    case .absent: return false
    case .unknown: return nil
    }
  }
}

/// Whether the Ollama model a surface will ask for is one the daemon actually has. Surface
/// specific: dictation asks for `settings.ollamaModel`, an import for its own field.
enum OllamaModelFact: Equatable {
  /// No model name is set for this surface.
  case notChosen
  /// The name matches a model in the daemon's own list (canonically, `llama2` == `llama2:latest`).
  case installed
  /// A name is set but the daemon does not have it (removed with `ollama rm`, or never pulled).
  case notInstalled
  /// #2884: the daemon has it but reports it cannot generate (an embedder), so polish skips it.
  case cannotGenerate

  /// The fact for `model` against the daemon's rows. Reads the FIRST row whose canonical name
  /// matches, as the runtime probe does (`OllamaConnector.classifyReadiness`), then that row's
  /// capability: a row that cannot generate is `.cannotGenerate`.
  static func from(model: String, models: [OllamaDownloadedModel]) -> OllamaModelFact {
    guard !model.isEmpty else { return .notChosen }
    let target = OllamaSetupService.canonicalModelName(model)
    guard
      let row = models.first(where: {
        OllamaSetupService.canonicalModelName($0.exactName) == target
      })
    else { return .notInstalled }
    return row.facts.isGenerationChoice ? .installed : .cannotGenerate
  }
}

/// A typed verdict about ONE provider's key, tied to the credential it was earned on. A
/// verdict about a key that has since been replaced says nothing about the new one, so the
/// revision must match the provider's current one before any policy reads it.
struct PolishCloudVerdict: Equatable {
  enum Result: Equatable {
    case checking
    case accepted
    case rejected
    /// The check finished without an answer about the key (network, provider error).
    case inconclusive
  }

  let provider: LLMProvider
  let credentialRevision: UInt64
  let result: Result
  /// #3438: when the answer arrived, so it is ordered against what a dictation's own request
  /// learned about the same key.
  var decidedAt: ContinuousClock.Instant = .now
  /// #3438: the last DEFINITIVE answer (accepted or rejected) about the same key, carried by a
  /// check still running or one that could not tell, so neither erases what is known.
  var definitive: Definitive? = nil

  struct Definitive: Equatable {
    let rejected: Bool
    let decidedAt: ContinuousClock.Instant
  }

  /// This verdict's own definitive answer, or the one it carries.
  var lastDefinitive: Definitive? {
    switch result {
    case .accepted: return Definitive(rejected: false, decidedAt: decidedAt)
    case .rejected: return Definitive(rejected: true, decidedAt: decidedAt)
    case .checking, .inconclusive: return definitive
    }
  }
}

/// #4353 D4: the newest DEFINITIVE answer about one cloud model, under the saved key it was
/// earned with. Two producers write it, both through `LLMModelDiscoveryCoordinator
/// .recordCloudModelObservation`: live discovery (a probe that worked, or the provider's own
/// "not there"), and a dictation (a polished take, or the provider's 404 for its request). A
/// cache load, a transport failure or an inconclusive probe writes nothing, so it neither
/// raises nor clears a warning.
struct CloudModelObservation: Equatable {
  let credentialRevision: UInt64
  let works: Bool
  let observedAt: ContinuousClock.Instant

  /// The one reading every projection uses (warnings, the model row): the chosen model is
  /// confirmed broken when the newest answer about it, for the key saved now, says so.
  static func confirmsUnavailable(
    _ observations: [LLMProvider: [String: CloudModelObservation]], provider: LLMProvider,
    model: String, credentialRevision: UInt64?
  ) -> Bool {
    guard let observation = observations[provider]?[model],
      observation.credentialRevision == credentialRevision
    else { return false }
    return observation.works == false
  }

  /// Newest wins for the same key; an answer about a different key replaces the old one.
  static func merged(
    _ current: CloudModelObservation?, with new: CloudModelObservation
  ) -> CloudModelObservation {
    guard let current, current.credentialRevision == new.credentialRevision,
      current.observedAt > new.observedAt
    else { return new }
    return current
  }
}

/// Everything the three policies read, captured once so they see the same snapshot.
struct PolishSetupFacts {
  let egOneInstall: EGOneInstallState
  let egOneHealth: EGOneHealth
  let s1MiniInstall: EGOneInstallState
  let s1MiniHealth: EGOneHealth
  /// #3988: each engine's outside stop not yet recovered from (the runtime's projection).
  var egOneOutsideStop: OutsideStopContext? = nil
  var s1MiniOutsideStop: OutsideStopContext? = nil
  let appleStatus: AIAvailabilityStatus?
  /// The latest report's reasons, empty when there is no report. The overall status alone
  /// cannot say WHY Apple Intelligence is unavailable, and the warnings must.
  let appleFailureReasons: [AIFailureReason]
  let appleIsChecking: Bool
  /// The provider the coordinator's verdict belongs to; another provider's verdict is never
  /// evidence about this one.
  let validationProvider: LLMProvider?
  let cloudValidation: LLMModelDiscoveryCoordinator.KeyValidationState
  /// The saved credential's revision per cloud provider; a save or a clear moves it.
  let credentialRevisions: [LLMProvider: UInt64]
  /// The typed key verdict, read only when its provider and credential revision match the
  /// current ones. `.invalid(String)` above also carries network and provider failures and is
  /// never evidence of a rejected key.
  /// The key check's verdicts, one per provider (#3438), each judged against that provider's
  /// current credential revision.
  let cloudVerdicts: [LLMProvider: PolishCloudVerdict]
  /// The CONFIRMED saved-key read per cloud provider: true present, false absent, nil when the
  /// Keychain read failed or has not answered.
  let openAIKeySaved: Bool?
  let geminiKeySaved: Bool?
  let claudeKeySaved: Bool?
  let ollamaSetup: OllamaSetupState
  let ollamaModel: OllamaModelFact
  /// #4353: the cloud model the scope will ask for, or nil when the caller does not judge the
  /// model (the import gate, a provider that is not the chosen one). Empty means none chosen.
  var selectedCloudModel: String? = nil
  /// #4353: the newest definitive answer per cloud provider and model.
  var cloudModelEvidence: [LLMProvider: [String: CloudModelObservation]] = [:]
  var egMInstall: EGOneInstallState = .notInstalled
  /// #5394: OpenAI's facts while its card is on "ChatGPT plan"; nil on "API key".
  var chatGPTPlan: ChatGPTPlanFact? = nil

  /// #3988: whether `provider`'s restart after an outside stop failed. A failure keeps its
  /// own red status and copy; it is never the informational stopped-outside notice.
  func localRestartFailed(_ provider: LLMProvider) -> Bool {
    let health: EGOneHealth
    switch provider {
    case .egOne: health = egOneHealth
    case .s1Mini: health = s1MiniHealth
    case .egM: return false
    case .openAI, .gemini, .claude, .ollama, .appleIntelligence, .none: return false
    }
    if case .red = health { return true }
    return false
  }

  func savedKey(for provider: LLMProvider) -> Bool? {
    switch provider {
    case .openAI: return openAIKeySaved
    case .gemini: return geminiKeySaved
    case .claude: return claudeKeySaved
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return nil
    }
  }

  /// The saved-key fact as the import gate reads it. Key-less engines answer `.absent`, which
  /// no policy reads for them.
  func savedKeyState(for provider: LLMProvider) -> SavedKeyState {
    switch provider {
    case .openAI, .gemini, .claude: return .from(savedKey(for: provider))
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return .absent
    }
  }

  /// The discovery verdict only when it is about `provider`.
  func validation(for provider: LLMProvider) -> LLMModelDiscoveryCoordinator.KeyValidationState {
    validationProvider == provider ? cloudValidation : .idle
  }
}

extension PolishSetupFacts {
  /// The facts composed from the live app-level owners. The things that differ per surface
  /// are passed in: which verdict counts here, the saved-key reads (the page editor holds its
  /// own, the DEBUG import door reads one provider), the typed verdict, and the surface's
  /// Ollama model. Credential revisions always come from the one presence owner.
  @MainActor
  static func live(
    localPolishRuntimes: LocalPolishRuntimeSet,
    egOneSize: EGOneSize,
    aiAvailability: AIAvailabilityCoordinator,
    setup: SetupCoordinator,
    validationProvider: LLMProvider?,
    cloudValidation: LLMModelDiscoveryCoordinator.KeyValidationState,
    openAIKeySaved: Bool?, geminiKeySaved: Bool?, claudeKeySaved: Bool?,
    savedKeyPresence: SavedKeyPresence,
    cloudVerdicts: [LLMProvider: PolishCloudVerdict],
    ollamaModel: String,
    selectedCloudModel: String?,
    cloudModelEvidence: [LLMProvider: [String: CloudModelObservation]],
    chatGPTPlan: ChatGPTPlanFact?,
    egmState: DeliveryState? = nil
  ) -> PolishSetupFacts {
    // #5394: on "ChatGPT plan" every OpenAI fact is the session's. The saved key, its check and
    // its revision describe a credential this mode does not use.
    var openAIKeySaved = openAIKeySaved
    var validationProvider = validationProvider
    var credentialRevisions = savedKeyPresence.revisions
    var cloudVerdicts = cloudVerdicts
    if let chatGPTPlan {
      openAIKeySaved = chatGPTPlan.session.asSavedFlag
      if validationProvider == .openAI { validationProvider = nil }
      credentialRevisions[.openAI] = chatGPTPlan.revision
      cloudVerdicts[.openAI] = nil
    }
    // #4473: EG-1's facts are the PREFERRED size's (plan §3.1.1 S3). Another size being
    // installed never answers for it, and a size with no runtime reads as not installed.
    let egOne = localPolishRuntimes.runtime(for: .egOne(egOneSize))
    return PolishSetupFacts(
      egOneInstall: egOne?.installState ?? .notInstalled,
      egOneHealth: egOne?.health ?? .red(reason: "not_running"),
      s1MiniInstall: localPolishRuntimes.s1Mini.installState,
      s1MiniHealth: localPolishRuntimes.s1Mini.health,
      egOneOutsideStop: egOne?.unresolvedOutsideStop,
      s1MiniOutsideStop: localPolishRuntimes.s1Mini.unresolvedOutsideStop,
      appleStatus: aiAvailability.latestReport?.overallStatus,
      appleFailureReasons: aiAvailability.latestReport?.failureReasons ?? [],
      appleIsChecking: aiAvailability.isChecking,
      validationProvider: validationProvider,
      cloudValidation: cloudValidation,
      credentialRevisions: credentialRevisions, cloudVerdicts: cloudVerdicts,
      openAIKeySaved: openAIKeySaved, geminiKeySaved: geminiKeySaved,
      claudeKeySaved: claudeKeySaved,
      ollamaSetup: setup.ollamaSetup.setupState,
      ollamaModel: .from(model: ollamaModel, models: setup.ollamaSetup.downloadedModels),
      selectedCloudModel: selectedCloudModel, cloudModelEvidence: cloudModelEvidence,
      egMInstall: egmInstallState(from: egmState), chatGPTPlan: chatGPTPlan)
  }

  static func egmInstallState(from deliveryState: DeliveryState?) -> EGOneInstallState {
    guard let deliveryState else { return EGMSummaryEngine.installState }
    switch deliveryState {
    case .notReady:
      return .notInstalled
    case .preparing(let validating):
      return validating ? .verifying : .downloading(fractionCompleted: 0, upgrade: nil)
    case .downloading(let fraction, _, _):
      return .downloading(fractionCompleted: fraction, upgrade: nil)
    case .verifying:
      return .verifying
    case .admitted:
      return .installed(version: "1.0")
    case .cancelled(let resumable):
      return resumable ? .paused : .notInstalled
    case .failed(let failure):
      switch failure.reason {
      case .sourceUnreachable, .sourceTimeout: return .failed(.network)
      case .source4xx, .source5xx, .permissionDenied, .unknown: return .failed(.http)
      case .integrityMismatch, .cacheRepairFailed: return .failed(.checksum)
      case .insufficientDisk: return .failed(.disk)
      case .cancelled: return .failed(.cancelled)
      }
    }
  }
}

// MARK: - Is the chosen model's setup unfinished?

/// A setup the person has not finished, for the provider they chose. Informational cases are
/// motion the app finishes by itself; the rest are the person's move.
enum PolishSetupProblem: Hashable {
  case cloudKeyMissing(LLMProvider)
  case cloudKeyRejected(LLMProvider)
  /// #5394: OpenAI is on "ChatGPT plan" and nobody is signed in.
  case chatGPTSignInNeeded
  /// #5394: OpenAI ended the ChatGPT session.
  case chatGPTSignedOut
  case ollamaNotInstalled
  case ollamaNotRunning
  /// Ollama runs but no model is chosen, or it has no models at all.
  case ollamaNoModel
  /// The chosen Ollama model is not in the daemon's list.
  case ollamaModelNotInstalled
  case localEngineNotDownloaded(LLMProvider)
  case localEngineDownloadPaused(LLMProvider)
  case localEngineUpdatePaused(LLMProvider)
  case localEngineFailed(LLMProvider)
  case localEngineDownloading(LLMProvider)
  case localEngineVerifying(LLMProvider)
  /// Only the reasons the person can act on or must be told about: no macOS 26, a Mac that
  /// is not eligible, Apple Intelligence switched off, or a build without it.
  case appleUnavailable(AIFailureReason)
  /// Apple's model is not ready. It MAY still be downloading; that is not established.
  case appleModelNotReady
  /// #3988: something outside the app stopped the installed engine's server; the next
  /// dictation starts it again. Informational, and never a leave dialog, banner, menu line or
  /// sidebar tag: only a take that actually missed polish earns its one notice.
  case localEngineStoppedOutside(LLMProvider, OutsideStopContext)
  /// #4353: a cloud provider is chosen but no model is.
  case cloudNoModel(LLMProvider)
  /// #4353: the chosen cloud model no longer works: the provider said so, in live discovery for
  /// the saved key or in a dictation's own request. The id is the one the person chose.
  case cloudModelUnavailable(LLMProvider, String)

  /// The cloud model problems open that scope's model menu (#4353 D4).
  var opensModelMenu: Bool {
    switch self {
    case .cloudNoModel, .cloudModelUnavailable: return true
    default: return false
    }
  }

  /// False for motion the app finishes on its own; those get an OK-only notice.
  var isActionable: Bool {
    switch self {
    case .localEngineDownloading, .localEngineVerifying, .appleModelNotReady,
      .localEngineStoppedOutside:
      return false
    case .cloudKeyMissing, .cloudKeyRejected, .chatGPTSignInNeeded, .chatGPTSignedOut,
      .ollamaNotInstalled, .ollamaNotRunning,
      .ollamaNoModel, .ollamaModelNotInstalled, .localEngineNotDownloaded,
      .localEngineDownloadPaused, .localEngineUpdatePaused, .localEngineFailed,
      .appleUnavailable, .cloudNoModel, .cloudModelUnavailable:
      return true
    }
  }

  /// #1454: the tag a confirmed Apple Intelligence miss carries. Nil for every other problem.
  var appleCardTag: PolishSetupProblemTag? {
    switch self {
    case .appleUnavailable: return .appleUnavailable
    case .appleModelNotReady: return .appleModelNotReady
    default: return nil
    }
  }

  /// #1454: may the post-dictation card show this problem? Every actionable problem, plus the
  /// two Apple Intelligence problems (including not-ready, which stays off the banner, menu and
  /// sidebar because `isActionable` is unchanged).
  var isEligibleForDictationCard: Bool {
    isActionable || appleCardTag != nil
  }
}

/// The answer for the chosen provider. Unknown and checking are not problems: a warning shows
/// only for a CONFIRMED unfinished setup.
enum PolishSetupReadiness: Equatable {
  case noProblem
  /// The facts cannot say (a Keychain read failed, no availability report, a transient error).
  case unknown
  /// A check is running and will answer by itself.
  case checking
  case problem(PolishSetupProblem)

  static func evaluate(provider: LLMProvider, facts: PolishSetupFacts) -> PolishSetupReadiness {
    switch provider {
    case .none:
      return .noProblem
    case .egOne:
      return local(.egOne, install: facts.egOneInstall, facts: facts)
    case .egM:
      return local(.egM, install: facts.egMInstall, facts: facts)
    case .s1Mini:
      return local(.s1Mini, install: facts.s1MiniInstall, facts: facts)
    case .appleIntelligence:
      return apple(facts)
    case .ollama:
      return ollama(facts.ollamaSetup, model: facts.ollamaModel)
    case .openAI, .gemini, .claude:
      return cloud(provider, facts: facts)
    }
  }

  // Install state only. An installed engine whose server is starting or unhealthy is not an
  // unfinished setup: the run starts the server itself (see `FileImportPolishGate`).
  // #3988: the one exception is an installed engine stopped from outside the app and not yet
  // back, informational only; a failed restart keeps its own red status instead.
  private static func local(
    _ provider: LLMProvider, install: EGOneInstallState, facts: PolishSetupFacts
  ) -> PolishSetupReadiness {
    switch install {
    case .installed:
      let stop = provider == .egOne ? facts.egOneOutsideStop : facts.s1MiniOutsideStop
      if let stop, stop.provider == provider, !facts.localRestartFailed(provider) {
        return .problem(.localEngineStoppedOutside(provider, stop))
      }
      return .noProblem
    case .notInstalled: return .problem(.localEngineNotDownloaded(provider))
    case .paused: return .problem(.localEngineDownloadPaused(provider))
    case .updatePaused: return .problem(.localEngineUpdatePaused(provider))
    case .failed: return .problem(.localEngineFailed(provider))
    case .downloading: return .problem(.localEngineDownloading(provider))
    case .verifying: return .problem(.localEngineVerifying(provider))
    }
  }

  // The overall status alone never invents a reason. Initialization and generation failures
  // are transient and keep their existing handling, so they read as unknown here.
  private static func apple(_ facts: PolishSetupFacts) -> PolishSetupReadiness {
    if facts.appleIsChecking { return .checking }
    switch facts.appleStatus {
    // `.degraded` is produced when model access or the functional probe timed out or failed
    // (`AppleIntelligenceDiagnostics`), so it does not confirm that polish works.
    case nil, .unknown, .degraded:
      return .unknown
    case .available:
      return .noProblem
    case .unavailable:
      let reasons = facts.appleFailureReasons
      for reason in [
        AIFailureReason.notCompiledIn, .unsupportedOS, .deviceNotEligible, .unsupportedHardware,
        .appleIntelligenceDisabled,
      ] where reasons.contains(reason) {
        return .problem(.appleUnavailable(reason))
      }
      if reasons.contains(.modelNotReady) { return .problem(.appleModelNotReady) }
      return .unknown
    }
  }

  private static func ollama(
    _ state: OllamaSetupState, model: OllamaModelFact
  ) -> PolishSetupReadiness {
    switch state {
    case .detecting, .pullingModel: return .checking
    case .error: return .unknown
    case .notInstalled: return .problem(.ollamaNotInstalled)
    case .installedNotRunning: return .problem(.ollamaNotRunning)
    case .runningNoModels: return .problem(.ollamaNoModel)
    case .ready:
      switch model {
      case .installed: return .noProblem
      case .notChosen, .cannotGenerate: return .problem(.ollamaNoModel)
      case .notInstalled: return .problem(.ollamaModelNotInstalled)
      }
    }
  }

  // The key first, then the model (#4353): a missing or rejected key is the person's first
  // move. With the key fine, no chosen model is a setup problem, and a chosen model is one
  // only when live discovery for the key saved NOW confirmed it unavailable.
  private static func cloud(
    _ provider: LLMProvider, facts: PolishSetupFacts
  ) -> PolishSetupReadiness {
    let key = cloudKey(provider, facts: facts)
    guard key == .noProblem else { return key }
    return cloudModelReadiness(provider, facts: facts)
  }

  /// #4353: the model half of a cloud provider's readiness, with the key taken as fine. Shared
  /// by `cloud` and by the monitor when a dictation proves a rejected key works again.
  static func cloudModelReadiness(
    _ provider: LLMProvider, facts: PolishSetupFacts
  ) -> PolishSetupReadiness {
    guard let model = facts.selectedCloudModel else { return .noProblem }
    if model.isEmpty { return .problem(.cloudNoModel(provider)) }
    if CloudModelObservation.confirmsUnavailable(
      facts.cloudModelEvidence, provider: provider, model: model,
      credentialRevision: facts.credentialRevisions[provider])
    {
      return .problem(.cloudModelUnavailable(provider, model))
    }
    return .noProblem
  }

  // A stored key that was never validated is not a setup problem; a rejection counts only
  // when a typed verdict says so about the key that is saved now.
  private static func cloudKey(
    _ provider: LLMProvider, facts: PolishSetupFacts
  ) -> PolishSetupReadiness {
    if provider == .openAI, let plan = facts.chatGPTPlan {
      switch plan.session {
      case .unknown: return .unknown
      case .absent:
        return .problem(plan.signedOutByServer ? .chatGPTSignedOut : .chatGPTSignInNeeded)
      case .present: return .noProblem
      }
    }
    switch facts.savedKeyState(for: provider) {
    case .unknown:
      return .unknown
    case .absent:
      return .problem(.cloudKeyMissing(provider))
    case .present:
      guard let verdict = facts.cloudVerdicts[provider],
        verdict.provider == provider,
        facts.credentialRevisions[provider] == verdict.credentialRevision
      else {
        return .noProblem
      }
      switch verdict.result {
      case .checking: return .checking
      case .accepted: return .noProblem
      case .rejected: return .problem(.cloudKeyRejected(provider))
      case .inconclusive:
        // A check that could not tell leaves the last definitive answer about this key.
        guard let known = verdict.definitive else { return .unknown }
        return known.rejected ? .problem(.cloudKeyRejected(provider)) : .noProblem
      }
    }
  }
}
