import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
import EnviousWisprServices
import Foundation

/// The production owners Setup is assembled from (#4528 chunk C2c.1). Built once by the window
/// wiring (C2c.2) from the bootstrapper's existing owners; nothing here is a second store.
@MainActor
struct OnboardingLiveOwners {
  let settings: SettingsManager
  let modelDelivery: ModelDeliveryHome
  let whisperSetup: WhisperSetupService
  /// #4578: speech-model questions and commands (installed, download, cancel).
  let speechModels: SpeechModelLibrary
  let localPolish: LocalPolishRuntimeSet
  let engineCoordinator: EngineCoordinator
  let aiAvailability: AIAvailabilityCoordinator
  let llmDiscovery: LLMModelDiscoveryCoordinator
  let savedKeyPresence: SavedKeyPresence
  let permissions: PermissionsService
  /// The EG-1 sizes' manifest totals, measured facts and versions, as the bootstrapper already
  /// stores them (`PolishSetupWiring.egOneSizeCatalog`): download sizes for the preflight and the
  /// Setup polish tiles (D3a, plan M77).
  let egOneSizeCatalog: EGOneSizeCatalog
  /// The cloud model list settings telemetry projects model ids with (F2b).
  let cloudModelList: CloudModelListHolder
  /// The engine warm-up owner (P2, `onboardingWarmup()`).
  let dictationRuntime: DictationRuntime
  /// Brings the app forward when Setup shows (the desktop-effects owner, #2455 C3).
  let application: any ApplicationActivating
  /// The Setup shortcut screen's rehearsal listener (D5; live type in DesktopEffects).
  let setupShortcutMonitor: any SetupShortcutMonitoring
  /// The saved-key writer over the Keychain, presence and discovery owners Settings uses: See
  /// all's Cloud tab saves and checks keys through it (D3b, M82).
  let credentials: CredentialWriter
  let liveRecording: LiveRecordingState
  let audioDevices: AudioDeviceList
}

extension OnboardingCoordinator.Dependencies {
  /// The coordinator's production dependencies over the existing owners.
  @MainActor
  static func live(
    _ owners: OnboardingLiveOwners, facts: OnboardingLiveFacts,
    sleepAssertion: OnboardingSleepAssertion,
    onPracticeOutcome: @escaping (OnboardingPracticeOutcome) -> Void,
    onCompleted: @escaping () -> Void
  ) -> Self {
    let settings = owners.settings
    let appleIntelligence: () -> AppleIntelligenceSetupState = {
      OnboardingLiveMapping.appleIntelligence(
        notice: owners.aiAvailability.onboardingPolishNoticeForDisplay,
        live: facts.appleIntelligenceLive)
    }
    // M73: the language is passed in; nil (not chosen yet) is the language the app already uses.
    let recommendation = { (language: LanguageMode?) in
      SetupAdvice.recommendation(
        languageMode: language ?? settings.languageMode, appleIntelligence: appleIntelligence(),
        capabilities: OnboardingLiveMapping.speechCapabilities,
        isOffered: { $0.family != .cohere || CohereModels.isOffered })
    }
    return Self(
      downloads: OnboardingDownloads(
        owners: OnboardingLiveMapping.downloadOwners(owners)),
      readinessSources: OnboardingLiveMapping.withFaults(
        .live(
          speechModels: owners.speechModels, engineCoordinator: owners.engineCoordinator,
          localPolish: owners.localPolish,
          appleIntelligence: appleIntelligence,
          cloudEvidence: { provider in
            OnboardingLiveMapping.cloudEvidence(
              provider: provider,
              selectedModel: settings.llmProvider == provider ? settings.llmModel : nil,
              verdict: owners.llmDiscovery.cloudVerdicts[provider],
              currentRevision: owners.savedKeyPresence.revision(for: provider),
              observations: owners.llmDiscovery.cloudModelObservations)
          },
          permissions: {
            // #4923: ready means the one classification is full (Choose Apps and pending are not).
            (
              owners.permissions.resolvedMicrophoneStatus == .authorized,
              owners.permissions.resolvedAccessibilityAccess == .full
            )
          },
          accessibility: { owners.permissions.resolvedAccessibilityAccess })),
      legacyState: { settings.onboardingState },
      checkpointData: { settings.onboardingCheckpointData },
      writeCheckpoint: { settings.onboardingCheckpointData = $0 },
      writeLegacyState: { settings.onboardingState = $0 },
      markCompleted: { settings.onboardingState = .completed },
      restartOnboarding: { settings.restartOnboarding() },
      writeLanguage: { mode in if settings.languageMode != mode { settings.languageMode = mode } },
      writeNonLocalPolish: { OnboardingCoordinator.writeNonLocalPolish($0, to: settings) },
      savedChoices: { OnboardingLiveMapping.savedChoices(settings) },
      recommended: { language in
        let advice = recommendation(language)
        return OnboardingLiveMapping.recommended(advice)
      },
      // Memory only (§3.2 `parallelDownloadsMinMemoryGiB`): no language dependence.
      downloadsInParallel: { recommendation(nil).parallelDownloads },
      downloadBytes: { model in
        let bytes = OnboardingLiveMapping.downloadBytes(
          model, parakeet: owners.modelDelivery.parakeetHandle?.modelTotalBytes,
          whisper: owners.modelDelivery.whisperRegistration?.manifest.totalBytes,
          egOne: owners.egOneSizeCatalog.downloadBytes,
          s1Mini: OnboardingLiveMapping.s1MiniBundledBytes)
        // Every model Setup offers ships a manifest: a missing size is a wiring defect, never 0.
        assert(bytes != nil, "no manifest size for \(model)")
        return bytes
      },
      freeDiskBytes: { nil },
      availableDiskBytes: { neededBytes, minGeneration in
        #if DEBUG
          // Fault `disk-short`: one free byte, so the real preflight blocks (no file written).
          if OnboardingDebugFaults.active.contains(.diskShort) { return 1 }
        #endif
        return MacProfileReader.availableStartupDiskBytes(
          neededBytes: neededBytes, minGeneration: minGeneration)
      },
      refreshDiskSpace: { MacProfileReader.refreshStartupDiskSpace() },
      acquireSleepAssertion: { sleepAssertion.acquire() },
      releaseSleepAssertion: { sleepAssertion.release() },
      now: { Date() },
      warmEngine: { engine in
        // Only the engine the person picked, once it is the loaded one and no switch runs: the
        // captured driver is then that engine's.
        let status = owners.engineCoordinator.status
        guard status.selected.family == engine, status.active.family == engine, status.switchPhase == .idle
        else { return nil }
        let warmup = owners.dictationRuntime.onboardingWarmup()
        #if DEBUG
          return OnboardingDebugFaults.apply(to: warmup)
        #else
          return warmup
        #endif
      },
      onPracticeOutcome: onPracticeOutcome,
      onCompleted: onCompleted,
      freshPermissions: { deadline in
        async let micOutcome = owners.permissions.liveMicrophoneStatus(deadline: deadline)
        // #4923: the same classification, read fresh; a newer blocking decision wins.
        async let axOutcome = owners.permissions.liveSetupAccessibility(deadline: deadline)
        let (mic, ax) = await (micOutcome, axOutcome)
        guard case .value(let status) = mic, case .value(let access) = ax else {
          return nil
        }
        return (status == .authorized, access == .full)
      },
      accessibilityDecisionMark: { owners.permissions.accessibilityDecisionSerial })
  }
}

extension OnboardingRuntime.Inputs {
  /// The runtime's production inputs over the same owners.
  @MainActor
  static func live(
    _ owners: OnboardingLiveOwners, coordinator: OnboardingCoordinator
  ) -> Self {
    Self(
      readObservedFacts: { [weak coordinator] in
        OnboardingLiveMapping.observedSnapshot(
          owners, choices: coordinator?.state.choices ?? .init())
      },
      downloadSnapshot: { [weak coordinator] in
        guard let coordinator else { return nil }
        #if DEBUG
          // Fault `slow-network`: a synthetic 0.1 MB/s stream for the notice; no real transfer.
          if OnboardingDebugFaults.active.contains(.slowNetwork) {
            return OnboardingDownloadSnapshot(
              speech: .init(
                id: "simulated-slow", phase: .downloading(fraction: nil),
                downloadedBytes: Int64(Date().timeIntervalSince1970 * 100_000), totalBytes: nil))
          }
        #endif
        return OnboardingLiveMapping.downloadSnapshot(
          choices: coordinator.state.choices, queuedPolish: coordinator.queuedPolishID,
          downloads: OnboardingDownloads(
            owners: OnboardingLiveMapping.downloadOwners(owners)),
          bytes: { model in
            OnboardingLiveMapping.downloadBytes(
              model, parakeet: owners.modelDelivery.parakeetHandle?.modelTotalBytes,
              whisper: owners.modelDelivery.whisperRegistration?.manifest.totalBytes,
              egOne: owners.egOneSizeCatalog.downloadBytes,
              s1Mini: OnboardingLiveMapping.s1MiniBundledBytes)
          })
      },
      downloadsFinished: { [weak coordinator] in
        guard let coordinator else { return false }
        let downloads = OnboardingDownloads(
          owners: OnboardingLiveMapping.downloadOwners(owners))
        return OnboardingLiveMapping.downloadsFinished(
          coordinator.state.choices, downloads: downloads)
      },
      sampleAppleIntelligence: {
        // `launchSnapshot()` is synchronous and "not guaranteed fast"
        // (AppleIntelligenceDiagnosticsService.launchSnapshot's caller contract): it must leave
        // the main actor. A plain `Task` would inherit the main actor; `@concurrent` cannot wrap
        // a synchronous static call from here. Same reader as AIAvailabilityCoordinator's.
        await Task.detached(priority: .utility) {
          AppleIntelligenceDiagnosticsService.launchSnapshot().liveAvailability
        }.value
      },
      recheckAppleIntelligence: { owners.aiAvailability.debouncedCheck() },
      now: { Date() },
      readOfferStage: { [weak coordinator] in
        OnboardingLiveMapping.offerStage(owners, choices: coordinator?.state.choices ?? .init())
      },
      refreshPermissions: {
        owners.permissions.refreshAllStatuses(domains: [.microphone, .accessibility])
      })
  }
}

/// Pure mappings from owner facts to Setup's inputs, tested directly.
enum OnboardingLiveMapping {
  /// The download owners every live closure uses, with any DEBUG fault applied at that boundary.
  @MainActor
  static func downloadOwners(_ owners: OnboardingLiveOwners) -> OnboardingDownloadOwners {
    let live = OnboardingDownloadOwners.live(
      settings: owners.settings, modelDelivery: owners.modelDelivery,
      whisperSetup: owners.whisperSetup, speechModels: owners.speechModels,
      localPolish: owners.localPolish)
    #if DEBUG
      return OnboardingDebugFaults.apply(to: live)
    #else
      return live
    #endif
  }

  /// Readiness sources with any DEBUG fault applied at that boundary.
  @MainActor
  static func withFaults(_ sources: OnboardingReadinessSources) -> OnboardingReadinessSources {
    #if DEBUG
      return OnboardingDebugFaults.apply(to: sources)
    #else
      return sources
    #endif
  }

  /// Until the first off-main sample arrives the live answer is unknown, which the one mapping
  /// treats as not available; no diagnosis is inferred from the OS or chip.
  static func appleIntelligence(
    notice: AppleIntelligenceAvailabilityReport.OnboardingPolishNotice?,
    live: AppleIntelligenceLiveAvailability?
  ) -> AppleIntelligenceSetupState {
    AppleIntelligenceSetupState.from(notice: notice, live: live ?? .unknown)
  }

  /// A cloud pick counts only with the CURRENT verdict (not a carried definitive answer) for
  /// the saved-key revision saved now, accepted, for the explicitly selected model, which no
  /// observation under that revision confirms unavailable. Checking, rejected and inconclusive
  /// all read not passed. Stored keys or cached model lists never pass.
  static func cloudEvidence(
    provider: LLMProvider, selectedModel: String?, verdict: PolishCloudVerdict?,
    currentRevision: UInt64?, observations: [LLMProvider: [String: CloudModelObservation]]
  ) -> OnboardingCloudEvidence? {
    guard let selectedModel, !selectedModel.isEmpty, let verdict, verdict.provider == provider
    else {
      return nil
    }
    let modelBroken = CloudModelObservation.confirmsUnavailable(
      observations, provider: provider, model: selectedModel, credentialRevision: currentRevision)
    return OnboardingCloudEvidence(
      provider: provider, model: selectedModel, checkedRevision: verdict.credentialRevision,
      currentRevision: currentRevision, accepted: verdict.result == .accepted && !modelBroken)
  }

  /// The manifest total for a model Setup may download, from its owner.
  static func downloadBytes(
    _ model: OnboardingModel, parakeet: Int64?, whisper: Int64?, egOne: [EGOneSize: Int64],
    s1Mini: Int64?
  ) -> Int64? {
    switch model {
    case .speech(.parakeet): return parakeet
    case .speech(.whisper): return whisper
    case .speech(.cohere): return nil  // Setup offers Cohere in phase 5 (#5414).
    case .polish(let id):
      if let size = id.size { return egOne[size] }
      return id.provider == .s1Mini ? s1Mini : nil
    }
  }

  /// S1-mini's registration is local to the bootstrapper's init (no owner keeps it), so its
  /// total is read from the same bundled manifest that registration loads, once.
  static let s1MiniBundledBytes: Int64? = try? DeliveryManifest.loadBundled(
    resource: "s1-delivery-manifest"
  ).totalBytes

  /// The picks a person mid-way through the old Setup already saved (legacy resume).
  @MainActor
  static func savedChoices(_ settings: SettingsManager) -> OnboardingChoices {
    var choices = OnboardingChoices()
    choices.languageMode = settings.languageMode
    choices.speech = settings.selectedBackend
    switch settings.llmProvider {
    case .none: choices.polish = OnboardingChoices.polishOff
    case .openAI, .gemini, .claude:
      choices.polish = OnboardingChoices.polishCloud
      choices.cloudProvider = settings.llmProvider
      choices.cloudModel = settings.llmModel.isEmpty ? nil : settings.llmModel
    case .ollama, .egM: choices.polish = nil
    case .egOne, .s1Mini, .appleIntelligence:
      let model = settings.polishModelID(for: settings.llmProvider)
      choices.polish = SetupRules.registeredPolish.first { $0.value == model }?.key
    }
    return choices
  }

  /// TEMPORARY BOUNDARY (#5414 chunk 5E): Setup's screens, coordinator and downloads still hold
  /// two engines, so the recommender's model becomes a Setup engine here. A Cohere suggestion
  /// becomes what Setup suggested before Cohere: the Cohere row comes after Parakeet's in the
  /// rules, so a Cohere pick means Parakeet does not speak the language, and today's answer there
  /// is Whisper. The Setup-screens writer deletes this function and `speechCapabilities` below
  /// once Setup handles `SpeechModelID`.
  static func setupEngine(for model: SpeechModelID) -> ASRBackendType {
    model.family == .cohere ? .whisper : model.family
  }

  /// The engines' languages for advice, plus Cohere's (`LanguageLockOptions.speechCapabilities`
  /// does not carry them yet).
  static var speechCapabilities: SpeechLanguageCapabilities {
    let base = LanguageLockOptions.speechCapabilities
    return SpeechLanguageCapabilities(
      parakeet: base.parakeet, whisper: base.whisper, cohere: CohereLanguages.codes)
  }

  /// The advice a Setup visit holds, every field from this one read (plan M71, M77).
  static func recommended(_ advice: SetupRecommendation) -> OnboardingRecommended {
    OnboardingRecommended(
      speech: setupEngine(for: advice.speech), polish: preselectedPolish(advice),
      rulesVersion: advice.rulesVersion,
      polishCards: advice.polishCards, appleIntelligence: advice.appleIntelligence)
  }

  /// The polish card the recommendation preselects (`SetupAdvice.recommendedPolishProvider`'s
  /// own expression, as the rule identifier).
  static func preselectedPolish(_ recommendation: SetupRecommendation) -> String {
    recommendation.polishCards.first { $0.preselected }?.model ?? recommendation.polishPrimary
  }

  /// #4845 D-A: one typed view of the current picks' downloads, from the owners' in-memory phases
  /// and the cached manifest sizes (no I/O). Downloaded bytes are owner fraction × manifest total,
  /// since the local runtimes publish fractions only; nil when the owner reports no fraction.
  @MainActor
  static func downloadSnapshot(
    choices: OnboardingChoices, queuedPolish: String?, downloads: OnboardingDownloads,
    bytes: (OnboardingModel) -> Int64?
  ) -> OnboardingDownloadSnapshot? {
    func pick(_ id: String, _ phase: OnboardingDownloadPhase?, _ model: OnboardingModel)
      -> OnboardingDownloadSnapshot.Pick?
    {
      guard let phase else { return nil }
      let size = bytes(model)
      var done: Int64?
      if case .downloading(let fraction?) = phase, let size {
        done = Int64(fraction * Double(size))
      }
      return .init(id: id, phase: phase, downloadedBytes: done, totalBytes: size)
    }
    var snapshot = OnboardingDownloadSnapshot()
    if let speech = choices.speech {
      snapshot.speech = pick(
        "speech:\(speech.rawValue)", downloads.speechPhase(speech), .speech(speech))
    }
    if let polish = choices.polish, let model = OnboardingDownloads.localModel(forPolish: polish) {
      snapshot.polish = pick("polish:\(polish)", downloads.polishPhase(polish), .polish(model))
      if queuedPolish == polish { snapshot.queuedPolishID = polish }
    }
    return snapshot.speech == nil && snapshot.polish == nil ? nil : snapshot
  }

  /// Every required current download is on the Mac (non-local polish needs none).
  @MainActor
  static func downloadsFinished(_ choices: OnboardingChoices, downloads: OnboardingDownloads)
    -> Bool
  {
    guard let speech = choices.speech, downloads.speechPhase(speech) == .installed else {
      return false
    }
    guard let polish = choices.polish, OnboardingDownloads.localModel(forPolish: polish) != nil
    else {
      return true
    }
    return downloads.polishPhase(polish) == .installed
  }

  /// #4845: the current polish pick's transfer stage without its progress (the runtime's
  /// `readOfferStage`); "none" for a pick with no local runtime.
  @MainActor
  static func offerStage(_ owners: OnboardingLiveOwners, choices: OnboardingChoices) -> AnyHashable
  {
    guard let polish = choices.polish,
      let model = OnboardingDownloads.localModel(forPolish: polish),
      let runtime = owners.localPolish.runtime(for: model)
    else { return AnyHashable("none") }
    return AnyHashable("\(polish):\(transferStage(runtime.installState))")
  }

  /// A transfer's stage without its progress.
  static func transferStage(_ state: EGOneInstallState) -> String {
    switch state {
    case .notInstalled: "none"
    case .downloading: "downloading"
    case .verifying: "verifying"
    case .installed: "installed"
    case .paused, .updatePaused: "paused"
    case .failed: "failed"
    }
  }

  /// The readiness-relevant summary of every tracked owner fact (read inside observation).
  @MainActor
  static func observedSnapshot(_ owners: OnboardingLiveOwners, choices: OnboardingChoices)
    -> AnyHashable
  {
    var facts: [String] = []
    let delivery = owners.modelDelivery
    if case .admitted = delivery.parakeetState { facts.append("parakeet:installed") }
    facts.append("parakeet:retry=\(delivery.parakeetNeedsExplicitRetry)")
    if case .ready = owners.whisperSetup.setupState { facts.append("whisper:installed") }
    let status = owners.engineCoordinator.status
    facts.append("engine:\(status.selected.rawValue):\(status.selectedReadiness)")
    if let polish = choices.polish, let model = OnboardingDownloads.localModel(forPolish: polish),
      let runtime = owners.localPolish.runtime(for: model)
    {
      if case .installed = runtime.installState { facts.append("polish:installed") }
      facts.append("polish:server=\(runtime.serverActivity)")
      if case .red = runtime.health { facts.append("polish:red") }
    }
    facts.append(
      "afm:\(String(describing: owners.aiAvailability.onboardingPolishNoticeForDisplay))")
    facts.append("afm:report=\(owners.aiAvailability.latestReport?.overallStatus.rawValue ?? "-")")
    if let provider = choices.cloudProvider {
      let verdict = owners.llmDiscovery.cloudVerdicts[provider]
      facts.append("cloud:\(verdict.map { "\($0.credentialRevision):\($0.result)" } ?? "-")")
      facts.append(
        "cloud:rev=\(owners.savedKeyPresence.revision(for: provider).map(String.init) ?? "-")")
      if let model = choices.cloudModel {
        let seen = owners.llmDiscovery.cloudModelObservations[provider]?[model]
        facts.append("cloud:model=\(seen.map { "\($0.credentialRevision):\($0.works)" } ?? "-")")
      }
    }
    facts.append(
      "perm:\(owners.permissions.resolvedMicrophoneStatus?.rawValue ?? -1):\(owners.permissions.resolvedAccessibilityAccess.map { "\($0)" } ?? "?")"
    )
    return AnyHashable(facts)
  }
}
