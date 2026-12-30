import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// Forwards live-mutable settings changes. Per-recording values are frozen
/// via `DictationSessionConfig` at `startRecording` and do not flow here —
/// see #195 plan for the full frozen/live classification.
@MainActor
final class PipelineSettingsSync {
  private let drivers: DictationDriverRoster
  private let audioCapture: any AudioCaptureInterface
  private let asrManager: any ASRManagerInterface
  private let hotkeyService: HotkeyService

  /// #1171 — fired when the user changes the engine picker. The composition root
  /// binds this to `EngineCoordinator.poke(.settingsChanged)`; the coordinator is
  /// the SOLE owner of engine selection / status / switching, so this settings
  /// fanout only forwards the trigger (it no longer stores any "want" state or
  /// calls `switchBackend`). Settable because the coordinator is built after this
  /// home; default no-op keeps legacy/test construction unchanged.
  var onSelectedBackendChanged: () -> Void = {}
  /// #5414: any dictation language choice; the EngineCoordinator cancels an earlier "use anyway".
  var onLanguageModeChanged: () -> Void = {}

  /// #2108: fired when Live Preview is switched OFF, so the limb can release a
  /// cached engine. Same shape as `onSelectedBackendChanged` above: a closure the
  /// composition root wires, so this type still learns nothing about the preview.
  var onLivePreviewDisabled: () -> Void = {}
  /// #2123: the chosen preview engine changed. Separate from the disabled hook
  /// because the two mean different things — "stop previewing" versus "preview
  /// with something else" — and a single hook would have to re-derive which.
  var onLivePreviewEngineChanged: () -> Void = {}
  /// #3853: the idle time both bundled polish helpers are launched with. The composition root
  /// binds the one value its launch factories read; a change of the setting updates it here and
  /// then reconciles the selected local engine, which relaunches it when the spec differs.
  var localPolishSleepIdle: LocalPolishSleepIdleSetting?

  /// Tracks the last evictable Ollama model for #295. Independent of the
  /// kernel's polish step because SettingsManager's cascading didSet can
  /// corrupt a pre-snapshot read from the polish step.
  private var lastEvictableOllamaModel: String?

  /// The import's counterpart (#2772). With dictation on another provider, an import can
  /// load its own Ollama model and leave it resident for the keep-alive window; tracking
  /// only dictation's model meant an import swap evicted nothing. Found by the cloud review
  /// of PR #2786, the same class as every other import-surface reach into shared engine
  /// state: the reconciler was keyed on dictation's settings alone.
  private var lastEvictableImportOllamaModel: String?

  /// #3853 (#4360): Ollama models owed an unload whose eviction was skipped because something
  /// still held them (canonical name to the spelling the request uses). A model enters when a
  /// local meeting summary starts using it, or when the dictation or import tracker leaves it
  /// while any `stillWanted` reason holds it (the holding surface's own tracker may be stuck
  /// behind a pin and never see it). It leaves when its unload is scheduled or it is proven
  /// remote. The meeting summary SETTING never keeps a model wanted: only summary work does
  /// (`summaryOllamaDemand`).
  private var pendingOllamaUnloads: [String: String] = [:]

  /// #1914: is this Ollama model one the daemon proxies to Ollama's servers?
  ///
  /// `true` proven remote · `false` proven local · **`nil` absent from the
  /// catalog**, which is a THIRD answer and not a synonym for either. Only
  /// `true` suppresses eviction; `nil` falls through to today's behaviour.
  ///
  /// Required, with no default. A defaulted lookup would silently answer for a
  /// composition root that forgot to wire it, and "silently answers" is the
  /// entire defect class this epic removes.
  private let ollamaRemotenessLookup: (String) -> Bool?

  /// #1914 test seam. Nil uses the production scheduler, which still routes
  /// through `LLMPolishStep.evictPreviousOllamaModel`.
  ///
  /// Shaped as an optional OVERRIDE rather than a defaulted closure (the shape
  /// `LLMPolishStep.evictOllamaModel` uses) because the production default
  /// needs `self.drivers`, and a stored property cannot reference `self`
  /// in its own initializer. The alternative — a no-op default reassigned in
  /// `init` — would leave a closure that silently disables eviction for any
  /// future initializer that forgot to overwrite it.
  ///
  /// It exists because suppression happens BEFORE any connector call, so the
  /// connector's own `networkExecutor` seam is downstream of the gate and
  /// cannot observe a request that was never scheduled.
  var evictionScheduler: ((String) -> Void)?

  /// #2648 — see the initializer parameter of the same name.
  private let importPinnedLocalModel: @MainActor () -> LocalPolishModelID?
  private let summaryPinnedLocalModel: @MainActor () -> LocalPolishModelID?

  /// #2648 — the Ollama model a RUNNING file import froze, or nil.
  private let importPinnedOllamaModel: @MainActor () -> String?
  private let summaryPinnedOllamaModel: @MainActor () -> String?
  /// #3853 (#4360) — see the initializer parameter of the same name.
  private let summaryOllamaDemand: @MainActor () -> Set<String>

  /// #3853 — see the initializer parameters of the same names.
  private let outputClassifierHolder: OutputClassifierHolder?
  private let loadOutputClassifier: @MainActor () -> Void
  private let importPinnedPolishProvider: @MainActor () -> LLMProvider?
  /// #5556 — drops the screen-check small models when no setting or in-flight take needs them.
  private let releaseScreenChecks: @MainActor () -> Void
  /// #3853: crash-recovery replays in progress whose recording froze a provider that uses the
  /// output classifier, counted from `outputClassifierRecoveryStarted` to `…Finished`.
  private var recoveriesNeedingOutputClassifier = 0

  /// #4353 D6: the cloud model list the diagnostic breadcrumb's model is projected under.
  private let cloudModelList: @MainActor () -> CloudModelList?

  init(
    drivers: DictationDriverRoster,
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface,
    hotkeyService: HotkeyService,
    cloudModelList: @escaping @MainActor () -> CloudModelList?,
    egOneRuntime: LocalPolishRuntime? = nil,
    additionalRuntimes: [LocalPolishRuntime] = [],
    s1MiniRuntime: LocalPolishRuntime? = nil,
    learnedWordChecker: @escaping @MainActor () -> (any LearnedWordChecking)? = { nil },
    ollamaRemotenessLookup: @escaping (String) -> Bool?,
    /// #2648 — the bundled local polisher a RUNNING file import has frozen, or
    /// nil.
    ///
    /// `pinnedLocalProvider()` reads the two dictation drivers' session configs,
    /// and an import has no session config, so switching provider mid-import
    /// deactivated the very server the import was polishing through and the
    /// remaining parts came back raw. Found by cloud review. Defaults to nil so
    /// every existing construction is unchanged.
    importPinnedLocalModel: @escaping @MainActor () -> LocalPolishModelID? = { nil },
    /// #4319 — the bundled model an EnviousMeet summary attempt holds
    /// (`LocalPolishRuntimeSet.summaryHeldProvider`), or nil. Like an import, it has no
    /// session config, and a provider switch must not tear its server down mid-summary.
    summaryPinnedLocalModel: @escaping @MainActor () -> LocalPolishModelID? = { nil },
    /// #2648 — the Ollama model a RUNNING file import froze, or nil.
    ///
    /// `isOllamaModelPinnedInFlight` reads the two DICTATION drivers' session
    /// configs, and an import has no session config, so its frozen model was
    /// unprotected: a provider or model change elsewhere in Settings evicted the
    /// weights the remaining passages were about to use, and each one then paid
    /// a reload it could exceed its polish deadline waiting for. Found by Codex.
    /// Defaults to nil so every existing construction is unchanged.
    importPinnedOllamaModel: @escaping @MainActor () -> String? = { nil },
    /// #4287 — the Ollama model a RUNNING local meeting summary call is using, or nil. Like
    /// an import, a summary has no session config, so without this a settings change could
    /// evict the weights a long summary call is using. Defaults to nil so every existing
    /// construction is unchanged.
    summaryPinnedOllamaModel: @escaping @MainActor () -> String? = { nil },
    /// #3853 (#4360) — the Ollama models meeting summary work needs now: every summary attempt
    /// from its start to its end, plus the selected summary model while a meeting's final pass
    /// runs. Only work keeps a summary model wanted, never the setting that selects it.
    /// Defaults to empty so every existing construction is unchanged.
    summaryOllamaDemand: @escaping @MainActor () -> Set<String> = { [] },
    /// #3853 — the output classifier's holder, released when no consumer needs it. Nil leaves
    /// the classifier out of this reconciliation (tests that do not care).
    outputClassifierHolder: OutputClassifierHolder? = nil,
    /// #3853 — starts the classifier load (idempotent; the composition root's prewarm, which
    /// owns the load's telemetry).
    loadOutputClassifier: @escaping @MainActor () -> Void = {},
    /// #3853 — the polish provider a file import froze, while that import holds the engine
    /// (which outlasts Stop until its work exits), or nil.
    importPinnedPolishProvider: @escaping @MainActor () -> LLMProvider? = { nil },
    /// #5556 — drops the screen-check small models when no setting or in-flight take needs them.
    releaseScreenChecks: @escaping @MainActor () -> Void = {}
  ) {
    self.cloudModelList = cloudModelList
    self.outputClassifierHolder = outputClassifierHolder
    self.loadOutputClassifier = loadOutputClassifier
    self.importPinnedPolishProvider = importPinnedPolishProvider
    self.releaseScreenChecks = releaseScreenChecks
    self.importPinnedLocalModel = importPinnedLocalModel
    self.summaryPinnedLocalModel = summaryPinnedLocalModel
    self.importPinnedOllamaModel = importPinnedOllamaModel
    self.summaryPinnedOllamaModel = summaryPinnedOllamaModel
    self.summaryOllamaDemand = summaryOllamaDemand
    self.drivers = drivers
    self.audioCapture = audioCapture
    self.asrManager = asrManager
    self.hotkeyService = hotkeyService
    self.egOneRuntime = egOneRuntime
    self.additionalRuntimes = additionalRuntimes
    self.s1MiniRuntime = s1MiniRuntime
    self.learnedWordChecker = learnedWordChecker
    self.ollamaRemotenessLookup = ollamaRemotenessLookup
    // #1271 matrix gap 3, #2649, #4473: Remove Model defers while an in-flight piece of work
    // froze THIS model, and a direct activation (refresh button, completed download) must not
    // evict the model a running take froze. The pinned-session authority is THIS class (it
    // owns both drivers), so it wires each runtime's reads itself, by exact model: one EG-1
    // size never answers for another, nor EG-1 for S1-mini.
    for runtime in localRuntimes {
      let model = runtime.modelID
      runtime.isPinnedInFlight = { [weak self] in self?.pinnedLocalModel() == model }
      runtime.isBlockedByOtherPinnedSession = { [weak self] in
        guard let pinned = self?.pinnedLocalModel() else { return false }
        return pinned != model
      }
    }
  }

  /// #1271 (Codex r2): EG-1 server lifecycle follows the PROVIDER SETTING,
  /// and this class is the canonical settings→pipeline side-effect route
  /// (same home as the Ollama eviction below). Switch to EG-1 → server up +
  /// probe; switch away → server down (a multi-GB child never lingers past
  /// its selection, the #295 RAM lesson).
  private let egOneRuntime: LocalPolishRuntime?
  /// #2649: the second local engine. Switching TO it must start it, and
  /// switching AWAY must stop it, exactly as EG-1 does.
  private let s1MiniRuntime: LocalPolishRuntime?
  /// #4473: the runtimes of the EG-1 sizes other than the full size.
  private let additionalRuntimes: [LocalPolishRuntime]
  /// Every local polish runtime this class reconciles, each exactly once.
  private var localRuntimes: [LocalPolishRuntime] {
    [egOneRuntime, s1MiniRuntime].compactMap { $0 } + additionalRuntimes
  }
  /// #5673: the app's dictionary model, or nil when it failed to load. The same for every
  /// polish choice.
  private let learnedWordChecker: @MainActor () -> (any LearnedWordChecking)?

  /// Seed live-mutable subsystems. Per-recording values are captured fresh
  /// at each `startRecording` and are not seeded here.
  ///
  /// Custom words are NOT seeded here — `CustomWordsPropagator` (registered
  /// in the former root state init) owns that fanout. See Phase D (#496).
  func applyInitialSettings(_ settings: SettingsManager) {
    syncPolishDiagnosticSelection(settings)
    for driver in drivers.all {
      driver.learnedWordCheck.checker = learnedWordChecker
      driver.wordCorrection.wordCorrectionEnabled = settings.wordCorrectionEnabled
      driver.learnedWordCheck.wordCorrectionEnabled = settings.wordCorrectionEnabled
      driver.fillerRemoval.fillerRemovalEnabled = settings.fillerRemovalEnabled
      driver.emojiFormatter.emojiFormatterEnabled = settings.emojiFormatterEnabled
      driver.spokenPunctuation = settings.spokenPunctuation
      driver.casualModeEnabled = settings.casualModeEnabled
    }

    audioCapture.selectedInputDeviceUID = settings.selectedInputDeviceUID
    audioCapture.preferredInputDeviceIDOverride = settings.preferredInputDeviceIDOverride
    audioCapture.inputChannelByDeviceUID = settings.inputChannelByDeviceUID
    audioCapture.warmEnginePolicy = settings.warmEnginePolicy
    audioCapture.configureVAD(
      autoStop: settings.vadAutoStop,
      silenceTimeout: settings.vadSilenceTimeout,
      sensitivity: settings.vadSensitivity,
      energyGate: settings.vadEnergyGate
    )

    // #295: seed eviction trackers. No initial eviction on app launch.
    lastEvictableOllamaModel = OllamaConnector.effectiveOllamaModel(
      provider: settings.llmProvider, model: settings.effectiveLLMModel
    )
    lastEvictableImportOllamaModel = OllamaConnector.effectiveOllamaModel(
      provider: settings.effectiveFileImportLLMProvider,
      model: settings.effectiveFileImportLLMModel
    )

    // #728: AppLogger defaults to debug=off / level=.info. Sync the persisted
    // values at launch so the file handle opens (or stays closed) according
    // to the user's saved preference instead of requiring a toggle off-then-on.
    // Capture values upfront so the unstructured Task is not racing settings
    // mutation. Level is set first so the file-open log line in `setDebugMode`
    // is not filtered out when the saved level is more permissive than .info.
    let logLevel = settings.debugLogLevel
    let debugEnabled = settings.isDebugModeEnabled
    Task {
      await AppLogger.shared.setLogLevel(logLevel)
      await AppLogger.shared.setDebugMode(debugEnabled)
    }
  }

  /// #1305: whether a `.llmModel` change should mirror into `ollamaModel` (the
  /// remembered Ollama preference). "" means "nothing armed" — discovery found
  /// no installed models — and must never overwrite the remembered preference,
  /// which powers the Download-suggestion copy in Settings. Non-empty picks
  /// mirror exactly as before. Pure + static so it is directly unit-testable.
  static func shouldMirrorLLMModelToOllama(provider: LLMProvider, llmModel: String) -> Bool {
    provider == .ollama && !llmModel.isEmpty
  }

  /// Handle a settings change by forwarding to the appropriate subsystem.
  func handleSettingChanged(_ key: SettingsManager.SettingKey, settings: SettingsManager) {
    if key == .languageMode { onLanguageModeChanged() }
    switch key {
    case .llmProvider, .llmModel, .ollamaModel, .fileImportLLMProvider, .fileImportLLMModel,
      .fileImportOllamaModel:
      syncPolishDiagnosticSelection(settings)
    default: break
    }
    switch key {
    case .selectedBackend:
      // #1171 — the EngineCoordinator owns engine selection, status, and the
      // switch operation (it reads `settings.selectedBackend` live, serializes
      // switches through a single mailbox, and defers while recording/recovering).
      // This fanout only notifies it of the picker change.
      onSelectedBackendChanged()
    case .recordingMode:
      hotkeyService.recordingMode = settings.recordingMode
    case .llmProvider:
      // Eviction fires for RAM management (#295). Pipeline polish uses the
      // frozen value from `DictationSessionConfig`; live steps are seeded per
      // recording, so nothing to mirror here since #1106 removed re-polish.
      reconcileOllamaEviction(settings: settings)
      // #1271: EG-1 server follows the provider selection live.
      reconcileEGOneActivation(settings: settings)
      reconcileOutputClassifierDemand(settings: settings, reason: "provider_switch")
      reconcileScreenChecksDemand(settings: settings, reason: "provider_switch")
    case .llmModel:
      if Self.shouldMirrorLLMModelToOllama(
        provider: settings.llmProvider, llmModel: settings.llmModel)
      {
        settings.ollamaModel = settings.llmModel
      }
      reconcileOllamaEviction(settings: settings)
    case .ollamaModel:
      reconcileOllamaEviction(settings: settings)
    // #2772: import preference changes trigger reconciliation. Ollama eviction tracks the
    // import's previous model beside dictation's and protects in-flight import pins.
    // Bundled-runtime activation for an import is the import's own job at run start, not
    // this reconciler's — see the note on `reconcileEGOneActivation`.
    case .fileImportLLMProvider, .fileImportLLMModel, .fileImportOllamaModel:
      // #2772 chunk 3: the import's model picker writes `fileImportLLMModel`, exactly as
      // dictation's writes `llmModel`. For Ollama the ARMED field is the ollama one, so
      // without this mirror an Ollama pick made on the Transcribe a File screen changed a
      // field nothing reads and the import kept running the previous model. Same policy
      // object as dictation's arm above, over the import's own two fields, so the two
      // surfaces cannot come to disagree about when a pick is mirrored.
      if key == .fileImportLLMModel,
        Self.shouldMirrorLLMModelToOllama(
          provider: settings.effectiveFileImportLLMProvider,
          llmModel: settings.fileImportLLMModel)
      {
        settings.fileImportOllamaModel = settings.fileImportLLMModel
      }
      reconcileOllamaEviction(settings: settings)
      reconcileEGOneActivation(settings: settings)
      if key == .fileImportLLMProvider {
        reconcileOutputClassifierDemand(settings: settings, reason: "provider_switch")
      }
    // #4287: the summary surface's model picker writes `meetingSummaryLLMModel`; for Ollama
    // the armed field is the Ollama one, mirrored by the same policy as the two arms above.
    // Summaries never activate a bundled engine here; eviction protection for the summary
    // model is the reconciler's.
    case .meetingSummaryLLMProvider, .meetingSummaryLLMModel, .meetingSummaryOllamaModel:
      if key == .meetingSummaryLLMModel,
        Self.shouldMirrorLLMModelToOllama(
          provider: settings.effectiveMeetingSummaryLLMProvider,
          llmModel: settings.meetingSummaryLLMModel)
      {
        settings.meetingSummaryOllamaModel = settings.meetingSummaryLLMModel
      }
      reconcileOllamaEviction(settings: settings)
    case .hotkeyEnabled:
      if settings.hotkeyEnabled { hotkeyService.start() } else { hotkeyService.stop() }
    case .cancelKeyCode:
      hotkeyService.cancelKeyCode = settings.cancelKeyCode
      hotkeyService.reapplyCancelBinding()
    case .recordUnpolishedBinding:
      hotkeyService.recordUnpolishedBinding = settings.recordUnpolishedBinding
      hotkeyService.reapplyAppShortcutBinding(.recordUnpolished)
    case .recordTranslatedBinding:
      hotkeyService.recordTranslatedBinding = settings.recordTranslatedBinding
      hotkeyService.reapplyAppShortcutBinding(.recordTranslated)
    case .toggleMeetingBinding:
      hotkeyService.toggleMeetingBinding = settings.toggleMeetingBinding
      hotkeyService.reapplyAppShortcutBinding(.toggleMeeting)
    case .meetingLiveOverlayMode:
      break
    case .quickAddKeyCode:
      hotkeyService.quickAddKeyCode = settings.quickAddKeyCode
      hotkeyService.reapplyAppShortcutBinding(.quickAdd)
    case .quickAddModifiers:
      hotkeyService.quickAddModifiers = settings.quickAddModifiers
      hotkeyService.reapplyAppShortcutBinding(.quickAdd)
    case .pasteLastKeyCode:
      hotkeyService.pasteLastKeyCode = settings.pasteLastKeyCode
      hotkeyService.reapplyAppShortcutBinding(.pasteLast)
    case .pasteLastModifiers:
      hotkeyService.pasteLastModifiers = settings.pasteLastModifiers
      hotkeyService.reapplyAppShortcutBinding(.pasteLast)
    case .copyLastKeyCode:
      hotkeyService.copyLastKeyCode = settings.copyLastKeyCode
      hotkeyService.reapplyAppShortcutBinding(.copyLast)
    case .copyLastModifiers:
      hotkeyService.copyLastModifiers = settings.copyLastModifiers
      hotkeyService.reapplyAppShortcutBinding(.copyLast)
    case .cancelModifiers:
      hotkeyService.cancelModifiers = settings.cancelModifiers
      hotkeyService.reapplyCancelBinding()
    case .toggleKeyCode:
      hotkeyService.toggleKeyCode = settings.toggleKeyCode
      reregisterHotkeys()
    case .toggleModifiers:
      hotkeyService.toggleModifiers = settings.toggleModifiers
      reregisterHotkeys()
    case .pushToTalkKeyCode, .pushToTalkModifiers:
      // PTT mirrors toggle — single hotkey, mode determines behavior. No separate registration needed.
      break
    case .modelUnloadPolicy:
      // Frozen per recording; cancel idle timer live when switched to .never.
      if settings.modelUnloadPolicy == .never {
        asrManager.cancelIdleTimer()
      }
    case .localPolishUnloadPolicy:
      // #3853: a new idle time is a new launch spec. The ordinary reconciliation relaunches the
      // selected bundled engine when its spec differs, and defers while a take, import or
      // summary pins it (the same deferral a provider or size change gets). The launch value
      // changes only when the reconciliation goes through, so nothing relaunches under a pin.
      reconcileLocalPolishUnloadPolicy(settings: settings)
    case .emojiFormatterEnabled:
      for driver in drivers.all {
        driver.emojiFormatter.emojiFormatterEnabled = settings.emojiFormatterEnabled
      }
    case .wordCorrectionEnabled:
      for driver in drivers.all {
        driver.wordCorrection.wordCorrectionEnabled = settings.wordCorrectionEnabled
      }
      for driver in drivers.all {
        driver.learnedWordCheck.wordCorrectionEnabled = settings.wordCorrectionEnabled
      }
    case .fillerRemovalEnabled:
      for driver in drivers.all {
        driver.fillerRemoval.fillerRemovalEnabled = settings.fillerRemovalEnabled
      }
    case .spokenPunctuation:
      // Live-mutable, matching its three Cleanup siblings above. A take already in
      // text processing keeps the value it started with (the step snapshots before
      // its actor hop); the next take uses the new value.
      for driver in drivers.all { driver.spokenPunctuation = settings.spokenPunctuation }
    case .casualModeEnabled:
      // #3737: live-mutable; a change also affects an in-flight take
      // if its Casual Ending step has not run yet.
      for driver in drivers.all { driver.casualModeEnabled = settings.casualModeEnabled }
    case .isDebugModeEnabled:
      Task { await AppLogger.shared.setDebugMode(settings.isDebugModeEnabled) }
    case .debugLogLevel:
      Task { await AppLogger.shared.setLogLevel(settings.debugLogLevel) }
    case .selectedInputDeviceUID:
      // Rebuilds next recording's capture source; in-flight recordings unaffected.
      audioCapture.selectedInputDeviceUID = settings.selectedInputDeviceUID
    case .preferredInputDeviceIDOverride:
      audioCapture.preferredInputDeviceIDOverride = settings.preferredInputDeviceIDOverride
    case .inputChannelByDeviceUID:
      // #2664: same contract as `.selectedInputDeviceUID` — rebuilds the next
      // recording's capture source (the manager's warm-reuse check reads this
      // map live); an in-flight recording is unaffected.
      audioCapture.inputChannelByDeviceUID = settings.inputChannelByDeviceUID
    case .warmEnginePolicy:
      audioCapture.warmEnginePolicy = settings.warmEnginePolicy
    case .meetingCaptureCallSound, .meetingCallSoundExplained, .meetingWriteSummary,
      .meetingOnboardingComplete, .meetingUseCalendarForNames, .meetingSummaryUserName,
      .meetingSummaryUserContext, .meetingCallDetection,
      .meetingCallAppsOff, .meetingCustomCallApps, .meetingCallNoTimestamps,
      .meetingCallFirstTipShown,
      .meetingLanguageMode,
      .meetingTranscriptEngine, .meetingLiveWordsEngine, .meetingLiveWordsLanguage:
      // #3972, #4017, #3973: read by EnviousMeet when a meeting starts or ends; not by the
      // pipeline. `.meetingLanguageMode` never touches dictation's language.
      break
    case .switchingCardHiddenOnYourWords, .switchingCardHiddenOnSnippets:
      // #5268: whether a Settings page shows its switching card; the pipeline never reads it.
      break
    case .transcribeFileShowsVideo:
      break  // #5634: read by Transcribe a File's Done page alone.
    case .meetingTurnsOffDictation:
      break  // #4069: read by `RecordingStarter` at each dictation start press; nothing to push.
    case .meetingFollowsCallMute:
      break  // #4248: EnviousMeet is told directly (`WisprBootstrapper`'s settings change route).
    case .autoCopyToClipboard, .fasterPolishOpenAI, .fasterPolishClaude, .openAIAuthMode,
      .automaticDictationPasteEnabled, .vadAutoStop, .silentMicWarnings,
      .vadSilenceTimeout,
      .vadSensitivity, .vadEnergyGate, .restoreClipboardAfterPaste,
      .keepDictationsOutOfClipboardHistory,
      .remoteDesktopPasteMode, .smartInsertion, .languageMode, .englishSpelling, .useStreamingASR:
      break  // Frozen per recording; see `DictationSessionConfig`.
    case .screenAwareness, .screenAwarenessSkippedApps:
      // #5556: frozen per recording, but a "no" also reaches the take in progress.
      for driver in drivers.all {
        driver.screenAwarenessChanged(
          enabled: settings.screenAwareness, skippedApps: settings.screenAwarenessSkippedApps)
      }
      if key == .screenAwareness {
        reconcileScreenChecksDemand(settings: settings, reason: "setting_changed")
      }
    case .translateKeyTarget:
      // #5005: read once by the Record and translate press (`RecordingStarter.makeSessionConfig`);
      // a take already running keeps the language it started with.
      break
    case .egOneSize:
      // #4473: the size new work freezes changed. The selected local model follows it like a
      // provider change: deferred while a running take, import or summary pins another model.
      reconcileEGOneActivation(settings: settings)
    case .whisperKitLanguage:
      break  // Deprecated — legacy migration only (SettingsManager:460-484).
    case .onboardingState, .hasCompletedOnboarding,
      .contactsSyncOnLaunchEnabled:
      break  // UI-only or cold flag.
    case .quickAddClipboardFallback:
      // #2465: read live by `QuickAddWiring` at each invocation, and there is no dictation session
      // to sync it into. Deliberately NOT grouped with the frozen-per-recording cases above, which
      // would be a false statement about when it takes effect.
      break
    case .crashRecoveryEnabled:
      break  // #1063: read by the recovery wiring at capture start, not the live pipeline.
    case .learnFromEdits:
      break  // #996: read live by the edit watcher at each paste; nothing in the pipeline reads it.
    case .fixLearnedWords:
      break  // Frozen per take; `LearnFromEditsWiring` lets the dictionary model go (#5673).
    case .shareUsageMetrics, .sendCrashReports:
      // #3269: `ObservabilityBootstrap` owns both. Usage metrics apply now (PostHog closes or
      // starts); crash reports are restart-only and never change the running Sentry. The
      // dictation pipeline never reads either.
      ObservabilityBootstrap.apply(
        usageMetrics: settings.shareUsageMetrics, crashReports: settings.sendCrashReports)
    case .s1MiniStyling, .s1MiniStructure, .s1MiniContext:
      // #2649: frozen into `DictationSessionConfig` at recording start, like
      // provider and model, so a pick applies to the NEXT recording. Recovery
      // replays the record-time value from the spool snapshot.
      break
    case .escapeRecoveryEnabled:
      // #2087: deliberately NOT synced live. The value is frozen into
      // `DictationSessionConfig` at recording start, so a recording always ends
      // under the rules it began with and a change applies to the NEXT one.
      // Same classification as `crashRecoveryEnabled` above.
      break
    case .stickyKeysModifierTap:
      hotkeyService.stickyKeysModifierTap = settings.stickyKeysModifierTap
    case .livePreviewEnabled:
      // #1988: display-only limb, read live by `LivePreviewCoordinator` off the
      // overlay seam. The PIPELINE still never learns it exists, which is the
      // point — this notifies the limb, not the pipeline.
      //
      // #2108: the limb now caches a loaded model, so switching the preview OFF
      // has to release it. Without this the release only ran at the next
      // recording start, which a user who simply stops using the feature never
      // reaches.
      onLivePreviewDisabled()
    case .livePreviewEngine:
      // #2123: the preview is still ON — the engine underneath it changed. The
      // limb releases what it prepared for the old one; the PIPELINE still never
      // learns the preview exists, which is why this is a notification and not a
      // dependency.
      onLivePreviewEngineChanged()
    case .appearance:
      break  // UI-only; applied to NSApp.appearance by the app shell (#1047).
    case .overlayPillPosition:
      break  // #1341: UI-only; read at fresh panel creation.
    case .recordingPillDesignWithoutWords, .recordingPillDesignWithWords:
      break  // #2376: UI-only; read at the start of the next fresh recording.
    case .fastBluetoothByDeviceUID:
      break  // #5416: the Bluetooth session reads the selected device's opt-in at use.
    case .showBluetoothTips:
      break  // #1480: UI-only; read by BluetoothAwarenessPresenter, no pipeline sync.
    case .showInDock:
      break  // #2480: UI-only; the bootstrapper's settings onChange routes it to the Dock policy owner.
    case .showMenuBarUpdateAlert:
      break  // #3441: UI-only; the bootstrapper's settings onChange refreshes the menu bar icon.
    case .playRecordingSounds, .recordingSoundPairing:
      break  // #1342: UI-only; read live by RecordingSoundCue, no pipeline sync.
    case .otherAudioWhileDictating:
      break  // #1413: UI-only; snapshotted per-recording by OtherAudioHold, no pipeline sync.
    case .saveDictationRecordings:
      break  // #3147 D1: read by the kernel's recording preference once per accepted take.
    case .dictationRecordingRetention, .meetingRecordingRetention,
      .recordingStorageWarningThreshold, .recordingThresholdBehavior:
      break  // #3147: read by RecordingRetention at each sweep; the bootstrapper asks it to re-check.
    }
  }

  // MARK: - Ollama eviction on swap (#295)

  /// Fires best-effort unload when the tracked previous Ollama model differs
  /// from the new one. Also coalesces cascading .llmModel → .ollamaModel fires.
  /// Set when a switch away from EG-1 arrived while a recording had `.egOne`
  /// frozen in its session config — stopping the server then would silently
  /// degrade that recording's polish to raw (#1271 Codex r7). The terminal
  /// pipeline transition retries (same shape as the Ollama eviction defer).
  private var egOneDeactivationPending = false

  /// EG-1 server follows the provider selection live: activate on switch-to,
  /// stop on switch-away — but never underneath an in-flight session that
  /// froze `.egOne` at recording start.
  private func reconcileEGOneActivation(settings: SettingsManager) {
    // #2649: a session that froze EITHER local engine blocks the whole
    // reconciliation, not just the stop half. Deferring only the stop and then
    // starting the incoming model would have the coordinator evict the frozen
    // engine to make room, which is the outcome the defer exists to prevent.
    // #4473: the selection is an exact model. A pinned take on another size of the same
    // provider defers the change like a pinned take on another engine.
    let selected = settings.polishModelID(for: settings.llmProvider)
    let pinned = pinnedLocalModel()
    if let pinned, pinned != selected {
      egOneDeactivationPending = true
      return
    }
    // #3853: the idle time is part of every launch from here on. Under a pin on the selected
    // model the value stays as it is (a relaunch under a take that froze the engine would skip
    // that take's polish); the end-of-pin retry applies it.
    if pinned == nil {
      localPolishSleepIdle?.seconds = LocalPolishSleepIdle.seconds(
        for: settings.localPolishUnloadPolicy)
    }
    // #2649: BOTH local engines are reconciled on every switch, and the order
    // is load-bearing. The outgoing model is stopped FIRST, so the incoming one
    // is never started while the other still holds the server — the coordinator
    // would then have to evict it mid-start, and the user would wait through a
    // stop the switch had already asked for.
    for runtime in localRuntimes {
      reconcile(runtime: runtime, isSelected: runtime.modelID == selected, deselectFirst: true)
    }
    for runtime in localRuntimes {
      reconcile(runtime: runtime, isSelected: runtime.modelID == selected)
    }
  }

  /// #3853: a change of "Unload polish model after". The idle time is part of the helper's launch,
  /// so the selected engine is relaunched, but ONLY when it is running or starting: an edit to a
  /// timer must never bring a stopped helper back (critical memory pressure, an outside stop, a
  /// failed start) and must never wait on or break a take, import or summary that holds it. Under
  /// a pin nothing changes now; `retryDeferredEGOneDeactivation` runs this again when work ends.
  private func reconcileLocalPolishUnloadPolicy(settings: SettingsManager) {
    guard pinnedLocalModel() == nil, let launchValue = localPolishSleepIdle else { return }
    let idleSeconds = LocalPolishSleepIdle.seconds(for: settings.localPolishUnloadPolicy)
    guard launchValue.seconds != idleSeconds else { return }
    let selected = settings.polishModelID(for: settings.llmProvider)
    guard let runtime = localRuntimes.first(where: { $0.modelID == selected }) else {
      // No local engine is selected: nothing runs; the value is for the next launch.
      launchValue.seconds = idleSeconds
      return
    }
    Task { @MainActor [weak self] in
      let lifecycle = await runtime.serverCoordinator.lifecycle(for: selected)
      // Everything can change while the lifecycle is read: a take starting, another provider
      // being selected, the choice being changed again. The launch value moves only when this
      // task can act, so an edit that could not act stays pending for the retry at the end of
      // the work that held it.
      guard let self, self.pinnedLocalModel() == nil,
        settings.polishModelID(for: settings.llmProvider) == selected,
        LocalPolishSleepIdle.seconds(for: settings.localPolishUnloadPolicy) == idleSeconds,
        launchValue.seconds != idleSeconds
      else { return }
      launchValue.seconds = idleSeconds
      switch lifecycle.state {
      case .starting, .ready:
        runtime.activateAndProbe()
      case .stopped, .pausedForMemoryPressure, .failed, .stoppedOutside:
        return
      }
    }
  }

  /// One pass over one engine. `deselectFirst` runs only the STOP half, so the
  /// caller can stop every unselected engine before starting the selected one.
  private func reconcile(
    runtime: LocalPolishRuntime?, isSelected: Bool, deselectFirst: Bool = false
  ) {
    guard let runtime else { return }
    if isSelected {
      guard !deselectFirst else { return }
      egOneDeactivationPending = false
      runtime.activateAndProbe()
      return
    }
    // #2649 (local review, after the class sweep): an unselected engine is
    // stopped in the FIRST pass only. The second pass used to stop it again,
    // which claimed a THIRD intent stamp after the selected engine's start.
    // Intents run in separate tasks that Swift does not order, so if that
    // later stop reached the coordinator first it stopped the resident and
    // advanced the honoured stamp past the start, which was then refused,
    // leaving BOTH engines off until the next activation. One stop, one
    // start, two stamps: the coordinator's ordering then does the right thing
    // whichever task runs first.
    guard deselectFirst else { return }
    // The guard is about the RECORDING, not about which engine it froze:
    // stopping ANY local server underneath a session that froze a local
    // provider degrades that take's polish to raw. `pinnedLocalProvider()`
    // reads the frozen provider, so it already answers for both — but the
    // reconciliation must return BEFORE starting the incoming model too,
    // otherwise the coordinator evicts the frozen one anyway on the caller's
    // behalf and the defer buys nothing.
    if isLocalPolishPinnedInFlight() {
      egOneDeactivationPending = true
      return
    }
    egOneDeactivationPending = false
    runtime.deactivate()
  }

  /// Retry a deferred EG-1 shutdown AND a deferred model removal after an
  /// in-flight session ends. Called alongside `retryDeferredOllamaEviction`
  /// on terminal pipeline states. Idempotent: each retry no-ops unless
  /// actually pending.
  /// - Parameter forceReconciliation: reconcile even when nothing armed the pending flag.
  ///   **#2772: a file import that started its OWN bundled polisher arms nothing.** The
  ///   flag is set when a SETTINGS CHANGE is deferred, and an import that runs start to
  ///   finish with no interaction never sets it — so dictation on S1-mini, an import on
  ///   EG-1, and a clean finish left EG-1 resident and S1-mini never restored. Caught by
  ///   chunk-2 review round 2; the first version's comment claimed restoration happened
  ///   through this path, which was a promise the code did not keep.
  ///   Requesting reconciliation is not the same as completing it: the pin checks inside
  ///   `reconcileEGOneActivation` still apply, which is why this routes through it rather
  ///   than activating anything directly.
  func retryDeferredEGOneDeactivation(
    settings: SettingsManager, forceReconciliation: Bool = false
  ) {
    // #2649: a deferred REMOVAL belongs to whichever model the user asked to remove, so every
    // runtime is retried. Retrying only EG-1 left an S1-mini removal pending forever, with the
    // model still on disk and nothing saying so.
    for runtime in localRuntimes {
      runtime.retryPendingRemoval()
    }
    if forceReconciliation || egOneDeactivationPending {
      reconcileEGOneActivation(settings: settings)
    } else {
      // #3853: a change of the idle time made under a pin applies when the work ends.
      reconcileLocalPolishUnloadPolicy(settings: settings)
    }
  }

  /// #1386 PR-2c: true while a Whisper dictation session is in flight —
  /// the Remove refusal's one read (a session-state READ, not an engine
  /// write; L7 untouched). Same authority pattern as the EG-1 twin below:
  /// this class owns the drivers, so it owns the read.
  func isWhisperDictationInFlight() -> Bool {
    drivers.driver(for: .whisper).currentSessionConfig != nil
  }

  /// #2649: which LOCAL engine an in-flight recording froze, if any.
  ///
  /// The old check named EG-1 because it was the only bundled engine. With two,
  /// a name is the wrong shape: the question is "is a local server load-bearing
  /// for a take that is still running", and the answer has to say WHICH, so a
  /// switch back to the frozen engine is not needlessly deferred.
  func pinnedLocalProvider() -> LLMProvider? { pinnedLocalModel()?.provider }

  /// #4473: the exact local model an in-flight piece of work froze, if any. Each holder
  /// answers with the identity it captured at its own start; Settings is not read.
  func pinnedLocalModel() -> LocalPolishModelID? {
    // #2648: the file import is a third holder of a bundled local server, and it
    // has no session config for the loop below to read.
    if let imported = importPinnedLocalModel() { return imported }
    // #4319: an EnviousMeet summary is a fourth holder, with no session config either.
    if let summarized = summaryPinnedLocalModel() { return summarized }
    for cfg in drivers.all.map(\.currentSessionConfig) {
      // #2651: the optional is unwrapped BEFORE the switch, so `.none` means
      // `LLMProvider.none` and nothing else. Matching on `cfg?.llmProvider`
      // directly makes `.none` read as `Optional.none`, which leaves the
      // provider's own `.none` case uncovered and does not compile.
      guard let cfg else { continue }
      switch cfg.llmProvider {
      case .egOne, .s1Mini: return cfg.polishModelID
      // Enumerated rather than `default:`. This answers "is a bundled local
      // server load-bearing for a take that is still running", so a NEW
      // bundled engine on a `default:` arm would report NOT pinned, and a
      // provider switch would tear its server down under a live recording.
      case .openAI, .gemini, .claude, .ollama, .appleIntelligence, .egM, .none: continue
      }
    }
    return nil
  }

  func isLocalPolishPinnedInFlight() -> Bool { pinnedLocalProvider() != nil }

  /// #2772: **bundled-runtime activation has ONE target, and it is dictation's.**
  ///
  /// The first version of this chunk took the UNION of both surfaces here. Chunk-2 review
  /// rejected it for two reasons, both correct. It only widened the DESELECT pass — the
  /// two activation calls below it still read dictation alone, so an import-only EG-1 was
  /// never started and the widening bought nothing. And widening the activation calls too
  /// would be worse: the #2649 note above records that these two engines COMPETE for one
  /// resource, so starting both is the outcome the ordering exists to prevent.
  ///
  /// The import does not need a permanently resident server. It needs one running for the
  /// length of its run, which is what `FileImportSettingsFreeze` already pins and what
  /// `pinnedLocalProvider()` already reports. So the import ACTIVATES its own bundled
  /// polisher as part of starting a run (`WisprBootstrapper`'s `beginRun`), the pin guard
  /// above keeps this reconciler off it while the run holds it, and `onEngineReleased`
  /// reconciles back to dictation's selection afterwards.

  private func syncPolishDiagnosticSelection(_ settings: SettingsManager) {
    let list = cloudModelList()
    SentryBreadcrumb.setPolishSelection(
      provider: settings.llmProvider,
      projectedModel: SettingsProjection.model(
        provider: settings.llmProvider, id: settings.effectiveLLMModel, list: list))
    SentryBreadcrumb.setPolishSelection(
      provider: settings.effectiveFileImportLLMProvider,
      projectedModel: SettingsProjection.model(
        provider: settings.effectiveFileImportLLMProvider, id: settings.effectiveFileImportLLMModel,
        list: list),
      fileImport: true)
  }

  private func reconcileOllamaEviction(settings: SettingsManager) {
    // #2772: two surfaces, two trackers, one policy. Each surface's PREVIOUS model is
    // evicted when that surface leaves it, unless the other surface still selects it: a
    // model one surface walked away from is not idle while the other is about to ask for
    // it. And a model both walked away from in the same pass is evicted once.
    let dictation = OllamaConnector.effectiveOllamaModel(
      provider: settings.llmProvider, model: settings.effectiveLLMModel
    )
    let fileImport = OllamaConnector.effectiveOllamaModel(
      provider: settings.effectiveFileImportLLMProvider,
      model: settings.effectiveFileImportLLMModel
    )
    // Canonical, like every other Ollama-name comparison in this file: `llama3.2` and
    // `llama3.2:latest` are one model, and the two surfaces can hold either spelling. An
    // exact set let an import walk away from `:latest` and evict the model dictation still
    // selected under the bare name. Found by the cloud review of PR #2786.
    // #3853 (#4360): the meeting summary is NOT a selection tracker any more. Its setting never
    // keeps a model wanted: only summary work does (`summaryOllamaDemand`: each attempt from
    // start to end, plus the selected summary model while a final pass runs).
    let demand = Set(summaryOllamaDemand().map(Self.canonical))
    let stillWanted = Set([dictation, fileImport].compactMap { $0 }.map(Self.canonical)).union(
      demand)
    var scheduledThisPass = Set<String>()
    reconcileEvictableModel(
      \.lastEvictableOllamaModel, new: dictation, stillWanted: stillWanted,
      scheduled: &scheduledThisPass)
    reconcileEvictableModel(
      \.lastEvictableImportOllamaModel, new: fileImport, stillWanted: stillWanted,
      scheduled: &scheduledThisPass)
    reconcilePendingOllamaUnloads(stillWanted: stillWanted, scheduled: &scheduledThisPass)
  }

  /// #3853: one-off work (a local meeting summary, a History Polish again with run) used `model`,
  /// which may leave it resident for the keep-alive window. It is owed an unload once nothing
  /// holds it. Records only: the caller reconciles through `retryDeferredOllamaEviction`, at a
  /// moment when the work's own pin is already clear.
  func recordOllamaModelUsedByOneOffWork(_ model: String) {
    guard !model.isEmpty else { return }
    pendingOllamaUnloads[Self.canonical(model)] = model
  }

  /// Pays each owed unload once nothing holds the model. Same checks as a tracker departure:
  /// already scheduled this pass (dropped), proven remote (dropped), held by a selection, summary
  /// demand or a running call (kept), else one scheduled unload.
  private func reconcilePendingOllamaUnloads(
    stillWanted: Set<String>, scheduled: inout Set<String>
  ) {
    for (key, model) in pendingOllamaUnloads {
      if scheduled.contains(key) {
        pendingOllamaUnloads[key] = nil
        continue
      }
      if ollamaRemotenessLookup(model) == true {
        pendingOllamaUnloads[key] = nil
        Task {
          await AppLogger.shared.log(
            "Ollama eviction skipped: model=\(model) reason=remote",
            level: .info, category: "Ollama")
        }
        continue
      }
      if stillWanted.contains(key) || isOllamaModelPinnedInFlight(model) { continue }
      pendingOllamaUnloads[key] = nil
      scheduled.insert(key)
      scheduleOllamaEviction(model)
    }
  }

  /// One surface's tracker. The rules below predate the second tracker and apply to each
  /// unchanged; only the "still wanted elsewhere" and "already scheduled" checks are new.
  private func reconcileEvictableModel(
    _ tracker: ReferenceWritableKeyPath<PipelineSettingsSync, String?>, new: String?,
    stillWanted: Set<String>, scheduled: inout Set<String>
  ) {
    let pre = self[keyPath: tracker]
    guard let pre, Self.canonical(pre) != new.map(Self.canonical) else {
      self[keyPath: tracker] = new
      return
    }
    // #3853: a model held by ANY wanted reason is handed to the pending map before this tracker
    // advances: the holding surface's own tracker may be stuck behind a pin on an older model
    // and never see it. An already-scheduled model is being unloaded this pass.
    if stillWanted.contains(Self.canonical(pre)) {
      pendingOllamaUnloads[Self.canonical(pre)] = pre
      self[keyPath: tracker] = new
      return
    }
    if scheduled.contains(Self.canonical(pre)) {
      self[keyPath: tracker] = new
      return
    }
    // #1914: remote models are skipped BEFORE the in-flight deferral below,
    // and the order is load-bearing. Eviction unloads weights from THIS Mac's
    // memory; a model running on Ollama's servers has none here, so the request
    // buys nothing and spends the user's cloud quota. A remote model may well
    // have a polish request in flight — what it does not have is local weights
    // the deferral exists to protect, so eviction is unnecessary either way.
    // Deferring would leave the tracker pinned at `pre` and re-ask the same
    // question on every later settings change.
    //
    // Only a PROVEN remote model is skipped. `nil` means the catalog has no row
    // for this name, and that falls through to eviction on purpose: the cost of
    // a needless unload is one local request, while the cost of skipping a real
    // local model is a model left resident in VRAM, which is the #286
    // Bluetooth-audio regression. That is the OPPOSITE default from the warm-up
    // policy (#1914 Chunk 3), which skips unknown models, because there the
    // costs are reversed: a needless warm-up spends cloud quota and a skipped
    // one only costs a slower first polish.
    if ollamaRemotenessLookup(pre) == true {
      self[keyPath: tracker] = new
      Task {
        await AppLogger.shared.log(
          "Ollama eviction skipped: model=\(pre) reason=remote",
          level: .info, category: "Ollama")
      }
      return
    }

    // Phase B: if either pipeline has frozen `pre` into its in-flight
    // session via `DictationSessionConfig`, the upcoming polish call is
    // pinned to that model. Evicting now would cold-swap the active
    // recording's polish. Defer by leaving the tracker at
    // `pre`; the next setting change re-evaluates.
    if isOllamaModelPinnedInFlight(pre) { return }
    self[keyPath: tracker] = new
    scheduled.insert(Self.canonical(pre))
    scheduleOllamaEviction(pre)
  }

  /// The repository's one Ollama-name identity rule, so a tag-less spelling and its
  /// `:latest` twin compare equal everywhere this file asks whether two names are one model.
  private static func canonical(_ model: String) -> String {
    OllamaSetupService.canonicalModelName(model)
  }

  /// #1106: eviction is a stateless server-unload by model NAME
  /// (`OllamaConnector.evictModel`), so it routes through the live kernel's
  /// polish step (where the Ollama models actually load) rather than the
  /// deleted re-polish step. Any `LLMPolishStep` instance works.
  ///
  /// #1914: extracted so a test can observe THIS call site. Suppression happens
  /// before the connector exists, so the connector's network seam is downstream
  /// of the gate and can never see a request that was never scheduled.
  private func scheduleOllamaEviction(_ model: String) {
    if let evictionScheduler {
      evictionScheduler(model)
      return
    }
    // Any driver's step can evict; the Parakeet driver's is the one this always used.
    let polishStep = drivers.driver(for: .parakeet).llmPolish
    Task { [polishStep, model] in
      await polishStep.evictPreviousOllamaModel(model)
    }
  }

  /// #1914: name to remoteness, against the Manage Models catalog.
  ///
  /// Production code, not a test helper, and the composition root calls THIS
  /// rather than writing its own matcher — a test that reimplemented canonical
  /// matching would prove only that the copy works.
  ///
  /// Matching is canonical (`llama2` and `llama2:latest` are one model), and
  /// the fact comes from the row's already-decoded `facts`. This never reads
  /// `remote_host`, never inspects the name for a `-cloud` suffix (plan §3
  /// Decision 1 rejects that classifier), and never issues a request.
  ///
  /// Returns `nil` when the catalog has no row for the name, which is a real
  /// third answer: the catalog can legitimately be empty before the first
  /// `/api/tags` refresh.
  static func ollamaRemoteness(
    of model: String, in catalog: [OllamaDownloadedModel]
  ) -> Bool? {
    let target = OllamaSetupService.canonicalModelName(model)
    let matched = catalog.first {
      OllamaSetupService.canonicalModelName($0.exactName) == target
    }
    return matched?.facts.isRemote
  }

  /// The production wiring for `ollamaRemotenessLookup`, living beside the
  /// semantics it depends on rather than in the composition root — which only
  /// needs to name it, not explain it.
  ///
  /// Reads `downloadedModels` at CALL time, never capturing a snapshot, so a
  /// model pulled or deleted after launch is seen. The capture is weak and a
  /// deallocated service answers `nil`, which is the fail-open direction: an
  /// unknown model is still evicted.
  static func liveOllamaRemotenessLookup(
    _ ollamaSetup: OllamaSetupService
  ) -> (String) -> Bool? {
    { [weak ollamaSetup] model in
      guard let ollamaSetup else { return nil }
      return ollamaRemoteness(of: model, in: ollamaSetup.downloadedModels)
    }
  }

  /// Retry a deferred Ollama eviction after an in-flight session ends.
  /// Called from the pipeline state-change side-effect path when either
  /// pipeline transitions to a terminal state. Idempotent: no-op if nothing
  /// is pending.
  func retryDeferredOllamaEviction(settings: SettingsManager) {
    reconcileOllamaEviction(settings: settings)
  }

  /// True if either pipeline's frozen `DictationSessionConfig` targets the
  /// given Ollama model. Used by `reconcileOllamaEviction` to avoid evicting
  /// a model the in-flight polish still needs.
  private func isOllamaModelPinnedInFlight(_ model: String) -> Bool {
    // #2648: a file import is the THIRD workload that can have this model
    // frozen, and it is the one with no `DictationSessionConfig` to read.
    let target = Self.canonical(model)
    if importPinnedOllamaModel().map(Self.canonical) == target { return true }
    // #4287: a running local meeting summary call is the fourth.
    if summaryPinnedOllamaModel().map(Self.canonical) == target { return true }
    for cfg in drivers.all.map(\.currentSessionConfig) {
      guard let cfg else { continue }
      if cfg.llmProvider == .ollama && Self.canonical(cfg.llmModel) == target {
        return true
      }
    }
    return false
  }

  // MARK: - Output classifier demand (#3853)

  /// Whether a polish through `provider` reads the output classifier. Only Apple Intelligence
  /// does (`LLMPolishStep.makePolisher`).
  static func providerUsesOutputClassifier(_ provider: LLMProvider) -> Bool {
    provider == .appleIntelligence
  }

  /// Every consumer of the shared classifier: dictation's selection, Transcribe a File's
  /// effective selection, and work already in flight by its FROZEN provider (the two dictation
  /// drivers' session configs, a running import, crash-recovery replays). A provider switch
  /// changes the settings but not a take that already started, so that take keeps its classifier.
  func outputClassifierIsNeeded(settings: SettingsManager) -> Bool {
    if recoveriesNeedingOutputClassifier > 0 { return true }
    let inFlight = drivers.all.compactMap { $0.currentSessionConfig?.llmProvider }
    let providers =
      [settings.llmProvider, settings.effectiveFileImportLLMProvider] + inFlight
      + [importPinnedPolishProvider()].compactMap { $0 }
    return providers.contains(where: Self.providerUsesOutputClassifier)
  }

  /// Loads the classifier while any consumer needs it and releases it once none does. Called on
  /// a polish-provider change, at launch and when a recovery replay starts; the release half is
  /// retried when in-flight work ends (`retryDeferredOutputClassifierRelease`).
  func reconcileOutputClassifierDemand(settings: SettingsManager, reason: String) {
    guard outputClassifierHolder != nil else { return }
    if outputClassifierIsNeeded(settings: settings) {
      loadOutputClassifier()
      return
    }
    releaseOutputClassifier(reason: reason)
  }

  /// Release only, never load: called on every dictation terminal, import release and replay
  /// end, where a load request would re-count an already-disabled classifier on every take.
  func retryDeferredOutputClassifierRelease(settings: SettingsManager) {
    guard !outputClassifierIsNeeded(settings: settings) else { return }
    releaseOutputClassifier(reason: "work_finished")
  }

  /// A recovery replay is about to polish with the provider its recording froze.
  func outputClassifierRecoveryStarted(provider: LLMProvider, settings: SettingsManager) {
    guard Self.providerUsesOutputClassifier(provider) else { return }
    recoveriesNeedingOutputClassifier += 1
    reconcileOutputClassifierDemand(settings: settings, reason: "recovery_started")
  }

  /// The replay that called `outputClassifierRecoveryStarted` with the same provider has ended.
  func outputClassifierRecoveryFinished(provider: LLMProvider, settings: SettingsManager) {
    guard Self.providerUsesOutputClassifier(provider) else { return }
    recoveriesNeedingOutputClassifier = max(0, recoveriesNeedingOutputClassifier - 1)
    retryDeferredOutputClassifierRelease(settings: settings)
  }

  private func releaseOutputClassifier(reason: String) {
    guard outputClassifierHolder?.release() == true else { return }
    Task {
      await AppLogger.shared.log(
        "output classifier released reason=\(reason)", level: .info, category: "LLM")
    }
  }

  // MARK: - Screen checks demand (#5556)

  /// Whether either dictation's selection or an in-flight take needs the screen-check models.
  /// Mirrors `KernelDictationDriver`'s gate (`screenAwareness && llmProvider != .none`).
  func screenChecksAreNeeded(settings: SettingsManager) -> Bool {
    if settings.screenAwareness && settings.llmProvider != .none { return true }
    return drivers.all.contains { driver in
      guard let cfg = driver.currentSessionConfig else { return false }
      return cfg.screenAwareness && cfg.llmProvider != .none
    }
  }

  func reconcileScreenChecksDemand(settings: SettingsManager, reason: String) {
    guard !screenChecksAreNeeded(settings: settings) else { return }
    releaseScreenChecks()
  }

  func retryDeferredScreenChecksRelease(settings: SettingsManager) {
    guard !screenChecksAreNeeded(settings: settings) else { return }
    releaseScreenChecks()
  }

  /// Re-register Carbon hotkeys after a config change.
  private func reregisterHotkeys() {
    guard hotkeyService.isEnabled else { return }
    // Not `stop()` + `start()`: that pair disarms an in-flight recording's cancel
    // key, because `start()` deliberately leaves cancel to the recording that
    // owns it. The service preserves the arming across the restart instead.
    hotkeyService.restartPreservingCancelArming()
  }
}
