import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation

/// Manages LLM model discovery, API key validation, and model caching.
@MainActor @Observable
final class LLMModelDiscoveryCoordinator {
  var discoveredModels: [LLMModelInfo] = []
  var isDiscoveringModels = false
  var keyValidationState: KeyValidationState = .idle

  /// #3438: the TYPED verdict beside `keyValidationState`, tied to the provider and the saved
  /// credential's revision it was earned on (`SavedKeyPresence`). `keyValidationState`'s
  /// `.invalid(String)` carries a rejected key, no network and provider errors alike; only the
  /// `.invalidAPIKey` catch below publishes `.rejected`. Cloud providers only, and only when a
  /// presence owner was injected.
  ///
  /// ONE PER PROVIDER, each tied to its own credential revision: a verdict about dictation's
  /// key must survive another surface (Transcribe a File) checking a different provider, and a
  /// replaced or cleared key already stops counting through its revision. A check in flight is
  /// kept APART from the last completed answer: it shows as `.checking` while it runs, and
  /// when it is abandoned (superseded, the key replaced, another surface's provider) the
  /// completed answer is what remains, never nothing.
  private var completedVerdicts: [LLMProvider: PolishCloudVerdict] = [:]
  private var pendingVerdicts: [LLMProvider: PolishCloudVerdict] = [:]

  /// #4353 D4: the newest definitive answer per cloud provider and model (`CloudModelObservation`).
  /// Live discovery and dictations write it; cache loads never do.
  private(set) var cloudModelObservations: [LLMProvider: [String: CloudModelObservation]] = [:]

  /// #4353: one discovered row as a definitive answer, stamped with its own probe's arrival time.
  /// Nil for an inconclusive row and for a row with no probe time (one read back from the cache).
  static func observation(
    of row: LLMModelInfo, credentialRevision: UInt64
  ) -> CloudModelObservation? {
    guard let observedAt = row.availabilityObservedAt else { return nil }
    switch row.availability {
    case .available:
      return CloudModelObservation(
        credentialRevision: credentialRevision, works: true, observedAt: observedAt)
    case .confirmedUnavailable:
      return CloudModelObservation(
        credentialRevision: credentialRevision, works: false, observedAt: observedAt)
    case .inconclusive:
      return nil
    }
  }

  /// Merges one definitive answer: newest wins for the same key.
  func recordCloudModelObservation(
    provider: LLMProvider, model: String, observation: CloudModelObservation
  ) {
    guard PolishSetupMonitor.usesCloudKey(provider), !model.isEmpty else { return }
    let merged = CloudModelObservation.merged(
      cloudModelObservations[provider]?[model], with: observation)
    guard merged != cloudModelObservations[provider]?[model] else { return }
    cloudModelObservations[provider, default: [:]][model] = merged
  }

  /// Every provider's verdict: a pending check where one runs, otherwise the last completed one.
  var cloudVerdicts: [LLMProvider: PolishCloudVerdict] {
    completedVerdicts.merging(pendingVerdicts) { _, pending in pending }
  }

  /// The verdict about the provider this coordinator's catalog and validation state describe,
  /// for the surfaces that show that provider.
  var cloudVerdict: PolishCloudVerdict? { stateProvider.flatMap { cloudVerdicts[$0] } }

  /// #2772 chunk 3: WHICH provider `discoveredModels` and `keyValidationState` describe,
  /// or `nil` when nothing has been loaded or validated.
  ///
  /// One coordinator serves two surfaces now. Dictation's polisher and the file import's
  /// polisher can be different providers, and a reader that takes these two fields at face
  /// value gets whichever surface last drove them: open AI Polish with a valid Gemini key,
  /// switch to Transcribe a File with OpenAI selected and no key at all, and the OpenAI
  /// pane reads "Key valid". Before the split that could not happen, because the only
  /// writer reset on every provider change.
  ///
  /// Deliberately ONE field for BOTH values rather than one each: they are written together
  /// on every path below, and two trackers is how they would come to disagree about who
  /// they describe. `loadCachedModels` is the one place they could separate, so it clears
  /// the validation state when the provider changes.
  private(set) var stateProvider: LLMProvider? {
    didSet {
      guard stateProvider != oldValue else { return }
      discoveredModels = []
      keyValidationState = .idle
    }
  }

  /// Which discovery request the published state belongs to.
  ///
  /// `stateProvider` alone did NOT enforce its own contract, and the comment above claimed
  /// it did. `validateKeyAndDiscoverModels` stamps the provider before its `await` and
  /// publishes after it, so an OpenAI request that finishes AFTER the user switched to
  /// Gemini overwrote Gemini's models and verdict while `stateProvider` still read
  /// `.gemini` — the wrong answer wearing the right label, which is worse than no label.
  /// Found by Codex. Every path that changes what the state is ABOUT bumps this, and a
  /// completion that does not match its own generation publishes nothing.
  private var discoveryGeneration = 0

  /// Changing providers clears the previous provider's catalog and verdict. Same-provider
  /// assignment preserves them.
  ///
  /// **Async attribution additionally requires generation invalidation and guarded
  /// completion; this observer does not replace those protections.** An earlier version of
  /// this note claimed the observer closed the late-completion case too, which it does not:
  /// a stale request that has already passed this point is stopped by
  /// `discoveryGeneration`, not by anything here. Narrowed by Codex.
  ///
  /// `didSet` rather than a helper method because assignment is the ONLY way to change this
  /// field, and Swift runs `didSet` on every one of them, including any added later.

  enum KeyValidationState: Equatable {
    case idle
    case validating
    case valid
    case invalid(String)
  }

  /// #3776: identity is reserved before storage can suspend. A later cache/provider/check
  /// owns a newer generation, even if an older save subsequently commits successfully.
  struct CredentialAdmission {
    fileprivate let generation: Int
    fileprivate let provider: LLMProvider
    fileprivate let surface: ProviderSetupSurface
    fileprivate let selectedProvider: LLMProvider?
    fileprivate let importOverride: LLMProvider?
    fileprivate let tracksSelection: Bool
    fileprivate let selectionRevision: UInt64?
  }

  struct SavedCredential {
    fileprivate let value: String
    fileprivate let revision: UInt64?
    fileprivate let admission: CredentialAdmission
  }

  func admitCredentialMutation(
    provider: LLMProvider, settings: SettingsManager?, surface: ProviderSetupSurface
  ) -> CredentialAdmission {
    advanceForegroundEpoch(provider)
    invalidateInFlightDiscovery()
    // A previous key's terminal display verdict must not label the replacement valid
    // while it is being stored, even if reopening supersedes its automatic validation.
    if stateProvider == provider { keyValidationState = .idle }
    let selected: LLMProvider?
    switch surface {
    case .dictation: selected = settings?.llmProvider
    case .fileImport: selected = settings?.effectiveFileImportLLMProvider
    case .meetingSummary: selected = settings?.effectiveMeetingSummaryLLMProvider
    }
    return CredentialAdmission(
      generation: discoveryGeneration, provider: provider, surface: surface,
      selectedProvider: selected, importOverride: settings?.fileImportLLMProvider,
      tracksSelection: settings != nil,
      selectionRevision: settings.map { surface.selectionRevision(in: $0) })
  }

  private func admissionIsCurrent(_ admission: CredentialAdmission, settings: SettingsManager?)
    -> Bool
  {
    guard discoveryGeneration == admission.generation else { return false }
    guard admission.tracksSelection else { return true }
    guard let settings,
      admission.surface.selectionRevision(in: settings) == admission.selectionRevision
    else { return false }
    switch admission.surface {
    case .dictation: return settings.llmProvider == admission.selectedProvider
    case .fileImport:
      return settings.effectiveFileImportLLMProvider == admission.selectedProvider
        && settings.fileImportLLMProvider == admission.importOverride
    case .meetingSummary:
      return settings.effectiveMeetingSummaryLLMProvider == admission.selectedProvider
    }
  }

  func finishCredentialMutation(
    _ admission: CredentialAdmission, cleared: Bool, settings: SettingsManager?
  ) {
    advanceForegroundEpoch(admission.provider)
    // Revision changes invalidate this provider's old verdict regardless of who now owns
    // discovery. Never erase a newer unrelated provider's check after a slow Clear.
    pendingVerdicts[admission.provider] = nil
    completedVerdicts[admission.provider] = nil
    if admissionIsCurrent(admission, settings: settings) {
      if cleared {
        reset()
      } else {
        invalidateInFlightDiscovery()
        if stateProvider == admission.provider { keyValidationState = .idle }
      }
    }
  }

  func validateSavedCredential(
    _ value: String, revision: UInt64?, admission: CredentialAdmission, settings: SettingsManager,
    setupProgress: SetupProgress? = nil
  ) async {
    guard admissionIsCurrent(admission, settings: settings) else { return }
    if savedKeyPresence != nil {
      guard credentialRevision(for: admission.provider) == revision else { return }
    }
    await validateKeyAndDiscoverModels(
      provider: admission.provider, settings: settings, surface: admission.surface, source: .save,
      savedCredential: SavedCredential(value: value, revision: revision, admission: admission),
      setupProgress: setupProgress)
  }

  /// Setup observes actual discovery milestones. The callback never carries credential bytes.
  enum SetupPhase: Equatable { case listingModels, probingModels }
  typealias SetupProgress = @MainActor @Sendable (SetupPhase, UInt64?) -> Void
  typealias SetupDiscovery = @MainActor (
    LLMProvider, String, @escaping @Sendable () async -> Void
  ) async throws -> [LLMModelInfo]

  private let keychainManager: KeychainManager
  private let credentialAccess: CredentialAccessLane
  /// Isolated fixture injection; production retains the existing telemetry call below.
  typealias ValidationEmitter = @MainActor (
    LLMProvider, String, ApiKeyValidationSource, Int?, String?
  ) -> Void
  private let validationEmitter: ValidationEmitter?

  /// Where the per-provider model cache lives.
  ///
  /// Injectable because the shared preference store on a real machine already holds this
  /// user's OpenAI catalog, so a test asserting an EMPTY list after a cache load passes or
  /// fails on what happens to be on disk rather than on the code. Production takes the
  /// default and is unchanged. Found by Codex.
  private let cacheDefaults: UserDefaults
  /// #2884: set once the Ollama cache can only hold capability-filtered rows.
  static let ollamaCacheFilteredKey = "ollamaCacheFilteredV1"

  /// The saved-key owner whose credential revision a typed verdict is tied to. nil in tests
  /// that do not exercise the typed verdict; production always injects it.
  private let savedKeyPresence: SavedKeyPresence?

  /// The network call, injectable so a test drives every publication path below with a
  /// scripted answer instead of a provider. Required: production passes a closure that builds
  /// `LLMModelDiscovery` around the cloud model list read once per discovery run (#4353 D6).
  private let setupDiscovery: SetupDiscovery?
  private let discoverModels: @MainActor (LLMProvider, String) async throws -> [LLMModelInfo]

  init(
    keychainManager: KeychainManager, cacheDefaults: UserDefaults = .standard,
    savedKeyPresence: SavedKeyPresence? = nil,
    credentialAccess: CredentialAccessLane = .live,
    validationEmitter: ValidationEmitter? = nil,
    setupDiscovery: SetupDiscovery? = nil,
    discoverModels: @escaping @MainActor (LLMProvider, String) async throws -> [LLMModelInfo]
  ) {
    self.keychainManager = keychainManager
    self.credentialAccess = credentialAccess
    self.validationEmitter = validationEmitter
    self.cacheDefaults = cacheDefaults
    self.savedKeyPresence = savedKeyPresence
    self.setupDiscovery = setupDiscovery
    self.discoverModels = discoverModels
  }

  /// The revision of `provider`'s saved credential now, for a cloud provider with a presence
  /// owner; nil otherwise, which publishes no typed verdict.
  private func credentialRevision(for provider: LLMProvider) -> UInt64? {
    switch provider {
    case .openAI, .gemini, .claude: return savedKeyPresence?.revision(for: provider)
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return nil
    }
  }

  /// Abandon any request still in flight, and clear the markers it was going to resolve.
  ///
  /// The second half is the part round 2 caught. A bumped generation makes the old
  /// completion return early, which is correct and leaves `.validating` and the spinner
  /// standing with nothing left that can ever clear them: the gate said "Checking that
  /// engine" forever. A verdict already REACHED is left alone; only a pending one is
  /// dropped, because it is the only one whose author has been dismissed.
  private func invalidateInFlightDiscovery() {
    discoveryGeneration += 1
    isDiscoveringModels = false
    if keyValidationState == .validating { keyValidationState = .idle }
    pendingVerdicts = [:]
  }

  /// Reset discovery state (used when switching providers or clearing keys).
  func reset() {
    // Invalidate pending work before clearing ownership.
    // The explicit payload clears below also enforce reset when ownership is ALREADY nil,
    // because the owner observer ignores equal assignments. Not redundant. Found by Codex.
    invalidateInFlightDiscovery()
    stateProvider = nil
    discoveredModels = []
    keyValidationState = .idle
  }

  /// Validate an API key and discover available models for the given provider.
  /// Pass `settings` to auto-correct model selection if the current model is unavailable.
  /// `source` (#1173) tags which user action drove the pass for telemetry; the
  /// six refresh / provider-switch call sites take the default.
  /// `surface` says WHOSE model fields a repair may rewrite (#2772 chunk 3). Discovery run
  /// from the Transcribe a File wizard must repair the import's model, never dictation's:
  /// the two can be on different providers, and before the split there was only one pair of
  /// fields for a result to land in.
  func validateKeyAndDiscoverModels(
    provider: LLMProvider, settings: SettingsManager,
    surface: ProviderSetupSurface = .dictation,
    source: ApiKeyValidationSource = .modelDiscovery,
    savedCredential: SavedCredential? = nil,
    setupProgress: SetupProgress? = nil
  ) async {
    // #4721: a foreground check owns this provider from entry, before its first `await`, until
    // it returns by ANY path. The decrement is its own unconditional `defer`, registered before
    // every early return (the generation-guarded `defer` below does not run on all of them).
    advanceForegroundEpoch(provider)
    foregroundInFlight[provider, default: 0] += 1
    defer { foregroundInFlight[provider, default: 1] -= 1 }
    // Every earlier request is dismissed here, so none of their `.checking` markers can
    // outlive them (a superseded check never publishes again).
    if let savedCredential {
      guard admissionIsCurrent(savedCredential.admission, settings: settings) else { return }
      if savedKeyPresence != nil {
        guard credentialRevision(for: provider) == savedCredential.revision else { return }
      }
    } else {
      invalidateInFlightDiscovery()
    }
    let generation = discoveryGeneration
    // The surface's OWNERSHIP MODE at the moment the request was made. A discovery started
    // while the import had its own provider must not repair DICTATION's model because the
    // user pressed "Use dictation's polish settings" while it was in flight, even though the
    // provider still matches. Found by Codex.
    let importOverrideAtStart: LLMProvider?
    if let savedCredential {
      importOverrideAtStart = savedCredential.admission.importOverride
    } else {
      importOverrideAtStart = settings.fileImportLLMProvider
    }
    // Owner first. Until this request publishes, the previous provider's catalog must not
    // be sitting under this provider's name — and the synchronous missing-key return below
    // would have left it there permanently. `didSet` clears it on a real owner change and
    // leaves a same-provider refresh's list on screen, which is what a refresh should look
    // like. Found by Codex.
    stateProvider = provider
    keyValidationState = .validating
    isDiscoveringModels = true
    // Exact saved-key checks keep their committed revision. Ordinary Refresh captures the
    // credential revision again when its ordered read begins, so a preceding Save is not
    // mistaken for a mutation after that read. Later mutations still reject publication.
    var revisionAtStart = credentialRevision(for: provider)
    let selectionRevisionAtStart = surface.selectionRevision(in: settings)
    @MainActor
    func requestIdentityIsCurrent() -> Bool {
      guard discoveryGeneration == generation else { return false }
      guard surface.selectionRevision(in: settings) == selectionRevisionAtStart else {
        isDiscoveringModels = false
        if keyValidationState == .validating { keyValidationState = .idle }
        pendingVerdicts[provider] = nil
        return false
      }
      return true
    }
    @MainActor
    func requestStillCurrent() -> Bool {
      requestIdentityIsCurrent() && credentialStillCurrent(provider, revisionAtStart)
    }
    if savedCredential != nil || provider == .ollama || provider == .appleIntelligence {
      pendingVerdicts[provider] = revisionAtStart.map {
        PolishCloudVerdict(
          provider: provider, credentialRevision: $0, result: .checking,
          definitive: lastDefinitive(provider, revision: $0))
      }
    }
    // Lowered by whoever raised it, and only if nothing newer has raised it since. An
    // unconditional clear on the way out of a SUPERSEDED request turns off the spinner a
    // live one is still showing.
    defer {
      if discoveryGeneration == generation {
        isDiscoveringModels = false
        if keyValidationState == .validating {
          keyValidationState = .idle
          pendingVerdicts[provider] = nil
        }
      }
    }

    let apiKey: String
    if let savedCredential {
      guard savedCredential.value.isEmpty == false else {
        keyValidationState = .invalid(Self.noKeyMessage)
        pendingVerdicts[provider] = nil
        return
      }
      apiKey = savedCredential.value
    } else if provider == .ollama || provider == .appleIntelligence {
      apiKey = ""
    } else {
      let keychainId: String
      switch provider {
      case .openAI: keychainId = KeychainManager.openAIKeyID
      case .gemini: keychainId = KeychainManager.geminiKeyID
      case .claude: keychainId = KeychainManager.claudeKeyID
      // #2651: enumerated rather than `default:`. These providers hold no API
      // key, so there is no id to look up and the guard below reports the
      // missing key that is correctly absent. A NEW key-carrying provider
      // reaching a `default:` here would have got `""` and reported "No API
      // key found" forever, with no compiler complaint.
      case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: keychainId = ""
      }
      let readTurn = credentialAccess.reserve()
      let read = await credentialAccess.run(turn: readTurn) {
        guard requestIdentityIsCurrent() else { return nil as Result<String?, any Error>? }
        // Refresh may wait behind Save. This is the revision of the key actually read,
        // not the earlier revision present when the refresh request was admitted.
        revisionAtStart = credentialRevision(for: provider)
        pendingVerdicts[provider] = revisionAtStart.map {
          PolishCloudVerdict(
            provider: provider, credentialRevision: $0, result: .checking,
            definitive: lastDefinitive(provider, revision: $0))
        }
        return await CredentialIO.perform(.read(keychainId), using: keychainManager)
      }
      guard let read, requestStillCurrent() else { return }
      if case .fileImport = surface {
        guard settings.fileImportLLMProvider == importOverrideAtStart else { return }
      }
      guard case .success(let stored) = read, let key = stored, !key.isEmpty else {
        // Missing-key guard: no validation actually ran, so NO
        // `api_key.validation_completed` event (#1173). A missing or unreadable key is a
        // presence fact (`SavedKeyPresence`), never a typed rejection.
        keyValidationState = .invalid(Self.noKeyMessage)
        // No key could be read (absent, or a Keychain that did not answer): the check asked
        // nothing, so it ends without a new answer about the key. #4721: where an earlier
        // answer about this key is known, the check is recorded as one that could not tell,
        // keeping that answer beneath it, so the chip shows this check's own failure rather
        // than the older "Key valid". With nothing known, nothing is written.
        if let revisionAtStart, lastDefinitive(provider, revision: revisionAtStart) != nil {
          publishVerdict(.inconclusive, provider: provider, revision: revisionAtStart)
        } else {
          pendingVerdicts[provider] = nil
        }
        return
      }
      apiKey = key
    }

    do {
      let models: [LLMModelInfo]
      if let setupProgress, let setupDiscovery {
        // Bind the progress closure to the request that actually owns the saved key.
        let revision = revisionAtStart
        setupProgress(.listingModels, revision)
        models = try await setupDiscovery(provider, apiKey) { @MainActor [weak self] in
          guard let self, self.discoveryGeneration == generation,
            self.credentialStillCurrent(provider, revision),
            surface.selectionRevision(in: settings) == selectionRevisionAtStart
          else { return }
          setupProgress(.probingModels, revision)
        }
      } else {
        models = try await discoverModels(provider, apiKey)
      }
      guard requestStillCurrent() else { return }
      discoveredModels = models
      if provider != .appleIntelligence {
        cacheModels(models, for: provider)
      }
      if PolishSetupMonitor.usesCloudKey(provider), let revisionAtStart {
        for model in models {
          guard let observation = Self.observation(of: model, credentialRevision: revisionAtStart)
          else { continue }
          recordCloudModelObservation(
            provider: provider, model: model.id, observation: observation)
        }
      }
      keyValidationState = .valid
      publishVerdict(.accepted, provider: provider, revision: revisionAtStart)
      emitValidationCompleted(
        provider: provider, result: "valid", source: source,
        modelCount: models.count,
        discoveryOutcome: models.isEmpty ? "zero_models" : "models_found")

      guard setupProgress == nil else { return }
      switch surface {
      case .dictation:
        settings.applyDiscoveredModels(models, for: provider)
      case .fileImport:
        guard settings.fileImportLLMProvider == importOverrideAtStart else { break }
        settings.applyDiscoveredModelsForFileImport(models, for: provider)
      case .meetingSummary:
        MeetingSummaryModelPolicy.applyDiscoveredModels(models, for: provider, to: settings)
      }
    } catch LLMError.providerUnavailable {
      guard requestStillCurrent() else { return }
      publishVerdict(.inconclusive, provider: provider, revision: revisionAtStart)
      keyValidationState = .invalid(
        provider == .ollama
          ? Self.ollamaNotRunningMessage
          : Self.appleIntelligenceUnavailableMessage
      )
      discoveredModels = []
      emitValidationCompleted(provider: provider, result: "provider_unavailable", source: source)
    } catch let error as LLMError where error == .invalidAPIKey {
      guard requestStillCurrent() else { return }
      // The ONE producer of a typed rejection: the provider refused this key.
      publishVerdict(.rejected, provider: provider, revision: revisionAtStart)
      keyValidationState = .invalid(Self.invalidKeyMessage)
      discoveredModels = []
      emitValidationCompleted(provider: provider, result: "invalid", source: source)
    } catch let failure as ModelDiscoveryFailure
      where failure == .permissionDenied || failure == .invalidKeyUnconfirmed
    {
      // Gemini 403, or a 400 that only MENTIONS the invalid-key reason: shown exactly as before
      // (an invalid key, with the same telemetry), but neither is evidence the key was refused,
      // so the typed verdict is inconclusive (#3438).
      guard requestStillCurrent() else { return }
      publishVerdict(.inconclusive, provider: provider, revision: revisionAtStart)
      keyValidationState = .invalid(Self.invalidKeyMessage)
      discoveredModels = []
      emitValidationCompleted(provider: provider, result: "invalid", source: source)
    } catch {
      guard requestStillCurrent() else { return }
      publishVerdict(.inconclusive, provider: provider, revision: revisionAtStart)
      keyValidationState = .invalid(Self.validationFailureMessage(for: error))
      discoveredModels = []
      emitValidationCompleted(provider: provider, result: "error", source: source)
    }
  }

  /// Whether the credential this request started on is still the saved one. When a save or
  /// clear moved it, the request publishes nothing about the old key: not its models, legacy
  /// verdict, typed verdict or model repair. The pending markers are cleared because this
  /// request was their only author; the save path starts the next check itself.
  private func credentialStillCurrent(_ provider: LLMProvider, _ revisionAtStart: UInt64?) -> Bool {
    guard credentialRevision(for: provider) != revisionAtStart else { return true }
    isDiscoveringModels = false
    if keyValidationState == .validating { keyValidationState = .idle }
    pendingVerdicts[provider] = nil
    return false
  }

  private func publishVerdict(
    _ result: PolishCloudVerdict.Result, provider: LLMProvider, revision: UInt64?
  ) {
    pendingVerdicts[provider] = nil
    if let revision {
      writeCompletedVerdict(result, provider: provider, revision: revision, decidedAt: .now)
    }
  }

  /// The one completed-verdict write, shared by the foreground check and the launch check
  /// (#4721). A check that could not tell keeps the last definitive answer about this key.
  private func writeCompletedVerdict(
    _ result: PolishCloudVerdict.Result, provider: LLMProvider, revision: UInt64,
    decidedAt: ContinuousClock.Instant
  ) {
    completedVerdicts[provider] = PolishCloudVerdict(
      provider: provider, credentialRevision: revision, result: result, decidedAt: decidedAt,
      definitive: result == .inconclusive ? lastDefinitive(provider, revision: revision) : nil)
  }

  /// #4721: a dictation's own answer about the saved key (the provider refused it, or a polish
  /// with it worked), at the moment it arrived. Newest answer wins for the same key, so the
  /// Settings chip, the summary engine's monitor and dictation's warnings agree. A check still
  /// running keeps showing as checking; this answer sits beneath it as the last known one.
  func recordTakeKeyOutcome(
    provider: LLMProvider, credentialRevision revision: UInt64, rejected: Bool,
    observedAt: ContinuousClock.Instant
  ) {
    guard PolishSetupMonitor.usesCloudKey(provider), credentialRevision(for: provider) == revision
    else { return }
    mergeDefinitive(
      rejected: rejected, provider: provider, revision: revision, decidedAt: observedAt)
  }

  // MARK: - Launch key check ownership (#4721)

  /// Per provider: moves at every foreground entry (Save or Clear admission, a finished
  /// mutation, any foreground check), synchronously, before that entry's first `await`. A launch
  /// answer whose admission saw an older value is about a world that has since moved.
  private var foregroundEpoch: [LLMProvider: UInt64] = [:]
  /// Per provider: foreground checks running now, counted from entry to return, so a Refresh
  /// still waiting on the credential lane (no pending verdict yet) already counts.
  private var foregroundInFlight: [LLMProvider: Int] = [:]

  private func advanceForegroundEpoch(_ provider: LLMProvider) {
    foregroundEpoch[provider, default: 0] &+= 1
  }

  /// The launch check's claim on one provider, taken before its first `await` and reused by its
  /// one retry, so anything the person did since launch, finished or running, wins.
  struct LaunchAdmission: Equatable {
    let provider: LLMProvider
    fileprivate let epoch: UInt64
  }

  /// What one launch check learned about the saved key.
  enum LaunchCheckOutcome {
    /// The provider answered the list (the key works); one row per probed chosen model.
    case accepted([LLMModelInfo])
    /// The provider refused this key (`LLMError.invalidAPIKey`).
    case rejected
    /// Anything that says nothing about the key: offline, timeout, Gemini 403, 5xx.
    case inconclusive
  }

  /// A launch check may claim `provider` now: onboarding is done, and no foreground check and
  /// no Save or Clear owns it. nil otherwise.
  func beginLaunchCheck(provider: LLMProvider, settings: SettingsManager) -> LaunchAdmission? {
    guard launchMayProceed(provider, settings: settings) else { return nil }
    return LaunchAdmission(provider: provider, epoch: foregroundEpoch[provider, default: 0])
  }

  /// The admission still stands: nothing foreground has entered for its provider since it was
  /// taken, nothing owns the provider now, and onboarding is still done (setup can be restarted
  /// from Diagnostics). Read before a retry spends a request, and again at publication.
  func launchAdmissionIsCurrent(_ admission: LaunchAdmission, settings: SettingsManager) -> Bool {
    launchMayProceed(admission.provider, settings: settings)
      && foregroundEpoch[admission.provider, default: 0] == admission.epoch
  }

  private func launchMayProceed(_ provider: LLMProvider, settings: SettingsManager) -> Bool {
    settings.onboardingState == .completed
      && foregroundInFlight[provider, default: 0] == 0
      && savedKeyPresence?.hasPendingMutation(for: provider) != true
  }

  /// A launch check's answer. Writes ONLY the provider's completed verdict and its chosen
  /// models' observations, and only while its admission stands and the saved key is still the
  /// one it read (`credentialRevision`). Never touches the published catalog, the shared
  /// validation state, `pendingVerdicts`, the generation, the cache or any setting. Otherwise
  /// the answer is dropped without a trace: a newer foreground answer owns the provider.
  ///
  /// `decidedAt` is when the provider answered the list over HTTP: always present for an
  /// accepted or rejected key; nil for a check with no HTTP answer, which then writes no new
  /// definitive answer and keeps the last one about this key. Each model row keeps its own
  /// probe's time, so a dictation's newer answer about the key or a model stays newer.
  func recordLaunchCheck(
    admission: LaunchAdmission, credentialRevision revision: UInt64,
    decidedAt: ContinuousClock.Instant?, outcome: LaunchCheckOutcome, settings: SettingsManager
  ) {
    let provider = admission.provider
    guard PolishSetupMonitor.usesCloudKey(provider) else { return }
    // The request was sent whatever happens next: every attempt is counted, even one whose
    // answer is dropped below because a Save, Clear or Refresh owns the provider now.
    switch outcome {
    case .accepted(let models):
      emitValidationCompleted(
        provider: provider, result: "valid", source: .launch, modelCount: models.count)
    case .rejected:
      emitValidationCompleted(provider: provider, result: "invalid", source: .launch)
    case .inconclusive:
      emitValidationCompleted(provider: provider, result: "error", source: .launch)
    }
    guard launchAdmissionIsCurrent(admission, settings: settings),
      credentialRevision(for: provider) == revision
    else { return }
    switch outcome {
    case .accepted(let models):
      guard let decidedAt else { return }
      mergeDefinitive(rejected: false, provider: provider, revision: revision, decidedAt: decidedAt)
      // Each model's answer keeps its own probe time; the per-model merge decides which is
      // newest, whatever happened to the key verdict.
      for model in models {
        guard let observation = Self.observation(of: model, credentialRevision: revision)
        else { continue }
        recordCloudModelObservation(provider: provider, model: model.id, observation: observation)
      }
    case .rejected:
      guard let decidedAt else { return }
      mergeDefinitive(rejected: true, provider: provider, revision: revision, decidedAt: decidedAt)
    case .inconclusive:
      // A check that could not tell writes nothing: it neither creates an "unknown" for a key
      // nobody judged (which would hide History actions) nor touches a known answer.
      break
    }
  }

  /// The one write of a background DEFINITIVE answer (a launch check's list, a dictation's own
  /// request) about `provider`'s key at `revision`: kept only when no answer about the same key
  /// is newer. Written beneath any check still running, so that check's own answer, or its
  /// inconclusive carry-forward, starts from it. The foreground check (`publishVerdict`) is
  /// "now" and writes directly.
  private func mergeDefinitive(
    rejected: Bool, provider: LLMProvider, revision: UInt64, decidedAt: ContinuousClock.Instant
  ) {
    if let known = lastDefinitive(provider, revision: revision), known.decidedAt >= decidedAt {
      return
    }
    writeCompletedVerdict(
      rejected ? .rejected : .accepted, provider: provider, revision: revision,
      decidedAt: decidedAt)
  }

  /// The last accepted or rejected answer about `provider`'s key at `revision`, if any.
  private func lastDefinitive(_ provider: LLMProvider, revision: UInt64)
    -> PolishCloudVerdict.Definitive?
  {
    guard let completed = completedVerdicts[provider], completed.credentialRevision == revision
    else { return nil }
    return completed.lastDefinitive
  }

  /// #3142: the key check's own sentences, apart from the flow so a test can pin the English.
  static var noKeyMessage: String {
    String(
      localized: "No API key found",
      comment: "AI Polish settings, checking the API key: no key is saved for this provider.")
  }

  static var ollamaNotRunningMessage: String {
    String(
      localized: "Ollama is not running. Start it with: ollama serve",
      comment:
        "AI Polish settings, checking the API key: Ollama is not running. Keep the command ollama serve as is."
    )
  }

  static var appleIntelligenceUnavailableMessage: String {
    String(
      localized: "Apple Intelligence not available on this system.",
      comment: "AI Polish settings, checking the API key: this Mac can't use Apple Intelligence.")
  }

  static var invalidKeyMessage: String {
    String(
      localized: "Invalid API key",
      comment: "AI Polish settings, checking the API key: the provider rejected the key.")
  }

  /// #3142: what the key check shows for an error it has no specific wording for. A discovery
  /// failure the app describes itself, then an LLMError's translated display message when it has
  /// one; otherwise the error's own description.
  nonisolated static func validationFailureMessage(for error: any Error) -> String {
    if let failure = error as? ModelDiscoveryFailure { return failure.displayMessage }
    return (error as? LLMError)?.localizedDisplayMessage ?? error.localizedDescription
  }

  /// #1173: emit `api_key.validation_completed` for a terminal validation result.
  /// Provider identity only — never the key. Gated to real cloud BYOK providers
  /// (Codex r2; widened to include Claude, issue #158): Ollama and Apple
  /// Intelligence are keyless local providers, so their discovery outcome is
  /// NOT an API-key validation and must stay out of the `api_key.*` metrics.
  private func emitValidationCompleted(
    provider: LLMProvider, result: String, source: ApiKeyValidationSource,
    modelCount: Int? = nil, discoveryOutcome: String? = nil
  ) {
    guard provider == .openAI || provider == .gemini || provider == .claude else { return }
    if let validationEmitter {
      validationEmitter(provider, result, source, modelCount, discoveryOutcome)
      return
    }
    TelemetryService.shared.apiKeyValidationCompleted(
      provider: provider.rawValue, result: result, source: source.rawValue,
      modelCount: modelCount, discoveryOutcome: discoveryOutcome)
  }

  /// Load cached models from UserDefaults for the given provider.
  ///
  /// #2884: a catalog cached before an exclusion pattern existed still carries the excluded
  /// id (`gemini-3.5-transcribe`), and the cloud panes' `onAppear` reaches only this path —
  /// discovery re-runs on a key save or a provider switch, never on a plain open. So the
  /// cache is pruned through discovery's own predicate here and re-written. #4353 D2: loading
  /// or pruning a cloud cache never writes any surface's selected model; a chosen id that the
  /// pruned list no longer holds stays chosen and is shown as chosen.
  func loadCachedModels(for provider: LLMProvider) {
    // #2772 chunk 3: a cache load says nothing about whether THIS provider's key works, so
    // a validation verdict earned by a different provider must not survive the switch.
    // A cache load is a new owner of the published state, so an in-flight discovery must not
    // land on top of it — and dismissing that request is what leaves a pending verdict with
    // no author, which `invalidateInFlightDiscovery` clears. The owner change itself clears
    // a DIFFERENT provider's models and verdict through `stateProvider`'s `didSet`.
    invalidateInFlightDiscovery()
    stateProvider = provider
    // #3142: Apple Intelligence's row comes from a local availability check, never the cache.
    // Discovery stopped caching it, but a cache written by an older build can still hold a row
    // whose status or language is stale; recomputing answers both, and parses no text.
    if provider == .appleIntelligence {
      discoveredModels = LLMModelDiscovery.appleIntelligenceModelInfo()
      return
    }
    let key = "cachedModels_\(provider.rawValue)"
    // #2884: rows cached before the capability filter carry no capability to prune by, so
    // the first load drops the Ollama cache once; live discovery refills it filtered.
    if provider == .ollama, !cacheDefaults.bool(forKey: Self.ollamaCacheFilteredKey) {
      cacheDefaults.removeObject(forKey: key)
      cacheDefaults.set(true, forKey: Self.ollamaCacheFilteredKey)
      discoveredModels = []
      return
    }
    guard let data = cacheDefaults.data(forKey: key),
      let models = try? JSONDecoder().decode([LLMModelInfo].self, from: data)
    else {
      discoveredModels = []
      return
    }
    // Mirrors `LLMModelDiscovery.discoverModels`: the three cloud catalogs are filtered,
    // Ollama's is not, and the bundled engines never reach this path.
    let pruned: [LLMModelInfo]
    switch provider {
    case .openAI, .gemini, .claude:
      pruned = models.filter { !LLMModelDiscovery.isExcludedModelID($0.id) }
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      pruned = models
    }
    discoveredModels = pruned
    if pruned.count != models.count { cacheModels(pruned, for: provider) }
  }

  private func cacheModels(_ models: [LLMModelInfo], for provider: LLMProvider) {
    let key = "cachedModels_\(provider.rawValue)"
    if let data = try? JSONEncoder().encode(models) {
      cacheDefaults.set(data, forKey: key)
      // A fresh Ollama list is already filtered; never let the one-time drop delete it.
      if provider == .ollama { cacheDefaults.set(true, forKey: Self.ollamaCacheFilteredKey) }
    }
  }
}
