import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// PR9 of #763 — Lifecycle home for pipeline state-change side effects plus the
/// seven PR8 backend-resolver symbols that PR8 left on the former root state (the
/// last-capturing-backend tiebreaker, the three resolver-state vars, and the three resolver helpers).
///
/// Owns three responsibilities the former root state god-object held:
///   1. Pipeline `onStateChange` side effects (overlay show/clear, hotkey
///      arbitration, telemetry, chip lifecycle, terminal settings sync).
///   2. Backend-resolver state + helpers for `DictationRuntime`'s routers
///      (`activeCaptureBackend()`, `isCurrentSession(_:)`).
///   3. Post-completion warning Task (cancellable, shared across backends).
///
/// Private to `DictationRuntime`'s composition — not environment-injected and
/// not consumed directly by views or AppDelegate. AppDelegate gets a weak
/// reference solely to wire `onPipelineStateChange` (icon updates).
@MainActor
final class DictationLifecycleCoordinator {
  // MARK: - Collaborators
  //
  // The 10th slot is `recordingLockedAccess`, a get/set closure-pair struct
  // that lets the coordinator read AND write the hands-free `isRecordingLocked`
  // flag without storing a reference to its owner. PR-C.3 of #763 rehomed that
  // flag onto `LiveRecordingState` (the closures retarget at the call site).

  /// #5414 §3.2: every engine's driver, keyed by family (was two slots, one per engine).
  let drivers: DictationDriverRoster  // 1
  let recordingOverlay: OverlayDirector  // 2
  let hotkeyService: HotkeyService  // 3
  let settingsSync: PipelineSettingsSync  // 4
  let audioCapture: any AudioCaptureInterface  // 5
  let transcriptCoordinator: TranscriptCoordinator  // 6
  let settings: SettingsManager  // 7
  let lastRecordingResult: LastRecordingResult  // 8
  let languageSuggestionPresenter: LanguageSuggestionPresenter?  // 9
  let recordingLockedAccess: RecordingLockedAccess  // 10

  /// #2648 — hands the shared-resource claim back when a session reaches a
  /// terminal state.
  ///
  /// A bare closure, not a package: it is ONE capability, matching how
  /// `RecordingStarter` stores `beginMinting` / `endMinting`.
  let releaseEngineClaim: @MainActor (EngineLease.Token) -> Void

  /// Bidirectional accessor for the hands-free `isRecordingLocked` flag (rehomed
  /// onto `LiveRecordingState` in PR-C.3 of #763). The state-change closure both
  /// READS the lock state (to pass into
  /// `recordingOverlay.show(...)` so hands-free visuals render correctly) AND
  /// WRITES it (to clear hands-free on any transition out of `.recording`).
  /// Packaging the pair as one struct keeps the cap at 11.
  struct RecordingLockedAccess {
    let get: @MainActor () -> Bool
    let set: @MainActor (Bool) -> Void
  }

  // MARK: - Owned mutable state (var; excluded from collaborator cap)

  /// #285 tiebreaker — which backend most recently entered an active state
  /// (startup, loading, or recording). Used when both pipelines are active
  /// simultaneously (e.g. one still polishing while the other begins a new
  /// capture). #5414: typed as the engine family itself (was a private
  /// two-case mirror of it).
  var lastCapturingBackend: ASRBackendType = .parakeet
  /// #4930: advanced when a new take starts on either engine; a queued Escape offer from an
  /// earlier take shows only while it still matches.
  private var escapeOfferGeneration: UInt64 = 0

  /// Previous active-state of each pipeline, tracked so we flip
  /// `lastCapturingBackend` only on inactive→active transitions. Without this,
  /// `.transcribing → .polishing` (active → active) would re-steal ownership
  /// after a different backend acquired the shared capture.
  /// #5414: keyed by family; a family never seen reads as inactive (`false`, as before).
  private var prevActive: [ASRBackendType: Bool] = [:]

  /// #1342: exact-once start/stop sound cue, tracked per backend. Owned state,
  /// not an injected collaborator.
  private var recordingSoundCue = RecordingSoundCue()

  /// #1413: the other-audio hold, the same per-transition slot as the cue. ONE
  /// instance shared with `DictationRuntime`, which exposes it to the app shell
  /// for the launch-time orphan adoption and the quit-time finish; this home
  /// drives it per transition. Held as a `var` like the cue: it is owned
  /// take-scoped state, not an injected collaborator. nil only in tests that construct the coordinator without one.
  private var otherAudioHold: OtherAudioHold?

  /// #2648 — the running session's claim on the shared ASR-and-polish resource,
  /// handed over by `RecordingStarter` at the moment the session was minted,
  /// **paired with the backend that minted it**.
  ///
  /// It lives here rather than on the start path because both start methods
  /// RETURN while the recording is still running
  /// (`RecordingStarter.swift:437-497`, `:610-626`), so a release on the way out
  /// of `start()` would admit a file import into the middle of a live dictation.
  /// Owned mutable state, not an injected collaborator.
  ///
  /// **The backend is stored because both handlers below read the same slot.**
  /// Without it, a terminal transition published by the backend that is NOT
  /// running this session releases the running session's claim, and the release
  /// looks entirely correct at the site that performs it. Found by cloud review
  /// of this chunk.
  private var liveEngineToken: (token: EngineLease.Token, backend: ASRBackendType)?

  /// Cancellable Task for the deferred polish-failed warning overlay. Cancelled
  /// on every new recording start. Shared across both backends because the
  /// 400ms-delayed guard checks `.complete` on either driver — moving this
  /// into a per-pipeline handler would split a shared lifecycle (see
  /// `PipelineStateChangeHandler.swift:13-22`). PR-5 Rung 5 (#827) collapsed
  /// the legacy `.complete | .ready` WhisperKit gate to just `.complete`
  /// because both drivers now share `PipelineState` vocabulary.
  private var postCompletionWarningTask: Task<Void, Never>?

  /// #4841: the silent-mic notice for the take now recording. One instance, shared by both
  /// engines; it binds to one take at a time (see `updateSilentMicTracker`).
  lazy var silentMicTracker: SilentMicNoticeTracker = {
    let audioCapture = self.audioCapture
    return SilentMicNoticeTracker(
      readRun: { audioCapture.exactZeroRun },
      currentCaptureSessionID: { audioCapture.currentCaptureSessionID },
      overlay: recordingOverlay,
      recordNotice: { takeID, strong in
        TelemetryService.shared.recordSilentMicNotice(takeID: takeID, strong: strong)
      },
      recordCleared: { takeID in TelemetryService.shared.recordSilentMicCleared(takeID: takeID) })
  }()

  /// AppDelegate sets this to update the menu-bar icon + drive update-banner
  /// suppression. Setter-injected post-init, the same precedent as PR4's
  /// `var languageSuggestionPresenter`.
  var onPipelineStateChange: ((PipelineState) -> Void)?

  /// #1063 PR1 — fires once per completed recording whose transcript carries a
  /// recovery session id, AFTER the durable save (the completion seam runs on
  /// `.complete`, which the kernel reaches only after `TranscriptStore.save`
  /// committed). `DictationRuntime` sets it to `RecoveryCoordinator.handleDurableSave`
  /// so that session's spool + key are deleted. Setter-injected like
  /// `onPipelineStateChange` (a `var` closure, off the collaborator cap); the
  /// default no-op keeps recovery-off behavior. Keeps the Pipeline recovery-unaware.
  var onDurableSave: (String) -> Void = { _ in }

  /// #1063 PR2 / #1464 — fires when a recording reaches a NON-`.completed`
  /// terminal, carrying this session's `recoverySessionID` (or nil if recovery was
  /// off) and the narrow `RecordingRecoveryEnding` the driver projected.
  /// `DictationRuntime` sets it to `RecoveryCoordinator
  /// .handleRecordingEndedWithoutDurableSave(recoverySessionID:ending:)`, which
  /// applies the sole delete-versus-retain predicate. Driven by the kernel's RAW
  /// terminal transition (via the driver's `onSessionEndedWithoutSave`), NOT the
  /// externalError-pinnable published state — so it never fires for `.completed`
  /// (whose save path runs `onDurableSave`) and the error pin can't trigger an
  /// early delete. Off-cap `var` closure, default no-op keeps recovery-off
  /// behavior. (PR1's published-state cleanup branch is replaced by this signal.)
  var onRecordingEndedWithoutDurableSave: (String?, RecordingRecoveryEnding) -> Void = { _, _ in }

  /// #1707 Phase 3 (GitHub cloud review, PR #1732 round 6) — fires when a
  /// recording reaches `.complete` but its History save FAILED. Distinct from
  /// `onRecordingEndedWithoutDurableSave` (which never fires for `.complete`)
  /// and from `onDurableSave` (which only fires on a SUCCESSFUL save).
  /// `DictationRuntime` sets it to
  /// `RecoveryCoordinator.handleHistorySaveFailed(recoverySessionID:)`, which
  /// (#1740) DESTROYS this session's spool rather than deferring it, after
  /// suppressing THIS SAME terminal transition's own
  /// `onDictationEndedForRecovery` wake-up so a failed deletion cannot be
  /// rediscovered this launch (both calls happen synchronously, in this order,
  /// from the kernel's single `fireStateChangeIfNeeded()` turn). Off-cap `var`
  /// closure, default no-op.
  var onDurableSaveFailed: (String?) -> Void = { _ in }

  /// #1171 — fired on every pipeline state change (both drivers). The composition
  /// root binds it to `EngineCoordinator.poke(.driverStateChanged)` so the
  /// coordinator refreshes engine status on non-terminal transitions AND applies
  /// an engine switch that was deferred while a recording was active once the
  /// pipeline reaches a terminal. Replaces the former
  /// `settingsSync.retryDeferredBackendSwitch` terminal calls (the coordinator now
  /// owns deferred-switch application). Off-cap `var` closure; default no-op keeps
  /// legacy/test construction unchanged.
  var onEngineRelevantStateChange: () -> Void = {}

  /// #5073: offers the once-per-launch remote desktop discovery card instead of the compact
  /// fallback pill when eligible. Off-cap `var` closures; default no-ops keep tests unchanged.
  var offerRemoteDesktopDiscovery: (@MainActor (String) -> Bool)?
  /// #5073, #5582: a recording began, so the feature cards drop what they still wanted to show.
  var onRecordingStarted: (@MainActor () -> Void)?
  /// #5582: one completed dictation whose words reached the person.
  var onDictationCompleted: (@MainActor (Transcript) -> Void)?

  /// Per-pipeline side-effect executors, built on a family's first transition so the
  /// closures can capture `self` after all stored properties are initialized (they were
  /// two `lazy var`s, one per engine).
  private var stateHandlers: [ASRBackendType: PipelineStateChangeHandler] = [:]

  private func stateHandler(for backend: ASRBackendType) -> PipelineStateChangeHandler {
    if let handler = stateHandlers[backend] { return handler }
    let handler = makeStateChangeHandler(backend: backend)
    stateHandlers[backend] = handler
    return handler
  }

  /// #4426: the shared per-app paste patience, handed to Escape Recovery Undo so its paste learns
  /// and waits exactly like a dictation's.
  let revealPatience: PasteRevealPatience

  init(
    drivers: DictationDriverRoster,
    recordingOverlay: OverlayDirector,
    hotkeyService: HotkeyService,
    settingsSync: PipelineSettingsSync,
    audioCapture: any AudioCaptureInterface,
    transcriptCoordinator: TranscriptCoordinator,
    settings: SettingsManager,
    lastRecordingResult: LastRecordingResult,
    languageSuggestionPresenter: LanguageSuggestionPresenter?,
    recordingLockedAccess: RecordingLockedAccess,
    releaseEngineClaim: @escaping @MainActor (EngineLease.Token) -> Void,
    revealPatience: PasteRevealPatience,
    otherAudioHold: OtherAudioHold? = nil
  ) {
    self.revealPatience = revealPatience
    self.drivers = drivers
    self.recordingOverlay = recordingOverlay
    self.hotkeyService = hotkeyService
    self.settingsSync = settingsSync
    self.audioCapture = audioCapture
    self.transcriptCoordinator = transcriptCoordinator
    self.settings = settings
    self.lastRecordingResult = lastRecordingResult
    self.languageSuggestionPresenter = languageSuggestionPresenter
    self.recordingLockedAccess = recordingLockedAccess
    self.releaseEngineClaim = releaseEngineClaim
    self.otherAudioHold = otherAudioHold
  }

  #if DEBUG
    /// #3765: the dev control door's receipt registry hears each take's ending through
    /// these, AFTER the recovery cleanup and the engine-claim release above have run in
    /// the same synchronous turn, so neither existing consumer's order changes.
    var devControlSessionEndedWithoutSave:
      (@MainActor (ASRBackendType, RecordingRecoveryEnding) -> Void)?
    var devControlSessionTerminalAccepted: (@MainActor (ASRBackendType, String) -> Void)?
  #endif

  /// Wire the two pipelines' `onStateChange` callbacks. Called once by the
  /// composition root (`EnviousWisprApp.init`) after `DictationLifecycleCoordinator`
  /// and the routers are constructed.
  func install() {
    // #5414: one loop per callback kind, walking the roster in family order (Parakeet, then
    // Whisper), so every callback is installed in the same order the per-engine lines used.
    for backend in drivers.families {
      drivers.driver(for: backend).onStateChange = { [weak self] newState in
        guard let self else { return }
        self.handle(newState: newState, backend: backend)
      }
    }
    // #1063 PR2 / #1755: the kernel's RAW non-`.completed` terminal signal,
    // carrying the recovery id + terminal KIND. Routed to the recovery cleanup
    // (every represented ending requests best-effort deletion under the
    // discard doctrine). Distinct from `onStateChange` (the pinnable published
    // state) — keyed off the kernel terminal so it never fires during `.finalizing`.
    for backend in drivers.families {
      drivers.driver(for: backend).onSessionEndedWithoutSave = { [weak self] id, ending in
        self?.onRecordingEndedWithoutDurableSave(id, ending)
        #if DEBUG
          self?.devControlSessionEndedWithoutSave?(backend, ending)
        #endif
      }
    }
    // #2648: the shared-resource claim comes back on the kernel's ACCEPTED
    // terminal, not on the published state.
    //
    // The published state was the first design and it was wrong in a way that is
    // reachable today, without file import: an error pinned during finalization
    // publishes a terminal while the kernel is still finalizing, and crash
    // recovery — which competes for this same claim — takes it and starts a
    // replay while the first take is still in the polish server. Found by cloud
    // review, which also supplied the sequence.
    for backend in drivers.families {
      drivers.driver(for: backend).onSessionTerminalAccepted = { [weak self] takeID in
        self?.releaseEngineClaimIfHeld(mintedBy: backend)
        #if DEBUG
          self?.devControlSessionTerminalAccepted?(backend, takeID)
        #endif
      }
    }
    // #930: the overlay-only sub-status channel. A `.transcribing` →
    // `.polishing` flip mid-`.finalizing` does NOT change the public
    // `PipelineState`, so it never reaches `onStateChange`; this dedicated
    // callback refreshes the overlay label through the same show seam. It is
    // display-only — wired ONLY to `showOverlayIntent`, never to lifecycle.
    for driver in drivers.all {
      driver.onOverlayIntentChange = { [weak self] intent in
        self?.showOverlayIntent(intent)
      }
    }
    // #1060: approaching-cap warning — display-only banner, no lifecycle authority.
    let onApproaching: (TimeInterval, String) -> Void = { [weak self] _, takeID in
      self?.showApproachingCapWarning(takeID: takeID)
    }
    for driver in drivers.all {
      driver.onApproachingMaxDuration = onApproaching
    }
  }

  /// The single overlay-show seam. Every push — state-handler driven
  /// (`makeStateChangeHandler`) and sub-status driven (`onOverlayIntentChange`)
  /// — flows through here so the providers and lock state are threaded
  /// identically; `OverlayReducer` dedups an identical intent (#930).
  ///
  /// **EXHAUSTIVE over `OverlayIntent` since C5a, and the refusals are the point.**
  /// It used to fall through to a generic `send` for everything it did not
  /// special-case, which meant this pipeline seam could construct ANY intent —
  /// including the six that belong to a feature owner and carry buttons. Those
  /// six are refused here rather than silently presented with nothing bound.
  ///
  /// Ten cases are legal at this seam. `cachingModel` is among them because the
  /// kernel can emit it while arming, not only ColdPressGuard.
  ///
  /// The six refused are owner-only: `passiveChip` and `bluetoothAwareness`
  /// belong to their presenters (C3), `escapeRecovery` to the lifecycle path that
  /// holds the payload (C4a), and `recoveringLastRecording` to `RecordingStarter`
  /// since C4b made its Discard owner required — this seam cannot construct it
  /// honestly. `engineReady` and `recoverySucceeded` are raised by their own
  /// owners and never arrive here.
  ///
  /// HYPOTHETICAL today: no production emitter sends the six through this seam.
  /// The assertion earns its place anyway because the alternative is an
  /// interactive pill on screen with no handler behind it, which fails silently.
  private func showOverlayIntent(_ intent: OverlayIntent) {
    let audioCapture = self.audioCapture
    // #1393: resolve the active driver the same way `activeTelemetryTarget()`
    // does, so the elapsed-time provider reads from whichever backend is
    // actually recording.
    let driver = drivers.driver(for: activeCaptureBackend() ?? lastCapturingBackend)

    switch intent {
    case .hidden:
      // `.announced`, which is what `.pipeline(.hidden)` did. A dictation ending
      // posts "Recording complete" to VoiceOver; only a chip or card dismissal is
      // silent.
      recordingOverlay.dismissCurrent(.announced)

    case .recording(let level):
      // The providers and the lock must arrive in the operation that PRESENTS,
      // not afterwards: the shipped panel commits the lock before drawing, so
      // supplying it separately renders unlocked and morphs a frame later.
      recordingOverlay.present(
        .recording(
          RecordingPillInput(
            audioLevel: level,
            levelSampleProvider: { audioCapture.audioLevelSample },
            recordingElapsedProvider: { [weak driver] in driver?.recordingElapsedSeconds },
            isLocked: recordingLockedAccess.get())))

    case .processing(let phase):
      recordingOverlay.present(.processing(phase: phase))
    case .clipboardFallback:
      recordingOverlay.present(.clipboardFallback)
    case .remoteClipboardFallback:
      recordingOverlay.present(.remoteClipboardFallback)
    case .screenSharingClipboardNotice(let verifiedOff):
      recordingOverlay.present(.screenSharingClipboardNotice(verifiedOff: verifiedOff))
    case .accessibilityToast:
      // Carries a once-per-session showing policy the director owns.
      recordingOverlay.present(.accessibilityNotice)
    case .accessibilityToastUntranslated:
      // #5005: the same policy and Grant button; the words also say the translation fact.
      recordingOverlay.present(.accessibilityNoticeUntranslated)
    case .warning(let reason):
      recordingOverlay.present(.warning(reason: reason))
    case .error(let reason):
      recordingOverlay.present(.error(reason: reason))
    case .advisory(let reason):
      recordingOverlay.present(.advisory(reason: reason))
    case .interruption(let reason):
      recordingOverlay.present(.interruption(reason: reason))
    case .cachingModel(let engineLabel):
      recordingOverlay.present(.cachingModel(engineLabel: engineLabel))

    case .passiveChip, .engineReady, .recoveringLastRecording,
      .recoverySucceeded, .bluetoothAwareness, .escapeRecovery:
      assertionFailure("An owner-only overlay intent reached the pipeline display seam")
    }
  }

  /// #1060: within the last minute before the cap. Show a PERSISTENT in-panel
  /// banner (no auto-dismiss) that stays until the recording stops; cleared by the
  /// transition out of recording. "Under a minute" reads accurately for the whole
  /// window, so no countdown or late-fire guard is needed. `DictationNarrator`
  /// owns the copy.
  /// #1846: `takeID` arrives from the kernel's warning stream, already validated
  /// against the recording session that produced it — the coordinator forwards it
  /// and never re-derives one from an active driver.
  private func showApproachingCapWarning(takeID: String) {
    recordingOverlay.update(.inPanelNotice(.approachingCap, dismissAfter: nil))
    TelemetryService.shared.recordingCapWarningShown(
      backend: lastCapturingBackend.rawValue,
      capSeconds: TimingConstants.maxRecordingDuration,
      takeID: takeID)
  }

  /// #4841: start the silent-mic tracker at ACTUAL recording entry (the published
  /// `.recording` state, after arming; a pill shown during prewarm never starts it) with the
  /// take's frozen config, and stop it when that same take leaves recording. Keyed by the
  /// driver's take identity, so one engine's idle state never stops the other's take.
  private func updateSilentMicTracker(_ newState: PipelineState, driver: KernelDictationDriver) {
    let takeID = driver.practiceTakeID
    if case .recording = newState {
      silentMicTracker.start(
        takeID: takeID,
        warningsEnabled: driver.currentSessionConfig?.silentMicWarningsEnabled ?? false)
    } else if silentMicTracker.binding?.takeID == takeID {
      silentMicTracker.stop()
    }
  }

  // MARK: - Per-pipeline state-change handling

  /// One engine's published state change. PR-5 Rung 5 (#827) gave Whisper a second
  /// `KernelDictationDriver` with the same `PipelineState` vocabulary; #5414 folded the two
  /// identical per-engine handlers into this one, keyed by the family that published.
  private func handle(newState: PipelineState, backend: ASRBackendType) {
    let driver = drivers.driver(for: backend)
    // #4773: first, before any other `.recording` work (status refresh, the
    // other-audio hold's device reads), so a queued Settings preview chime
    // cannot become ready and play into the live recording meanwhile.
    if newState == .recording { recordingSoundCue.noteRecordingEntered() }
    onPipelineStateChange?(newState)
    // #1171 — every transition refreshes engine status; the terminal ones apply a
    // switch deferred while this recording was active (coordinator-owned).
    onEngineRelevantStateChange()
    // #1413: BEFORE the cue. On `.recording` this only schedules a delayed apply,
    // so the start cue is invoked first; on every other state it restores
    // synchronously, so the stop cue renders at the restored level.
    otherAudioHold?.handle(
      newState, backend: backend, mode: settings.otherAudioWhileDictating,
      startDelay: settings.playRecordingSounds ? RecordingSoundCue.longestStartCueSeconds : 0,
      startCueSettled: settings.playRecordingSounds
        ? recordingSoundCue.startCueSettled(for: backend) : nil,
      takeID: driver.practiceTakeID)
    // #1342: capture-overlap tradeoff documented on `RecordingSoundCue`.
    recordingSoundCue.handle(
      newState, backend: backend,
      enabled: settings.playRecordingSounds, selectedPairing: settings.recordingSoundPairing,
      outputGate: otherAudioHold?.outputRestoreGate)
    if newState == .recording {
      // The actual hold and cue now own this take. The provisional speaker
      // obligation must not wait for transcription or a final paste.
      (audioCapture as? any BluetoothPressCapture)?.endSpeakerIntent(takeID: driver.practiceTakeID)
    }
    // #2087: the cancel affordance is ONE decision, applied identically for every
    // backend, instead of register/unregister calls spread across per-engine
    // switches that could drift apart. The switch keeps its lock, polish and
    // deferred-setting work — those are genuinely per-state and are not an
    // affordance question.
    hotkeyService.setCancelHotkeyEnabled(
      CancelAffordancePolicy.isShortcutEnabled(state: newState))
    hotkeyService.setRecordingActive(newState.isActive)
    switch newState {
    case .recording:
      // PR7 of #763 — clear the prior recording's polish error on every new
      // recording start. Reset matrix locked in PR7 plan: cancel does NOT
      // clear (prior error stays cleared by next start). Sunset PR11.
      lastRecordingResult.polishError = nil
      onRecordingStarted?()
    case .loadingModel, .transcribing, .polishing:
      recordingLockedAccess.set(false)
    // #1891: an advisory is a concluded terminal — same teardown as any ending.
    case .error, .idle, .complete, .advisory:
      recordingLockedAccess.set(false)
      // Session ended — retry any Ollama eviction deferred because the
      // frozen session pinned the old model.
      settingsSync.retryDeferredOllamaEviction(settings: settings)
      settingsSync.retryDeferredEGOneDeactivation(settings: settings)
      settingsSync.retryDeferredOutputClassifierRelease(settings: settings)
      settingsSync.retryDeferredScreenChecksRelease(settings: settings)
    // #1171 — a switch deferred while this recording was active is applied by
    // the EngineCoordinator via `onEngineRelevantStateChange()` (fired above).
    // #1063 PR2: the recovery-spool cleanup is NO LONGER keyed off this
    // externalError-pinnable published state. It is driven by the kernel's RAW
    // terminal transition via each driver's `onSessionEndedWithoutSave` (wired in
    // `install()`), which carries the recovery id + terminal KIND and never
    // fires during `.finalizing` — resolving PR1's "delete a beat early" hole.
    }
    let nowActive = newState.isActive
    if nowActive && !(prevActive[backend] ?? false) {
      lastCapturingBackend = backend
      escapeOfferGeneration &+= 1
    }
    prevActive[backend] = nowActive
    // The argument assembly lives in `PipelineStateChangeDispatch` so every
    // engine's path runs the same steps (#2087).
    PipelineStateChangeDispatch.run(stateHandler(for: backend), driver: driver, to: newState)
    if !newState.isActive {
      transcriptCoordinator.retireFinishedTake(driver.lastHistoryPublication)
    }
    // #4841: AFTER the dispatch, which draws the recording pill for this state; the tracker
    // binds to that pill.
    updateSilentMicTracker(newState, driver: driver)
    // #1707 Phase 3 (GitHub cloud review, PR #1732 round 6): a `.complete`
    // whose History save failed has its spool destroyed (#1740), but `onSessionEndedWithoutSave`
    // never fires for `.complete` — the destruction is marked here, protecting it from THIS
    // SAME transition's own `onDictationEndedForRecovery` wake-up (fired moments later by the
    // kernel's single `fireStateChangeIfNeeded()` turn) before that wake-up runs.
    if case .complete = newState, !driver.lastHistorySaved,
      let sid = driver.currentTranscript?.recoverySessionID
    {
      onDurableSaveFailed(sid)
    }
    // PR7 of #763 — push polish error to the post-recording result home so
    // views can read `lastRecordingResult.polishError` without reaching
    // through the former root state. Sunset PR11.
    lastRecordingResult.polishError = driver.lastPolishError
    dispatchChipLifecycle(
      newState: newState, lastPolishError: driver.lastPolishError,
      escapeOfferMayFollow: driver.lastHistorySaved
        && driver.currentTranscript?.escapeRecoveredAt != nil)
  }

  // PR4 of #763 (#252): dispatch chip lifecycle to LanguageSuggestionPresenter.
  // Race guards (Codex P2 r2+r3+r7) preserved verbatim: skip surface when
  // polish failed; clearBuffer on .recording to drain stale triggers.
  private func dispatchChipLifecycle(
    newState: PipelineState, lastPolishError: String?, escapeOfferMayFollow: Bool
  ) {
    switch newState {
    case .recording:
      languageSuggestionPresenter?.clearBuffer()
    case .complete:
      // #4930 phase 2: a saved Escape Recovery row's offer is presented from its queued History
      // refresh, after this dispatch. It used to take the slot first and refuse the chip; keep
      // that refusal so the chip neither flashes nor counts as shown ahead of the offer.
      if lastPolishError == nil {
        languageSuggestionPresenter?.surfaceBufferedChipIfPossible(
          currentLanguageMode: settings.languageMode,
          slotReservedForEscapeOffer: escapeOfferMayFollow)
      } else {
        languageSuggestionPresenter?.clearBuffer()
      }
    // #1891: an advisory is a terminal with no transcript, like `.error`, so it
    // must clear a stale chip too. Found by sweeping `default` arms — the
    // compiler could not flag this one.
    case .error, .advisory:
      languageSuggestionPresenter?.clearCurrentChip()
      languageSuggestionPresenter?.clearBuffer()
    default:
      break
    }
  }

  // MARK: - PR8 deferred resolver helpers

  /// #3437: the settings an Escape Recovery Undo delivers with, read at the press. Auto-paste
  /// follows the same rule a recording-start config uses (`allowsAutoPaste`): only while the active
  /// pipeline is idle, so an Undo pressed during a new dictation copies instead of pasting into it.
  private func undoDeliverySettings() -> HeldDeliverySettings {
    let driver = drivers.driver(for: activeCaptureBackend() ?? lastCapturingBackend)
    return HeldDeliverySettings(
      smartInsertion: settings.smartInsertion,
      autoPasteToActiveApp: driver.state.allowsAutoPaste && settings.automaticDictationPasteEnabled,
      restoreClipboardAfterPaste: settings.restoreClipboardAfterPaste,
      keepDictationsOutOfClipboardHistory: settings.keepDictationsOutOfClipboardHistory,
      copyOnlyByPreference: !settings.automaticDictationPasteEnabled,
      remoteDesktopPasteMode: settings.remoteDesktopPasteMode)
  }

  /// #285 — resolve which backend owns the shared audio capture right now.
  /// Returns nil when both pipelines are fully idle. Shared helper for both
  /// telemetry routing and engine-interrupt routing so the two paths cannot
  /// drift.
  func activeCaptureBackend() -> ASRBackendType? {
    let active = drivers.families.filter { drivers.driver(for: $0).state.isActive }
    if active.count > 1 { return lastCapturingBackend }
    return active.first
  }

  /// #285 — belt-and-suspenders filter for late callbacks that somehow slip
  /// past the per-source `isCapturing` / observer-removal guards during a
  /// backend switch.
  func isCurrentSession(_ sessionID: UInt64) -> Bool {
    sessionID == audioCapture.currentCaptureSessionID
  }

  func activeTelemetryTarget() -> (any HeartPathTelemetryTarget)? {
    // Idle → attribute to the backend that most recently owned a session.
    drivers.driver(for: activeCaptureBackend() ?? lastCapturingBackend)
  }

  // MARK: - Post-completion warning

  /// Cancel any pending deferred polish-failed warning. Called by the former root state's
  /// PR10-scope start paths (`hotkeyService.onStartRecording`,
  /// `toggleRecording(source:)`) BEFORE a new recording overlay shows, so a
  /// stale warning from the previous session cannot race the new dictation's
  /// visual feedback. PR10 will inline this when start/stop/cancel migrate
  /// into the recording-state homes; this method retires with it.
  /// #2648 — takes ownership of this session's claim on the shared resource,
  /// naming the backend that minted it.
  ///
  /// Called once per minted session, by whichever start route minted it. A
  /// second call before the first session ends would mean two live sessions,
  /// which the claim itself makes impossible; if it ever happened, the earlier
  /// token would be dropped rather than released, so it is released here first.
  func acceptEngineToken(_ token: EngineLease.Token, mintedBy backend: ASRBackendType) {
    if let liveEngineToken { releaseEngineClaim(liveEngineToken.token) }
    liveEngineToken = (token, backend)
  }

  /// Hands the claim back on the kernel's ACCEPTED terminal, **and only for the
  /// backend that minted it**.
  ///
  /// Driven from `onSessionTerminalAccepted` for both backends, which fires
  /// exactly once per take from `finishTerminal`'s own `defer` — after the
  /// guards, unreachable from a stale or losing terminal, and independent of the
  /// published state that an external reason can pin early.
  ///
  /// The backend check is what keeps two call sites from being worse than one:
  /// the idle engine reaches terminals too, and an unmatched release hands the
  /// shared resource away while the running session is still using it.
  ///
  /// A repeated or unrelated completion does nothing: the claim is cleared
  /// before it is handed back, and a token that is not the live one cannot
  /// release it (`EngineLease.release`).
  private func releaseEngineClaimIfHeld(mintedBy backend: ASRBackendType) {
    guard let held = liveEngineToken, held.backend == backend else { return }
    liveEngineToken = nil
    releaseEngineClaim(held.token)
  }

  func cancelPendingWarning() {
    postCompletionWarningTask?.cancel()
  }

  private func schedulePostCompletionWarning(reason: RecordingWarningReason) {
    postCompletionWarningTask?.cancel()
    postCompletionWarningTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled, let self else { return }
      // Only show if we're still in the completed state (no new recording started)
      guard self.drivers.all.contains(where: { $0.state == .complete }) else { return }
      self.recordingOverlay.present(.warning(reason: reason))
    }
  }

  // MARK: - State-handler factory

  /// #1408: the closure bodies live in `PipelineStateChangeHandlerFactory`; this
  /// hands it the coordinator-owned seams they reach back into. #1567: the factory
  /// now forwards typed `RecordingWarningReason` facts and `DictationNarrator`
  /// owns every user-facing sentence. Extracted rather than grown in place: the
  /// coordinator's job is to SEQUENCE a dictation, and the bodies of every
  /// per-state reaction are not that.
  private func makeStateChangeHandler(backend: ASRBackendType) -> PipelineStateChangeHandler {
    let driver = drivers.driver(for: backend)
    return PipelineStateChangeHandlerFactory.make(
      backendLabel: backend.rawValue,
      deps: .init(
        showOverlay: { [weak self] intent in self?.showOverlayIntent(intent) },
        cancelPendingWarning: { [weak self] in self?.postCompletionWarningTask?.cancel() },
        schedulePostCompletionWarning: { [weak self] reason in
          self?.schedulePostCompletionWarning(reason: reason)
        },
        refreshTranscript: { [weak self] t, publication in
          self?.transcriptCoordinator.enqueueFinishedTakeRefresh(publication, with: t)
        },
        onDurableSave: { [weak self] sid in self?.onDurableSave(sid) },
        inputMode: { [weak self] in self?.settings.recordingMode.rawValue },
        driver: driver,
        // #2087: straight to the director, because the payload carries AX
        // handles the `Sendable` overlay intent cannot. The Paste handler arrives
        // WITH the presentation, so a pill is never up with nothing behind it.
        presentEscapeRecoveryPill: { [weak self] payload in
          guard let self else { return }
          // **The typed request is the only presentation path since C4a.** The
          // wrapper that used to sit here — take the payload, dismiss, forward —
          // is now the director's own binding, so there is exactly one place the
          // order can be got wrong. The paste callback is the SAME production
          // composition, so the cascade and its `.pill` telemetry source are
          // unchanged.
          _ = self.recordingOverlay.present(
            .escapeRecovery(
              payload: payload,
              onPaste: EscapeRecoveryWiring.pasteAction(
                coordinator: self.transcriptCoordinator,
                overlay: self.recordingOverlay,
                settingsAtPress: { [weak self] in
                  guard let self else {
                    return HeldDeliverySettings(
                      smartInsertion: false, autoPasteToActiveApp: false,
                      restoreClipboardAfterPaste: false,
                      keepDictationsOutOfClipboardHistory: false)
                  }
                  return self.undoDeliverySettings()
                },
                revealPatience: self.revealPatience,
                report: EscapeRecoveryWiring.restoreReporter(source: .pill))))
        },
        // The SAME refresh an ordinary completion uses. A held row differs by carrying an
        // expiry stamp, not by needing a second path, and History's read-time filter is what
        // decides whether it is shown. A coordinator already gone answers not-live: no offer.
        refreshPendingTranscript: { [weak self] transcript, publication, onLive in
          guard let self else { return }
          let generation = self.escapeOfferGeneration
          // The offer runs inside the History command, and only while no newer take started,
          // the same backend still owns the last capture, and nothing is capturing now.
          self.transcriptCoordinator.enqueueFinishedTakeRefresh(publication, with: transcript) {
            [weak self] in
            guard let self, self.escapeOfferGeneration == generation,
              self.lastCapturingBackend == backend, self.activeCaptureBackend() == nil
            else { return }
            onLive?()
          }
        },
        // `lastTakeID` is the driver's CONCLUDED key — what a failed recovery
        // still has when there is no row to read one from.
        reportEscapeRecoveryCompleted: { outcome, transcript in
          EscapeRecoveryCompletionReport.report(
            outcome: outcome, transcript: transcript, fallbackTakeID: driver.lastTakeID,
            // #3546 §3.7 T1: keyed by the take this report names; absent when the
            // driver's frozen pair belongs to another take.
            modelForTake: { takeID in
              // The row's own recorded take first; a row-less terminal falls back to the
              // driver's frozen pair, which answers only for that same take id.
              if let row = transcript,
                let concluded = driver.concludedTake(forTranscriptID: row.id),
                concluded.takeID == takeID
              {
                return concluded.model
              }
              return driver.concludedModelAttribution(forTakeID: takeID)
            })
        },
        presentRemoteDesktopDiscovery: { [weak self] appName in
          self?.offerRemoteDesktopDiscovery?(appName) ?? false
        },
        onDictationCompleted: { [weak self] t in self?.onDictationCompleted?(t) }))
  }
}
