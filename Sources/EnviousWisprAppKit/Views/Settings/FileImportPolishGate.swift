import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish

// MARK: - May the import proceed with the engine it has chosen? (#2772 chunk 3)

/// #2772 finding 7a: the old Polish step let a user press Continue with a cloud engine selected
/// and no API key at all. The card said "Needs a key" and the wizard moved on, then the
/// import ran and polish was silently skipped. This decides whether the engine can be used:
/// Set up's button and the AI polish page's Use both ask it, and the page says why not (#5613).
///
/// **Why this is not `ProviderStatusMapping`.** That mapping answers "what do I show for
/// this engine", and its answers are deliberately reassuring where a state is transient —
/// a cloud key that is present but never validated reads "Not checked", which is correct to
/// display and says nothing about whether the run may start. This answers "may the run
/// start", and the two disagree on real states. They read the SAME facts
/// (`PolishSetupFacts`, #3438), so a new engine must be added to both; both are exhaustive
/// switches over `LLMProvider`, which is what makes the compiler ask rather than a reader
/// remembering to.
///
/// Pure and value-typed on purpose: `FileImportPolishGateTests` walks the whole grid with no
/// app running.
enum FileImportPolishReadiness: Equatable {
  case ready
  case blocked(FileImportPolishBlock)

  var isReady: Bool { self == .ready }

  /// #5394: a file cannot start on the ChatGPT plan without a model, because it would come back
  /// without polish. Every other verdict stands.
  func requiring(_ model: ChatGPTModelChoice) -> FileImportPolishReadiness {
    switch (self, model) {
    case (.blocked, _), (.ready, .chosen): return self
    case (.ready, .asking): return .blocked(.checking)
    case (.ready, .missing): return .blocked(.needsSetup)
    }
  }

  /// The footer sentence under the disabled Continue button, or nil when nothing blocks.
  var footer: String? {
    switch self {
    case .ready: return nil
    case .blocked(let block): return block.footer
    }
  }
}

/// Why the run may not start. Three of these are the user's move and one clears itself; the
/// sentences differ because "finish setting this up" is wrong advice for a Mac that cannot
/// run the engine at all, and worse advice while we are still asking.
enum FileImportPolishBlock: Equatable {
  /// The user must finish setting the chosen engine up, or choose a different one.
  case needsSetup
  /// We are still asking, and the answer arrives on its own in a moment.
  case checking
  /// The engine or its model is downloading. Apart from `checking` because it can take many
  /// minutes, and the setup page shows how far it is (#5613).
  case downloading
  /// The saved credential could not be read at all. Distinct from "there is no key",
  /// because telling a user with a working key that they have none is the failure mode
  /// §7 of the plan names.
  case couldNotCheckKey
  /// The engine reports something other than available, and we cannot say why from here.
  ///
  /// Distinct from `needsSetup`, which tells the user to finish something, and from a claim
  /// that the Mac cannot run it — an overall availability status does not establish that,
  /// and the editor below already shows the report's own explanation and a re-check. Found
  /// by Codex, on a first version that said "cannot run on this Mac" for a degraded or
  /// unknown reading.
  case availabilityUnconfirmed
  /// A key is TYPED but not saved. Distinct from "no key", because the user has done the
  /// work and is one button from finished, and because polish reads the Keychain and not
  /// the text field, so an unsaved draft would run as no key at all.
  case unsavedKey

  var footer: String {
    switch self {
    case .needsSetup:
      // Founder copy, from the approved prototype. Do not reword.
      return String(
        localized: "Finish setting this one up, or pick another.",
        comment: "Transcribe a File, AI polish page: why the engine cannot be used yet.")
    case .checking:
      return String(
        localized: "Checking that engine. One moment.",
        comment: "Transcribe a File, AI polish page: why the engine cannot be used yet.")
    case .downloading:
      return String(
        localized: "Still downloading. Wait for it, or pick another.",
        comment: "Transcribe a File, AI polish page: why the engine cannot be used yet.")
    case .availabilityUnconfirmed:
      return String(
        localized: "That engine is not ready. Check its status below, or pick another.",
        comment: "Transcribe a File, AI polish page: why the engine cannot be used yet.")
    case .couldNotCheckKey:
      return String(
        localized: "We could not check your saved key. Try again, or pick another.",
        comment: "Transcribe a File, AI polish page: why the engine cannot be used yet.")
    case .unsavedKey:
      return String(
        localized: "Press Save to finish, or pick another.",
        comment:
          "Transcribe a File, AI polish page: why the engine cannot be used yet. Save is the button beside the API key field."
      )
    }
  }
}

enum FileImportPolishGate {
  /// The decision composed from the LIVE coordinators, for `provider`. One composer for the
  /// two callers that must agree: the Transcribe a File screen (Continue and Start) and the
  /// DEBUG import door (#2885), which walks the same steps without the screen and must
  /// refuse exactly what the screen refuses. The screen alone knows whether a key was
  /// TYPED but not saved; the door has no draft and passes `false`.
  ///
  /// `keyValidation` is taken only when the discovery coordinator's verdict is about THIS
  /// provider: it is shared with the AI Polish page, which may have validated another.
  @MainActor
  static func readiness(
    provider: LLMProvider,
    savedKey: SavedKeyState,
    hasUnsavedKeyDraft: Bool,
    importOllamaModel: String,
    llmDiscovery: LLMModelDiscoveryCoordinator,
    localPolishRuntimes: LocalPolishRuntimeSet,
    egOneSize: EGOneSize,
    aiAvailability: AIAvailabilityCoordinator,
    setup: SetupCoordinator,
    savedKeyPresence: SavedKeyPresence,
    chatGPTPlan: ChatGPTPlanFact?
  ) -> FileImportPolishReadiness {
    // Storage admitted through either editor or the dev door is not ready yet. Cached
    // saved flags cannot authorize an import while that key is being replaced/cleared.
    // #5394: on "ChatGPT plan" the OpenAI key is not used, so its changes do not matter.
    let onPlan = provider == .openAI && chatGPTPlan != nil
    if !onPlan, savedKeyPresence.hasPendingMutation(for: provider) { return .blocked(.checking) }
    // The caller's one saved-key read goes in this provider's slot; no other slot is read.
    let saved = savedKey.asSavedFlag
    return readiness(
      provider: provider,
      facts: .live(
        localPolishRuntimes: localPolishRuntimes,
        egOneSize: egOneSize,
        aiAvailability: aiAvailability, setup: setup,
        validationProvider: llmDiscovery.stateProvider,
        cloudValidation: llmDiscovery.keyValidationState,
        openAIKeySaved: provider == .openAI ? saved : nil,
        geminiKeySaved: provider == .gemini ? saved : nil,
        claudeKeySaved: provider == .claude ? saved : nil,
        savedKeyPresence: savedKeyPresence,
        cloudVerdicts: llmDiscovery.cloudVerdicts,
        // The import's own OLLAMA field, never the effective model, and present in the
        // daemon's own list, not merely remembered (`OllamaModelFact.from(model:models:)`).
        ollamaModel: importOllamaModel,
        // #4353: the import gate decides whether an import may START. An empty or broken cloud
        // model does not block it: the import's polish step skips with deterministic text.
        selectedCloudModel: nil, cloudModelEvidence: [:], chatGPTPlan: chatGPTPlan),
      hasUnsavedKeyDraft: hasUnsavedKeyDraft)
  }

  /// The probes the gate's inputs depend on that nothing runs by itself: Ollama's daemon
  /// state (`.detecting` from launch until asked, and stale the moment the daemon starts
  /// or stops) and Apple Intelligence availability (taken at launch, stale after a
  /// Settings change). The screen runs both on every appearance
  /// (`ProviderSetupLifecycle`); the DEBUG import door runs them on every check (#2885).
  /// One owner for the two callers, so neither can forget a probe the other has.
  ///
  /// Not here, on purpose: the status watch, the cloud catalog, model discovery for the
  /// picker, and the editor's key drafts. Those are screen state, not gate inputs.
  @MainActor
  static func armImport(
    _ provider: LLMProvider, trigger: String,
    setup: SetupCoordinator, availability: AIAvailabilityCoordinator
  ) async {
    switch provider {
    case .ollama:
      await setup.ollamaSetup.detectState(trigger: trigger)
    case .appleIntelligence:
      await availability.checkAvailability(trigger: trigger)
    case .egOne, .egM, .s1Mini, .openAI, .gemini, .claude, .none:
      break
    }
  }

  /// The saved-key fact for `provider` read straight from the Keychain, for a caller with
  /// no editor on screen. Key-less engines answer `.absent`, which the gate ignores for
  /// them; a thrown read answers `.unknown`.
  @MainActor
  static func savedKey(
    for provider: LLMProvider, keychain: KeychainManager, presence: SavedKeyPresence
  )
    -> SavedKeyState
  {
    guard presence.hasPendingMutation(for: provider) == false else { return .unknown }
    return SavedKeyState.read(provider, keychain: keychain)
  }

  /// The whole decision, as a pure function of the same facts `ProviderStatusMapping.status`
  /// reads, plus the one fact a status chip has no reason to carry: whether a key was typed
  /// and not saved. `keyValidation` counts only when the verdict is about THIS provider: the
  /// coordinator is shared with the AI Polish page, which may have validated another.
  static func readiness(
    provider: LLMProvider,
    facts: PolishSetupFacts,
    hasUnsavedKeyDraft: Bool
  ) -> FileImportPolishReadiness {
    switch provider {
    case .none:
      // Polish explicitly off for imports. There is nothing to set up, and the transcript
      // still gets numbers, dates, saved words and filler removal.
      return .ready
    case .egOne:
      return localServer(install: facts.egOneInstall, health: facts.egOneHealth)
    case .s1Mini:
      return localServer(install: facts.s1MiniInstall, health: facts.s1MiniHealth)
    case .egM:
      return localServer(install: facts.egMInstall, health: .green)
    case .appleIntelligence:
      return apple(facts.appleStatus)
    case .openAI, .gemini, .claude:
      // #5394: only the ChatGPT sign-in counts on "ChatGPT plan", never a typed or checked key.
      if provider == .openAI, let plan = facts.chatGPTPlan {
        switch plan.session {
        case .present: return .ready
        case .absent: return .blocked(.needsSetup)
        case .unknown: return .blocked(.availabilityUnconfirmed)
        }
      }
      return cloud(
        savedKey: facts.savedKeyState(for: provider), hasUnsavedDraft: hasUnsavedKeyDraft,
        validation: facts.validation(for: provider))
    case .ollama:
      return ollama(facts.ollamaSetup, modelIsArmed: facts.ollamaModel == .installed)
    }
  }

  // A bundled engine: it must be ON DISK. Anything in motion clears itself, so the user is
  // asked to wait rather than to act. `health` is deliberately unused — see the `.installed`
  // arm — and stays in the signature so the caller keeps supplying it and the next reader
  // finds the reason here rather than wondering why it is missing.
  private static func localServer(
    install: EGOneInstallState, health _: EGOneHealth
  ) -> FileImportPolishReadiness {
    switch install {
    case .downloading:
      return .blocked(.downloading)
    case .verifying:
      return .blocked(.checking)
    case .notInstalled, .paused, .updatePaused, .failed:
      return .blocked(.needsSetup)
    case .installed:
      // **INSTALLED is the whole question, and HEALTH deliberately is not.**
      //
      // A first version required green health here and it blocked forever in Live UAT on
      // 2026-09-10. There is ONE local inference slot. Selecting EG-1 for an import starts
      // its server, and `PipelineSettingsSync` then reconciles the slot back to DICTATION's
      // engine, because outside a run nothing pins the import's choice — the app log shows
      // `Local polish server ready` for EG-1 and then for S1-mini twenty-six seconds later.
      // So health never reached green, Continue stayed grey behind "Checking that engine",
      // and a user whose dictation polisher differs from their import polisher could never
      // start an import at all.
      //
      // The run is what makes the server this run's: `prepareLocalPolish` starts it and
      // AWAITS it (chunk 2), and the claim then defers the reconciliation that would take
      // it away. Requiring the server to be up BEFORE the run inverts that ordering and
      // asks a question only the run can answer.
      //
      // Health still matters and is still shown: the detail card below reports Starting,
      // Live or Not working, and the run refuses on its own if the server will not come up.
      // This decides admission, not diagnosis.
      return .ready
    }
  }

  // Apple Intelligence needs macOS 26 and a Mac that has it switched on. `nil` is "we have
  // not asked yet" and the availability check is already in flight from the lifecycle.
  // Everything else blocks WITHOUT diagnosing: `.unavailable` on an overall report does not
  // establish that this Mac cannot run it, and the editor below shows the per-gate reason
  // and a re-check that this line cannot.
  private static func apple(_ status: AIAvailabilityStatus?) -> FileImportPolishReadiness {
    switch status {
    case .available: return .ready
    case nil: return .blocked(.checking)
    case .unavailable, .degraded, .unknown: return .blocked(.availabilityUnconfirmed)
    }
  }

  // A cloud engine needs a key that is actually stored. A stored key that has never been
  // validated is allowed through: validation costs a network round trip nobody asked for,
  // and refusing on it would block every user who has a working key and has not pressed
  // Refresh this session.
  private static func cloud(
    savedKey: SavedKeyState, hasUnsavedDraft: Bool,
    validation: LLMModelDiscoveryCoordinator.KeyValidationState
  ) -> FileImportPolishReadiness {
    if case .validating = validation { return .blocked(.checking) }
    switch savedKey {
    case .unknown: return .blocked(.couldNotCheckKey)
    // Typed but not saved is its own answer. Polish reads the Keychain, never the field, so
    // a draft left unsaved runs exactly as if no key existed; a user who has typed one and
    // is told "finish setting this up" reasonably believes they already did.
    case .absent: return .blocked(hasUnsavedDraft ? .unsavedKey : .needsSetup)
    // A REPLACEMENT typed over a saved key is the same fact and reads WORSE: the run
    // proceeds under the OLD key while the user believes they changed it, so the failure is
    // silent rather than blocked. `hasUnsavedDraft` is asked FIRST for that reason. Found by
    // the cloud review of PR #2786.
    case .present:
      if hasUnsavedDraft { return .blocked(.unsavedKey) }
      if case .invalid = validation { return .blocked(.needsSetup) }
      return .ready
    }
  }

  // Ollama is a separate app. Not installed, not running and no models are all the user's
  // move; `.ready` still needs a model chosen, which is finding 7f's second half.
  private static func ollama(
    _ state: OllamaSetupState, modelIsArmed: Bool
  ) -> FileImportPolishReadiness {
    switch state {
    case .detecting:
      return .blocked(.checking)
    case .notInstalled, .installedNotRunning, .runningNoModels, .error:
      return .blocked(.needsSetup)
    // A pull in flight is motion, not a missing step, and the model it is fetching is the
    // one about to be armed.
    case .pullingModel:
      return .blocked(.downloading)
    case .ready:
      return modelIsArmed ? .ready : .blocked(.needsSetup)
    }
  }
}

// MARK: - The card subtitle, driven by the same decision (#2772 finding 7g)

/// The one line under an engine's name on the AI polish page.
///
/// Founder, on the shipped screen showing a fixed word whatever the state: "Card subtitles
/// are STATE-DRIVEN, and this is the free tell for 7a." So this is computed FROM the gate's
/// verdict rather than from a second reading of the same states. A card cannot say
/// "Cloud based" beside a Continue button the gate has disabled, because there is no
/// separate mapping in which the two could disagree.
enum FileImportPolishSubtitle {
  static func text(
    provider: LLMProvider, readiness: FileImportPolishReadiness, onChatGPTPlan: Bool = false
  ) -> String {
    switch readiness {
    case .ready:
      switch provider {
      case .egOne, .egM, .s1Mini, .appleIntelligence:
        return String(
          localized: "On device",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      // NOT "On this Mac". Readiness does not decide LOCATION: the daemon proxies some
      // models to Ollama's own servers, and a card claiming local processing over one of
      // those is a false privacy claim on the screen where the user approves the choice.
      // Location is `coordinator.polishOllamaLocalityNow()`, which knows the model. Found
      // by Codex.
      case .ollama:
        return String(
          localized: "Ready",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      case .openAI, .gemini, .claude:
        return String(
          localized: "Cloud based",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      case .none:
        return String(
          localized: "No cleanup",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      }
    case .blocked(.needsSetup):
      switch provider {
      // Every Ollama setup step happens in the Ollama app: install it, start it, or add a
      // model to it. One sentence covers all three honestly.
      case .ollama:
        return String(
          localized: "Needs the app",
          comment:
            "Transcribe a File, AI polish page: the line under an engine's name. The Ollama app must be installed or started."
        )
      // #5394: a plan needs no key; the card below says which step is open.
      case .openAI where onChatGPTPlan:
        return String(
          localized: "Needs setup",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      case .openAI, .gemini, .claude:
        return String(
          localized: "Needs a key",
          comment:
            "Transcribe a File, AI polish page: the line under an engine's name. An API key is needed."
        )
      case .egOne, .egM, .s1Mini:
        return String(
          localized: "Needs setup",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      // Unreachable: `.appleIntelligence` never blocks with `.needsSetup` and `.none` never
      // blocks at all. Spelled out rather than defaulted so a new state has to be decided.
      case .appleIntelligence, .none:
        return String(
          localized: "Needs setup",
          comment: "Transcribe a File, AI polish page: the line under an engine's name.")
      }
    case .blocked(.unsavedKey):
      return String(
        localized: "Key not saved",
        comment: "Transcribe a File, AI polish page: the line under an engine's name.")
    case .blocked(.checking):
      return String(
        localized: "Checking",
        comment: "Transcribe a File, AI polish page: the line under an engine's name.")
    case .blocked(.downloading):
      return String(
        localized: "Downloading",
        comment: "Transcribe a File, AI polish page: the line under an engine's name.")
    case .blocked(.availabilityUnconfirmed):
      return String(
        localized: "Not ready",
        comment: "Transcribe a File, AI polish page: the line under an engine's name.")
    case .blocked(.couldNotCheckKey):
      return String(
        localized: "Key not checked",
        comment: "Transcribe a File, AI polish page: the line under an engine's name.")
    }
  }
}
