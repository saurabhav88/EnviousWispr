import AppKit
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprServices
import EnviousWisprStorage
import Foundation

// Issue #574: `EnviousWisprAudio` and `EnviousWisprASR` are needed in release
// builds because `AudioSystemEventReporter` (production telemetry) references
// `AudioCaptureInterface` and `ASRManagerInterface` from those modules.
// PR-C.3 of #763: `EnviousWisprPipeline` is now an unconditional import — the
// `KernelDictationDriver` homes are stored properties (still read only by
// `DebugFaultEndpoint` in debug builds). PR-5 Rung 5 (#827) flipped the
// WhisperKit home from the legacy `WhisperKitPipeline` to a second
// `KernelDictationDriver`.

/// PR-B.4 of #763: App-owned home for the process-lifecycle sequence.
///
/// Coordinates the launch / foreground-activation / termination side effects
/// that were previously inlined in `AppDelegate`'s `NSApplicationDelegate`
/// callbacks. `EnviousWisprApp` owns this as `@State`; `AppDelegate` holds a
/// weak ref and forwards its three lifecycle callbacks here. The three `run*`
/// methods are verbatim relocations of the corresponding `AppDelegate`
/// callback bodies — same launch order, same telemetry, same teardown.
@MainActor
final class AppLifecycleCoordinator {
  // Owned process-lifetime objects: constructed in `runDidFinishLaunching`,
  // torn down in `runWillTerminate`.
  private var audioEnvironmentSnapshotter: AudioEnvironmentSnapshotter?
  private var audioSystemEventReporter: AudioSystemEventReporter?
  private var systemPowerAudioObservers: SystemPowerAudioObservers?
  private var accessibilityWarmupObserver: AccessibilityWarmupObserver?
  // #3062: one local scroll-wheel monitor for the whole process, built by the
  // bootstrapper with the live desktop seam; started here, stopped in
  // `runWillTerminate`. Every wheel decision lives on the smoother.
  private let wheelScrollSmoother: WheelScrollSmoother
  // #4101: the app the user came from, which History Paste pastes into. Started here, stopped in
  // `runWillTerminate`, unconditionally: not behind the warmup observer's UAT switch.
  private let previousApplicationTracker: PreviousApplicationTracker

  #if DEBUG
    /// V2 fault-injection control surface (issue #291). Started only when
    /// `EW_FAULT_INJECTION=1` is set in the launching environment. Stopped in
    /// `runWillTerminate`. Compiled out of release entirely.
    private var debugFaultEndpoint: DebugFaultEndpoint?
    var qualificationChildTrap:
      (@MainActor () async -> LocalPolishProcessManager.QualificationChildSignal?)?
  #endif

  // Injected dependencies — delegated to, never owned.
  // PR-C.3 of #763: the single `appState` reference is replaced by the 10
  // specific homes the launch/become-active/terminate bodies actually read.
  private let settings: SettingsManager
  private let permissions: PermissionsService
  private let keychainManager: KeychainManager
  /// #4353 D6: the cloud model list in use now; each warm-up reads it once.
  private let cloudModelList: @MainActor () -> CloudModelList?
  /// #4578 §3.9: `app.launched` `speech_models_installed`, nil when unknown (omitted).
  private let speechModelsInstalled: @MainActor () -> String?
  /// #2997: the launch `settings.snapshot` emitter, built by the bootstrapper, which holds
  /// every coordinator the snapshot reads. Replaces the `customWordsCoordinator` this type
  /// stored only to build the same emitter here.
  private let standingSnapshotBuilder: StandingSnapshotBuilder
  private let contactsImportCoordinator: ContactsImportCoordinator
  private let aiAvailability: AIAvailabilityCoordinator
  private let audioCapture: any AudioCaptureInterface
  private let asrManager: any ASRManagerInterface
  private let kernelDriver: KernelDictationDriver
  private let whisperKernelDriver: KernelDictationDriver
  private let setup: SetupCoordinator
  private let dictationRuntime: DictationRuntime
  private let dictationLifecycleCoordinator: DictationLifecycleCoordinator
  private let liveRecordingState: LiveRecordingState
  private let menuBarController: MenuBarController
  private let appWindowCoordinator: AppWindowCoordinator
  private let hotkeyService: HotkeyService
  // #1451: App Translocation recovery limb. This instance reports the launch state once on
  // launch (the child's ack, stale-decline clearing) and never blocks anything below it; the
  // offer itself runs earlier, in the pre-flight (#3252).
  private let applicationRelocationCoordinator: ApplicationRelocationCoordinator
  // #1480: forwards launch / device-change / pipeline-state facts to the
  // Bluetooth awareness card's single decision owner. The coordinator carries no
  // Bluetooth predicate, overlay branching, or once-per-launch state — it only
  // hands the presenter a `Trigger` fact.
  private let bluetoothAwarenessPresenter: BluetoothAwarenessPresenter
  /// #1707 Phase 2: DEBUG fault-injection oracle (§11.1/§3.2a-i), forwarded
  /// into `DebugFaultEndpoint`'s construction below: one genuinely new
  /// capability adding exactly one dependency.
  private let batchDecodeFaultController: BatchDecodeFaultController?
  /// #3735: DEBUG `whisper_memory_pressure` command target, forwarded into
  /// `DebugFaultEndpoint`; nil in Release.
  private let whisperMemoryPressure: (@MainActor () async -> Bool)?
  /// #2787: the persisted stage checkpoint. Read once at launch for the
  /// previous process's interrupted take, and mirrored into every telemetry
  /// flush as `last_stage` / `stage_age_ms`.
  private let transcriptionCheckpointStore: TranscriptionCheckpointStore

  /// #996: what each real transition into `.recording` tells the learn-from-edits
  /// watcher (a new dictation cancels a live edit watch, plan §3.1 step 4). One
  /// closure, stored because the pipeline-state closure is installed in
  /// `applicationDidFinishLaunching`, after `init` has returned; one narrow
  /// callback rather than a second pipeline observer.
  private let onRecordingStarted: @MainActor () -> Void
  /// #4021: asks the device list for a fresh snapshot (read off the main actor). An OS audio
  /// event requests one; the Bluetooth card is re-judged after that snapshot is applied, never
  /// on facts that may be stale.
  private let requestDeviceRefresh: @MainActor () -> Void
  /// #4934: refreshes ONLY output-device telemetry on its dedicated lane without marking cached
  /// input-microphone facts stale or occupying the input `CoreAudioQueryLane`.
  private let requestOutputDeviceRefresh: @MainActor () -> Void
  /// #4934: reconciles cached device snapshot after system wake (`audioDeviceList`).
  private let onSystemDidWake: @MainActor () -> Void
  /// #4934: fans `kAudioHardwarePropertyServiceRestarted` out to device list, capture manager,
  /// and meeting coordinator.
  private let onAudioServiceRestarted: @MainActor () -> Void
  /// #4721: told of every activation; the launch key check owns whether it retries.
  private let onBecameActive: @MainActor () -> Void
  /// #4021: DEBUG `force_core_audio_stall` target, forwarded into `DebugFaultEndpoint`; nil in
  /// Release.
  private let coreAudioStall: ((Duration) -> Void)?
  /// #4601: DEBUG `force_core_audio_stall(N,unit:...)` target, forwarded the same way; nil in
  /// Release.
  private let audioUnitStall: ((AudioUnitLane.Operation, Duration) -> Void)?

  init(
    wheelScrollSmoother: WheelScrollSmoother,
    previousApplicationTracker: PreviousApplicationTracker,
    settings: SettingsManager,
    permissions: PermissionsService,
    keychainManager: KeychainManager,
    cloudModelList: @escaping @MainActor () -> CloudModelList?,
    speechModelsInstalled: @escaping @MainActor () -> String?,
    standingSnapshotBuilder: StandingSnapshotBuilder,
    contactsImportCoordinator: ContactsImportCoordinator,
    aiAvailability: AIAvailabilityCoordinator,
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface,
    kernelDriver: KernelDictationDriver,
    whisperKernelDriver: KernelDictationDriver,
    setup: SetupCoordinator,
    dictationRuntime: DictationRuntime,
    dictationLifecycleCoordinator: DictationLifecycleCoordinator,
    liveRecordingState: LiveRecordingState,
    menuBarController: MenuBarController,
    appWindowCoordinator: AppWindowCoordinator,
    hotkeyService: HotkeyService,
    applicationRelocationCoordinator: ApplicationRelocationCoordinator,
    bluetoothAwarenessPresenter: BluetoothAwarenessPresenter,
    transcriptionCheckpointStore: TranscriptionCheckpointStore,
    batchDecodeFaultController: BatchDecodeFaultController? = nil,
    whisperMemoryPressure: (@MainActor () async -> Bool)? = nil,
    requestDeviceRefresh: @escaping @MainActor () -> Void,
    requestOutputDeviceRefresh: @escaping @MainActor () -> Void = {},
    onSystemDidWake: @escaping @MainActor () -> Void,
    onAudioServiceRestarted: @escaping @MainActor () -> Void,
    onBecameActive: @escaping @MainActor () -> Void,
    coreAudioStall: ((Duration) -> Void)? = nil,
    audioUnitStall: ((AudioUnitLane.Operation, Duration) -> Void)? = nil,
    // Required and non-defaulted (review r1): a composition that forgets it
    // must fail to compile, not silently drop the watcher's cancellation.
    onRecordingStarted: @escaping @MainActor () -> Void
  ) {
    self.onRecordingStarted = onRecordingStarted
    self.requestDeviceRefresh = requestDeviceRefresh
    self.requestOutputDeviceRefresh = requestOutputDeviceRefresh
    self.onSystemDidWake = onSystemDidWake
    self.onAudioServiceRestarted = onAudioServiceRestarted
    self.onBecameActive = onBecameActive
    self.coreAudioStall = coreAudioStall
    self.audioUnitStall = audioUnitStall
    self.wheelScrollSmoother = wheelScrollSmoother
    self.previousApplicationTracker = previousApplicationTracker
    self.settings = settings
    self.permissions = permissions
    self.keychainManager = keychainManager
    self.cloudModelList = cloudModelList
    self.speechModelsInstalled = speechModelsInstalled
    self.standingSnapshotBuilder = standingSnapshotBuilder
    self.contactsImportCoordinator = contactsImportCoordinator
    self.aiAvailability = aiAvailability
    self.audioCapture = audioCapture
    self.asrManager = asrManager
    self.kernelDriver = kernelDriver
    self.whisperKernelDriver = whisperKernelDriver
    self.setup = setup
    self.dictationRuntime = dictationRuntime
    self.dictationLifecycleCoordinator = dictationLifecycleCoordinator
    self.liveRecordingState = liveRecordingState
    self.menuBarController = menuBarController
    self.appWindowCoordinator = appWindowCoordinator
    self.hotkeyService = hotkeyService
    self.applicationRelocationCoordinator = applicationRelocationCoordinator
    self.bluetoothAwarenessPresenter = bluetoothAwarenessPresenter
    self.batchDecodeFaultController = batchDecodeFaultController
    self.whisperMemoryPressure = whisperMemoryPressure
    self.transcriptionCheckpointStore = transcriptionCheckpointStore

  }

  func runDidFinishLaunching() {
    // #2480: no Dock-policy write here. Launch used to force `.accessory` once
    // onboarding was done, which left the launch window behind other apps with no
    // app menu or Cmd-Tab entry. `AppWindowCoordinator` owns the policy now
    // (`beginLaunch`, then `openFirstSurfaceAtLaunch`, whose window activates the app; #4842).

    // #1451: App Translocation recovery. Runs on EVERY launch (NOT gated by
    // onboarding — the 14 stuck users already finished onboarding), is synchronous and
    // cheap, and is a limb: it never blocks the launch sequence below. #3252: the OFFER
    // itself no longer runs here. A bad-location launch is offered before this
    // bootstrapper is built (`LaunchSequencer` / `LaunchOfferDriver`), so what remains
    // is the relaunched child's health ack and clearing a stale decline.
    applicationRelocationCoordinator.reportLaunchState()

    // #879: the launch-preload telemetry callback wiring was removed. The
    // launch warm-up now routes through `KernelDictationDriver.ensureEngineWarm
    // (reason: .launch)`, which emits `launch.model_preload_completed` directly
    // (it depends on `EnviousWisprServices`, so no cross-module callback hop is
    // needed the way the ASR-layer reporter required).

    // PR-B.2 of #763: the window-close observer lives on AppWindowCoordinator.
    appWindowCoordinator.installOnLaunch()

    // PR-B.3 of #763: the menu bar surface lives on `MenuBarController`.
    menuBarController.installStatusItem()

    // #1386 PR-2: the app is now on screen, so the multilingual migration may
    // look in ~/Documents — the one phase that can raise a Files-and-Folders
    // prompt, which must never appear before there is an app behind it. Owned by
    // `SetupCoordinator` (it already owns this engine's setup lifecycle), so no
    // new dependency lands on this coordinator. A limb: never blocks launch, and
    // a denied prompt leaves the user's copy untouched.
    setup.startWhisperMigrationThenDetect()

    // Update menu bar icon whenever pipeline state changes. The closure is
    // composite — it also triggers the audio-environment snapshotter on
    // `.recording`. PR-B.4 of #763: both the snapshotter and this closure now
    // live in `AppLifecycleCoordinator`, so the closure is one coherent unit.
    dictationLifecycleCoordinator.onPipelineStateChange = { [weak self] state in
      guard let self else { return }
      self.menuBarController.updateIcon()
      // Issue #739: do NOT forward pipeline state to the update widget. The
      // widget is bundle-version-driven only — visible whenever an update is
      // pending, matching Claude Desktop / Slack / Cursor conventions.
      if state == .recording {
        self.audioEnvironmentSnapshotter?.recordingStarted()
        // #996: a new dictation cancels a live edit watch (plan §3.1 step 4).
        self.onRecordingStarted()
      }
      // #1480: any pipeline-state change re-evaluates the Bluetooth card — a
      // record start supersedes + dismisses it (records `record_started`); a
      // return to idle lets a not-yet-shown card surface (scenario 4). Deferred to
      // the next run-loop cycle because this callback fires at the TOP of the
      // pipeline handler, BEFORE the terminal overlay intent clears the recording
      // pill (cloud review P2); reconcile must observe the settled `.hidden` slot,
      // else the "Bluetooth connected mid-recording, show when idle returns" case
      // is suppressed. Mirrors how the language chip surfaces after the overlay
      // handler (`DictationLifecycleCoordinator.dispatchChipLifecycle`). Card
      // teardown stays synchronous (single-slot dedup); only this bookkeeping/
      // show re-check is deferred, so the §3D supersession contract holds.
      DispatchQueue.main.async { [weak self] in
        self?.bluetoothAwarenessPresenter.reconcile(trigger: .pipelineStateChanged)
      }
    }

    // Start hotkeys now that the event loop is running.
    // Carbon RegisterEventHotKey requires an active run loop for event delivery.
    dictationRuntime.startHotkeyServiceIfEnabled()

    // Telemetry Bible Phase 1 (#1170): supply `active_recording` / `app_phase`
    // to every telemetry flush (Sparkle pre-relaunch + normal-quit terminate)
    // without coupling the sink to pipeline types. Wired here at launch, before
    // any flush path can fire, so the provider is never nil in production.
    TelemetryService.shared.flushContextProvider = { [weak self] in
      let phase = self?.liveRecordingState.pipelineState ?? .idle
      // #2787: the stage the take in flight last reached, if any, so a graceful
      // quit during `transcribing` names the step and not just the phase.
      let checkpoint = self?.transcriptionCheckpointStore.current
      return TelemetryService.FlushContext(
        activeRecording: phase.isActive, appPhase: phase.telemetryLabel,
        lastStage: checkpoint?.stage.rawValue,
        stageAgeMs: checkpoint.map {
          max(0, Int(Date().timeIntervalSince($0.stageEnteredAt) * 1000))
        })
    }

    // #2787: report the take the PREVIOUS process died in the middle of, once.
    // Before the recovery scan can replay its audio, so the two signals — "it
    // stuck at stage X" and "its audio replayed fine" — arrive in that order.
    TranscriptionInterruptionReporter.reportOrphanIfAny(from: transcriptionCheckpointStore)

    // Run Apple Intelligence diagnostics via coordinator.
    // Handles: Sentry context, PostHog event, persistence, first-launch re-check.
    let isFreshInstall = settings.onboardingState != .completed
    if isFreshInstall {
      aiAvailability.firstLaunchCheck()
    } else {
      Task { await aiAvailability.checkAvailability(trigger: "app_launch") }
    }

    // Fire structured app.launched event (issue #1073). Compute the AI snapshot
    // OFF the launch main thread: the eligibility read (SystemLanguageModel
    // .availability) is synchronous but its cold-boot cost on the main thread is
    // not provable-safe (council + grounded review), so it must never sit on the
    // heart-adjacent launch path. Hop back to the @MainActor TelemetryService to
    // emit (no second telemetry path). The event emits within ms of launch (far
    // faster than awaiting the up-to-10s deep checkAvailability above), though as
    // a detached emit it is best-effort and may be missed on an immediate quit.
    // Task.detached (not Task {}): a plain Task inherits this MainActor context
    // and would run the read on main; withTaskGroup/@concurrent do not fit a
    // one-off fire-and-forget that must leave the actor.
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    let osVer = ProcessInfo.processInfo.operatingSystemVersion
    let osVersion = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
    // #4578 §3.9: the row also says which speech models are installed when the speech
    // library's first reads have already settled; omitted, never guessed, when they have not.
    let speechModelsInstalled = speechModelsInstalled
    Task.detached(priority: .utility) {
      let snap = AppleIntelligenceDiagnosticsService.launchSnapshot()
      let installed = await MainActor.run { speechModelsInstalled() }
      await TelemetryService.shared.appLaunched(
        version: version, build: build, osVersion: osVersion,
        hardware: snap.hardwareClass, deviceModel: snap.deviceModel,
        isFreshInstall: isFreshInstall,
        aiCapable: snap.isCapable, aiEnabled: snap.isEnabled,
        speechModelsInstalled: installed)
    }

    // Check Accessibility permission on launch (query only — never auto-prompt).
    permissions.refreshOnLaunch()
    menuBarController.updateIcon()  // Reflect accessibility warning state in icon.

    // Begin smart polling if Accessibility is not yet granted.
    permissions.startMonitoring()

    if settings.onboardingState == .completed {
      // Telemetry Bible Phase 0 (#1169) seam, extended by Phase 3 (#1172) with
      // microphone / Accessibility posture. Emitted AFTER refreshOnLaunch() so
      // the posture fields reflect the settled launch state — in particular
      // accessibility_warning_dismissed, which refreshOnLaunch() resets to false
      // when Accessibility is denied (Codex code-diff review caught the stale
      // pre-refresh read). The seven pre-existing settings fields are unaffected
      // by ordering.
      standingSnapshotBuilder.emit()

      // #1480: first launch-time evaluation of the Bluetooth card, after
      // refreshOnLaunch() settled the launch state. Runs only for completed
      // onboarding (onboarding owns the window otherwise); the presenter's own
      // guards re-check Bluetooth / idle / tips-enabled. A headset that connects
      // later is covered by the device-change ingress.
      bluetoothAwarenessPresenter.reconcile(trigger: .launch)
    }

    // Pre-warm LLM backend with a real inference request.
    LLMNetworkSession.shared.preWarmModel(
      provider: settings.llmProvider,
      model: settings.llmModel,
      keychainManager: keychainManager,
      cloudModelList: cloudModelList()
    )

    // #636: opt-in launch re-scan of Contacts. Add-only, off the launch path —
    // an unawaited background Task so a slow Contacts read never blocks launch.
    // Limb: the coordinator itself no-ops unless access is granted.
    if settings.contactsSyncOnLaunchEnabled {
      Task { await contactsImportCoordinator.syncNewContacts() }
    }

    // Onboarding auto-open is the bootstrapper's `openFirstSurfaceAtLaunch` call, right after
    // this method returns (#4842). No deferred dispatch required here.

    #if DEBUG
      // V2 fault-injection (issue #291). Only when explicitly opted in via env var.
      if DebugFaultEndpoint.isRequested {
        let endpoint = DebugFaultEndpoint(
          audioCapture: audioCapture as? AudioCaptureManager,
          kernelDriver: kernelDriver,
          whisperKernelDriver: whisperKernelDriver,
          activeBackend: { [weak self] in
            self?.settings.selectedBackend ?? .parakeet
          },
          batchDecodeFaultController: batchDecodeFaultController,
          whisperMemoryPressure: whisperMemoryPressure,
          qualificationChildTrap: qualificationChildTrap,
          coreAudioStall: coreAudioStall,
          audioUnitStall: audioUnitStall
        )
        endpoint.start()
        debugFaultEndpoint = endpoint
      }
    #endif

    audioEnvironmentSnapshotter = AudioEnvironmentSnapshotter(
      routeProvider: { [weak self] in
        self?.audioCapture.currentAudioRoute
      }
    )
    SentryBreadcrumb.audioEnvironmentProvider = { [weak self] in
      self?.audioEnvironmentSnapshotter?.latestForError()
    }

    // Production telemetry: OS-level audio events (issue #574). Always on in
    // release; ships to all users so we get cross-user data on what real
    // devices/routes/connections users actually hit.
    audioSystemEventReporter = AudioSystemEventReporter(
      audioCapture: audioCapture,
      asrManager: asrManager,
      pipelineStateProvider: { [weak self] in
        // PR7 of #763: pipeline phase resolves through LiveRecordingState.
        self?.liveRecordingState.pipelineState ?? .idle
      },
      onAudioDeviceEvent: { [weak self] in
        self?.audioEnvironmentSnapshotter?.audioDeviceEventOccurred()
        // #1480/#4021: input device connect/disconnect/default-change refreshes the device
        // snapshot; the Bluetooth card is reconciled when that snapshot is applied.
        self?.requestDeviceRefresh()
      },
      onAudioOutputDeviceEvent: { [weak self] in
        self?.audioEnvironmentSnapshotter?.audioDeviceEventOccurred()
        // #4934: default-output changes refresh ONLY output telemetry on its dedicated lane so
        // speaker switches never mark valid input-mic facts stale or occupy the input query lane.
        self?.requestOutputDeviceRefresh()
      },
      onAudioServiceRestarted: { [weak self] in
        self?.audioEnvironmentSnapshotter?.audioDeviceEventOccurred()
        self?.onAudioServiceRestarted()
      }
    )

    // #4934: retire idle warm AUHAL units and latch lifecycle invalidation on system sleep,
    // display sleep, and screen lock (never interrupting live capture for sleep/lock alone), and
    // reconcile cached device facts + audio lifecycle generation on wake.
    let powerObservers = SystemPowerAudioObservers(
      onSleepOrLock: { [weak self] in
        self?.audioCapture.tearDownWarmEngineForSystemSleep()
      },
      onWake: { [weak self] in
        self?.onSystemDidWake()
        self?.audioSystemEventReporter?.reconcileAfterSystemWake()
        self?.audioCapture.reconcileAfterSystemWake()
      }
    )
    powerObservers.start()
    systemPowerAudioObservers = powerObservers

    // #1986: nudge a newly-frontmost app's own on-demand accessibility
    // activation to start as early as possible, so slow-to-warm apps
    // (Chrome/Chromium) get the whole time the user spends in that app to
    // wake up, instead of only the retry #1980 fires at commit time. #3802:
    // the wake is an `AXRole` read on the app element; a focus read alone
    // leaves current Chrome asleep (see AccessibilityWarmupObserver).
    if !Self.accessibilityWarmupSuppressedForUAT() {
      let warmupObserver = AccessibilityWarmupObserver()
      warmupObserver.start()
      accessibilityWarmupObserver = warmupObserver
    }

    // #3062: a clicking mouse wheel moved the page 7 points per notch in one
    // frame (reporter's video, discussion #3059); Chrome moves about 100 with a
    // glide. The smoother rewrites only non-precise wheel events.
    wheelScrollSmoother.start()

    // #4101: outside the warmup suppression above, in every build.
    previousApplicationTracker.start()
  }

  /// #3802 (Live UAT only): the sleeping-Chrome phases in
  /// `Tests/RuntimeUAT/paste_landing_uat.py` need a Chrome nothing has woken,
  /// which the warmup observer now prevents. With `EW_UAT_SKIP_AX_WARMUP=1` in
  /// the launch environment the observer never starts. DEBUG-only, logged when
  /// used; Release compiles none of it and always starts the observer.
  private static func accessibilityWarmupSuppressedForUAT() -> Bool {
    #if DEBUG
      if ProcessInfo.processInfo.environment["EW_UAT_SKIP_AX_WARMUP"] == "1" {
        Task {
          await AppLogger.shared.log(
            "AXWarmup disabled by EW_UAT_SKIP_AX_WARMUP", level: .info,
            category: "AccessibilityWarmup")
        }
        return true
      }
    #endif
    return false
  }

  func runDidBecomeActive() {
    audioEnvironmentSnapshotter?.applicationBecameActive()

    // Re-warm LLM backend when app comes to foreground.
    LLMNetworkSession.shared.preWarmModel(
      provider: settings.llmProvider,
      model: settings.llmModel,
      keychainManager: keychainManager,
      cloudModelList: cloudModelList()
    )

    // #2549: a permission revoked in System Settings while the app was
    // backgrounded is otherwise invisible until the next poll tick.
    // `accessibilityGranted` is a CACHED property (unlike mic, which reads
    // live), so it must be refreshed before the restart decision reads it.
    permissions.refreshAccessibilityStatus()
    permissions.refreshCalendarStatus()
    permissions.restartMonitoringIfNeeded()
    menuBarController.updateIcon()

    setup.applicationDidBecomeActive()
    // #3897: a stored "turned off" / "not ready" report is re-checked when the live answer
    // changed while the app was away (the user fixed it in System Settings). Every activation
    // is forwarded; the coordinator owns eligibility and the retry budget.
    aiAvailability.applicationDidBecomeActive()
    onBecameActive()
  }

  func runWillTerminate() {
    // Telemetry Bible Phase 1 (#1170): best-effort at-quit delivery attempt +
    // a clean-quit marker (carries active_recording / app_phase). Runs FIRST so
    // the context reflects the real in-flight phase (teardown below resets
    // pipeline state). Captures run on the PostHog lane, not here (#4930), so
    // the drain then waits, at most 2 s, for earlier capture attempts, this
    // marker and the flush request to finish on the lane. Termination is
    // committed here and cannot be refused, so it is where the quit waits: up
    // to 2 s for telemetry, then up to 1 s for the checkpoint queue below (3 s
    // at most). SDK filtering, storage failures and asynchronous delivery
    // still apply.
    // Crash-time flush is intentionally absent — native crash handlers can't
    // safely do async network; events the SDK already wrote to its disk queue
    // survive a crash, while captures still waiting on the lane do not.
    TelemetryService.shared.flushTelemetry(reason: .appTerminate)
    TelemetryService.shared.drainForTermination()
    // #4930: checkpoint file work runs on its own queue; let a pending clear land so a take
    // that finished before this quit is not reported as interrupted next launch.
    transcriptionCheckpointStore.drainForTermination()

    // PR-B.2 of #763: both window-close observers are torn down by the
    // coordinator now.
    appWindowCoordinator.tearDown()
    setup.cleanup()
    // PR10 of #763 — shared HotkeyService is owned by EnviousWisprApp as
    // `@State`; this coordinator holds an injected ref.
    hotkeyService.stop()
    LLMNetworkSession.shared.invalidate()

    #if DEBUG
      debugFaultEndpoint?.stop()
      debugFaultEndpoint = nil
    #endif

    // Issue #574, #4934: tear down audio-event and power/lock/wake observers cleanly.
    systemPowerAudioObservers?.stop()
    systemPowerAudioObservers = nil
    audioSystemEventReporter?.stop()
    audioSystemEventReporter = nil
    SentryBreadcrumb.audioEnvironmentProvider = nil
    audioEnvironmentSnapshotter = nil

    accessibilityWarmupObserver?.stop()
    accessibilityWarmupObserver = nil

    previousApplicationTracker.stop()

    wheelScrollSmoother.stop()
  }
}

/// #4934: Registers and removes all four system sleep, display-sleep, screen-lock, and wake
/// observers owned by `AppLifecycleCoordinator`.
@MainActor
final class SystemPowerAudioObservers {
  static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")

  private let workspaceCenter: NotificationCenter
  private let distributedCenter: NotificationCenter
  private let onSleepOrLock: @MainActor () -> Void
  private let onWake: @MainActor () -> Void

  private var willSleepObserver: (any NSObjectProtocol)?
  private var screensDidSleepObserver: (any NSObjectProtocol)?
  private var screenLockedObserver: (any NSObjectProtocol)?
  private var didWakeObserver: (any NSObjectProtocol)?

  init(
    workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
    distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
    onSleepOrLock: @escaping @MainActor () -> Void,
    onWake: @escaping @MainActor () -> Void
  ) {
    self.workspaceCenter = workspaceCenter
    self.distributedCenter = distributedCenter
    self.onSleepOrLock = onSleepOrLock
    self.onWake = onWake
  }

  func start() {
    guard willSleepObserver == nil else { return }
    willSleepObserver = workspaceCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.onSleepOrLock() }
    }
    screensDidSleepObserver = workspaceCenter.addObserver(
      forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.onSleepOrLock() }
    }
    screenLockedObserver = distributedCenter.addObserver(
      forName: Self.screenIsLockedNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.onSleepOrLock() }
    }
    didWakeObserver = workspaceCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.onWake() }
    }
  }

  func stop() {
    if let willSleepObserver {
      workspaceCenter.removeObserver(willSleepObserver)
    }
    willSleepObserver = nil
    if let screensDidSleepObserver {
      workspaceCenter.removeObserver(screensDidSleepObserver)
    }
    screensDidSleepObserver = nil
    if let screenLockedObserver {
      distributedCenter.removeObserver(screenLockedObserver)
    }
    screenLockedObserver = nil
    if let didWakeObserver {
      workspaceCenter.removeObserver(didWakeObserver)
    }
    didWakeObserver = nil
  }
}
