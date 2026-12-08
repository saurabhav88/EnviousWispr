import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// PR8 of #763 — App-level home composing the heart-path event routers.
/// Holds two private collaborators (`AudioEventRouter`, `WedgeRecoveryRouter`)
/// that install their callbacks on `audioCapture` at construction.
///
/// PR9 of #763 — gains `dictationLifecycleCoordinator` as a fourth private
/// collaborator. The lifecycle home owns pipeline state-change side effects,
/// the post-completion warning Task, and the backend-resolver state + helpers
/// that the routers' injected closures consume via the resolver closures.
///
/// PR10 of #763 — promoted from a private composition node to the App-level
/// `@State` home that the UI / menus / hotkey OS callbacks talk to as the
/// only command surface for recording. Gains three private collaborators:
/// `hotkeyController` (callback wiring + suspend/resume), `starter`
/// (start / prewarm / toggle dispatch / post-condition guard), and
/// `finalizer` (user stop / cancel / lock cleanup / reset). DR.init builds
/// `HeartControlRecovery` locally and passes it by value to Starter +
/// Finalizer (HCR is a struct of closure fields — identity lives in the
/// captures, not the struct), then calls `hotkeyController.install()` as
/// the last init step. No external `dictationRuntime.install()` exists.
/// `@Observable` so PR10's environment injection works
/// (`SwiftUI.Environment(DictationRuntime.self)` requires `Observable`
/// conformance). All stored properties are `let`; the @Observable macro
/// adds tracking infrastructure but no facade state ever mutates.
@MainActor
@Observable
final class DictationRuntime {
  // periphery:ignore - retain anchor: owns the lifecycle coordinator (installs weak-self driver callbacks)
  private let dictationLifecycleCoordinator: DictationLifecycleCoordinator
  // periphery:ignore - retain anchor: owns the audio event router (AVAudio observer + weak-self callbacks)
  private let audioEventRouter: AudioEventRouter
  // periphery:ignore - retain anchor: owns the wedge-recovery router (audioCapture weak-self callbacks)
  private let wedgeRecoveryRouter: WedgeRecoveryRouter
  private let hotkeyController: HotkeyController
  private let starter: RecordingStarter
  private let finalizer: RecordingFinalizer
  private let pendingRequests: PendingDictationRequests
  /// #1413: the other-audio hold, driven per transition by the lifecycle
  /// coordinator (which shares this instance) and reached from the app shell
  /// for `adoptOrphans()` at launch and `finishForTermination()` at quit.
  let otherAudioHold: OtherAudioHold
  /// #5005 §3.9: the app-lifetime Record and translate eligibility, built by the bootstrapper and
  /// wired here into the hotkey service. Nil for legacy and test constructions (never eligible).
  let translateKeyEligibility: TranslateKeyEligibility?

  /// Whether Record and translate is live now: the one published decision the Keybinds row reads
  /// and the hotkey service arms on.
  var recordTranslatedEligible: Bool { translateKeyEligibility?.isEligible ?? false }

  init(
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface,
    kernelDriver: KernelDictationDriver,
    whisperKernelDriver: KernelDictationDriver,
    settings: SettingsManager,
    permissions: PermissionsService,
    recordingOverlay: OverlayDirector,
    hotkeyService: HotkeyService,
    lastRecordingResult: LastRecordingResult,
    languageSuggestionPresenter: LanguageSuggestionPresenter?,
    dictationLifecycleCoordinator: DictationLifecycleCoordinator,
    otherAudioHold: OtherAudioHold,
    recoveryCoordinator: RecoveryCoordinator,
    recordingLockedAccess: DictationLifecycleCoordinator.RecordingLockedAccess,
    // #2648 — passed straight through to `RecordingStarter`, never stored here.
    // This type owns no arbitration decision; it forwards the one seam the start
    // path needs so the composition root stays the only place that knows the
    // shared claim exists.
    engineAdmission: EngineAdmissionAccess,
    resolveActiveCaptureBackend: @escaping @MainActor () -> DictationLifecycleCoordinator
      .LastCapturingBackend?,
    resolveActiveTelemetryTarget: @escaping @MainActor () -> (any HeartPathTelemetryTarget)?,
    isCurrentSession: @escaping @MainActor (UInt64) -> Bool,
    // #1171 — start-of-recording engine reconciliation; bound to
    // `EngineCoordinator.ensureSelectedReadyForPress` + `.isSwitching`. Default
    // `.notReady` for legacy/tests.
    ensureSelectedReadyForPress: @escaping @MainActor () async -> EngineCoordinator.PressReadiness =
      {
        .notReady
      },
    isEngineSwitching: @escaping @MainActor () -> Bool = { false },
    beginMinting: @escaping @MainActor () -> Void = {},
    isSelectedModelInstalled: @escaping @MainActor () async -> Bool = { true },
    selectedEngineRequiresRetry: @escaping @MainActor (ASRBackendType) -> Bool = { _ in false },
    confirmSelectedEngineRequiresRetry: @escaping @MainActor (ASRBackendType) async -> Bool = {
      _ in false
    },
    endMinting: @escaping @MainActor () -> Void = {},
    // #3546 A3: a press during the in-session Ultra activation; nil for legacy/tests.
    isActivatingParakeetUpgrade: (@MainActor () -> Bool)? = nil,
    // #4069: "Turn off dictation during meetings" applies now; false for legacy/tests.
    isDictationOffForMeeting: @escaping @MainActor () -> Bool = { false },
    // #5005 §3.9: Record and translate eligibility; nil for legacy/tests.
    translateKeyEligibility: TranslateKeyEligibility? = nil
  ) {
    self.dictationLifecycleCoordinator = dictationLifecycleCoordinator
    self.otherAudioHold = otherAudioHold
    self.translateKeyEligibility = translateKeyEligibility
    self.audioEventRouter = AudioEventRouter(
      audioCapture: audioCapture,
      kernelDriver: kernelDriver,
      whisperKernelDriver: whisperKernelDriver,
      resolveActiveCaptureBackend: resolveActiveCaptureBackend
    )
    self.wedgeRecoveryRouter = WedgeRecoveryRouter(
      audioCapture: audioCapture,
      kernelDriver: kernelDriver,
      whisperKernelDriver: whisperKernelDriver,
      isCurrentSession: isCurrentSession,
      resolveActiveTelemetryTarget: resolveActiveTelemetryTarget
    )

    // PR10 of #763 — build the recording subsystem locally. HeartControlRecovery
    // is a struct of closure fields (HeartControlRecovery.swift:19-22); identity
    // lives in the captured references (overlay, lock setter, backend reader),
    // not in the struct itself. Value-copy is safe; Finalizer + Starter each
    // receive their own copy.
    let heartControlRecovery = HeartControlRecovery(
      // ANNOUNCED despite the name: this is the ordinary end of a dictation and
      // `.hidden` says "Recording complete". Only a feature dismissal is silent.
      hideOverlay: { [recordingOverlay] in recordingOverlay.dismissCurrent(.announced) },
      setLocked: { locked in recordingLockedAccess.set(locked) },
      backend: { [asrManager] in asrManager.activeBackendType.rawValue }
    )
    // #3973 C1: ONE owner of a press waiting for its engine turn, shared by the starter (which
    // waits), the finalizer (release, Stop, cancel) and quit (`closeDictationRequests`).
    let pendingRequests = PendingDictationRequests(access: engineAdmission)
    self.pendingRequests = pendingRequests
    let finalizer = RecordingFinalizer(
      kernelDriver: kernelDriver,
      whisperKernelDriver: whisperKernelDriver,
      asrManager: asrManager,
      recordingOverlay: recordingOverlay,
      heartControlRecovery: heartControlRecovery,
      recordingLockedAccess: recordingLockedAccess,
      languageSuggestionPresenter: languageSuggestionPresenter,
      pendingRequests: pendingRequests,
      abandonPendingStart: { [weak audioCapture] in audioCapture?.abandonPendingStart() }
    )
    self.finalizer = finalizer
    let starter = RecordingStarter(
      audioCapture: audioCapture,
      asrManager: asrManager,
      kernelDriver: kernelDriver,
      whisperKernelDriver: whisperKernelDriver,
      settings: settings,
      permissions: permissions,
      recordingOverlay: recordingOverlay,
      heartControlRecovery: heartControlRecovery,
      recordingLockedAccess: recordingLockedAccess,
      lastUserStopAccess: finalizer.lastUserStopAccess,
      lastRecordingResult: lastRecordingResult,
      dictationLifecycleCoordinator: dictationLifecycleCoordinator,
      // **One slot, five seams, one collaborator** (#2292 C4b). Every closure
      // below is bound to the SAME `RecoveryCoordinator`; they were five separate
      // arguments until the architectural ceiling caught the accretion. Still
      // bare closures, so the starter stays off its collaborator cap and the
      // kernel never sees the coordinator.
      recovery: RecoveryWiring.access(binding: recoveryCoordinator),
      engineAdmission: engineAdmission,
      pendingRequests: pendingRequests,
      // #1171: drive the selected engine to ready before recording, gate a press
      // during an in-flight switch, and hold the start-window state-gate so the
      // coordinator can't switch the engine out mid-startup.
      ensureSelectedReadyForPress: ensureSelectedReadyForPress,
      isEngineSwitching: isEngineSwitching,
      beginMinting: beginMinting,
      endMinting: endMinting
    )
    starter.isSelectedModelInstalled = isSelectedModelInstalled
    starter.selectedEngineRequiresRetry = selectedEngineRequiresRetry
    starter.confirmSelectedEngineRequiresRetry = confirmSelectedEngineRequiresRetry
    starter.isActivatingParakeetUpgrade = isActivatingParakeetUpgrade
    starter.isDictationOffForMeeting = isDictationOffForMeeting
    self.starter = starter
    // #1063 PR1: on a durable transcript save, delete that session's spool + key.
    // Keeps the Pipeline recovery-unaware — the host observes the saved transcript.
    dictationLifecycleCoordinator.onDurableSave = { id in
      recoveryCoordinator.handleDurableSave(recoverySessionID: id)
    }
    // #1063 PR2 / #1464 / #1755: a recording that ends at a non-saved terminal
    // routes to recovery cleanup — under the discard doctrine the coordinator's
    // predicate requests best-effort deletion for EVERY represented ending.
    dictationLifecycleCoordinator.onRecordingEndedWithoutDurableSave = { id, ending in
      recoveryCoordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: id, ending: ending)
      #if DEBUG
        // #1755 chunk 6: crash-boundary hold — the live-ending API has
        // ACTUALLY returned (never faked inside the coordinator). While this
        // boundary is armed, the detached key deletion is gated at its
        // pre-point, in either schedule. Unarmed: no-op.
        CrashBoundaryFaultController.shared.boundaryReached(.destructionAPIReturn)
      #endif
    }
    // #1707 Phase 3 (GitHub cloud review, PR #1732 round 6): a `.complete`
    // whose History save failed fires no `onDurableSave` delete callback; this destroys its
    // spool instead (#1740), after protecting it from this same transition's own recovery
    // wake-up.
    dictationLifecycleCoordinator.onDurableSaveFailed = { id in
      recoveryCoordinator.handleHistorySaveFailed(recoverySessionID: id)
    }
    let hotkeyController = HotkeyController(
      hotkeyService: hotkeyService,
      starter: starter,
      finalizer: finalizer,
      settings: settings,
      initialRecordTranslatedEligible: translateKeyEligibility?.isEligible ?? false
    )
    self.hotkeyController = hotkeyController
    hotkeyController.install()
    translateKeyEligibility?.onChange = { [weak hotkeyController] eligible in
      hotkeyController?.setRecordTranslatedEligible(eligible)
    }
  }

  // MARK: - Facade (UI / menus / AppDelegate command surface)

  var hotkeyDescription: String { hotkeyController.hotkeyDescription }

  /// #3273: is `role`'s currently saved shortcut the one Carbon most recently refused with -9878
  /// (the cause is unknown)?
  func isCurrentBindingConflicted(_ role: ShortcutRole) -> Bool {
    hotkeyController.isCurrentBindingConflicted(role)
  }

  func startHotkeyServiceIfEnabled() { hotkeyController.startIfEnabled() }
  func suspendHotkeys() { hotkeyController.suspend() }
  func resumeHotkeys() { hotkeyController.resume() }

  func toggleRecording(source: TriggerSource) async {
    await starter.toggle(source: source)
  }

  /// #3973 C1, quit: a press waiting for its engine turn ends, and no new one waits. Called
  /// before meeting teardown releases the engine, so that release cannot wake a start.
  func closeDictationRequests() { pendingRequests.endForQuit() }

  /// #4930 phase 2: Quit was denied after `closeDictationRequests`, so presses are admitted again.
  func reopenDictationRequestsAfterDeniedQuit() { pendingRequests.reopenAfterDeniedQuit() }

  /// #3973 C1: what re-arms dictation's unload timers when a press given the engine turn by a
  /// meeting gives it back without recording (the meeting skipped that re-arm at the hand-off).
  func onTurnGivenBackUnused(_ rearm: @escaping @MainActor () -> Void) {
    pendingRequests.onTurnGivenBackUnused = rearm
  }

  func cancelRecording(trigger: UserCancelTrigger) async {
    await finalizer.cancel(trigger: trigger)
  }

  #if DEBUG
    /// #3765: the dev control door's explicit stop. The stop control's own path: it clears
    /// the hands-free lock and stamps the stop request, and it never starts a take, which
    /// a toggle could.
    func devControlUserStop() async { await finalizer.userStop() }
  #endif

  /// #4528 P2 (plan M70): the new Setup's warm-up for the engine active NOW, with its cancel
  /// bound to that same driver. The driver is captured once, so a later cancel never reaches
  /// a newer engine's load after the person switched engines.
  func onboardingWarmup() -> OnboardingWarmup {
    let driver = starter.activeDriver
    return OnboardingWarmup(
      run: { await driver.ensureEngineWarm(reason: .onboarding) },
      cancel: { await driver.cancelSessionlessWarmup() })
  }
}
