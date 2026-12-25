import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprEG1Engine
import EnviousWisprLLM
import EnviousWisprLivePreview
import EnviousWisprLlamaEngine
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
import EnviousWisprNoteApps
import EnviousWisprPipeline
import EnviousWisprServices
import EnviousWisprStorage
import SwiftUI
import os

/// #919: the single production composition root, relocated out of the `@main`
/// `EnviousWisprApp` struct into `EnviousWisprAppKit` so the unit-test target
/// can link this code WITHOUT launching the app. The thin `EnviousWisprApp`
/// shell (still `@main`, still owning the `@NSApplicationDelegateAdaptor` and
/// app identity) constructs ONE of these in `App.init()`, attaches it to the
/// shell `AppDelegate`. The main window is an AppKit window `AppWindowCoordinator` owns
/// (#4842), so the shell declares no main scene.
/// App-owned homes stay `internal` to this module (no public leak); only the
/// bootstrapper type + its init + the lifecycle methods + the transcript view factory +
/// `showMainWindow()` cross to the shell.
@MainActor
package final class WisprBootstrapper {
  // App-owned homes (epic #763 composition root). Held as `let` on this
  // bootstrapper (which the shell keeps alive via a single `@State`); injected
  // into views via `.environment(...)` inside the view factories below.
  let navigationCoordinator: NavigationCoordinator
  let diagnosticsCoordinator: DiagnosticsCoordinator
  /// Owns the crash-recovery limb: arms each recording's encrypted spool,
  /// deletes it on durable save, and on launch scans for orphan spools and
  /// replays them (#1063 PR2 — replaces PR1's launch purge).
  let recoveryCoordinator: RecoveryCoordinator
  let languageSuggestionPresenter: LanguageSuggestionPresenter
  let updateCoordinatorHolder: UpdateCoordinatorHolder
  /// #3545: injected into the main window for the Settings search arrival's key watcher.
  let settingsKeyMonitor: any SettingsKeyMonitoring
  /// #4611: History's click watcher, so clicking away from a rename field saves it.
  let historyClickMonitor: any HistoryClickMonitoring
  /// #5652: for the Apple Notes setup window, where macOS may ask for the permission.
  let appleNotesSetupEvents: any AppleNotesEvents
  /// #5652: the Notion sign-in and what the Note Apps tab asks Notion.
  let notionAccess: NotionAccess
  /// #4528 D5: the Setup shortcut screen's window-scoped rehearsal listener.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the Setup shortcut listener alive
  let setupShortcutMonitor: any SetupShortcutMonitoring
  /// #3147 PR4A: the meeting page's macOS 14 scroll watcher (`HistoryScrollMonitoring`).
  let historyScrollMonitor: any HistoryScrollMonitoring
  let sparkleUpdateController: SparkleUpdateController
  let updateTriggerCoordinator: UpdateTriggerCoordinator
  let transcriptCoordinator: TranscriptCoordinator
  /// #3972 — EnviousMeet's one owner of meetings: recording, the processing queue, recovery,
  /// deletion and quit.
  let meetingCoordinator: MeetingCoordinator
  /// #5652: which notes apps are on. `meetingCoordinator.noteSender` sends the notes.
  let noteAppsModel: NoteAppsModel
  /// #3972 C5: the one route to a meeting Start, shared by the EnviousMeet page and the menu bar.
  let meetingStartFlow: MeetingStartFlow
  /// #4017: EnviousMeet's setup visit, kept for the app run so leaving the page keeps the place.
  let meetingOnboardingModel: MeetingOnboardingModel
  /// #4105: the Live words row's state and downloads, kept for the app run so closing Settings
  /// never drops a transfer's owner. Shares the choice owner meeting Start uses.
  let meetingLiveWordsRow: MeetingLiveWordsRowModel
  /// #4355 PR C: the Speaker labels card (EnviousMeet > Models).
  let meetingSpeakerLabels: MeetingSpeakerLabelsModel
  /// #4325: starts a Universal download that waited for the meeting to end.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the observer alive
  private let meetingIdleObserver: MeetingIdleObserver
  /// #3973 C3: EnviousMeet > Models' Transcript engine row.
  let meetingTranscriptEngineRow: MeetingTranscriptEngineRowModel
  /// #4012: notices calls and asks to record them.
  let callDetection: CallDetectionCoordinator
  let meetingMemoryPressure: MeetingMemoryPressure
  /// #3147: recording storage use, and the keep periods and storage warning that act on it.
  let recordingUsage: RecordingUsage?
  let recordingRetention: RecordingRetention?
  /// #2648 — Transcribe a File's state machine, held here so the run survives
  /// the page being closed.
  let fileImportCoordinator: FileImportCoordinator
  /// #5613: tells the person that a file ended while they were somewhere else.
  let fileImportFinishedCard: FileImportFinishedCard
  let historyRepolish: HistoryRepolishRunner
  /// #3147 PR3: the original files of imported transcripts (lookup, relink, playback reader).
  let importedSources: ImportedSources
  /// #3147 PR3: the installed models Transcribe again with offers.
  let importedModelCatalog: ImportedModelCatalog
  /// #3147 PR3: Transcribe again with, one job state shared by every window.
  let transcriptRetranscription: TranscriptRetranscription
  #if DEBUG
    /// #2885 — the DEBUG-only door through which Live UAT hands a file to
    /// `fileImportCoordinator` without the screen. Installed after launch, removed at quit.
    let debugImportDoor: DebugImportDoor
    /// #3765 — the DEBUG-only Unix-socket door through which scripts read and change app
    /// state through the owners below. Installed after launch, closed first at quit.
    let devControlDoor: DevControlDoor
    /// The launch-time install, kept so quit can cancel it; `uninstall()` is what stops a
    /// listener, before or while it starts.
    private var devControlInstall: Task<Void, Never>?
    /// #4254 runtime checkpoint: holds Quit until its detection witness is written.
    private let quitWitnessGate = QuitWitnessGate(write: QuitWitnessGate.appLog)
  #endif
  /// #4930 phase 2: Quit's bounded wait for an admitted live History commit.
  private let liveCommitQuitWait = LiveCommitQuitWait()
  let liveRecordingState: LiveRecordingState
  let lastRecordingResult: LastRecordingResult
  let backendMetadata: BackendMetadata
  /// #1171 — the sole owner of ASR-engine selection, status, and switching.
  let engineCoordinator: EngineCoordinator
  /// #4578: the one owner of the speech engine models on this Mac (report, install, remove).
  let speechModels: SpeechModelLibrary
  let dictationRuntime: DictationRuntime
  let hotkeyService: HotkeyService
  let appWindowCoordinator: AppWindowCoordinator
  /// #4101: the one record of the app the user came from; started by `appLifecycleCoordinator`,
  /// read by History Paste through the main window's environment.
  let previousApplicationTracker: PreviousApplicationTracker
  /// #4101: History's Paste, one instance, so both details and the main window share the one
  /// paste that may be waiting.
  let historyPaste: HistoryPaste
  /// #4611: History's own More menu, shown through the panel seam.
  let historyMenu: HistoryMenuPresenter
  /// #4799: History's Save audio, one owner for every surface, so a save in flight is seen by
  /// both meeting menus and by both retention sweeps.
  let historyAudioExport: HistoryAudioExport
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the menu bar item alive
  let menuBarController: MenuBarController
  let appLifecycleCoordinator: AppLifecycleCoordinator
  private let fastBluetooth: FastBluetoothCoordinator?
  /// #4934: retained narrow quit closure bound to the concrete `AudioCaptureManager`
  /// (initializer-local) so `applicationWillTerminate()` stops dictation capture and preserves
  /// any unfed recovery-spool tail as `.interrupted` before meeting closes and the shared lane
  /// retirement barrier.
  private let stopAudioCaptureForTermination: @MainActor () -> Void
  private let drainDictationSpoolForTermination: @MainActor (DispatchTime) -> Void

  // The nine view-facing subsystems (epic #763), injected into both Window
  // scenes' environment by the view factories.
  let settings: SettingsManager
  let permissions: PermissionsService
  /// #1176: in-flight onboarding session, read at app-quit to emit abandon.
  let onboardingProgress = OnboardingProgress()
  let setupSession: SetupSession
  let asrManager: any ASRManagerInterface
  /// #1386 PR-2: the one door to whichever engine is active. Shared plumbing —
  /// crash recovery (constructed here) and the Diagnostics benchmark (via the
  /// environment) both need the SAME routing, and `DiagnosticsCoordinator` is
  /// capped at its single benchmark collaborator by design.
  let activeEngine: ActiveEngineOperation
  let customWordsCoordinator: CustomWordsCoordinator
  let snippetsCoordinator: SnippetsCoordinator
  let contactsImportCoordinator: ContactsImportCoordinator
  /// #1701 Chunk 2 — UI Cancel routes through `customWordsCoordinator.cancelBulkImportEnrichment`.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the coordinator alive
  let bulkImportEnrichmentCoordinator: BulkImportEnrichmentCoordinator
  let setup: SetupCoordinator
  /// #1271 — EG-1 native runtime home (model store + inference server).
  /// #2649: both local engines, named. See `LocalPolishRuntimeSet`.
  ///
  /// This REPLACED a separate `egOneRuntime` property rather than joining it.
  /// The set already holds that runtime, so keeping both properties would
  /// retain the same runtime twice.
  let localPolishRuntimes: LocalPolishRuntimeSet
  /// #1348 Phase 2: owned model-delivery home (controller + Parakeet
  /// registration + telemetry bridge + observable UI mirror). The +1 stored
  /// property is the plan's named cost.
  let modelDelivery: ModelDeliveryHome
  /// The take selector also answers the Dictionary status line.
  let checkerEligibility: LearnedWordCheckerEligibility

  /// #1386 PR-2; #3735: the Whisper model migration. Stored because nothing else owns it: it
  /// is reached only through closures (`SetupCoordinator` calls one once) that capture it
  /// weakly, and a closure capture cannot keep it alive. Held here, it lives as long as the
  /// app — which is what "runs on every launch" requires.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the migration alive
  let whisperMigration: WhisperModelMigration
  let audioDeviceList: AudioDeviceList
  /// #2376 C7: the Appearance page's window onto the recording pill. A
  /// view-facing home like the nine beside it, injected into every window root
  /// that hosts Settings.
  let pillAppearance: PillAppearanceModel
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the reconciler alive
  let inputDevicePreferenceReconciler: InputDevicePreferenceReconciler
  let aiAvailability: AIAvailabilityCoordinator
  let keychainManager: KeychainManager
  let llmDiscovery: LLMModelDiscoveryCoordinator
  /// #4353 D6: the cloud model list (website, last good copy, bundled copy). Started at launch.
  let cloudModelList: CloudModelListHolder
  /// #4721: the once-per-launch check of the saved cloud keys both AI engines use.
  let cloudKeyLaunchCheck: CloudKeyLaunchCheck
  /// #3438: the AI polish setup warnings as ONE slot (the `learnFromEdits` shape): which cloud
  /// keys are saved, and which warnings may show.
  let polishSetup: PolishSetupWiring
  let egmSummaryEngine: EGMSummaryEngine
  /// #5073: once-per-launch discovery card when dictating into a remote desktop app while
  /// `remoteDesktopPasteMode == .off`.
  let remoteDesktopDiscovery: RemoteDesktopDiscoveryPresenter
  /// #5582: the one-time star card.
  let starParty: StarPartyPresenter
  let vocabularyPackManager: VocabularyPackManager

  /// Quick Add (#2381), as ONE slot rather than four.
  ///
  /// The coordinator, the panel host and the Services provider all live inside it. That is the
  /// documented way to spend one stored-property slot on a group of collaborators here, and it is
  /// what keeps the feature's deletability honest: removing Quick Add is three directories, this
  /// property, and the one `install()` call below.
  let quickAdd: QuickAddWiring

  /// App-owned output-safety classifier holder (#832/#913 PR8). The classifier
  /// is loaded asynchronously off the heart path at prewarm; the holder lets the
  /// live-dictation `LLMPolishStep`s pick it up once ready.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the holder alive
  let outputClassifierHolder: OutputClassifierHolder

  /// Telemetry Bible Phase 4 (#1173). Observes the settings funnel for coalesced
  /// `settings.changed` deltas + the onboarding-completion baseline. Held
  /// app-lifetime (a weak-only hold would dealloc and silently stop emitting).
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the emitter alive
  let settingsChangeTelemetry: SettingsChangeTelemetry

  /// #2377 Phase 6 C4: the app-lifetime overlay owner, previously a local
  /// only. Storing it here is what lets `applicationDidFinishLaunching()`
  /// call `recordingOverlay.prewarmFirstRender()` — the +1 stored property
  /// is the plan's named cost.
  let recordingOverlay: OverlayDirector
  #if DEBUG
    /// #3736: plays sample pills through `recordingOverlay` for Settings > Diagnostics > Pill
    /// Preview. Absent from Release.
    let pillPreviewController: PillPreviewController
    /// #4232: plays call pop-ups in their own panel for the same Diagnostics section.
    let callPopupPreviewController: CallPopupPreviewController
  #endif

  /// #996: Self-Learning Dictionary as ONE app-lifetime slot (the Quick Add
  /// shape). The learned correction coordinator, the Undo-pill presenter, the
  /// paste observer, the watcher and the dictionary model (`DictionaryJudge`,
  /// #5673) live inside it; the coordinator and the paste registry hold their
  /// collaborators weakly, so this property is what keeps the feature alive for
  /// the app's lifetime.
  let learnFromEdits: LearnFromEditsWiring
  /// #4843: the delivered-dictation broadcast, also read by Settings search (`AppHomesEnvironment`).
  let pasteCompletionRegistry: PasteCompletionRegistry

  /// - Parameter makeHotkeyEffects: supplies the live desktop-effect adapter the
  ///   one shared `HotkeyService` will use.
  ///
  /// **Required and non-defaulted, which is the point (#2455 C1).** A default here
  /// would let this module assemble a production root on its own and would make
  /// `EnviousWisprAppLive` a passive forwarder — the shape grounded review r2
  /// rejected in advance. With no default, every caller must state its choice, and
  /// AppLive is the only production-choice site.
  ///
  /// C2 (#2459) made what AppLive passes here a live adapter from
  /// `EnviousWisprDesktopEffects`, which `EnviousWisprTests` may not import —
  /// enforced by `scripts/check-dependency-direction.sh`, not by the module graph,
  /// which does not enforce itself under Xcode. The seam does not move.
  /// #2455 C3: this type's own activation seam, for the onboarding-dismissal
  /// policy change in the scene body below.
  ///
  /// One stored property, not two: the panel seam is consumed by collaborators
  /// rather than by this type, so only the activator is retained.
  ///
  /// `fileprivate`, not `private`, from when a separate view type in this file was handed it
  /// (that type went with the SwiftUI main scene in #4842). Still unreachable from anywhere
  /// else, which is what the C3 seam is for.
  // periphery:ignore - lifetime: the bootstrapper's reference keeps the activation seam alive
  fileprivate let application: any ApplicationActivating

  /// - Parameter presentationEffects: the activation and panel-presentation seams
  ///   (#2455 C3). Required and non-defaulted for the same reason
  ///   `makeHotkeyEffects` is: a default would let this module assemble a
  ///   production root that reaches the real desktop, which is precisely what
  ///   `EnviousWisprTests` links.
  package init(
    makeHotkeyEffects: () -> any DesktopHotkeyEffects,
    presentationEffects: DesktopPresentationEffects,
    // #3062: the live scroll-wheel monitor seam. Required and non-defaulted for
    // the same reason `makeHotkeyEffects` is: a default would let this
    // test-linked module install a monitor on the developer's desktop.
    scrollWheelMonitor: any ScrollWheelMonitoring,
    // #3545: the Settings search arrival's key watcher. Required and non-defaulted for the same
    // reason as `scrollWheelMonitor`.
    settingsKeyMonitor: any SettingsKeyMonitoring,
    // #4611: History's click watcher. Required and non-defaulted for the same reason as
    // `scrollWheelMonitor`.
    historyClickMonitor: any HistoryClickMonitoring,
    // #5652: Apple Notes for its setup window, which may make macOS ask for the permission, and
    // for the sender, which never may. Required and non-defaulted for the same reason as
    // `scrollWheelMonitor`.
    appleNotesSetupEvents: any AppleNotesEvents,
    appleNotesSendEvents: any AppleNotesEvents,
    // #4528 D5: the Setup shortcut rehearsal listener. Required and non-defaulted for the same
    // reason as `scrollWheelMonitor`.
    setupShortcutMonitor: any SetupShortcutMonitoring,
    // #3147 PR4A: the meeting page's scroll watcher. Required and non-defaulted for the same
    // reason as `scrollWheelMonitor`.
    historyScrollMonitor: any HistoryScrollMonitoring,
    relocationRelauncher: any RelocationRelaunching,
    overlayEffects: DesktopOverlayEffects,
    // #1413: the output-volume and media-player seams. Required and non-defaulted
    // for the same reason `makeHotkeyEffects` is: a default would let this
    // test-linked module lower the developer's speakers or pause their Spotify.
    otherAudioEffects: OtherAudioEffects
  ) {
    self.application = presentationEffects.application
    // ===== Subsystem construction (epic #763) =====
    // `EnviousWisprApp` is the composition root: every subsystem is constructed
    // here. Construction order is load-bearing: `pasteCompletionRegistry` before
    // the pipelines (they receive it); `settingsSync` after both pipelines +
    // `setup`.

    // #923: one-time dev→shared settings migration; MUST precede SettingsManager()
    // (mutates the store it reads). Release/shipped builds no-op. See migration doc.
    SettingsDefaultsMigration.migrateIfNeeded()
    let settings = SettingsManager()
    // #4473 (plan §3.1.1 S4): the EG-1 size preference is set HERE, before model delivery is
    // built and before any launch work can admit, clean up or replace an EG-1 install: the
    // install records it reads must be the ones the last run left.
    settings.resolveEGOneSizeIfNeeded(
      hasEGOneInstallRecord: PriorRevisionAdmission.hasReadableMarker(
        family: .egOne, name: LLMProvider.egOneModelName,
        metadataDirectory: FileManager.default.urls(
          for: .applicationSupportDirectory, in: .userDomainMask)[0]
          .appendingPathComponent("EnviousWispr/ModelDelivery", isDirectory: true)),
      recommendation: SetupAdvice.recommendedEGOneSize(languageMode: settings.languageMode))
    // #1047: apply the persisted appearance before any window is built so a
    // pinned Dark never flashes white. `.system` clears the override (follow OS).
    AppearanceController.apply(settings.appearancePreference)
    // #4532: a completed Setup marks a returning user, so Grant may repair a stale entry.
    // #4923: the event-posting check (Choose Apps) runs only on macOS 27.3 and later.
    let permissions = PermissionsService(
      eventPostingReader: PermissionsService.liveEventPostingReader(
        os: ProcessInfo.processInfo.operatingSystemVersion),
      onboardingEverCompleted: { [weak settings] in settings?.onboardingEverCompleted ?? false })
    // #1177 (Telemetry Bible Phase 8): inject the live LLM-module telemetry sink at the
    // composition root. This is the ONLY KeychainManager that gets `.live`; it carries
    // the sink for the legacy-key-cleanup (Q3.3) + cloud-prewarm (A6) quiet limbs.
    let keychainManager = KeychainManager(telemetrySink: .live)
    // **The host is built early and the DIRECTOR is not** (#2292 C2).
    //
    // `OverlayWindowHost.init` registers an active-Space observer and nothing
    // else — no panel exists until the first `present` — so it costs nothing to
    // sit here, and moving it would buy nothing.
    //
    // The director moved DOWN, to just after the Live Preview installation
    // below. It needs that installation's bridge at construction, and the
    // installer needs `audioCapture` and `settingsSync`, both of which are built
    // further down this function. `PipelineSettingsSync` is downstream of both
    // ASR pipelines, so hoisting the installer would mean hoisting those — the
    // move that does work is this one.
    let overlayHost = OverlayWindowHost(
      screens: {
        .live(isAccessibilityTrusted: { permissions.accessibilityGranted })
      },
      effects: overlayEffects)
    // #4021: one Core Audio lane for every idle-time device read, owned for the app's lifetime
    // through `audioDeviceList.lane`, so only one read can ever be stuck in a driver.
    let coreAudioLane = CoreAudioQueryLane(hooks: CoreAudioLaneReporting.hooks())
    // #4601 §3.8: the audio-unit lane (every microphone start, release and check) reports a job
    // that stops answering. Installed here, before any microphone work.
    AudioUnitLane.shared.installHooks(AudioUnitLaneReporting.hooks())
    // #4021: the one microphone-choice owner, shared by Settings, Setup and the menu bar, so
    // only the latest choice can be saved after its off-main check.
    let microphoneChoices = MicrophoneChoiceOwner(lane: coreAudioLane)
    let audioDeviceList = AudioDeviceList(lane: coreAudioLane, choices: microphoneChoices)
    let inputDevicePreferenceReconciler = InputDevicePreferenceReconciler(settings: settings)
    // Reconciles only from an inventory that proves absence. There is deliberately no
    // synchronous launch reconcile any more: the list is empty until the first snapshot arrives
    // off the main actor, and reconciling that empty list would un-pin a microphone. The first
    // complete snapshot reconciles through this callback.
    audioDeviceList.onDevicesChanged = { [weak inputDevicePreferenceReconciler] devices in
      inputDevicePreferenceReconciler?.reconcile(availableDevices: devices)
    }
    let captureTelemetry = CaptureTelemetryState()
    let customWordsCoordinator = CustomWordsCoordinator()
    let snippetsCoordinator = SnippetsCoordinator()
    // #636: contacts-import orchestrator (opt-in import + bulk-remove + background
    // alias enrichment via the reused on-device suggester). #636 follow-up.
    let contactsImportCoordinator = ContactsImportCoordinator(
      customWords: customWordsCoordinator,
      aliasSuggester: customWordsCoordinator.aliasSuggester)
    let customWordsPropagator = CustomWordsPropagator()
    // #633 Phase 9: owns enabled vocabulary-pack state; merges pack terms into
    // the corrector lane (default OFF). Wired into `wireCustomWords` below.
    let vocabularyPackManager = VocabularyPackManager()
    // #3897: automatic repair of a stale report runs only while its readers can show it:
    // dictation's provider is Apple Intelligence, or onboarding (whose card reads it) is open.
    let aiAvailability = AIAvailabilityCoordinator(
      repairDependencies: AppleAvailabilityRepairDependencies(
        isRepairEligible: { [settings] in
          AppleAvailabilityRepair.isEligible(
            provider: settings.llmProvider,
            onboardingComplete: settings.onboardingState == .completed)
        }))

    // Audio capture runs in-process (#1543, D-028 — the separate XPC audio
    // helper was collapsed away). The ASR helper below stays isolated.
    //
    // #1807 (§C): kept as a separate, concretely-typed reference so its
    // `onRecoveryWriterQuiescent` closure can be wired to `recoveryCoordinator`
    // once that exists below — the closure lives on the concrete type, not
    // the `AudioCaptureInterface` protocol, so every other conformer (test
    // fakes, simulator doubles) needs no change.
    let audioCaptureManager = AudioCaptureManager()
    // #4934: wire cached off-main device snapshot state so route resolution and diagnostic
    // default-input reads never block `@MainActor` or `AudioUnitLane` on live CoreAudio queries.
    audioCaptureManager.deviceSnapshotProvider = { [weak audioDeviceList] in
      audioDeviceList?.snapshotState ?? DeviceSnapshotState(snapshot: nil, freshness: .missing)
    }
    let audioCapture: any AudioCaptureInterface = InputResolutionTelemetryReporting.observing(
      audioCaptureManager)

    // #1707 Phase 3 (§3.2): the atomic mutual-exclusion primitive between
    // crash-recovery replay and every OTHER engine-mutating operation. One
    // instance per app session, injected downward as closures into every
    // guarded call site below — never referenced by concrete type outside
    // `EnviousWisprAppKit` (the composition root is the only place both
    // this AppKit-level type and the lower-module call sites are in scope
    // together).
    // #1741 Chunk 3 — moved before `asrManager` (was constructed 10 lines
    // below it): `asrManager`'s new required `engineMutationScope` argument
    // needs the gate, and the one shared capability value below, to already
    // exist.
    let engineRecoveryGate = EngineRecoveryGate()
    // #2648 — the ONE claim on the shared ASR-and-polish resource, built here
    // beside `engineRecoveryGate` because it is the same kind of thing: an
    // arbitration authority the composition root owns and hands downward as
    // narrow closures, so no lower module imports upward to reach it.
    //
    // It is NOT the same authority. `engineRecoveryGate` keeps crash recovery
    // away from engine MUTATION and deliberately admits several mutations at
    // once; this admits exactly one WORKLOAD — a dictation, a replay, or (from
    // #2648's later chunks) a file import — onto EG-1's single inference slot.
    let engineLease = EngineLease()
    // #3972 C4a: EnviousMeet's wake signal. Built this early because the lease release and the
    // engine switch below poke it (#4052: a final pass waits on both).
    let meetingWakes = MeetingWakeSignal()
    // #1741 Chunk 3 — forward reference for the shared scope's wake closure;
    // `recoveryCoordinator` isn't constructed until much later in this
    // function. Matches the existing `engineCoordinatorForRecoveryGate`
    // forward-declared-then-assigned-after-construction pattern below.
    weak var recoveryCoordinatorForEngineMutationScope: RecoveryCoordinator?
    // #2648, cloud review — the same forward-declared-then-assigned pattern, for
    // the same reason: the engine-switch gate and the local-polisher pin are
    // both constructed long before the import coordinator exists, and both have
    // to be able to see a running import.
    weak var fileImportCoordinatorForGates: FileImportCoordinator?
    weak var fileImportFinishedCardForMenu: FileImportFinishedCard?
    // #3147 PR3: Transcribe again with is a file import too (same lease, same cleanup runner),
    // so every gate that sees a running import sees it.
    weak var transcriptRetranscriptionForGates: TranscriptRetranscription?
    weak var historyRepolishForGates: HistoryRepolishRunner?
    // #4287: same pattern; the settings sync is built long before the meeting summary owner,
    // and its eviction check must see a summary call that is running on an Ollama model.
    weak var meetingSummariesForEviction: MeetingSummaryOwner?
    // #3853 (#4360): same pattern; a running meeting final pass keeps the selected summary
    // model wanted, because it may start a summary on it.
    weak var meetingCoordinatorForEviction: MeetingCoordinator?
    // #3853: same pattern; the import's frozen polish provider lives on the runner.
    weak var fileImportRunnerForGates: FileImportRunner?
    // GitHub cloud review, PR #1732: captured by `isDictationActive` below,
    // assigned once `engineCoordinator` exists. (#3546 A3: declared here, ahead of the
    // Diagnostics speed test, which also reads its switch gate.) A record
    // press that has called `beginMinting()` but not yet reached an active
    // kernel session (still suspended in `preWarm`/the recovery-arm await)
    // does not make `liveRecordingState.isDictationActive` true — without
    // this, recovery's per-item scan could reclaim the engine for the next
    // orphan during exactly that window, and the in-flight press would
    // abort when its own stale-gate re-check catches up.
    // `weak`, matching every other cross-reference between these two
    // coordinators in this file — avoids a retain cycle.
    weak var engineCoordinatorForRecoveryGate: EngineCoordinator?
    // #1741 — the ONE shared mutation-side capability (§3 construction-
    // topology correction: one value, not one per consumer), threaded through
    // each consumer's required initializer argument as this plan migrates it
    // off the old defaulted-closure-triplet shape, one type at a time across
    // several chunks. A consumer not yet migrated stays on its existing
    // per-consumer closure wiring below until its own chunk lands.
    let engineMutationScope = EngineMutationScope.live(
      // #2787: no warm-up, unload, download or migration while an abandoned
      // vendor decode still owns the engine — the hold is the one holder the
      // recovery gate cannot see, because it is not a recovery.
      tryBegin: { [engineRecoveryGate, engineLease] in
        guard engineLease.currentHolder != .abandonedDecode else { return false }
        return engineRecoveryGate.tryBeginMutation()
      },
      end: { [engineRecoveryGate] in engineRecoveryGate.endMutation() },
      wake: { recoveryCoordinatorForEngineMutationScope?.requestRecoveryRecheck() },
      onRefused: { site in TelemetryService.shared.recoveryEngineActionDeferred(site: site) })

    // #1908: ASR now always runs in-process, same as Whisper — the XPC
    // helper this used to conditionally route to (`ASRManagerProxy` /
    // `EnviousWisprASRService`) is deleted; macOS can no longer reclaim it
    // out from under an idle dictation. The `useXPCASRService` selector and
    // its `defaults write` escape hatch are retired along with it.
    // #3546: ONE Parakeet load-request provider, handed to the manager here and
    // to the Parakeet adapter through `ParakeetInputs` below, so every load
    // reads the request the adapter's warm-up wrote.
    let parakeetSelection = ParakeetSelectionProvider()
    // #3972: kept concrete as well, for EnviousMeet's offline-mode admission.
    let concreteASRManager = ASRManager(
      engineMutationScope: engineMutationScope, parakeetSelection: parakeetSelection)
    let asrManager: any ASRManagerInterface = concreteASRManager
    // #3972 C4a: EnviousMeet's one coordinator is built after the dictation runtime; owners
    // built before it (the engine switch, the output hold) read it through this box.
    let meetingBox = MeetingCoordinatorBox()
    // #2787: owns the engine AFTER a session ends with its decode still running.
    let abandonedDecodeHold = AbandonedDecodeHold(
      lease: engineLease, occupancy: asrManager.vendorDecodeOccupancy)
    // #2787: the persisted per-take stage checkpoint (see `TranscriptionCheckpointStore`).
    let transcriptionCheckpointStore = TranscriptionCheckpointStore()
    let transcriptionCheckpoint: @MainActor (TranscriptionCheckpointEvent) -> Void = {
      [transcriptionCheckpointStore] event in transcriptionCheckpointStore.apply(event)
    }

    let savedKeyPresence = SavedKeyPresence()
    // #4353 D6: reads the local copies now (a few milliseconds); the network waits for launch.
    let cloudModelList = CloudModelListHolder.live()
    let chatGPTAccount = ChatGPTAccountStatus(
      settings: settings,
      fetchModels: { [cloudModelList] in
        try await ChatGPTPlanModels.fetch(list: cloudModelList.snapshot?.list)
      })
    let llmDiscovery = LLMModelDiscoveryCoordinator(
      keychainManager: keychainManager, savedKeyPresence: savedKeyPresence,
      setupDiscovery: { [cloudModelList] provider, apiKey, didListModels in
        try await LLMModelDiscovery(cloudModelList: cloudModelList.snapshot?.list)
          .discoverModels(provider: provider, apiKey: apiKey, didListModels: didListModels)
      },
      discoverModels: { [cloudModelList] provider, apiKey in
        // One read per discovery run: the probes and filters of this run share one list.
        try await LLMModelDiscovery(cloudModelList: cloudModelList.snapshot?.list)
          .discoverModels(provider: provider, apiKey: apiKey)
      })
    // #4721: started after the setup monitors (below), retried once on a later activation.
    let cloudKeyLaunchCheck = CloudKeyLaunchCheck(
      settings: settings, savedKeyPresence: savedKeyPresence, keychain: keychainManager,
      credentialAccess: .live, discovery: llmDiscovery,
      check: { [cloudModelList] provider, apiKey, models in
        try await LLMModelDiscovery(cloudModelList: cloudModelList.snapshot?.list)
          .checkSavedKey(provider: provider, apiKey: apiKey, chosenModels: models)
      })

    let historySourceChanges = HistorySourceChanges()
    let transcriptStore = TranscriptStore(historyChanges: historySourceChanges)
    let meetingStore = MeetingStore(historyChanges: historySourceChanges)
    let recordingArchive = RecordingArchive()
    // The History half of #2811's turn-label telemetry; the wizard half is wired on
    // `FileImportCoordinator` below, and both emit the same shape-only events.
    let transcriptCoordinator = TranscriptCoordinator(
      store: transcriptStore,
      emitRenameTelemetry: { outcome in
        TelemetryService.shared.trackFileImportRename(outcome: outcome)
      },
      emitTurnsDisplayedTelemetry: {
        TelemetryService.shared.trackFileImportTurnsDisplayed(screen: .history)
      },
      // #3147: the one dictation recording archive.
      recordingArchive: recordingArchive)
    transcriptCoordinator.catalogSession = HistoryCatalogSession(
      changes: historySourceChanges,
      sources: transcriptStore.historyCatalogSources(meetings: meetingStore),
      directory: AppConstants.appSupportURL.appendingPathComponent(
        "HistoryCatalog", isDirectory: true))
    // #3147 §3.3: History opens on the tab the user left it on.
    transcriptCoordinator.browser.restoreHistoryTab(settings.lastHistoryTab)
    transcriptCoordinator.browser.onHistoryTabSelected = { [weak settings] tab in
      settings?.lastHistoryTab = tab
    }
    // #3147: interrupted encodes and orphaned recordings are cleaned once, before any new
    // recording is admitted.
    transcriptCoordinator.recordings?.start()

    // #832/#913 PR8: app-owned output-safety classifier holder. Created before
    // the polish service + both kernel drivers so all three receive the same
    // instance; the classifier itself loads asynchronously at prewarm (below).
    let outputClassifierHolder = OutputClassifierHolder()

    // Phase 0 (#640) — single shared paste-completion registry, owned by the
    // composition root and injected into both kernel drivers' instances of
    // `KernelFinalizationWiring` (and any future #629 auto-learn subscriber).
    // One instance per app session; constructed before both drivers so they
    // share the same registry. (#1106 re-homed this from the deleted re-polish
    // service per `state-ownership.md` shared-infra-homes-not-feature-services.)
    let pasteCompletionRegistry = PasteCompletionRegistry()
    self.pasteCompletionRegistry = pasteCompletionRegistry

    // #1348 Phase 2/3 — owned model delivery. Constructed BEFORE EG-1 so the
    // EG-1 adapter receives the ONE shared `ModelDeliveryController` (#1348
    // §Decision A construction-order fix: the adapter must exist before launch
    // activation calls it). A failed bundled-manifest load leaves the Parakeet
    // handle nil (legacy path), unit-tested can't-happen.
    // #1741 Chunk 6 — `.main` is the ONLY production value: the signed app's
    // own bundle stays the manifest trust root (contract §4a), unchanged.
    let modelDelivery = ModelDeliveryHome(
      engineMutationScope: engineMutationScope, manifestBundle: .main)
    // #3546: the one Parakeet selection-policy owner, sharing the request
    // provider `asrManager` was built with above.
    let parakeetUpgrade = modelDelivery.installParakeetUpgrade(
      parakeetSelection: parakeetSelection,
      isOnboardingComplete: { [weak settings] in settings?.onboardingState == .completed })
    // Usability counts a ready serving Parakeet model, not just its request.
    parakeetUpgrade.servingReadiness = { [asrManager] in
      asrManager.activeBackendType == .parakeet && asrManager.isModelLoaded
    }

    // #1707 Phase 2: `whisperBackend` is hoisted here (only these two
    // lines — NOT the full Whisper dictation driver, which still needs
    // `vadSource`/`languageDetector` built later) so `BatchDecodeFaultController`
    // can be constructed with BOTH backend references before the Parakeet
    // driver below. No circular dependency: `WhisperDeliveryWiring.make`'s
    // inputs are already in scope. #3735: the backend is transcribe.cpp.
    // #4578: the one speech-model owner. Built before the Whisper wiring, whose Remove is this
    // library's command; the Whisper parts it drives are attached right after they exist.
    let speechModels = SpeechModelLibrary(modelDelivery: modelDelivery)
    let whisper = WhisperDeliveryWiring.make(
      modelDelivery: modelDelivery, settings: settings, engineMutationScope: engineMutationScope,
      removeModel: SpeechModelLibrary.whisperRemoveAction(speechModels))
    speechModels.attachWhisper(
      .init(
        setupService: whisper.setupService, migration: whisper.migration, removal: whisper.removal))
    // The first Parakeet installation read (joins the launch migration started just above).
    speechModels.refreshParakeet()
    modelDelivery.isSelectedSpeechModelInstalled = { [weak speechModels] in
      let selected = settings.selectedSpeechModel
      guard selected.family != .parakeet else { return false }
      return await speechModels?.freshInstalled(model: selected) ?? false
    }
    // #4578: whether an interrupted removal left Parakeet bytes behind.
    Task { await speechModels.refreshLeftovers() }
    let whisperBackend = whisper.backend
    // #5414: the one Cohere backend, both sizes. It reads the admitted file of the selected size
    // and never fetches. Parked unless Cohere is the stored engine, so no load can put it beside
    // another engine's model.
    let activeCohereSize = ActiveCohereSize(selected: settings.selectedSpeechModel)
    let cohereBackend = CohereDeliveryWiring.makeBackend(
      modelDelivery: modelDelivery, initialModel: activeCohereSize.model,
      initiallyParked: settings.selectedBackend != .cohere)
    // #3973 C3: EnviousMeet's own Whisper Large v3 Turbo (used only while dictation runs
    // Parakeet). One instance for the process; loaded for one engine operation at a time.
    let meetingWhisperEngine = LiveMeetingWhisperEngine(driver: LiveWhisperExecutorDriver())
    // #3147 PR3: Transcribe again with's own Whisper copy, freed by Remove like the meeting's.
    let importWhisperEngine = LiveMeetingWhisperEngine(driver: LiveWhisperExecutorDriver())
    // #5414: EnviousMeet's own Cohere copy, used only while dictation runs another model. Apart
    // from a file's copy below, as with Whisper: each holds one size, so sharing one would let a
    // file run free the model under a meeting.
    let meetingCohereEngine = LiveMeetingCohereEngine(driver: LiveCohereExecutorDriver())
    // #5414: the Cohere copy of a file that does not run on dictation's model.
    let importCohereEngine = LiveMeetingCohereEngine(driver: LiveCohereExecutorDriver())

    // #1707 Phase 2: DEBUG fault-injection oracle (§11.1/§3.2a-i) — the SOLE
    // owner of every batch-decode fault command, dispatching to whichever
    // backend-specific mechanism it holds a reference to. #1908: passes the
    // `ASRManagerInterface` existential directly rather than downcasting to
    // the (now-deleted) concrete `ASRManagerProxy` type — that downcast is
    // exactly what went silently dark when the composition root stopped
    // constructing it.
    //
    // Codex r6: the CONTROLLER TYPE is deliberately not `#if DEBUG`-gated
    // (only its real-engine-boundary methods are, § the type's own header
    // comment), but that does not mean it should exist in a Release build's
    // OBJECT GRAPH — every real decode call consults its adapter-boundary
    // `shouldForceFailBatchDecode`, which now also records an ever-growing,
    // never-cleared attempt-identity list. Construct a real instance only in
    // DEBUG; Release wires `nil`, exactly like production already does for
    // every other DEBUG-only fault seam.
    #if DEBUG
      let batchDecodeFaultController: BatchDecodeFaultController? = BatchDecodeFaultController(
        whisperBackend: whisperBackend,
        asrManager: asrManager)
    #else
      let batchDecodeFaultController: BatchDecodeFaultController? = nil
    #endif
    // #3735: the DEBUG `whisper_memory_pressure` fault command runs the backend's real
    // pressure handler (authorized idle unload), never a simulated one.
    #if DEBUG
      let whisperMemoryPressure: (@MainActor () async -> Bool)? = { [whisperBackend] in
        await whisperBackend.handleMemoryPressure()
        return await whisperBackend.isReady
      }
    #else
      let whisperMemoryPressure: (@MainActor () async -> Bool)? = nil
    #endif

    // #1271/#1348 Phase 3 — EG-1 native runtime: the model bytes now move
    // through the shared delivery engine via `EGOneDeliveryAdapter` (a limb —
    // a delivery failure degrades polish to raw text, never blocks dictation).
    // Shared-infra home, threaded into both kernel drivers + crash recovery.
    // Launch-start below so dictation never depends on settings opening;
    // `isActiveProvider` is a LIVE read (r2). The runtime keeps the EGOne
    // manifest (contextTokens / promptFamily / activation blockers); the
    // adapter owns the delivery manifest (fetch/install/content identity).
    //
    // #1386 PR-1 rev2: retire the one shipped EG-1 monolith. The coordinator
    // recognizes it by exact size + digest, records the owed replacement,
    // deletes it, and asks the adapter for the normal download; fresh
    // installs land in the owned `Models/eg-1` home.
    let egOneAppSupport = FileManager.default.urls(
      for: .applicationSupportDirectory, in: .userDomainMask)[0]
    // S1-mini's server, and (#4473) EG-1's: the EnviousDecode helper in `Contents/MacOS`.
    let llamaServerBinaryURL = Bundle.main.url(forResource: "llama-server", withExtension: nil)
    let egOneHelperURL = Bundle.main.url(forAuxiliaryExecutable: "envious-decode")
    // ONE coordinator for every local polish model: one-model-at-a-time is a property of the
    // set, and two coordinators would each own a process (#2649).
    let localPolishCoordinator = LocalPolishServerCoordinator()
    #if DEBUG
      let debugScriptedChecker = LearnedWordCheckUATDoor.configuration()
      // #4473: EG-1's GGUF adapter door is retired; asking it logs the refusal when its keys
      // are set. S1-mini's door is unchanged.
      if debugScriptedChecker == nil {
        _ = LearnedWordCheckAdapterDoor.configuration(.egOne(.full))
      }
      let debugS1LearnedWordAdapter =
        debugScriptedChecker == nil
        ? LearnedWordCheckAdapterDoor.configuration(.s1Mini) : nil
    #else
      let debugScriptedChecker: (any LearnedWordChecking)? = nil
      let debugS1LearnedWordAdapter: (url: URL, threshold: Double)? = nil
    #endif

    // #3853: the bundled polish helpers' idle time. One value both engines read at each launch;
    // the settings-change route (`PipelineSettingsSync`) keeps it in step with the setting.
    let localPolishSleepIdle = LocalPolishSleepIdleSetting(
      seconds: LocalPolishSleepIdle.seconds(for: settings.localPolishUnloadPolicy))

    // #4473: one EG-1 size on the EnviousDecode engine. Each size is its own model: its own
    // runtime facts, delivery registration (model folder plus draft model), engine, checker
    // adapter and persisted keys. Only the server coordinator is shared.
    struct EGOneSizeWiring {
      let facts: EGOneManifest?
      let registration: DeliveryRegistration?
      let adapter: EGOneDeliveryAdapter?
      let runtime: LocalPolishRuntime
    }
    func makeEGOne(
      _ size: EGOneSize, facts factsResource: String, delivery deliveryResource: String
    )
      -> EGOneSizeWiring
    {
      let facts = try? EGOneManifest.loadBundled(resourceName: factsResource)
      let registration = (try? DeliveryManifest.loadBundled(resource: deliveryResource)).flatMap {
        try? EGOneArtifactCatalog.modelRegistration(
          size, manifest: $0, appSupport: egOneAppSupport)
      }
      let adapter = registration.map {
        EGOneDeliveryAdapter(
          controller: modelDelivery.controller, registration: $0,
          version: facts?.resolvedDisplayVersion)  // #2109: label, not revision
      }
      // The engine is handed FOLDERS, decided by the catalog from the admitted registration.
      let folders = registration.flatMap { EGOneArtifactCatalog.launchFolders(for: $0) }
      let checker = LearnedWordCheckerEngine.egOne(size)
      let runtime = LocalPolishRuntime(
        manifest: facts?.runtimeFacts(
          expectedModelName: LLMProvider.localModel(for: .egOne, ollamaModel: "") ?? ""),
        serverBinaryURL: egOneHelperURL, delivery: adapter,
        engine: registration.map {
          EGOneArtifactCatalog.engine(for: $0, sleepIdleSeconds: localPolishSleepIdle.reader)
        }
          ?? EGOneArtifactCatalog.unregisteredEngine(
            size, appSupport: egOneAppSupport, sleepIdleSeconds: localPolishSleepIdle.reader),
        coordinator: localPolishCoordinator, modelID: .egOne(size),
        launchLocation: { folders?.model },
        learnedWordAdapterProvider: {
          guard let registration, let promptTemplateID = facts?.promptTemplateID else {
            return nil
          }
          return await modelDelivery.admittedCompatibleCheckerURL(
            engine: checker, baseRegistration: registration, promptTemplateID: promptTemplateID)
        })
      // Active means: this exact size is what new dictation freezes.
      runtime.isActiveProvider = { [weak settings] in
        guard let settings else { return false }
        return settings.polishModelID(for: settings.llmProvider) == .egOne(size)
      }
      runtime.onEvent = EGOneTelemetryBridge.handler(engine: .egOne, size: size)
      runtime.removeLearnedWordAdapter = { await modelDelivery.removeCheckerAdapter(checker) }
      return EGOneSizeWiring(
        facts: facts, registration: registration, adapter: adapter, runtime: runtime)
    }
    // Every size is published and has its own runtime; a take is polished by the size it
    // was frozen on, never by another one.
    let egOneFull = makeEGOne(.full, facts: "eg1-manifest", delivery: "eg1-mlx-delivery-manifest")
    let egOneMicro = makeEGOne(
      .micro, facts: "eg1-micro-manifest", delivery: "eg1-micro-delivery-manifest")
    let egOneMini = makeEGOne(
      .mini, facts: "eg1-mini-manifest", delivery: "eg1-mini-delivery-manifest")
    /// The sizes other than full, which the upgrade coordinator below owns.
    let egOneOtherSizes: [(size: EGOneSize, wiring: EGOneSizeWiring)] = [
      (.mini, egOneMini), (.micro, egOneMicro),
    ]
    let egOneRuntime = egOneFull.runtime

    // The upgrade coordinator belongs to the FULL size, whatever size the user prefers: it
    // replaces the installed llama EG-1 (and, before it, the one shipped monolith, #1386) with
    // the full size's current revision in the same `Models/eg-1` home.
    var egOneUpgrade: (registration: DeliveryRegistration, coordinator: EGOneUpgradeCoordinator)?
    if let registration = egOneFull.registration, let adapter = egOneFull.adapter {
      let coordinator = EGOneUpgradeCoordinator(
        adapter: adapter,
        appSupportDirectory: egOneAppSupport,
        identity: registration.manifest.identity,
        installDirectory: registration.installDirectory,
        isOnboardingComplete: { [weak settings] in settings?.onboardingState == .completed })
      // `selected_provider` attaches here (settings in scope); coordinator
      // stays provider-ignorant.
      coordinator.onEvent = EGOneTelemetryBridge.upgradeHandler(
        selectedProvider: { [weak settings] in settings?.llmProvider == .egOne })
      egOneUpgrade = (registration, coordinator)
    }
    if let egOneUpgrade {
      // First-run baseline (#1348 §16.2) → legacy launch table → the RUNTIME
      // decides if the completed replacement boots the server (PR #1500 P1).
      let delivery = modelDelivery
      Task {
        await delivery.controller.sweepSupersededStaging(egOneUpgrade.registration)  // #2119
        await delivery.recordFirstRunBaseline(for: egOneUpgrade.registration)
        await egOneUpgrade.coordinator.runLaunch()
        egOneRuntime.activateAfterAutomaticReplacementIfNeeded()
        // #3105: the word check follows the installed base, selected or not.
        if let prompt = egOneFull.facts?.promptTemplateID {
          _ = await delivery.ensureCheckerAdapter(
            engine: .egOne(.full), baseRegistration: egOneUpgrade.registration,
            promptTemplateID: prompt)
        }
      }
    }
    for (size, wiring) in egOneOtherSizes {
      guard let registration = wiring.registration else { continue }
      let delivery = modelDelivery
      let prompt = wiring.facts?.promptTemplateID
      Task {
        await delivery.controller.sweepSupersededStaging(registration)
        await delivery.recordFirstRunBaseline(for: registration)
        if let prompt {
          _ = await delivery.ensureCheckerAdapter(
            engine: .egOne(size), baseRegistration: registration, promptTemplateID: prompt)
        }
      }
    }
    // #2649: S1-mini's install path, built beside EG-1's and sharing its
    // SERVER COORDINATOR. Sharing that object is what makes one-model-at-a-time
    // true: two independently constructed coordinators would each own a process,
    // and 3.4 GB resident is the regression that would follow.
    //
    // Everything else is separate on purpose — its own manifest, its own install
    // directory, its own delivery flag, its own persisted keys. A shared value
    // there would let one model's state describe the other's.
    //
    // No upgrade coordinator: that machinery exists to retire the one shipped
    // EG-1 monolith, and S1-mini has no predecessor to retire.
    let s1Manifest = try? EGOneManifest.loadBundled(resourceName: "s1-manifest")
    // #3105: hoisted, because S1-mini's word check pins this registration's
    // admitted base exactly as EG-1's pins its own registration.
    let s1BaseRegistration = (try? DeliveryManifest.loadBundled(resource: "s1-delivery-manifest"))
      .map { s1DeliveryManifest in
        DeliveryRegistration(
          manifest: s1DeliveryManifest,
          installDirectory: egOneAppSupport.appendingPathComponent(
            "EnviousWispr/Models/s1-mini", isDirectory: true),
          metadataDirectory: egOneAppSupport.appendingPathComponent(
            "EnviousWispr/ModelDelivery", isDirectory: true))
      }
    let s1Adapter = s1BaseRegistration.map {
      EGOneDeliveryAdapter(
        controller: modelDelivery.controller, registration: $0,
        version: s1Manifest?.resolvedDisplayVersion)
    }
    // #3105: S1-mini's word check (D5): the Debug door first, then the delivered adapter
    // pinned to the admitted S1-mini base.
    let s1LearnedWordAdapterProvider: @MainActor () async -> URL? = {
      if let debugS1LearnedWordAdapter { return debugS1LearnedWordAdapter.url }
      guard let base = s1BaseRegistration, let promptTemplateID = s1Manifest?.promptTemplateID
      else { return nil }
      return await modelDelivery.admittedCompatibleCheckerURL(
        engine: .s1Mini, baseRegistration: base, promptTemplateID: promptTemplateID)
    }
    let s1MiniRuntime = LocalPolishRuntime(
      manifest: s1Manifest?.runtimeFacts(
        expectedModelName: LLMProvider.localModel(for: .s1Mini, ollamaModel: "") ?? ""),
      serverBinaryURL: llamaServerBinaryURL, delivery: s1Adapter,
      engine: LlamaServerEngine(sleepIdleSeconds: localPolishSleepIdle.reader),
      coordinator: localPolishCoordinator, modelID: .singleModel(for: .s1Mini),
      learnedWordAdapterProvider: s1LearnedWordAdapterProvider)
    s1MiniRuntime.removeLearnedWordAdapter = { await modelDelivery.removeCheckerAdapter(.s1Mini) }
    s1MiniRuntime.isActiveProvider = { [weak settings] in settings?.llmProvider == .s1Mini }
    // #2649 (cloud review): the second engine reports through the same bridge,
    // keyed by engine. Found on the "composition-root wiring" axis the class
    // sweep did not cover: every `egOneRuntime.<property> =` needs its twin.
    s1MiniRuntime.onEvent = EGOneTelemetryBridge.handler(engine: .s1Mini)
    let localPolishRuntimes = LocalPolishRuntimeSet(
      egOne: egOneRuntime, s1Mini: s1MiniRuntime,
      additional: egOneOtherSizes.map(\.wiring.runtime))
    // #4911: Remove Model deletes only a model no surface selects (dictation, Transcribe a
    // File, meeting summaries). One loop over every runtime, by exact model, so no size or
    // engine can miss it.
    for runtime in localPolishRuntimes.all {
      let model = runtime.modelID
      runtime.isSelectedOnAnySurface = { [weak settings] in
        guard let settings else { return false }
        return PolishSettings.selectsLocalPolishModel(model, in: settings)
      }
    }
    // #4473: the per-size download controls, shared by the size cards and the DEBUG door.
    let egOneSizeActions = EGOneSizeActions(runtimes: localPolishRuntimes)
    let egOneWirings: [EGOneSize: EGOneSizeWiring] = [
      .full: egOneFull, .mini: egOneMini, .micro: egOneMicro,
    ]
    let egOneSizeCatalog = EGOneSizeCatalog(
      facts: EGOneSizeFacts.loadBundled(),
      downloadBytes: egOneWirings.compactMapValues { $0.registration?.manifest.totalBytes },
      displayVersions: egOneWirings.compactMapValues { $0.facts?.resolvedDisplayVersion })
    // #4473: the runtime handles of the EG-1 sizes other than full, by exact model, for the
    // polish step of live dictation, crash recovery and file import.
    let additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [
      .egOne(.mini): egOneMini.runtime,
      .egOne(.micro): egOneMicro.runtime,
    ]
    // #4473: the one place that names the engine behind each bundled model. Live dictation,
    // crash recovery and file import all receive this same pair; the pipeline builds no
    // connector of its own. EG-1 (every size) speaks to the EnviousDecode helper.
    let localPolishers = BundledLocalPolisherFactories(
      egOne: { EGOneConnector(endpoint: $0) },
      s1Mini: { S1MiniConnector(endpoint: $0) })

    // #4473: ONE ordered pass over BOTH child binaries, then the one activation. A child left
    // by a crashed launch is reaped only while nothing is starting (the reap is idle-gated in
    // the process manager), so the sweeps must finish before the selected model starts; the
    // per-runtime fire-and-forget sweeps this replaces could be skipped by that gate.
    // Whichever local model new dictation freezes is the one that starts; none for a cloud
    // provider, Ollama, Apple Intelligence or Off (#2651: both binaries are still swept).
    let launchModel = settings.polishModelID(for: settings.llmProvider)
    Task {
      for binary in [llamaServerBinaryURL, egOneHelperURL] {
        guard let path = binary?.path else { continue }
        await localPolishCoordinator.reapOrphansIfIdle(binaryPath: path)
      }
      localPolishRuntimes.runtime(for: launchModel)?.startIfActiveProvider()
    }

    // PR-5 Rung 5 (#827): the VAD signal source is App-owned and shared
    // between both kernel drivers. `audioCapture.onVADAutoStop` is bound
    // exactly once here; the factory's `assembleDriver` no longer binds
    // (Codex r2 new defect 1). Without this, the second driver's
    // construction would silently overwrite the first driver's VAD callback.
    let vadSource = KernelDictationDriverFactory.makeSharedVADSignalSource(
      audioCapture: audioCapture)
    let screenNameCheck = KernelDictationDriverFactory.makeScreenNameCheck()

    // PR-4b.4 of #827: Parakeet recordings flow through the kernel via the
    // driver constructed by `KernelDictationDriverFactory`. The factory
    // builds the kernel + Parakeet engine adapter + lifecycle telemetry sink
    // + heart-path telemetry observer internally and wires kernel-state
    // observation post-construction (PR-4b.2).
    let makeRecoverySpoolStore = EscapeRecoveryWiring.makeSpoolStore
    // #3106 PR B: the late clipboard notice. Created BEFORE either driver, because both report into
    // it from their first dictation; connected to the overlay once `OverlayDirector` exists below.
    let retainedPasteNotice = RetainedPasteNotice()
    // #4426: ONE estimate of how long each app takes to reveal a paste, for the whole process:
    // both engines' deliveries and Escape Recovery Undo learn into and read from the same table.
    let revealPatience = PasteRevealPatience()
    // #4930 phase 2: ONE History commit for both engines. The row is written on History's
    // storage worker and published inside the same admitted command, in order with Delete All.
    // The ticket (and its receipt, which Quit will wait on) is taken here, synchronously at
    // admission, before this closure first suspends.
    let historyCommit: HistoryCommit = { [transcriptCoordinator] transcript, pending in
      let ticket = transcriptCoordinator.enqueueFinishedTakeCommit(transcript, pending: pending)
      let commit = await ticket.result()
      // A measured failure keeps its error and carries its timing to the take's store step.
      if case .failed(let error) = commit, let timing = ticket.measured.timing {
        return .failed(HistoryCommitFailure(underlying: error, timing: timing))
      }
      return commit
    }
    // #5331: both engines ask the one record-chord release gate, which the hotkey owner below
    // creates; the relay carries it to them once it exists.
    let chordModifierClear = ChordModifierClearRelay()
    let parakeetDriver = KernelDictationDriverFactory.makeForParakeet(
      inputs: KernelDictationDriverFactory.ParakeetInputs(
        audioCapture: audioCapture,
        asrManager: asrManager,
        parakeetUpgrade: parakeetUpgrade,
        vadSignalSource: vadSource,
        historyCommit: historyCommit,
        keychainManager: keychainManager,
        localPolishers: localPolishers,
        captureTelemetry: captureTelemetry,
        pasteCompletionRegistry: pasteCompletionRegistry,
        engineMutationScope: engineMutationScope,
        outputClassifierHolder: outputClassifierHolder,
        // #3147 D1: App Settings > Recordings' switch, read live; the kernel freezes it once
        // per accepted take.
        recordingPreference: DictationRecordings.livePreference(settings),
        recordingSink: transcriptCoordinator.recordings,
        checkMicrophonePermissionDenied: { deadline in
          await permissions.liveMicrophonePermissionIsDenied(deadline: deadline)
        },
        egOneRuntime: egOneRuntime,
        additionalLocalRuntimes: additionalLocalRuntimes,
        s1MiniRuntime: s1MiniRuntime,
        batchDecodeFaultController: batchDecodeFaultController,
        escapeRecovery: EscapeRecoveryWiring.wire(),
        transcriptionCheckpoint: transcriptionCheckpoint,
        onTakeAccepted: { [retainedPasteNotice] takeID in
          retainedPasteNotice.takeAccepted(takeID)
        },
        revealPatience: revealPatience,
        onRetained: { [retainedPasteNotice] takeID, changeCount, reportShown in
          retainedPasteNotice.retained(
            takeID: takeID, changeCount: changeCount, reportShown: reportShown)
        },
        // #4930 phase 6: each finalization waits (bounded) for the snippet store's startup.
        snippetStartup: snippetsCoordinator.startup,
        // #4052: the adapter's wedge recovery leaves a model EnviousMeet is decoding on alone.
        isSharedEngineHeldByOtherWorkload: { [engineLease] in
          engineLease.currentHolder == .meeting
        },
        chordModifierClear: chordModifierClear,
        screenNameCheck: screenNameCheck
      ))

    // W6: language-flip telemetry wired via a closure so `EnviousWisprASR`
    // stays vendor-contained. The detector fires this from an actor; hop to
    // MainActor to call the @MainActor-isolated `TelemetryService`.
    let languageDetector = LanguageDetector(
      onLanguageFlip: { @Sendable event in
        Task { @MainActor in
          TelemetryService.shared.trackLanguageFlip(
            fromLang: event.fromLang,
            toLang: event.toLang,
            confidenceBoth: event.confidenceBoth
          )
        }
      }
    )

    // PR-5 Rung 5 (#827): Whisper recordings now flow through a second
    // `KernelDictationDriver` built by the factory's Whisper branch. The
    // App still builds one driver per backend; PR-6 (#827) introduced the
    // `KernelAdapterFactory` construction owner that the driver factory calls
    // into, not a single-dispatch-surface consolidation (still two drivers).
    // LID-to-polish wiring is
    // owned by `KernelFinalizationWiring.processText` via the
    // `ASREngineLanguageIdentifying` cast on the adapter; the launch warm-up
    // is owned by the shared `ensureEngineWarm(reason: .launch)` (#879).
    // #1386 PR-2: the multilingual engine's delivery wiring (owned folder,
    // migration, one gated backend, setup surface). Detail lives in
    // `WhisperDeliveryWiring`; the root just names it.
    // #1707 Phase 2: `whisper`/`whisperBackend` are constructed earlier
    // (hoisted above the Parakeet driver, see the #1707 comment near
    // `modelDelivery`) — only `whisperMigration` is extracted here, from that
    // SAME already-constructed `whisper` value.
    let whisperMigration = whisper.migration

    let whisperDriver = KernelDictationDriverFactory.makeForWhisper(
      inputs: KernelDictationDriverFactory.WhisperInputs(
        audioCapture: audioCapture,
        whisperBackend: whisperBackend,
        languageDetector: languageDetector,
        vadSignalSource: vadSource,
        historyCommit: historyCommit,
        keychainManager: keychainManager,
        localPolishers: localPolishers,
        captureTelemetry: captureTelemetry,
        pasteCompletionRegistry: pasteCompletionRegistry,
        engineMutationScope: engineMutationScope,
        vendorDecodeOccupancy: asrManager.vendorDecodeOccupancy,
        whisperModelIdentity: modelDelivery.whisperRegistration?.manifest.identity
          .asrModelIdentity,
        outputClassifierHolder: outputClassifierHolder,
        // #3147 D1: App Settings > Recordings' switch, read live; the kernel freezes it once
        // per accepted take.
        recordingPreference: DictationRecordings.livePreference(settings),
        recordingSink: transcriptCoordinator.recordings,
        checkMicrophonePermissionDenied: { deadline in
          await permissions.liveMicrophonePermissionIsDenied(deadline: deadline)
        },
        egOneRuntime: egOneRuntime,
        additionalLocalRuntimes: additionalLocalRuntimes,
        s1MiniRuntime: s1MiniRuntime,
        batchDecodeFaultController: batchDecodeFaultController,
        escapeRecovery: EscapeRecoveryWiring.wire(),
        transcriptionCheckpoint: transcriptionCheckpoint,
        onTakeAccepted: { [retainedPasteNotice] takeID in
          retainedPasteNotice.takeAccepted(takeID)
        },
        revealPatience: revealPatience,
        onRetained: { [retainedPasteNotice] takeID, changeCount, reportShown in
          retainedPasteNotice.retained(
            takeID: takeID, changeCount: changeCount, reportShown: reportShown)
        },
        snippetStartup: snippetsCoordinator.startup,
        chordModifierClear: chordModifierClear,
        screenNameCheck: screenNameCheck
      ))
    // #5414: the Cohere driver, one for both sizes.
    let cohereDriver = KernelDictationDriverFactory.makeForCohere(
      inputs: KernelDictationDriverFactory.CohereInputs(
        audioCapture: audioCapture,
        cohereBackend: cohereBackend,
        vadSignalSource: vadSource,
        historyCommit: historyCommit,
        keychainManager: keychainManager,
        localPolishers: localPolishers,
        captureTelemetry: captureTelemetry,
        pasteCompletionRegistry: pasteCompletionRegistry,
        engineMutationScope: engineMutationScope,
        vendorDecodeOccupancy: asrManager.vendorDecodeOccupancy,
        cohereModelIdentity: { [modelDelivery] model in
          CohereDeliveryWiring.identity(of: model, in: modelDelivery)
        },
        outputClassifierHolder: outputClassifierHolder,
        recordingPreference: DictationRecordings.livePreference(settings),
        recordingSink: transcriptCoordinator.recordings,
        checkMicrophonePermissionDenied: { deadline in
          await permissions.liveMicrophonePermissionIsDenied(deadline: deadline)
        },
        egOneRuntime: egOneRuntime,
        additionalLocalRuntimes: additionalLocalRuntimes,
        s1MiniRuntime: s1MiniRuntime,
        batchDecodeFaultController: batchDecodeFaultController,
        escapeRecovery: EscapeRecoveryWiring.wire(),
        transcriptionCheckpoint: transcriptionCheckpoint,
        onTakeAccepted: { [retainedPasteNotice] takeID in
          retainedPasteNotice.takeAccepted(takeID)
        },
        revealPatience: revealPatience,
        onRetained: { [retainedPasteNotice] takeID, changeCount, reportShown in
          retainedPasteNotice.retained(
            takeID: takeID, changeCount: changeCount, reportShown: reportShown)
        },
        snippetStartup: snippetsCoordinator.startup,
        chordModifierClear: chordModifierClear,
        screenNameCheck: screenNameCheck
      ))
    // #5414 §3.2: the one holder of every driver. Everything below reaches a driver through
    // it; the locals above exist only to build it.
    let drivers = DictationDriverRoster(
      parakeet: parakeetDriver, whisper: whisperDriver, cohere: cohereDriver)

    // Phase F (#501) — `SetupCoordinator` needs `asrManager` + the Whisper
    // preload closure. `[weak drivers]` so it does not retain the Whisper driver.
    // The Whisper launch warm-up routes through the shared
    // `ensureEngineWarm(reason: .launch)` (gated by `SetupCoordinator` on
    // `setupState == .ready`, so it only fires for a downloaded model — never
    // an unprompted download for a non-opted-in user).
    let setup = SetupCoordinator(
      asrManager: asrManager,
      whisperSetup: whisper.setupService,
      // Fired from runDidFinishLaunching once the app is on screen. #3735: the
      // Whisper migration no longer reads `~/Documents` (the reason this was
      // deferred: a Files-and-Folders prompt before the app has drawn); it stays
      // deferred so its deletions and any download start after launch work, never
      // inside construction.
      runDocumentsMigration: { [weak whisperMigration] in
        await whisperMigration?.runLaunch()
      },
      preloadAction: { [weak drivers] in
        _ = await drivers?.driver(for: .whisper).ensureEngineWarm(reason: .launch)
        #if DEBUG
          // Re-check the SELECTED and ACTIVE backend, not just this driver's
          // own readiness (#2377, C1 repair). A backend switch mid-await can
          // leave this driver `.ready` while it is no longer the one a press
          // would actually route to — emitting on its readiness alone would
          // tell the harness the wrong engine warmed, recreating the exact
          // ColdPressGuard (#879) false alarm this marker exists to avoid.
          if settings.selectedBackend == .whisper,
            asrManager.activeBackendType == .whisper,
            drivers?.driver(for: .whisper).engineReadiness == .ready
          {
            OverlayFirstRenderMarkers.emitEngineReadyOnce()
          }
        #endif
      }
    )

    // PR10 of #763 — shared `HotkeyService`. One owner so the single instance
    // threads into `HotkeyController`, `PipelineSettingsSync`,
    // `DictationLifecycleCoordinator`, and `AppDelegate` termination.
    // #1175: the live telemetry sink is constructor-injected so it is in place
    // before `start()` runs any registration (heart-path + bootstrap ordering).
    // #2455 C1/C2: the SERVICE is still constructed here, at exactly this
    // position, so construction ORDER is unchanged. What the caller supplies is
    // the desktop-effect adapter it will use — the only part that touches the OS.
    // #1175: the live telemetry sink is constructor-injected so it is in place
    // before `start()` runs any registration (heart path + bootstrap ordering).
    let hotkeyService = HotkeyService(effects: makeHotkeyEffects(), telemetry: .live)
    chordModifierClear.gate = hotkeyService.modifierReleaseGate
    // #5005 §3.9: the one Record and translate eligibility, seeded from the cached model list
    // now, before `DictationRuntime` hands it to the hotkey wiring and before the launch
    // registration. Recomputed from the settings fanout below, the Ollama list commits it observes
    // itself, and app activation (`applicationDidBecomeActive`).
    let translateKeyEligibility = TranslateKeyEligibility(
      settings: settings, ollama: setup.ollamaSetup,
      requestOllamaRefresh: { [weak setup] in setup?.requestOffPageOllamaRefresh() })
    translateKeyEligibility.start()
    // #4532 D3: a returning Accessibility grant installs the missing keyboard listener at once.
    permissions.onAccessibilityGranted = { [weak hotkeyService] in
      hotkeyService?.accessibilityDidReturn()
    }
    // #4923: limited (Choose Apps) became full: replace the deaf listener once.
    permissions.onAccessibilityLimitCleared = { [weak hotkeyService] in
      hotkeyService?.accessibilityLimitCleared()
    }
    // #4532 W3'': real listener install results settle a repair restart's outcome.
    hotkeyService.onListenerInstalled = { [weak permissions] in
      permissions?.noteListenerInstalled()
    }
    // #4532 W1'': the listener's stuck streak feeds the one Accessibility warning state.
    hotkeyService.onAccessibilityStuckChanged = { [weak permissions] stuck in
      permissions?.setAccessibilityStuck(stuck)
    }
    // A listener retry that read Accessibility off refreshes the cached read (polling may be off).
    hotkeyService.onListenerSawAccessibilityDenied = { [weak permissions] in
      permissions?.refreshAccessibilityStatus()
    }

    // 2c: the Remove drain's engine-unload seam — assignable only now that the
    // driver (and its adapter) exist; the wiring that built the coordinator ran
    // before them. L1: the drain awaits this BEFORE the delivery deletion.
    // #3973 C3: EnviousMeet's own Turbo copy is freed too, before the bytes go, and it
    // starts no load until the deletion has finished.
    whisper.removal.unloadForRemoval = {
      [weak drivers, meetingWhisperEngine, importWhisperEngine] in
      await drivers?.driver(for: .whisper).unloadEngine()
      await meetingWhisperEngine.closeForRemoval()
      // #3147 PR3: Transcribe again with's own Whisper copy goes too; its decode then fails
      // and the old History text stays.
      await importWhisperEngine.closeForRemoval()
    }
    whisper.removal.finishRemoval = { [meetingWhisperEngine, importWhisperEngine] in
      await meetingWhisperEngine.reopenAfterRemoval()
      await importWhisperEngine.reopenAfterRemoval()
    }
    // ONE lookup, three readers: the polish-runtime eviction rule below, the
    // import page's privacy line, and the configuration an import freezes at
    // Start. Two of those are promises to the user about where their words went,
    // so they must not be able to disagree with the third.
    let ollamaRemoteness = PipelineSettingsSync.liveOllamaRemotenessLookup(setup.ollamaSetup)
    // #3105: one eligibility owner, one engine table. Each engine brings its
    // admitted base, the prompt its adapter was trained with and its runtime.
    let checkerEligibility = LearnedWordCheckerEligibility(
      delivery: modelDelivery,
      engines: [
        // #4473: one row per PUBLISHED EG-1 size, each with its own base and runtime.
        .egOne(.full): .init(
          base: egOneFull.registration, promptTemplateID: egOneFull.facts?.promptTemplateID,
          runtime: egOneFull.runtime, debugThreshold: nil),
        .egOne(.mini): .init(
          base: egOneMini.registration, promptTemplateID: egOneMini.facts?.promptTemplateID,
          runtime: egOneMini.runtime, debugThreshold: nil),
        .egOne(.micro): .init(
          base: egOneMicro.registration, promptTemplateID: egOneMicro.facts?.promptTemplateID,
          runtime: egOneMicro.runtime, debugThreshold: nil),
        .s1Mini: .init(
          base: s1BaseRegistration, promptTemplateID: s1Manifest?.promptTemplateID,
          runtime: s1MiniRuntime, debugThreshold: debugS1LearnedWordAdapter?.threshold),
      ],
      debugScriptedChecker: debugScriptedChecker)
    for runtime in [egOneFull.runtime] + egOneOtherSizes.map(\.wiring.runtime) {
      let report = EGOneTelemetryBridge.handler(engine: .egOne, size: runtime.modelID.size)
      runtime.onEvent = { event in
        report(event)
        Task { @MainActor in checkerEligibility.statusDidChange() }
      }
    }
    s1MiniRuntime.onEvent = { event in
      EGOneTelemetryBridge.handler(engine: .s1Mini)(event)
      Task { @MainActor in checkerEligibility.statusDidChange() }
    }
    // Founder 2026-09-26 (#3105): every INSTALLED engine gets its word check,
    // selected or not. Two triggers per engine: launch (EG-1's runs after its
    // upgrade pass above; S1-mini has none, so here) and the base's own
    // admission, which is what a first-time download of either engine reaches.
    // Selection and import activation never fetch.
    Task { await checkerEligibility.requestAdapterDownload(for: .s1Mini) }
    let runtimes: [LearnedWordCheckerEngine: LocalPolishRuntime] = [
      .egOne(.full): egOneFull.runtime, .egOne(.mini): egOneMini.runtime,
      .egOne(.micro): egOneMicro.runtime, .s1Mini: s1MiniRuntime,
    ]
    for engine in LearnedWordCheckerEngine.published {
      guard let checkerIdentity = modelDelivery.checkerRegistrations[engine]?.manifest.identity,
        let runtime = runtimes[engine]
      else { continue }
      // #4473: each checker follows ITS OWN model's admission. One identity for every EG-1
      // size would leave Mini and Micro without their word check after a first download.
      let baseIdentity = engine.baseIdentity(
        egOne: { size in
          switch size {
          case .full: egOneFull.registration?.manifest.identity
          case .mini: egOneMini.registration?.manifest.identity
          case .micro: egOneMicro.registration?.manifest.identity
          }
        },
        s1Mini: s1BaseRegistration?.manifest.identity)
      // Act on admission EDGES only. A runtime refresh can re-adopt the base,
      // which republishes `.admitted`; acting on every event would request the
      // checker again and refresh the runtime again (confirming review of #3227).
      let edges = AdmissionEdges()
      Task {
        await modelDelivery.controller.addStateObserver { identity, state in
          let admitted: Bool
          if case .admitted = state { admitted = true } else { admitted = false }
          if identity == baseIdentity {
            guard edges.changed(identity, admitted: admitted), admitted else { return }
            Task { @MainActor in await checkerEligibility.requestAdapterDownload(for: engine) }
            return
          }
          guard identity == checkerIdentity else { return }
          let admissionChanged = edges.changed(identity, admitted: admitted)
          Task { @MainActor in
            // The Dictionary row follows every step of the download; the
            // server restarts only when admission itself turns on or off.
            checkerEligibility.statusDidChange()
            if admissionChanged { runtime.adapterAvailabilityDidChange() }
          }
        }
      }
    }
    let settingsSync = PipelineSettingsSync(
      drivers: drivers,
      audioCapture: audioCapture,
      asrManager: asrManager,
      hotkeyService: hotkeyService,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      egOneRuntime: egOneRuntime,
      additionalRuntimes: egOneOtherSizes.map(\.wiring.runtime),
      s1MiniRuntime: s1MiniRuntime,
      checkerSelectionProvider: { [checkerEligibility] model, language in
        await checkerEligibility.selection(model: model, language: language)
      },
      ollamaRemotenessLookup: ollamaRemoteness,
      importPinnedLocalModel: {
        fileImportCoordinatorForGates?.pinnedLocalPolishModel
          ?? transcriptRetranscriptionForGates?.heldRun?.configuration.localPolishModel
          ?? historyRepolishForGates?.heldRun?.configuration.localPolishModel
      },
      summaryPinnedLocalModel: { [localPolishRuntimes] in
        localPolishRuntimes.summaryHeldModel
      },
      importPinnedOllamaModel: {
        fileImportCoordinatorForGates?.pinnedOllamaModel
          ?? transcriptRetranscriptionForGates?.heldRun?.configuration.ollamaModel
          ?? historyRepolishForGates?.heldRun?.configuration.ollamaModel
      },
      summaryPinnedOllamaModel: { meetingSummariesForEviction?.summaryPinnedOllamaModel },
      // #3853 (#4360): only summary WORK keeps a summary model wanted, never the setting: each
      // attempt from its start to its end, plus the selected model while a final pass runs.
      summaryOllamaDemand: {
        var demand = meetingSummariesForEviction?.ollamaSummaryDemand ?? []
        if meetingCoordinatorForEviction?.processing != nil,
          let selected = OllamaConnector.effectiveOllamaModel(
            provider: settings.effectiveMeetingSummaryLLMProvider,
            model: settings.effectiveMeetingSummaryLLMModel)
        {
          demand.insert(selected)
        }
        return demand
      },
      outputClassifierHolder: outputClassifierHolder,
      loadOutputClassifier: { [outputClassifierHolder] in
        WisprBootstrapper.prewarmOutputClassifier(holder: outputClassifierHolder)
      },
      // #3853: the same held-engine-plus-frozen-provider read the word check uses (#3289).
      importPinnedPolishProvider: {
        guard
          fileImportCoordinatorForGates?.isEngineHeld == true
            || transcriptRetranscriptionForGates?.isEngineHeld == true
            || historyRepolishForGates?.heldRun != nil
        else { return nil }
        return fileImportRunnerForGates?.frozenLLMProvider
      }
    )
    settingsSync.localPolishSleepIdle = localPolishSleepIdle
    settingsSync.applyInitialSettings(settings)
    // #3242: the word check for polish engines without their own. Held by the eligibility
    // owner (its only reader); driven by the Dictionary switch and both engine choices.
    let wordCheck = WordCheckRuntime(
      delivery: modelDelivery,
      isDictionaryEnabled: { [weak settings] in settings?.wordCorrectionEnabled ?? false },
      areLearnedFixesEnabled: { [weak settings] in settings?.fixLearnedWords ?? false },
      someEngineLacksOwnChecker: { [weak settings] in
        guard let settings else { return false }
        return !LearnedWordCheckerEngine.hasOwnChecker(settings.llmProvider)
          || !LearnedWordCheckerEngine.hasOwnChecker(settings.effectiveFileImportLLMProvider)
      },
      isOnboardingComplete: { [weak settings] in settings?.onboardingState == .completed })
    wordCheck.onStatusChange = { [checkerEligibility] in checkerEligibility.statusDidChange() }
    checkerEligibility.wordCheck = wordCheck
    settingsSync.onWordCheckInputsChanged = { [weak wordCheck] in
      wordCheck?.refresh(trigger: .settingsChanged)
    }
    settingsSync.onWordCheckWorkFinished = { [weak wordCheck] in wordCheck?.workFinished() }

    // #1988: the live-preview limb, wired ONLY to the overlay. See the installer.
    //
    // **This runs BEFORE the director now** (#2292 C2) and hands back a bridge
    // rather than pushing providers into an overlay that had to already exist.
    let livePreviewInstallation = LivePreviewInstaller.install(
      capture: audioCapture, settings: settings,
      settingsSync: settingsSync, modelDelivery: modelDelivery,
      recordingFixLearnedWords: { [weak drivers] in
        // The first driver, in roster order, with a take in flight.
        drivers?.all.lazy.compactMap { $0.currentSessionConfig?.fixLearnedWords }.first
          ?? settings.fixLearnedWords
      })
    let livePreview = livePreviewInstallation.coordinator

    // **The director is constructed HERE, roughly 360 lines below where it used
    // to be, and this is the whole point of C2.** Its Live Preview seams are now
    // required at construction, and they cannot exist any earlier: the installer
    // needs `audioCapture` and `settingsSync`, and `PipelineSettingsSync` is
    // downstream of both ASR pipelines. So the director moved to its
    // dependencies rather than its dependencies moving to it.
    //
    // Nothing outside this function can observe the move: `EnviousWisprApp`
    // completes `WisprBootstrapper()` before `appDelegate.attach(bootstrapper:)`,
    // so the director exists before any lifecycle callback, any scene, or any
    // recording. Its own `init` creates no panel, hosting view, status item or
    // task.
    let recordingOverlay = OverlayDirector(
      host: overlayHost,
      position: { settings.overlayPillPosition },
      accessibilityEligibility: OverlayAccessibilityEligibility(
        warningDismissed: { [weak permissions] in
          permissions?.accessibilityWarningDismissed ?? false
        }),
      livePreview: livePreviewInstallation.bridge,
      // Grant leaves the router in C2, captured STRONGLY on purpose. The
      // router's targets were weak because they were settable and their feature
      // owners anchored them; a REQUIRED construction argument has the opposite
      // obligation — a weak capture reintroduces the silent failure this
      // parameter exists to make unspellable, where the button renders and
      // reaches nobody.
      //
      // No cycle: `PermissionsService` lives in `EnviousWisprServices`, which is
      // downstream of this module and cannot name `OverlayDirector` — zero hits.
      // Its one callback has a single assignment (`MenuBarController.swift:76`)
      // and that captures weakly. `WisprBootstrapper` owns the service for the
      // app's lifetime regardless.
      grantAccessibility: { _ = permissions.requestAccessibilityAccess() },
      // #2549: the notice pill's "Open Settings" button, on the SAME shared
      // owner Part 2 of #2549 already gave the Settings page and onboarding.
      openMicrophoneSettings: {
        Task { await permissions.requestMicrophoneAccessOrOpenSettings() }
      },
      // #4601: the not-responding notice's "How to fix" opens the help section in the browser.
      openMicrophoneHelp: {
        NSWorkspace.shared.open(DictationNarrator.microphoneNotRespondingHelpURL)
      },
      // #2664: the silent-take advisory names the multi-input device the user
      // would find selected in Settings right now. Same device rule as the
      // settings row (`InputSocket.socketDevice`), same strong captures as the
      // closures beside it — the bootstrapper owns both for the app's lifetime.
      advisoryHint: { reason in
        MultiInputAdvisoryHint.make(
          reason: reason,
          socketDevice: InputSocket.socketDevice(
            preferredInputDeviceIDOverride: settings.preferredInputDeviceIDOverride,
            devices: audioDeviceList.availableInputDevices,
            // #4021 / #4934: presentation-only socket hint stays aligned with the Settings picker's
            // display facts (`snapshotState.snapshot`), without relaxing `.current` routing checks.
            resolvedAutoInputDeviceID: {
              audioDeviceList.snapshotState.snapshot?.resolvedAutoDeviceID
            }))
      },
      // **THE SEAM PHASE 3 LEFT, NOW SPENT** (#2376 Phase 4, C6). It is a closure
      // so that it can be: the director lives for the app's lifetime, so a stored
      // pair would freeze the user's choice at launch — a picker would appear to
      // work, change nothing, and only take effect after a relaunch.
      //
      // Phase 3 returned a constant and predicted that Phase 4 would replace this
      // closure's BODY and nothing else: not `PillCatalog.entry`, not
      // `DesignResolution`, not the call site, not where the director resolves
      // capability. That held — this is the only line of composition that moved.
      //
      // `settings` is captured strongly, exactly as `position:` above captures it,
      // and the bootstrapper owns both for the app's lifetime so there is no
      // cycle. Every party is already `@MainActor`, so there is no hop and nothing
      // to make `Sendable`.
      selections: {
        PillDesignSelections(
          withoutWords: settings.recordingPillDesignWithoutWords,
          withWords: settings.recordingPillDesignWithWords)
      })
    // #2377 Phase 6 C4: stored immediately so `applicationDidFinishLaunching()`
    // can reach it later. Every use below this line keeps reading the bare
    // `recordingOverlay` identifier, which still resolves to this same local —
    // Swift resolves an unqualified name to the innermost declaration in
    // scope, and the local shadows the property for the rest of `init`.
    self.recordingOverlay = recordingOverlay
    // #3106 PR B: the late clipboard notice can present from here on. Held strongly by both
    // drivers' callbacks; the director is held weakly by the notice.
    retainedPasteNotice.connect(recordingOverlay)
    // #5005: a take's own driver says whether its translation failed (its last take only).
    retainedPasteNotice.isUntranslatedTake = { [weak drivers] takeID in
      drivers?.all.contains { driver in
        driver.lastTakeID == takeID && driver.lastPolishNotice?.isTranslationFailure == true
      } ?? false
    }
    // #3546 A3: the Parakeet Ultra upgrade's downloading and ready pills. Only with the Ultra
    // target is there an upgrade to show. Chained after the telemetry observer the delivery
    // home installed, which keeps receiving every outcome first.
    if let ultraCacheKey = parakeetUpgrade.upgradeTargetCacheKey {
      let upgradePills = ParakeetUpgradePillPresenter(
        overlay: recordingOverlay, targetCacheKey: ultraCacheKey,
        isUltraReady: { [settings, asrManager, parakeetUpgrade] in
          settings.selectedBackend == .parakeet && asrManager.activeBackendType == .parakeet
            && asrManager.isModelLoaded && parakeetUpgrade.presentedModel == .ultra
        })
      let upstreamOutcome = parakeetUpgrade.onOutcome
      parakeetUpgrade.onOutcome = { outcome in
        upstreamOutcome?(outcome)
        upgradePills.observe(outcome)
      }
      let upstreamBackground = parakeetUpgrade.onBackgroundUpgradeChanged
      parakeetUpgrade.onBackgroundUpgradeChanged = { state in
        upstreamBackground?(state)
        upgradePills.backgroundUpgradeChanged(state)
      }
    }
    // #4845 LIFE-5: the one "AI polish download complete" pill, for a download this process
    // completed (Setup's Skip ahead or Settings). Held by the onboarding completion below.
    let polishDownloadPills = PolishDownloadPillPresenter(
      overlay: recordingOverlay,
      inputs: .init(
        sources: { [localPolishRuntimes] in localPolishRuntimes.all },
        setupComplete: { [settings] in settings.onboardingState == .completed },
        summaryHoldsServer: { [localPolishRuntimes] in localPolishRuntimes.summaryHeldModel != nil
        },
        modelName: { model in
          if let size = model.size { return EGOneSizeCardCopy.title(size) }
          return model.provider.displayName
        },
        schedule: PolishDownloadPillPresenter.mainActorSchedule))
    polishDownloadPills.start()

    // #996 chunk 5h: composed here because every collaborator it needs already
    // exists (settings, the word list, the packs, the overlay director, the
    // paste registry) and `settings.onChange` below needs it.
    // #5673: the app's one dictionary model. It loads at the first question, never at launch.
    let learnAvailability = LearnFromEditsAvailability()
    let dictionaryJudge = DictionaryJudge(
      resourceURL: Bundle.main.resourceURL,
      onUnavailable: LearnFromEditsWiring.judgeUnavailableHandler(availability: learnAvailability))
    let learnFromEdits = LearnFromEditsWiring(
      settings: settings,
      customWords: customWordsCoordinator,
      packs: vocabularyPackManager,
      overlay: recordingOverlay,
      pasteCompletionRegistry: pasteCompletionRegistry,
      judge: dictionaryJudge,
      availability: learnAvailability,
      telemetry: WisprBootstrapper.learnFromEditsTelemetrySink())
    self.learnFromEdits = learnFromEdits

    // #2376 C7: the Appearance page's window onto the pill. Built HERE because
    // this is where the live-preview bridge already is, so the picker reads the
    // same capability the director does rather than re-deriving one.
    let pillAppearance = PillAppearanceModel(
      settings: settings, capability: livePreviewInstallation.bridge.wordsCapability)
    // Removal suppression is the one capability input no settings key records, so
    // it has to be pushed. Weak, for the reason every other hook into this limb is
    // weak: a settings page must never be what keeps it alive.
    livePreview.onWordsCapabilityMayHaveChanged = { [weak pillAppearance] in
      pillAppearance?.capabilityDidChange()
    }

    // #1701 Chunk 2: bulk-import-enrichment producer, a sibling of
    // `contactsImportCoordinator` on the same alias-suggester permit lane.
    // Moved down with the director (#2292 C2). Construction and scanning are both
    // unconditional: without this wiring `onImportCommitted` stays nil and a
    // committed import never enriches.
    //
    // The WHOLE block moves because `presentStatus` closes over
    // `recordingOverlay`; leaving it above the director would need the mutable
    // forward-reference shape this chunk removes. `requestDrain()` stays after
    // both callbacks and before `wireCustomWords`, unchanged from before the
    // move — its MainActor task cannot run until this synchronous initializer
    // yields, which it does not do before returning.
    let bulkImportEnrichmentCoordinator = BulkImportEnrichmentCoordinator(
      customWords: customWordsCoordinator,
      aliasSuggester: customWordsCoordinator.aliasSuggester,
      presentStatus: { [weak recordingOverlay] message in
        recordingOverlay?.present(.importStatus(message: message))
      })
    customWordsCoordinator.onImportCommitted = { [weak bulkImportEnrichmentCoordinator] in
      bulkImportEnrichmentCoordinator?.requestDrain()
    }
    customWordsCoordinator.cancelBulkImportEnrichment = {
      [weak bulkImportEnrichmentCoordinator] in
      bulkImportEnrichmentCoordinator?.cancel()
    }
    bulkImportEnrichmentCoordinator.requestDrain()

    // #1224 (#1543): the VAD source reports a typed readiness FACT when the
    // bundled model can't load. The App shell emits a typed in-panel notice and
    // `DictationNarrator` owns the user-facing sentence (#1567). The notice
    // no-ops when no recording panel is showing.
    //
    // `vadSource` itself stays where it is built, above; only this BINDING moved
    // down with the director. The notice can only fire during a recording, which
    // cannot start until bootstrap returns, so no reachable interval exists where
    // it is unbound.
    // Share one closure between VAD production and DEBUG staging so both exercise
    // the same notice and expiry path.
    let presentAutoStopUnavailableNotice: @MainActor () -> Void = { [weak recordingOverlay] in
      recordingOverlay?.update(.inPanelNotice(.autoStopUnavailable, dismissAfter: 4.0))
    }
    vadSource.onAutoStopUnavailableNotice = presentAutoStopUnavailableNotice
    #if DEBUG
      DebugOverlayStaging.presentAutoStopUnavailableNotice = presentAutoStopUnavailableNotice
    #endif

    // Custom-words propagator wiring (seed → register consumers → install
    // `onWordsChanged`). Phase D (#496). `wireCustomWords` strong-captures the
    // propagator so its lifetime is anchored to `customWordsCoordinator`.
    wireCustomWords(
      propagator: customWordsPropagator,
      initialWords: customWordsCoordinator.customWords,
      // Per driver in roster order: its corrector, then its learned-word check.
      correctorConsumers: drivers.all.flatMap { driver -> [any CorrectorVocabularyConsumer] in
        [driver.wordCorrection, driver.learnedWordCheck]
      } + [
        // #1988: the preview corrects displayed text with the SAME lane, so a
        // user's own names do not visibly mangle while the pasted text is fixed.
        livePreview
      ],
      polishConsumers: drivers.all.map { driver -> any PolishVocabularyConsumer in
        driver.llmPolish
      },
      coordinator: customWordsCoordinator,
      packManager: vocabularyPackManager
    )

    // #628 snippet wiring. TWO drivers, and seeding one is half the job — the same shape the
    // custom-words wiring above has to satisfy. Seed both now, then republish on every change
    // so a snippet saved mid-session is live on the next dictation without a relaunch.
    //
    // KNOWN LIMIT, stated rather than claimed away: this replaces the vocabulary on the live
    // step, so a snippet edited WHILE a dictation is in flight applies to that take. The step's
    // own header used to call this a per-take freeze, and that was an overclaim — corrected
    // there. It matches how custom words already behave (`CustomWordsPropagator` can replace
    // `correctorVocabulary` mid-session, which `KernelFinalizationWiring` says out loud), and
    // the outcome is that the user's NEWEST snippet wins rather than any data being wrong.
    // A real record-start freeze is a separate change with a hook recording does not have yet.
    //
    // Recovery is wired separately, at `RecoverySpoolReplayer`'s `currentSnippets` provider,
    // because that processor is built per replay.
    let seedSnippets: @MainActor (SnippetVocabulary) -> Void = { [drivers] vocabulary in
      for driver in drivers.all { driver.snippetExpansion.snippetVocabulary = vocabulary }
    }
    seedSnippets(snippetsCoordinator.vocabulary)
    snippetsCoordinator.onVocabularyChanged = seedSnippets

    // Restore persisted backend selection synchronously (no race with first record).
    asrManager.setInitialBackendType(settings.selectedBackend)
    SentryBreadcrumb.updateASRBackend(settings.selectedBackend.rawValue)
    ASRModelScopeOwner.shared.activate(settings.selectedBackend)

    // #1173: settings-change telemetry observer. `emitBaseline` re-emits the
    // comprehensive `settings.snapshot` at onboarding-completion (fixes the
    // first-run gap for a long-running app). Built before the funnel is wired.
    // #2997: one builder for both emission points (launch, via the lifecycle coordinator,
    // and onboarding completion, via the settings funnel). The snippet state rides as two
    // closures so the builder depends on one coordinator type.
    let standingSnapshotBuilder = StandingSnapshotBuilder(
      settings: settings, keychainManager: keychainManager,
      customWordsCoordinator: customWordsCoordinator, permissions: permissions,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      snippetsCount: { [snippetsCoordinator] in snippetsCoordinator.snippets.count },
      snippetsKeywordIsDefault: { [snippetsCoordinator] in
        snippetsCoordinator.keyword == SnippetVocabulary.defaultKeyword
      },
      afterSnippetStartup: { [snippetsCoordinator] emit in
        snippetsCoordinator.afterStartupPublished(emit)
      })
    let settingsChangeTelemetry = SettingsChangeTelemetry(
      settings: settings,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      emitBaseline: { standingSnapshotBuilder.emit() })
    // #1173: drain a pending settings delta before any telemetry flush (quit /
    // update-relaunch) so a change made inside the debounce window isn't lost.
    TelemetryService.shared.onBeforeFlush = { [weak settingsChangeTelemetry] in
      settingsChangeTelemetry?.flush()
    }

    // PR-B.2 of #763: window-lifecycle home, and since #2480 the sole owner of the
    // Dock policy. **Built HERE, before `settings.onChange` and Sparkle, because both
    // report to it** (the "Show app in Dock" switch, the update dialog). Its inputs,
    // `presentationEffects` and `settings`, already exist, so this is a reorder, not
    // a late-bound seam: same reasoning as `MenuBarController` below.
    let appWindowCoordinator = AppWindowCoordinator(
      application: presentationEffects.application,
      // Strong: `settings` holds no reference back to the coordinator, and a nil fallback
      // would be a second copy of the default, which lives only in `SettingsDefaultValues`.
      showInDock: { [settings] in settings.showInDock },
      isOnboardingComplete: { [weak settings] in
        settings?.onboardingState == .completed
      }
    )

    // #1480: late-binding bridge so this early-assigned onChange closure can
    // forward setting-change facts to the (later-constructed) presenter.
    let bluetoothAwarenessPresenterHolder = BluetoothAwarenessPresenterHolder()
    // #3438: the same late binding for the setup-warning monitors (dictation's and, #4321, the
    // summary engine's), built further down. Their configuration and eligibility move here,
    // synchronously, never only by later observation.
    let polishSetupMonitorHolder = PolishSetupMonitorHolder()
    let remoteDesktopDiscoveryHolder = RemoteDesktopDiscoveryPresenterHolder()
    let menuBarControllerHolder = MenuBarControllerHolder()
    // #3289 §8b: the same late binding for the idle-memory observer, built further down; a usage
    // metrics change restarts its idle stretch.
    weak var idleMemoryObserverForSettings: IdleMemoryObserver?
    weak var fastBluetoothForSettings: FastBluetoothCoordinator?
    // #3147: the same late binding for recording retention, built with the meetings below.
    weak var recordingRetentionForSettings: RecordingRetention?

    settings.onChange = {
      [
        weak settingsSync, weak settings, weak settingsChangeTelemetry,
        bluetoothAwarenessPresenterHolder, weak egOneCoordinator = egOneUpgrade?.coordinator,
        weak learnFromEdits, weak appWindowCoordinator, polishSetupMonitorHolder,
        remoteDesktopDiscoveryHolder, menuBarControllerHolder, meetingBox, weak drivers,
        asrManager, weak translateKeyEligibility, weak chatGPTAccount
      ] key
      in
      guard let settingsSync, let settings else { return }
      settingsSync.handleSettingChanged(key, settings: settings)
      fastBluetoothForSettings?.settingsChanged(key)
      // #3438, #4321: dictation's and the summary engine's setup monitors, then (#5005 §3.9) the
      // Record and translate eligibility, after the sync applied a provider or model change (it may
      // mirror the model). The order is the helper's: see `TranslateKeyEligibility.settingChanged`.
      TranslateKeyEligibility.settingChanged(
        key, monitors: polishSetupMonitorHolder, eligibility: translateKeyEligibility)
      if key == .openAIAuthMode {
        // #5394: switching the credential starts the plan afresh, so an old limit does not stick.
        Task {
          await ChatGPTSessionStore.shared.clearBlock()
          await chatGPTAccount?.refreshModels()
        }
      }
      if key == .shareUsageMetrics {
        idleMemoryObserverForSettings?.usageMetricsChanged()
        // #5498: an attempt that saw sharing off is never sent, even if it is back on later.
        if !settings.shareUsageMetrics { fileImportCoordinatorForGates?.discardJourneyTelemetry() }
      }
      // #3147: a committed keep period or a threshold change is applied by the next sweep, now.
      switch key {
      case .dictationRecordingRetention, .meetingRecordingRetention,
        .recordingStorageWarningThreshold, .recordingThresholdBehavior:
        recordingRetentionForSettings?.settingsChanged()
      default: break
      }
      // #5073: withdraw the remote desktop discovery card immediately if auto-paste is enabled or
      // global automatic pasting is turned off.
      if key == .remoteDesktopPasteMode || key == .automaticDictationPasteEnabled {
        remoteDesktopDiscoveryHolder.presenter?.reconcile()
      }
      // #1173: emit coalesced settings.changed deltas (fire-and-forget, never
      // throws/awaits into the setter path).
      settingsChangeTelemetry?.handle(key)
      // #996: the learn-from-edits toggle reaches the watcher (cancels a live
      // watch on off; re-read at every boundary otherwise). #5673: off also lets the
      // dictionary model go.
      learnFromEdits?.settingChanged(key, settings: settings)
      // #2480: the Dock switch takes effect now, not at the next window close.
      if key == .showInDock {
        appWindowCoordinator?.refreshActivationPolicy(excluding: nil)
      }
      // #4248: "Leave my voice out when I'm muted" applies to a recording in progress at once.
      if key == .meetingFollowsCallMute {
        meetingBox.coordinator?.muteFollowingChanged()
      }
      if key == .meetingOnboardingComplete || key == .meetingSummaryLLMProvider {
        modelDelivery.refreshEGMAutoDownload()
      }
      if key == .meetingSummaryLLMProvider, settings.effectiveMeetingSummaryLLMProvider != .egM {
        Task { @MainActor in
          await meetingBox.coordinator?.summaries?.resumeAfterModelDownload()
        }
      }
      // #5034: call-detection setting changes arm or park the demand-driven presentation clock.
      if key == .meetingOnboardingComplete || key == .meetingCallDetection
        || key == .meetingCallAppsOff || key == .meetingCallNoCounts
        || key == .meetingCallFirstTipShown
      {
        meetingBox.callDetection?.settingsChanged()
      }
      // #3441: the update-alert switch changes the menu bar icon now.
      if key == .showMenuBarUpdateAlert {
        menuBarControllerHolder.controller?.updateIcon()
      }
      // #1047: appearance is a view-shell concern (no pipeline sync) — apply it
      // to NSApp here so both the menu and the Settings picker take effect live.
      if key == .appearance {
        AppearanceController.apply(settings.appearancePreference)
      }
      // #832/#913 PR8, #3853: a polish-provider change loads or releases the output classifier
      // inside `settingsSync.handleSettingChanged` above (`reconcileOutputClassifierDemand`).
      // #2096: EG-1's automatic model upgrade stands aside while first-run setup runs, so the
      // heart's model download owns the bandwidth. `runLaunch` fires once at bootstrap, so
      // without this the deferral would mean "never until relaunch" rather than "later".
      // #3242: the word check needs first-run setup done, so every onboarding change (completion,
      // or a Diagnostics reset) re-evaluates its download and residency.
      if key == .onboardingState {
        checkerEligibility.wordCheck?.refresh(trigger: .onboardingChanged)
      }
      if key == .onboardingState, settings.onboardingState == .completed {
        Task {
          guard await egOneCoordinator?.onboardingDidComplete() == true else { return }
          egOneRuntime.activateAfterAutomaticReplacementIfNeeded()
        }
        // #3546 E22: a held background Parakeet upgrade starts now.
        parakeetUpgrade.onboardingDidComplete()
        // #4845 LIFE-5: a download-complete pill held back during Setup can show now.
        polishDownloadPills.attempt()
        // #4528: launch skips the speech warm until Setup completes (LaunchEngineWarm), so
        // completion warms instead. Setup usually left the engine warm already (this joins or
        // no-ops); after a completion restored on relaunch, or Skip practice while Practice
        // was still preparing, it is what keeps the first dictation from starting cold.
        Task { [weak drivers, weak speechModels] in
          // #4578: a missing engine is not warmed (a warm of a missing Parakeet downloads it).
          let model = settings.selectedSpeechModel
          guard
            LaunchEngineWarm.allowed(selectedBackend: model.family, onboardingState: .completed),
            await speechModels?.freshInstalled(model: model) == true,
            settings.selectedSpeechModel == model, asrManager.activeBackendType == model.family
          else { return }
          _ = await drivers?.driver(for: model.family).ensureEngineWarm(reason: .onboarding)
        }
      }
      // #1480: tips on/off, input-device change, and onboarding completion each
      // re-evaluate the Bluetooth card (dismiss/suppress, route re-check, or first
      // surface after onboarding). Deferred to the next run-loop cycle because the
      // input picker writes `preferredInputDeviceIDOverride` and
      // `selectedInputDeviceUID` as a synchronous PAIR (AudioSettingsView), so a
      // reconcile on the first write would read a half-updated selection (cloud
      // review P2). Deferring coalesces the pair into one evaluation over the
      // settled state; the second fires and no-ops.
      switch key {
      case .showBluetoothTips, .fastBluetoothByDeviceUID, .preferredInputDeviceIDOverride, .selectedInputDeviceUID,
        .onboardingState:
        DispatchQueue.main.async {
          bluetoothAwarenessPresenterHolder.presenter?.reconcile(trigger: .settingChanged)
        }
      default:
        break
      }
    }

    // Pre-load the selected backend's model in the background to eliminate
    // cold-start delay. Parakeet: shared warm-up via the active driver.
    // Whisper: observation-based (waits for setupState to become .ready
    // first, then `preloadAction` → `ensureEngineWarm`).
    // #3546 row T: Settings' Try again loads right after the granted cycle,
    // through the same guarded warm-up, only while Parakeet is selected and
    // active.
    modelDelivery.warmParakeetAfterExplicitRetry = { [weak drivers, asrManager] in
      guard settings.selectedBackend == .parakeet,
        asrManager.activeBackendType == .parakeet
      else { return }
      _ = await drivers?.driver(for: .parakeet).ensureEngineWarm(reason: .explicitRetry)
    }

    // #4837: a Parakeet download admitted while the app runs loads the engine now. Setup warms
    // itself and launch skips the warm until Setup ends, so this runs only after Setup finished.
    modelDelivery.warmParakeetAfterAdmission = { [weak drivers, asrManager] in
      guard
        LaunchEngineWarm.allowedAfterDownload(
          selectedBackend: settings.selectedBackend, activeBackend: asrManager.activeBackendType,
          onboardingState: settings.onboardingState)
      else { return }
      _ = await drivers?.driver(for: .parakeet).ensureEngineWarm(reason: .afterDownload)
    }

    if LaunchEngineWarm.allowed(
      selectedBackend: settings.selectedBackend, onboardingState: settings.onboardingState)
    {
      let launchModel = settings.selectedSpeechModel
      let launchEngine = launchModel.family
      // #3546: launch is a model-selection point.
      if launchEngine == .parakeet { parakeetUpgrade.markSelectionPoint() }
      Task { [weak drivers, weak speechModels] in
        // #4578: the initial installation read settles first; a missing engine is not warmed.
        guard await speechModels?.freshInstalled(model: launchModel) == true else { return }
        // Discard the outcome so the Task's Success type stays Void
        // (`EngineWarmupOutcome` does not declare Sendable conformance).
        _ = await drivers?.driver(for: launchEngine).ensureEngineWarm(reason: .launch)
        #if DEBUG
          // Same re-check as the Whisper path, mirrored: the SELECTED and
          // ACTIVE backend, not just this driver's own readiness (#2377, C1
          // repair).
          if settings.selectedBackend == launchEngine,
            asrManager.activeBackendType == launchEngine,
            drivers?.driver(for: launchEngine).engineReadiness == .ready
          {
            OverlayFirstRenderMarkers.emitEngineReadyOnce()
          }
        #endif
      }
    }

    let navigationCoordinator = NavigationCoordinator()
    let chatGPTSignIn = ChatGPTSignInCoordinator(
      account: chatGPTAccount,
      dependencies: .init(showSettings: {
        [weak appWindowCoordinator] in appWindowCoordinator?.showWindow()
      }))
    // #1386 PR-2: the one door to whichever engine is active, for the callers
    // that never used the normal dictation doors — crash recovery, Diagnostics,
    // and since #2648 file import, which needs the engine the user picked on the
    // speech model page rather than the one the manager happens to own.
    let activeEngine = ActiveEngineOperation.live(
      asrManager: asrManager, parakeetUpgrade: parakeetUpgrade,
      whisperBackend: whisperBackend, cohereBackend: cohereBackend)

    // The benchmark is a FOURTH workload on the one inference slot, so it takes
    // the same claim a dictation, a replay and an import take. Built here rather
    // than inside `DiagnosticsCoordinator`, which should not know about the
    // pipeline: its job is owning the surface.
    let diagnosticsCoordinator = DiagnosticsCoordinator(
      benchmark: BenchmarkSuite(
        engineMutationScope: engineMutationScope, engineLease: engineLease,
        isEngineSwitching: { engineCoordinatorForRecoveryGate?.isSwitching ?? false },
        // #4578: both speed-test entry points load through `ensureModelLoaded`; the job
        // decision runs there first. The active engine is the one the test loads.
        missingEngineLabel: { [weak speechModels, asrManager, drivers] in
          guard let speechModels else { return nil }
          let engine = asrManager.activeBackendType
          guard await !speechModels.admits(.benchmark, requested: engine) else { return nil }
          return drivers.driver(for: engine).engineDisplayName
        }))

    // **Two arguments, and no self-reference problem to solve** (#2292 C3).
    // This used to hand over three closures, one of which resolved the chip's
    // buttons through the router BECAUSE the presenter they belonged to did not
    // exist yet. The buttons now ride on the chip's own request, which the
    // presenter builds in a method, so `self` is simply in scope.
    let languageSuggestionPresenter = LanguageSuggestionPresenter(
      overlay: recordingOverlay,
      onLanguageAccepted: OverlayChipWiring.acceptedLanguage(settings: settings)
    )
    // Wires the `LanguageDetector` actor's passive-chip callback to the
    // presenter. The presenter is captured directly (App-lifetime `@State`).
    Task {
      await languageDetector.setPassiveChipHandler {
        @Sendable (trigger: PassiveChipTrigger) in
        Task { @MainActor in
          languageSuggestionPresenter.bufferTrigger(trigger)
        }
      }
    }

    let updateCoordinatorHolder = UpdateCoordinatorHolder()
    let sparkleUpdateController = SparkleUpdateController(
      holder: updateCoordinatorHolder, updateDialogPresenter: appWindowCoordinator)

    // #1019: event-driven update-discovery triggers (wake / network). Data-free
    // — it reads `updateCoordinator` lazily (nil until `startUpdater()`), so it
    // tolerates being constructed before Sparkle boots.
    let updateTriggerCoordinator = UpdateTriggerCoordinator(
      onTrigger: { [weak sparkleUpdateController] trigger in
        sparkleUpdateController?.updateCoordinator?.checkForUpdatesProactively(trigger: trigger)
      })

    let liveRecordingState = LiveRecordingState(
      drivers: drivers,
      audioCapture: audioCapture,
      asrManager: asrManager
    )
    // #1063 PR2: crash-recovery owner. The per-orphan replayer (decrypt →
    // transcribe → polish → save) is built from existing app deps; the coordinator
    // owns the launch scan, the recording gate, dedup, and cleanup routing. The
    // key store + spool-store factory are shared so arm/recover/cleanup agree on
    // backend + paths.
    let recoveryKeyStore = RecoveryKeyStore()
    let recoverySpoolReplayer = RecoverySpoolReplayer(
      activeEngine: activeEngine,
      keyStore: recoveryKeyStore,
      makeSpoolStore: makeRecoverySpoolStore,
      transcriptStore: transcriptStore,
      transcriptCoordinator: transcriptCoordinator,
      keychainManager: keychainManager,
      localPolishers: localPolishers,
      outputClassifierHolder: outputClassifierHolder,
      egOneRuntime: egOneRuntime,
      additionalLocalRuntimes: additionalLocalRuntimes,
      s1MiniRuntime: s1MiniRuntime,
      checkerSelectionProvider: { [checkerEligibility] model, language in
        await checkerEligibility.selection(model: model, language: language)
      },
      // #3289: start loading the word check behind the recovered recording's transcription when
      // its frozen polish engine uses it (the model is no longer loaded at launch).
      // #3853: and the output classifier counts the replay as a consumer, by the same provider.
      onReplayWillTranscribe: {
        [weak checkerEligibility, weak settingsSync, settings] provider, allowsLearnedFixes in
        checkerEligibility?.wordCheck?.recoveryStarted(
          needsWordCheck: allowsLearnedFixes && !LearnedWordCheckerEngine.hasOwnChecker(provider))
        settingsSync?.outputClassifierRecoveryStarted(provider: provider, settings: settings)
      },
      onReplayFinished: {
        [weak checkerEligibility, weak settingsSync, settings] provider, allowsLearnedFixes in
        checkerEligibility?.wordCheck?.recoveryFinished(
          needsWordCheck: allowsLearnedFixes && !LearnedWordCheckerEngine.hasOwnChecker(provider))
        settingsSync?.outputClassifierRecoveryFinished(provider: provider, settings: settings)
      },
      // #4578: replay never downloads a missing engine; it ends through the terminal refusal.
      activeEngineMissing: { [weak speechModels, asrManager] in
        guard let speechModels else { return nil }
        let model = activeCohereSize.activeModel(family: asrManager.activeBackendType)
        return await speechModels.admits(.recoveryReplay, model: model) ? nil : model.family
      },
      activeEngineFamily: { [asrManager] in asrManager.activeBackendType },
      // Best-effort: the snapshot carries only the custom-words version, so recovery
      // applies the user's CURRENT words (pack terms omitted) — normal-quality, not
      // byte-exact. `+ 1` keeps the cache generation non-zero so terms take effect.
      currentCloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      currentOpenAIAuth: { [settings] in settings.openAIAuthMode },
      currentVocabulary: { [customWordsCoordinator] in
        LanePartitioner.split(
          customWordsCoordinator.customWords,
          generation: UInt64(customWordsCoordinator.customWords.count) &+ 1)
      },
      currentSnippets: { [snippetsCoordinator] in snippetsCoordinator.vocabulary },
      snippetStartup: snippetsCoordinator.startup)
    // #1741 Chunk 2 — the recovery-side capability, required at construction
    // (replacing the post-init `tryBeginRecoveryClaim`/`endRecoveryClaim`
    // closure assignments this plan removes below).
    let recoveryEngineClaim = RecoveryEngineClaim.live(
      tryBegin: { [engineRecoveryGate] in engineRecoveryGate.tryBeginRecovery() },
      end: { [engineRecoveryGate] in engineRecoveryGate.endRecovery() })
    let recoveryCoordinator = RecoveryCoordinator(
      keyStore: recoveryKeyStore,
      makeSpoolStore: makeRecoverySpoolStore,
      replayer: recoverySpoolReplayer,
      // #2087: BOTH namespaces — the store owns the definition.
      existingRecoveryIDs: { [transcriptStore] in
        (try? await transcriptStore.allRecoveredSessionIDs()) ?? []
      },
      isDictationActive: { [liveRecordingState] in
        liveRecordingState.isDictationActive
          || (engineCoordinatorForRecoveryGate?.isMintingAnySession ?? false)
      },
      recoveryEngineClaim: recoveryEngineClaim,
      // #2648 — a replay runs the same polish server a dictation does, so it
      // takes the same one-workload claim for the whole item.
      engineAdmission: .live(lease: engineLease, as: .crashRecovery),
      // Discard hard-resets the ACTIVE engine (#445 service-kill) so an in-flight,
      // otherwise-uncancellable recovery load/transcribe aborts and the next
      // recording gets a clean engine. Routed through the active-engine door
      // because recovery itself runs there: resetting only the Parakeet manager
      // would leave a Whisper recovery uncancellable (Codex 2b-r2 P1).
      resetEngine: { [activeEngine] in Task { await activeEngine.hardCancel() } })
    // #1741 Chunk 3 — now that `recoveryCoordinator` exists, the shared
    // `engineMutationScope`'s wake closure (constructed before `asrManager`,
    // above) can reach it.
    recoveryCoordinatorForEngineMutationScope = recoveryCoordinator
    // #1807 (§C) — the one narrow Audio→Coordinator wire this chunk adds:
    // Audio's writer-completion ack (fired for a real writer AND for every
    // explicit no-writer case) tells the coordinator's per-session join that
    // this session's writer will never touch its spool again. Direct wiring,
    // no Pipeline involvement — matches the plan's proposed shape.
    audioCaptureManager.onRecoveryWriterQuiescent = { [weak recoveryCoordinator] sessionID in
      recoveryCoordinator?.acknowledgeWriterQuiescent(recoverySessionID: sessionID)
    }
    // #1063 PR2: the "recovering" pill's Discard action.

    // #1464: after a leftover recording lands in History, post the standalone green
    // success notice (the `.recovered` path was silent before).
    recoveryCoordinator.onRecoverySucceeded = { [weak recordingOverlay] in
      recordingOverlay?.present(.recoverySucceeded)
    }
    // #1171 — the single owner of ASR-engine selection, status, and switching.
    // Reads the user's choice + active engine + readiness LIVE (no stored "want"
    // copies); serializes switches through one mailbox; defers while a pipeline is
    // active, recovery is replaying, or the active engine is mid-load; publishes
    // one `EngineStatus`. Built here (after recoveryCoordinator, so it can read
    // `isRecovering`; before BackendMetadata + DictationRuntime, which consume it).
    let engineCoordinator = EngineCoordinator(
      dependencies: EngineCoordinator.Dependencies(
        selectedModel: { settings.selectedSpeechModel },
        activeModel: { [asrManager] in
          activeCohereSize.activeModel(family: asrManager.activeBackendType)
        },
        readiness: { [drivers] backend in drivers.driver(for: backend).engineReadiness },
        // #2787: an engine whose abandoned decode is still running is ACTIVE
        // for switching purposes, whatever the pipeline state says.
        isEngineActive: { [drivers, engineLease] backend in
          engineLease.currentHolder == .abandonedDecode
            || drivers.driver(for: backend).state.isActive
        },
        isRecovering: { [weak recoveryCoordinator] in recoveryCoordinator?.isRecovering ?? false },
        // `isEngineHeld`, not `isRunning`: Stop flips the visible state at the
        // press while the cancelled work is still inside the engine, and a
        // switch admitted in that window unloads the backend underneath it.
        isFileImportRunning: {
          fileImportCoordinatorForGates?.isEngineHeld == true
            || transcriptRetranscriptionForGates?.isEngineHeld == true
            || historyRepolishForGates?.heldRun != nil
        },
        isEngineHeld: { [engineLease] in engineLease.isBusy },
        isMeetingEngineResident: { [meetingBox] in
          meetingBox.coordinator?.isMeetingModelWorkActive ?? false
        },
        isMeetingOwnModelResident: { [meetingBox] model in
          meetingBox.coordinator?.isFinalPassOwnModelResident(model) ?? false
        },
        // #4578: the library's settled fact; unknown is not installed here, and
        // `isInstallationKnown` keeps the switch and warm waiting until it settles.
        isInstalled: { [weak speechModels] model in
          speechModels?.installedSnapshot(model: model) ?? false
        },
        isInstallationKnown: { [weak speechModels] model in
          speechModels?.installedSnapshot(model: model) != nil
        },
        automaticLoadStopPoint: { [weak modelDelivery] backend in
          backend == .parakeet ? modelDelivery?.parakeetAutomaticLoadStopPoint : nil
        },
        awaitInstallation: { [weak speechModels] model in
          _ = await speechModels?.freshInstalled(model: model)
        },
        stateLabel: { [drivers] backend in drivers.driver(for: backend).state.telemetryLabel },
        performSwitch: {
          [asrManager, parakeetUpgrade, drivers, meetingWakes, cohereBackend] model in
          let backend = model.family
          // #3546 E21: an actual transition INTO Parakeet is a selection point;
          // re-selecting the already-active Parakeet is not.
          if backend == .parakeet, asrManager.activeBackendType != .parakeet {
            parakeetUpgrade.markSelectionPoint()
          }
          await Self.switchEngine(
            to: model,
            activeModel: { activeCohereSize.activeModel(family: asrManager.activeBackendType) },
            park: { await drivers.driver(for: $0).parkEngine() },
            switchManager: { backend in
              await asrManager.switchBackend(to: backend)
            },
            selectCohereSize: { model in
              await cohereBackend.select(model)
              activeCohereSize.record(model)
            },
            unpark: { await drivers.driver(for: $0).unparkEngine() },
            log: { line in
              await AppLogger.shared.log(line, level: .info, category: "ASR")
            })
          SentryBreadcrumb.updateASRBackend(backend.rawValue)
          // #3546 §3.7 T3: the model tags follow the engine now active.
          ASRModelScopeOwner.shared.activate(backend)
          // #4052: a meeting pass waiting for the switch to settle chooses its route now.
          meetingWakes.poke()
        },
        warm: { [drivers] backend in
          await drivers.driver(for: backend).ensureEngineWarm(reason: .engineSwap)
        },
        // #1707 Phase 3 (§3.2, row 4) / #1741 Chunk 7: `startWarm()`'s
        // background convenience warm must never race recovery on the shared
        // engine — guarded by the one shared `engineMutationScope`.
        engineMutationScope: engineMutationScope,
        // #3546 A3: the in-session Ultra activation at the first quiet moment. Marks the
        // selection point the next Parakeet load consumes, releases v3 through the same
        // unload the idle timer uses, then warms; the load's own plan (row A, A-fail, E19)
        // decides whether Ultra or v3 serves.
        isParakeetActivationOwed: { [parakeetUpgrade] in parakeetUpgrade.isActivationOwed },
        activateParakeetUpgrade: { [parakeetUpgrade, asrManager, drivers] in
          guard parakeetUpgrade.beginOwedActivation() else { return }
          // An idle-unload timer firing mid-load would cancel the Ultra load it lands on.
          drivers.driver(for: .parakeet).cancelPendingEngineUnload()
          await asrManager.unloadModel()
          // The quiet gates exclude a live stream and recovery, the unload's only two
          // refusals. If v3 is somehow still resident, load nothing now: the marked
          // selection point waits for the next real load, so two models never load.
          guard !asrManager.isModelLoaded else {
            await AppLogger.shared.log(
              "Parakeet upgrade activation: v3 unload refused; Ultra waits for the next load",
              level: .info, category: "Upgrade")
            return
          }
          _ = await drivers.driver(for: .parakeet).ensureEngineWarm(reason: .engineSwap)
        },
        // #5414 §3.7: "Download & use".
        knowsChosenLanguage: { model in
          guard case .locked(let code) = settings.languageMode else { return true }
          return LanguageLockOptions.isLockHonoured(code, by: model.family)
        },
        saveSelection: { settings.selectedSpeechModel = $0 },
        onHeldPickFailed: { [weak recordingOverlay] failed, _ in
          recordingOverlay?.present(
            .warning(reason: .modelRequiresExplicitRetry(engineLabel: failed.displayName)))
        },
        // #5414: "Download & use anyway" sets Automatic when its pick is saved.
        chosenLanguage: {
          guard case .locked(let code) = settings.languageMode else { return nil }
          return code
        },
        setLanguageAutomatic: { LanguagePickerContent.commitDictation(nil, to: settings) }))
    parakeetUpgrade.onActivationOwed = { [weak engineCoordinator] in
      engineCoordinator?.poke(.parakeetUpgradeOwed)
    }
    // #3546 A3: an activation deferred because the engine lease was held (a speed test, a
    // decode still finishing for an abandoned take) is offered again when it is released.
    // #3849: every poke re-runs every gate, so a switch deferred by gate 6c applies here too.
    engineLease.onReleased = { [weak engineCoordinator, meetingWakes, localPolishRuntimes] in
      engineCoordinator?.poke(.parakeetUpgradeOwed)
      // #4052: a meeting pass waiting for the engine takes its turn.
      meetingWakes.poke()
      // #4845 LIFE-5: a completed AI polish download waiting for its readiness check asks again
      // whenever the engine frees up, whoever held it (a take, including a cancelled or too-short
      // one, a decode still finishing for an abandoned take, a file import, a speed test).
      for runtime in localPolishRuntimes.all { runtime.confirmPendingDownload() }
    }
    // #4845 LIFE-5: that check never makes a holder wait: claiming the engine cancels it, and the
    // helper stops the cancelled request at its next generation round.
    engineLease.onGranted = { [localPolishRuntimes] in
      for runtime in localPolishRuntimes.all { runtime.standDownDownloadConfirmation() }
    }
    // #3973 C1: a meeting operation waiting behind a dictation's reservation looks again when
    // that press ends without taking the turn.
    engineLease.onReservationWithdrawn = { [meetingWakes] in meetingWakes.poke() }
    // GitHub cloud review, PR #1732: now that `engineCoordinator` exists,
    // `isDictationActive` (wired above) can read its minting state.
    engineCoordinatorForRecoveryGate = engineCoordinator
    // The picker change notifies the coordinator (it reads the live selection).
    settingsSync.onLanguageModeChanged = { [weak engineCoordinator] in
      engineCoordinator?.personChoseLanguage()
    }
    settingsSync.onSelectedBackendChanged = { [weak engineCoordinator, weak modelDelivery] in
      engineCoordinator?.personPickedModel()
      modelDelivery?.speechModelUsabilityMayHaveChanged()
    }
    // #1063 PR2 / #1171: recovery never starts on top of an in-flight switch.
    recoveryCoordinator.activeSpeechModel = { [asrManager] in
      activeCohereSize.activeModel(family: asrManager.activeBackendType)
    }
    recoveryCoordinator.isEngineSwitching = { [weak engineCoordinator] in
      engineCoordinator?.isSwitching ?? false
    }
    // #1171 — after a recovery scan finishes (engine free again), poke the
    // coordinator so an engine switch deferred while recovery held the engine applies.
    recoveryCoordinator.onDiscardOfferEnded = {
      [weak recordingOverlay, menuBarControllerHolder] offer in
      recordingOverlay?.dismissRecoveryNotice(for: offer)
      menuBarControllerHolder.controller?.removeRecoveryDiscard(offer)
    }
    recoveryCoordinator.onRecoveryComplete = { [weak engineCoordinator] in
      engineCoordinator?.poke(.recoveryComplete)
    }

    // §3.4 wake-up table: a completed switch/warm/setup-change may unblock a
    // recovery pass that previously yielded.
    engineCoordinator.onEngineStateChangedForRecovery = { [weak recoveryCoordinator] in
      recoveryCoordinator?.requestRecoveryRecheck()
    }
    // Rows 4/12/13/15/16/18 (via `ensureEngineWarm()`'s shared choke point) +
    // row 6 (the Whisper adapter) + row 21 (the owned
    // `RecordingSessionKernel`'s `preWarm()`) — #1741 Chunk 9: every
    // dictation driver, their owned kernels, and the Whisper
    // adapter all received the shared `engineMutationScope` directly at
    // THEIR OWN construction, via the factories above; no post-init
    // forwarding needed here anymore. §3.4's "active dictation ended" wake-up
    // cause still needs per-driver wiring.
    for driver in drivers.all {
      driver.onDictationEndedForRecovery = { [weak recoveryCoordinator] in
        recoveryCoordinator?.requestRecoveryRecheck()
      }
      // #4537: any settled warm-up republishes engine status (a launch preload never poked it).
      driver.onEngineWarmSettled = { [weak engineCoordinator] in
        engineCoordinator?.poke(.driverStateChanged)
      }
    }
    // Row 7: Parakeet's idle-unload choke point. #1741 Chunk 3 — `asrManager`
    // (whichever concrete type) already received the shared `engineMutationScope`
    // at construction, above; no post-init wiring needed here anymore.
    // Rows 9/10: Whisper Settings Remove/Download/Cancel. #1741 Chunk 4 —
    // `whisper.setupService` already received the shared `engineMutationScope`
    // at construction, via `WhisperDeliveryWiring.make(...)` above; no
    // post-init wiring needed here anymore.
    // Row 14 (#3735): the WhisperKit retirement held a claim across its
    // delete+refetch window because a recovery replay's load read those same
    // files. The Whisper migration deletes only retired CoreML files no engine
    // loads any more, and the GGUF it fetches is admitted atomically by the
    // delivery controller, so it takes no claim.
    // Row 17: Parakeet Settings Download/Cancel. #1741 Chunk 6 —
    // `modelDelivery` already received the shared `engineMutationScope` at
    // construction, above; no post-init wiring needed here anymore.
    // Rows 23/27: the Diagnostics benchmark suite (DEBUG-only surface).
    // #1741 Chunk 5 — `diagnosticsCoordinator.benchmark` already received the
    // shared `engineMutationScope` at construction, above; no post-init
    // wiring needed here anymore.

    let lastRecordingResult = LastRecordingResult()
    let backendMetadata = BackendMetadata(
      settings: settings,
      llmDiscovery: llmDiscovery,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      // The coordinator's published snapshot covers BOTH engines; the manager's
      // own flag is Parakeet-only since #1386 (cloud review P2).
      activeModelLoaded: { [engineCoordinator] in engineCoordinator.status.activeModelLoaded },
      parakeetModelLabel: { [modelDelivery] in modelDelivery.parakeetModelLabel }
    )
    // PR9 of #763: construct the lifecycle home BEFORE DictationRuntime.
    // PR-C.3: the hands-free lock flag is rehomed onto `LiveRecordingState`.
    let recordingLockedAccess = DictationLifecycleCoordinator.RecordingLockedAccess(
      get: { liveRecordingState.isRecordingLocked },
      set: { locked in liveRecordingState.isRecordingLocked = locked }
    )
    // #2787: when the abandoned decode finally returns, wake the two consumers
    // that deferred work while the engine was held — a pending engine switch
    // and a deferred crash-recovery pass.
    abandonedDecodeHold.onSettled = { [weak engineCoordinator, weak recoveryCoordinator] _ in
      // Order matters: destroy the retained stop-waiting spool BEFORE the
      // recovery recheck, or the recheck could replay it in this launch.
      recoveryCoordinator?.handleAbandonedDecodeReturned()
      engineCoordinator?.poke(.driverStateChanged)
      recoveryCoordinator?.requestRecoveryRecheck()
    }
    // #1413: ONE hold, shared by the coordinator (per-transition driver) and the
    // runtime (the app shell's launch/quit entry points). Not stored here: the
    // composition root's stored-property cap is at its limit and the runtime
    // already owns this take-scoped family.
    let otherAudioHold = OtherAudioHold(
      dependencies: OtherAudioHold.Dependencies(
        effects: otherAudioEffects,
        defaultOutputDeviceID: { AudioDeviceEnumerator.defaultOutputDeviceID() },
        store: OtherAudioHoldStore(),
        telemetry: LiveOtherAudioTelemetrySink(),
        log: { line in
          Task { await AppLogger.shared.log(line, level: .info, category: "OtherAudio") }
        },
        nowMicros: { Int(DispatchTime.now().uptimeNanoseconds / 1_000) },
        sleep: { seconds in try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
        pid: ProcessInfo.processInfo.processIdentifier,
        isProcessAlive: { pid in
          // Alive AND ours: a reused pid names some other executable, and a
          // process whose path cannot be read is not a running EnviousWispr.
          guard kill(pid, 0) == 0 || errno == EPERM else { return false }
          var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
          let written = buffer.withUnsafeMutableBytes { bytes -> Int32 in
            guard let base = bytes.baseAddress else { return 0 }
            return proc_pidpath(pid, base, UInt32(bytes.count))
          }
          guard written > 0, Int(written) <= buffer.count else { return false }
          let path = String(
            decoding: buffer[..<Int(written)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
          return path.hasSuffix("/EnviousWispr")
        },
        isMeetingCapturing: { [meetingBox] in meetingBox.coordinator?.isCapturing ?? false }))
    // #5416: the same lane admits dictation and meeting microphones. Only
    // AppLive installs a writer. Neither the hold nor the lane retains the other.
    let bluetoothFormat = AudioUnitLane.shared.bluetoothFormat
    if let request = otherAudioEffects.requestBluetoothFormat,
      let restore = otherAudioEffects.restoreBluetoothRate
    {
      bluetoothFormat.install(
        speakers: .init(
          reserve: { [weak otherAudioHold] uid, id, revoke in
            otherAudioHold?.reserveFormatChange(outputUID: uid, id: id, revoke: revoke) == true
          },
          finish: { [weak otherAudioHold] id in otherAudioHold?.finishFormatChange(id: id) },
          manage: { [weak otherAudioHold] uid in otherAudioHold?.setManagedOutput(uid) }),
        request: request, restore: restore, openLink: otherAudioEffects.openBluetoothLink)
      otherAudioHold.onFormatAvailabilityChanged = { [weak bluetoothFormat] in
        bluetoothFormat?.speakerChanged()
      }
    }
    let dictationLifecycleCoordinator = DictationLifecycleCoordinator(
      drivers: drivers,
      recordingOverlay: recordingOverlay,
      hotkeyService: hotkeyService,
      settingsSync: settingsSync,
      audioCapture: audioCapture,
      transcriptCoordinator: transcriptCoordinator,
      settings: settings,
      lastRecordingResult: lastRecordingResult,
      languageSuggestionPresenter: languageSuggestionPresenter,
      recordingLockedAccess: recordingLockedAccess,
      // #2648 — the running session's claim comes back here, on the session's
      // terminal transition, because both start methods return while the
      // recording is still running. #2787: through the hold, which keeps the
      // engine claimed if the session's vendor decode is still running.
      releaseEngineClaim: { [abandonedDecodeHold] token in
        abandonedDecodeHold.releaseFromDictation(token)
      },
      revealPatience: revealPatience,
      otherAudioHold: otherAudioHold
    )
    dictationLifecycleCoordinator.install()
    // #1171 — every pipeline state change pokes the coordinator: non-terminal
    // transitions refresh engine status; terminals apply a deferred switch.
    dictationLifecycleCoordinator.onEngineRelevantStateChange = { [weak engineCoordinator] in
      engineCoordinator?.poke(.driverStateChanged)
    }

    // PR8 of #763: heart-path event-routing home. PR10: also constructs
    // HotkeyController / RecordingStarter / RecordingFinalizer internally.
    let dictationRuntime = DictationRuntime(
      audioCapture: audioCapture,
      asrManager: asrManager,
      drivers: drivers,
      settings: settings,
      permissions: permissions,
      recordingOverlay: recordingOverlay,
      hotkeyService: hotkeyService,
      lastRecordingResult: lastRecordingResult,
      languageSuggestionPresenter: languageSuggestionPresenter,
      dictationLifecycleCoordinator: dictationLifecycleCoordinator,
      otherAudioHold: otherAudioHold,
      recoveryCoordinator: recoveryCoordinator,
      recordingLockedAccess: recordingLockedAccess,
      // #2648 — the record-start paths claim the shared resource as a DICTATION
      // and can claim as nothing else: the holder is bound here, not at the call
      // site.
      engineAdmission: .live(lease: engineLease, as: .dictation),
      resolveActiveCaptureBackend: { [weak dictationLifecycleCoordinator] in
        dictationLifecycleCoordinator?.activeCaptureBackend()
      },
      resolveActiveTelemetryTarget: { [weak dictationLifecycleCoordinator] in
        dictationLifecycleCoordinator?.activeTelemetryTarget()
      },
      isCurrentSession: { [weak dictationLifecycleCoordinator] sessionID in
        dictationLifecycleCoordinator?.isCurrentSession(sessionID) ?? false
      },
      // #1171 — the start-of-recording safety check drives the SELECTED engine to
      // ready (the coordinator owns the single-flight switch + warm) before
      // recording, and gates a press during an in-flight switch.
      ensureSelectedReadyForPress: { [weak engineCoordinator] in
        await engineCoordinator?.ensureSelectedReadyForPress() ?? .notReady
      },
      // #5414: a Cohere size that is not active yet is owed a switch like another engine is;
      // the starter's own check compares engine families only.
      isEngineSwitching: { [weak engineCoordinator] in
        guard let engineCoordinator else { return false }
        return engineCoordinator.isSwitching || !engineCoordinator.isSelectedModelActive
      },
      beginMinting: { [weak engineCoordinator] in engineCoordinator?.beginMinting() },
      // #1386 PR-2c (founder): a press on a removed/never-installed model shows
      // the honest not-installed pill — and a model MID-REMOVAL counts as
      // removed (founder: no new dictations during a removal drain; the drain's
      // first instants can still read installed+ready). Defaults OPEN on a
      // missing authority.
      isSelectedModelInstalled: { [weak engineCoordinator, weak speechModels] in
        guard let engineCoordinator, let speechModels else { return true }
        // #4578: one decision over fresh facts. A model mid-removal reads not installed
        // (`installedSnapshot`), as before.
        return await speechModels.admits(.dictation, model: engineCoordinator.status.selected)
      },
      selectedEngineRequiresRetry: { [weak engineCoordinator] backend in
        engineCoordinator?.selectedEngineRequiresRetry(backend) ?? false
      },
      confirmSelectedEngineRequiresRetry: { [weak engineCoordinator] backend in
        await engineCoordinator?.confirmSelectedEngineRequiresRetry(backend) ?? false
      },
      endMinting: { [weak engineCoordinator] in engineCoordinator?.endMinting() },
      // #3546 A3: a press during the in-session Ultra activation gets the upgrade pills.
      isActivatingParakeetUpgrade: { [weak engineCoordinator] in
        engineCoordinator?.isActivatingParakeetUpgrade ?? false
      },
      // #4069: the coordinator is assigned to the box later in this init, so read it live.
      isDictationOffForMeeting: { [settings, meetingBox] in
        meetingBox.refusesDictation(turnedOff: settings.meetingTurnsOffDictation)
      },
      // #5005 §3.9: seeds the hotkey service before the launch registration and keeps it current.
      translateKeyEligibility: translateKeyEligibility
    )

    // PR-B.3 of #763: menu bar surface home.
    // **Built HERE rather than at its `self.quickAdd =` assignment below, because the menu-bar
    // action needs it (#2412) and that assignment is a hundred lines further on.** A closure cannot
    // reach it there: `[weak self]` is illegal while `self` is still being initialised, and
    // `[weak quickAdd]` names nothing yet.
    //
    // Every dependency it takes already exists well above this line — `customWordsCoordinator`
    // (:141), `vocabularyPackManager` (:150), `hotkeyService` (:438) — so this is a reorder, not a
    // new dependency.
    //
    // The alternative was a settable seam on `MenuBarController`, and it is worse for a reason this
    // issue is about: it makes the wiring optional at the type level, so "the menu item does nothing
    // because nobody set the seam" becomes a state that compiles. A menu entry that silently does
    // nothing is exactly the failure #2412 exists to route around.
    let quickAdd = QuickAddWiring(
      hotkeyService: hotkeyService,
      customWords: customWordsCoordinator,
      packManager: vocabularyPackManager,
      presentationEffects: presentationEffects,
      settings: settings)

    // #3106: Paste and Copy Last Dictation. One action owns the menu item and both chords; the
    // chords are wired here, and installing `onPasteLast` / `onCopyLast` is what lets the hotkey
    // service register them at all.
    let openPermissionsWindow: @MainActor () -> Void = {
      navigationCoordinator.request(.appSettings(.permissions))
      appWindowCoordinator.showWindow()
    }
    let lastDictationAction = LastDictationAction.live(
      transcripts: transcriptCoordinator,
      liveRecordingState: liveRecordingState,
      settings: settings,
      application: presentationEffects.application,
      overlay: recordingOverlay,
      openPermissions: openPermissionsWindow)
    let historyPaste = HistoryPaste.live(
      settings: settings, permissions: permissions, application: presentationEffects.application)
    hotkeyService.onPasteLastPressed = { lastDictationAction.notePasteChordPressed() }
    hotkeyService.onPasteLast = { lastDictationAction.pasteFromChord() }
    hotkeyService.onCopyLast = { lastDictationAction.copyFromChord() }

    let openTranscribeFilePage: @MainActor () -> Void = {
      navigationCoordinator.request(.transcribeFile)
      appWindowCoordinator.showWindow()
    }
    let menuBarController = MenuBarController(
      liveRecordingState: liveRecordingState,
      backendMetadata: backendMetadata,
      sparkleUpdateController: sparkleUpdateController,
      settings: settings,
      permissions: permissions,
      actions: MenuBarActions(
        addSelectedWord: { quickAdd.beginFromMenuBar(selection: $0, context: $1) },
        continueOnboarding: { appWindowCoordinator.openOnboardingWindow() },
        openMainWindow: {
          navigationCoordinator.request(.history)
          appWindowCoordinator.showWindow()
        },
        openHelpCenter: {
          if let url = URL(string: HelpCenter.rootURL) { NSWorkspace.shared.open(url) }
        },
        // #3454: the Settings dropdown's own titles ("<name> · <connection>"), read as the menu opens.
        // #4021: from the frozen snapshot facts, never a Core Audio read as the menu opens.
        microphoneChoices: {
          let facts = audioDeviceList.microphoneFacts
          return facts.devices.map { device in
            MicrophoneMenuChoice(
              uid: device.uid,
              title: MicrophoneDevicePicker.optionTitle(
                for: device, transportToken: facts.transportTokens[device.id]))
          }
        },
        // #3479 / #4021: one shared owner checks the device off the main actor at click time
        // and saves only the latest choice.
        chooseMicrophone: { uid in
          microphoneChoices.choose(uid: uid) { settings.chooseInputDevice(uid: $0) }
        },
        openTranscribeFile: openTranscribeFilePage,
        openPermissions: openPermissionsWindow,
        // #3438: evaluated live as the menu is built (the monitor is bound later; until it is,
        // nothing shows).
        polishSetupWarning: { [polishSetupMonitorHolder] in
          // #4721: each monitor answers for its own engine; the line names one or both.
          @MainActor func shown(_ monitor: PolishSetupMonitor?) -> PolishSetupPromptSubject? {
            guard let monitor else { return nil }
            _ = monitor.currentContext()
            return monitor.shows(.menu) ? monitor.promptSubject : nil
          }
          return PolishSetupWarningSubjects(
            dictation: shown(polishSetupMonitorHolder.monitor),
            summary: shown(polishSetupMonitorHolder.summaryMonitor))
        },
        openAIPolish: { [polishSetupMonitorHolder] subjects in
          // The menu line is the only way here; report what it showed when it was built, one
          // row per engine it named.
          subjects.finishSetup(
            dictationMonitor: polishSetupMonitorHolder.monitor,
            summaryMonitor: polishSetupMonitorHolder.summaryMonitor, on: .menu,
            request: { navigationCoordinator.request($0) },
            showWindow: { appWindowCoordinator.showWindow() })
        },
        toggleRecording: { await dictationRuntime.toggleRecording(source: .menuBar) },
        meetingPhase: { [meetingBox] in meetingBox.coordinator?.phase },
        requestMeetingStart: { [meetingBox] in
          await meetingBox.startFlow?.requestStart(from: .menu)
        },
        stopMeeting: { [meetingBox] in await meetingBox.coordinator?.stop(reason: .user) },
        meetingMenuFacts: { [meetingBox] in
          guard let coordinator = meetingBox.coordinator else { return nil }
          return MeetingsPresentation.MenuFacts(
            phase: coordinator.phase, processing: coordinator.processing,
            callSound: coordinator.callSoundStatus,
            waitingOnSummary: coordinator.passWaitsOnSummary)
        },
        showMeeting: { [weak transcriptCoordinator] meetingID in
          transcriptCoordinator?.browser.showMeetings(meetingID: meetingID)
          navigationCoordinator.request(.history)
          appWindowCoordinator.showWindow()
        },
        quit: { NSApp.terminate(nil) },
        lastDictation: { [weak transcriptCoordinator] in
          transcriptCoordinator?.lastPasteableDictation()
        },
        pasteLastDictation: { rowID, target in
          lastDictationAction.pasteFromMenu(rowID: rowID, target: target)
        },
        // #4845 D-F: the selected bundled model's download, after Setup only (the slot is
        // Setup-gated by `renderMenu` too); verifying shows nothing, failed keeps the warning.
        polishDownload: { [settings, localPolishRuntimes] in
          let model = settings.polishModelID(for: settings.llmProvider)
          return PolishDownloadMenu.line(
            setupComplete: settings.onboardingState == .completed, selected: model,
            installState: localPolishRuntimes.runtime(for: model)?.installState)
        },
        openAIPolishForDownload: {
          navigationCoordinator.request(.aiPolish)
          appWindowCoordinator.showWindow()
        },
        resumePolishDownload: { [settings, localPolishRuntimes] model in
          // A stale line (another model selected since, or no longer paused) starts nothing.
          let runtime = localPolishRuntimes.runtime(for: model)
          PolishDownloadMenu.resume(
            model, selected: settings.polishModelID(for: settings.llmProvider),
            installState: runtime?.installState
          ) { runtime?.startDownload() }
        },
        recoveryDiscard: { recoveryCoordinator.offeredDiscard },
        performRecoveryDiscard: { offer in recoveryCoordinator.discardActiveRecovery(offer) },
        // #5047: the menu repeats the persistent overlay card the host is showing.
        overlayCard: { [recordingOverlay] in
          OverlayCardMenu.make(from: recordingOverlay.visiblePresentation)
        },
        performOverlayCardAction: { [recordingOverlay] id, action in
          recordingOverlay.perform(action, on: id)
        },
        fileNotice: { fileImportFinishedCardForMenu?.notice },
        openFileNotice: { fileImportFinishedCardForMenu?.openFile() },
        recordTranslatedEligible: { [weak translateKeyEligibility] in
          translateKeyEligibility?.isEligible ?? false
        }
      )
    )

    // #1451: App Translocation recovery limb, driven from the launch sequence.
    let applicationRelocationCoordinator = ApplicationRelocationCoordinator.live(
      presentation: presentationEffects, relauncher: relocationRelauncher)

    // #1480: Bluetooth cold-start card. Single decision owner; ingress facts come
    // from AppLifecycleCoordinator + settings.onChange. Wiring lives in `.live(...)`;
    // built before AppLifecycleCoordinator (which stores it).
    let bluetoothAwarenessPresenter = BluetoothAwarenessPresenter.live(
      overlay: recordingOverlay,
      settings: settings,
      liveRecordingState: liveRecordingState,
      navigationCoordinator: navigationCoordinator,
      appWindowCoordinator: appWindowCoordinator,
      audioDeviceList: audioDeviceList
    )
    bluetoothAwarenessPresenterHolder.presenter = bluetoothAwarenessPresenter
    let fastBluetooth = bluetoothFormat.supportsStandby && otherAudioEffects.openBluetoothLink != nil
      ? FastBluetoothCoordinator(
        mode: .init(settings: settings, devices: audioDeviceList), audio: audioCaptureManager,
        permissions: permissions, format: bluetoothFormat, presenter: bluetoothAwarenessPresenter)
      : nil
    self.fastBluetooth = fastBluetooth
    fastBluetoothForSettings = fastBluetooth
    // #4021: the card is judged on fresh device facts, after each accepted snapshot
    // (including the first after launch, so that first evaluation's breadcrumb trigger
    // may read `device_changed` rather than `launch`; the trigger labels breadcrumbs and
    // selects no behaviour).
    audioDeviceList.onSnapshotApplied = { [weak bluetoothAwarenessPresenter, weak fastBluetooth] in
      fastBluetooth?.devicesChanged()
      bluetoothAwarenessPresenter?.reconcile(trigger: .deviceChanged)
    }

    // #3289 §8b: is the app working, for the idle-memory sample. A dictation is in flight from
    // arming to its terminal (the drivers' session config, which outlives an `.error` the pipeline
    // may publish early); anything else that works holds the engine lease (a file import until its
    // work exits, which outlasts Stop; crash recovery; an abandoned decode), and a running import
    // counts from Start, before its claim. The word check's idle
    // timer asks a narrower question, work that uses THAT check (`inFlightWorkNeedsWordCheck`).
    let isWorkInFlight: @MainActor () -> Bool = {
      [weak drivers, weak engineLease] in
      drivers?.all.contains { $0.currentSessionConfig != nil } == true
        || engineLease?.isBusy == true
        // An import is running from Start, including while it readies the engine before it claims
        // the lease (#3289 final review).
        || fileImportCoordinatorForGates?.isRunning == true
        || transcriptRetranscriptionForGates?.isEngineHeld == true
    }
    // #3289 §8b: one idle-memory sample per launch. Its task keeps it alive until it sends.
    let idleMemoryObserver = IdleMemoryObserver(
      isWorkInFlight: isWorkInFlight,
      // Every engine claim, plus every Transcribe a File action (choose, Start, Stop, start over,
      // Clean it again move its `generation`), including a Start that ends before its claim. Both
      // only increase, so any activity changes the sum.
      workEpoch: { [weak engineLease] in
        (engineLease?.admissionEpoch ?? 0) &+ (fileImportCoordinatorForGates?.generation ?? 0)
      },
      usageMetricsOn: { [settings] in settings.shareUsageMetrics },
      wordCheckState: { [weak checkerEligibility] in
        (
          checkerEligibility?.wordCheck?.isLoadedForTelemetry ?? false,
          checkerEligibility?.wordCheck?.isWantedForTelemetry ?? false
        )
      },
      emit: { [asrManager, drivers] sample in
        TelemetryService.shared.appIdleMemory(
          footprintMB: sample.footprintMB, minutesSinceLaunch: sample.minutesSinceLaunch,
          wordCheckLoaded: sample.wordCheckLoaded, wordCheckWanted: sample.wordCheckWanted,
          // #3546 §3.7 T1: the active engine's loaded model, nil when none is loaded.
          model: drivers.driver(for: asrManager.activeBackendType).servingModelAttribution)
      })
    idleMemoryObserver.start()
    idleMemoryObserverForSettings = idleMemoryObserver

    // PR-B.4 of #763: process-lifecycle home. Constructed last. It receives the
    // 10 specific homes it reads.
    let previousApplicationTracker = PreviousApplicationTracker()
    let wheelScrollSmoother = WheelScrollSmoother(monitor: scrollWheelMonitor)
    let appLifecycleCoordinator = AppLifecycleCoordinator(
      wheelScrollSmoother: wheelScrollSmoother,
      previousApplicationTracker: previousApplicationTracker,
      settings: settings,
      permissions: permissions,
      keychainManager: keychainManager,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      speechModelsInstalled: { [weak speechModels] in speechModels?.launchInstalledLabel() },
      standingSnapshotBuilder: standingSnapshotBuilder,
      contactsImportCoordinator: contactsImportCoordinator,
      aiAvailability: aiAvailability,
      audioCapture: audioCapture,
      asrManager: asrManager,
      drivers: drivers,
      setup: setup,
      dictationRuntime: dictationRuntime,
      dictationLifecycleCoordinator: dictationLifecycleCoordinator,
      liveRecordingState: liveRecordingState,
      menuBarController: menuBarController,
      appWindowCoordinator: appWindowCoordinator,
      hotkeyService: hotkeyService,
      applicationRelocationCoordinator: applicationRelocationCoordinator,
      bluetoothAwarenessPresenter: bluetoothAwarenessPresenter,
      transcriptionCheckpointStore: transcriptionCheckpointStore,
      batchDecodeFaultController: batchDecodeFaultController,
      whisperMemoryPressure: whisperMemoryPressure,
      requestDeviceRefresh: { [weak audioDeviceList] in audioDeviceList?.requestRefresh() },
      requestOutputDeviceRefresh: { [weak audioDeviceList] in
        audioDeviceList?.requestOutputTelemetryRefresh()
      },
      onSystemDidWake: { [weak audioDeviceList] in audioDeviceList?.reconcileAfterSystemWake() },
      onAudioServiceRestarted: { [weak audioDeviceList, meetingBox] in
        audioDeviceList?.handleAudioServiceRestarted()
        audioCaptureManager.handleAudioServiceRestarted()
        meetingBox.coordinator?.handleAudioServiceRestarted()
      },
      // #4721: one retry of a launch key check that could not tell, on a later return.
      onBecameActive: { [cloudKeyLaunchCheck] in cloudKeyLaunchCheck.appBecameActive() },
      coreAudioStall: debugCoreAudioStall(lane: audioDeviceList.lane),
      audioUnitStall: debugAudioUnitStall(lane: .shared),
      // #996: each real transition into `.recording` cancels a live edit watch.
      // #3242: and pre-loads the word check so the take's check finds it ready.
      // #5537: no polish model loads here: a load beside the capture froze a full Mac and
      // lost the first words. The chain brings the take's engine up after transcription
      // (`TextProcessingRunner`, `LocalPolishRuntime.loadForTake`).
      onRecordingStarted: {
        [weak learnFromEdits, weak checkerEligibility, weak drivers] in
        learnFromEdits?.recordingStarted()
        // The take's frozen provider (set at arming), never the mutable setting: the first
        // driver, in roster order, with a take in flight.
        guard
          let config = drivers?.all.lazy.compactMap(\.currentSessionConfig).first
        else { return }
        checkerEligibility?.wordCheck?.recordingStarted(
          needsWordCheckForRecording: config.fixLearnedWords && settings.wordCorrectionEnabled
            && !LearnedWordCheckerEngine.hasOwnChecker(config.llmProvider))
      }
    )

    #if DEBUG
      appLifecycleCoordinator.qualificationChildTrap = {
        [coordinator = egOneRuntime.serverCoordinator] in
        await coordinator.qualificationTrapOwnedReadyChild()
      }
    #endif

    self.navigationCoordinator = navigationCoordinator
    self.diagnosticsCoordinator = diagnosticsCoordinator
    #if DEBUG
      self.pillPreviewController = PillPreviewController(
        presenter: recordingOverlay,
        isPipelineBusy: { [liveRecordingState] in
          liveRecordingState.isDictationActive || liveRecordingState.pipelineState.isActive
        },
        overlayIsEmpty: { [recordingOverlay] in
          recordingOverlay.renderModel.state.presentation == nil
        })
    #endif
    self.recoveryCoordinator = recoveryCoordinator
    self.languageSuggestionPresenter = languageSuggestionPresenter
    self.updateCoordinatorHolder = updateCoordinatorHolder
    self.settingsKeyMonitor = settingsKeyMonitor
    self.historyClickMonitor = historyClickMonitor
    self.appleNotesSetupEvents = appleNotesSetupEvents
    self.setupShortcutMonitor = setupShortcutMonitor
    self.historyScrollMonitor = historyScrollMonitor
    self.sparkleUpdateController = sparkleUpdateController
    self.updateTriggerCoordinator = updateTriggerCoordinator
    // #2648 — Transcribe a File. Built here because the job outlives every view
    // that shows it: leaving the page and coming back has to land on whatever
    // the run has reached.
    //
    // The runner is constructed with the same polish handles live dictation and
    // crash recovery use, so an imported part is polished by the same engine,
    // under the same key, as anything else this app produces.
    let fileImportRunner = FileImportRunner(
      keychainManager: keychainManager,
      localPolishers: localPolishers,
      egOneRuntime: egOneRuntime,
      additionalLocalRuntimes: additionalLocalRuntimes,
      s1MiniRuntime: s1MiniRuntime,
      // #2648, cloud review: the SAME output-safety classifier live dictation
      // and crash recovery get. Without it an imported part polished by Apple
      // Intelligence silently loses the classifier-aware output filter, even
      // when the classifier prewarmed successfully.
      outputClassifierHolder: outputClassifierHolder,
      checkerSelectionProvider: { [checkerEligibility] model, language in
        await checkerEligibility.selection(model: model, language: language)
      })
    fileImportRunnerForGates = fileImportRunner
    // #2648: the health probe asks the lease, not the settings sync, because
    // the question is "is the ONE inference slot occupied" and every workload
    // that can occupy it takes this claim. `isBusy` had no production reader
    // when the lease shipped; file import is what made the gap live, so it is
    // wired here rather than deferred again. Codex confirming round.
    // #4319: the coordinator is the authority for the summary reservation. The UI projection
    // can clear after a cancelled drain already released that reservation. Using it as a
    // second admission gate can discard the selected probe as it wakes. The summary epoch
    // still invalidates a probe measured across a summary's acquisition.
    for runtime in localPolishRuntimes.all {
      runtime.isSharedEngineBusy = { [weak engineLease] in
        engineLease?.isBusy ?? false
      }
      runtime.sharedEngineAdmissionEpoch = { [weak engineLease, localPolishRuntimes] in
        (engineLease?.admissionEpoch ?? 0) &+ localPolishRuntimes.summaryAdmissionEpoch
      }
    }

    // #4052: one readiness drive and one unload-timer pair for the two workloads that borrow the
    // selected engine under the lease: Transcribe a File and EnviousMeet's final pass.
    //
    // The SAME authority a record press uses, so "is the engine the user
    // picked ready" has one answer in the app rather than two.
    //
    // **`.notReady` is not a refusal on its own, and this is the import's own
    // cold-press path.** `ensureSelectedReadyForPress` deliberately leaves a
    // SELECTED-AND-ACTIVE BUT COLD engine to dictation's cold-press path,
    // which warms it on the next press. Import has no next press, so it read
    // that answer as "no" and refused a file whose engine only needed loading
    // — reachable through the ordinary memory-saving unload setting. Found by
    // Codex. `load()`'s postcondition is readiness, not merely that the call
    // returned, so a warm that fails still refuses.
    let ensureSelectedEngineReady:
      @MainActor (ASRBackendType?) async -> FileImportCoordinator.EngineReadiness = {
        [weak engineCoordinator, activeEngine, settings, asrManager] fileBackend in
        guard let engineCoordinator else { return .notReady }
        switch await engineCoordinator.ensureSelectedReadyForPress() {
        case .ready: return .ready
        case .notInstalled: return .notInstalled
        case .notReady:
          if let fileBackend {
            let needsRetry = await engineCoordinator.confirmSelectedEngineRequiresRetry(fileBackend)
            // Convergence can give up while a different engine is still busy.
            guard settings.selectedBackend == fileBackend,
              asrManager.activeBackendType == fileBackend, engineCoordinator.isSelectedModelActive
            else { return .notReady }
            if needsRetry { return .requiresExplicitRetry }
          }
          if (try? await activeEngine.load()) != nil, await activeEngine.isLoaded() {
            return .ready
          }
          if let fileBackend,
            await engineCoordinator.confirmSelectedEngineRequiresRetry(fileBackend)
          {
            return .requiresExplicitRetry
          }
          return .notReady
        }
      }
    // **The disarm/re-arm pair, handed over as a pair.** A dictation minutes
    // earlier arms a timer under the user's model-unload setting, and its
    // mutation gate does not consult `EngineLease`, so it could fire mid-import
    // and clear the model the decoder is running on. Each engine arms its OWN
    // timer, so both are named on both sides; `ParakeetEngineAdapter` forwards
    // to `ASRManager.noteTranscriptionComplete`, which is why going through
    // the adapters covers both engines rather than one of them twice.
    // Idempotent, so both are always touched rather than whichever looks
    // active.
    let disarmEngineTimers: @MainActor () -> Void = { [drivers] in
      for driver in drivers.all { driver.cancelPendingEngineUnload() }
    }
    let rearmEngineTimers: @MainActor () -> Void = { [drivers, settings] in
      for driver in drivers.all { driver.applyEngineUnloadPolicy(settings.modelUnloadPolicy) }
    }
    // #3973 C1: a press handed the engine by a meeting, then given back unused, re-arms them.
    dictationRuntime.onTurnGivenBackUnused(rearmEngineTimers)
    // #5626: the unload after a reload take with no text stands down while another workload has
    // the engine; a meeting or an import re-arms the timers when it releases it.
    for driver in drivers.all {
      driver.isEngineHeldByOtherWorkload = { [engineLease] in
        engineLease.currentHolder.map { $0 != .dictation } ?? false
      }
    }

    // #5414: the models a file can run on, and the one set of engine copies Transcribe a File and
    // Transcribe again share (the `.fileImport` claim keeps the two from overlapping).
    let importedModelCatalog = ImportedModelCatalog(
      offers: SpeechModelTable.rows().map { .init(model: $0.model, title: $0.name) },
      parakeetSelections: { [parakeetUpgrade] in await parakeetUpgrade.importSelections() },
      fileSelection: { [weak modelDelivery] model in
        switch model {
        case .parakeet: return nil
        case .whisper:
          guard let path = await whisper.admittedModelPath(),
            let identity = modelDelivery?.whisperRegistration?.manifest.identity.asrModelIdentity
          else { return nil }
          return .whisper(modelFile: URL(fileURLWithPath: path), identity: identity)
        case .cohereLarge, .cohereSmall:
          return await CohereDeliveryWiring.importSelection(of: model, in: modelDelivery)
        }
      })
    let importedEngineCopies = ImportedEngineCopies(
      parakeet: .init(
        offlineModeAdmission: concreteASRManager,
        isModelSourceUsable: { [modelDelivery] in
          modelDelivery.parakeetHandle?.isEnabled() ?? false
        },
        isInstallAdmitted: { [parakeetUpgrade] directory in
          await parakeetUpgrade.importSelections().contains {
            $0.directory.standardizedFileURL == directory.standardizedFileURL
          }
        },
        modelUseGate: modelDelivery.controller.meetingModelUseGate),
      whisper: .live(
        engine: importWhisperEngine, admittedModelPath: whisper.admittedModelPath,
        isDeliveryEnabled: whisper.isDeliveryEnabled),
      cohere: .live(
        engine: importCohereEngine,
        admittedModelPath: { [weak modelDelivery] model in
          await CohereDeliveryWiring.admittedPath(of: model, in: modelDelivery)
        }))

    let fileImportCoordinator = FileImportCoordinator(
      decode: { url in try await AudioFileDecoder.decode(url: url) },
      readStill: { url in await FilePreview.still(of: url) },
      // **The user's locked language reaches ASR, not just the cleanup.** Cloud
      // review found `.default` here: Whisper uses `options.language` to turn
      // auto-detection OFF and Parakeet uses it for its language/script filter,
      // so a locked non-English recording could be recognised in the wrong
      // script before post-processing ever saw it.
      // **Through `ActiveEngineOperation`, which is the ONE door for "whichever
      // speech engine is active".** Calling `asrManager.transcribe` directly
      // reached Parakeet and only Parakeet: with All Languages selected it threw
      // `ASRManagerNotOwnedError`, because Whisper does not live in the
      // manager.
      //
      // No load here: `ensureEngineReady` above owns warming, and it runs before
      // the claim precisely so the switch it may trigger is not deferred by the
      // claim. A second loader here would be a second answer to the same
      // question, which is the shape that produced this feature's first defect.
      transcribe: { [activeEngine] samples, language, onProgress, onInferenceEntered in
        var options = TranscriptionOptions.default
        options.language = language
        // The engine's own language answer travels with the words. Reducing this
        // to `.text` threw away the better half: the cleanup chain's ladder
        // prefers what the engine heard over what a text identifier guesses from
        // the ASR output.
        // #2809: widened to the full ASRResult so `wordTimings`/`wordTimingCoverage` reach
        // the coordinator — the only consumer today is the speaker step's telemetry.
        // #2918: the Working card's transcribing bar. Installed for THIS call and cleared
        // on both exits, so a dictation that follows never inherits the import's sink.
        await activeEngine.setTranscriptionProgressObserver(onProgress)
        do {
          // #3546 §3.7 T1: the run's own inference observation travels with this call.
          // #5414: the file call, which asks Cohere for the times the speaker step and the
          // subtitles need.
          let result = try await activeEngine.transcribe(
            fileSamples: samples, options: options, onInferenceEntered: onInferenceEntered)
          await activeEngine.setTranscriptionProgressObserver(nil)
          return result
        } catch {
          await activeEngine.setTranscriptionProgressObserver(nil)
          throw error
        }
      },
      // #2809: the dormant speaker step. Loads the bundled models fresh per call (see
      // `SpeakerLabeler`) and never touches the network — a phase-2 limb that runs after
      // ASR on the same PCM, bounded and cancellable, with no UI signal on any outcome.
      speakerLabeler: { samples, durationSeconds in
        await SpeakerLabeler().run(samples: samples, durationSeconds: durationSeconds)
      },
      emitSpeakerTelemetry: { outcome, durationSeconds, analysisMs, wordTimingCoverage in
        TelemetryService.shared.trackFileImportSpeakers(
          outcome: outcome, durationSeconds: durationSeconds, analysisMs: analysisMs,
          wordTimingCoverage: wordTimingCoverage)
      },
      emitTurnTelemetry: { outcome, turnCount, fallbackTurnCount in
        TelemetryService.shared.trackFileImportTurns(
          outcome: outcome, turnCount: turnCount, fallbackTurnCount: fallbackTurnCount)
      },
      emitRenameTelemetry: { outcome in
        TelemetryService.shared.trackFileImportRename(outcome: outcome)
      },
      emitSpeakerRetryTelemetry: { outcome in
        TelemetryService.shared.trackFileImportSpeakerRetry(outcome: outcome)
      },
      emitTurnsDisplayedTelemetry: {
        TelemetryService.shared.trackFileImportTurnsDisplayed(screen: .wizard)
      },
      // #3069: which engine, whether it and the configured polisher succeeded.
      emitRunTelemetry: {
        outcome, backend, asrModel, durationSeconds, asrOutcome, polishOutcome, provider, model,
        modelSize in
        TelemetryService.shared.trackFileImportCompleted(
          outcome: outcome, asrBackend: backend, model: asrModel,
          durationSeconds: durationSeconds, asrOutcome: asrOutcome, polishOutcome: polishOutcome,
          polishProvider: provider, polishModel: model, polishModelSize: modelSize)
      },
      // #3069: same `.asrFailed` category and fingerprint dictation's own ASR failures use
      // (one engine defect, one Sentry issue), tagged `stage: "file_import"` so it is
      // filterable separately in the Sentry UI.
      captureASRFailure: { error, backend in
        SentryBreadcrumb.captureError(
          SentryCaptureBoundaryError.normalizingTranscriptionFailure(error),
          category: .asrFailed, stage: "file_import", extra: ["backend": backend.rawValue])
      },
      // #5498: one shape-only row per attempt, and whether the import's AI Polish follows
      // dictation (no import-only choice) at the moment a run is admitted.
      emitJourneyTelemetry: { summary in
        TelemetryService.shared.trackFileImportJourney(summary)
      },
      polishFollowsDictationNow: { [settings] in settings.fileImportLLMProvider == nil },
      usageMetricsOn: { [settings] in settings.shareUsageMetrics },
      // The third workload, claiming the same one-slot engine as a dictation and
      // a crash replay.
      engineAdmission: .live(lease: engineLease, as: .fileImport),
      // The SAME lookup the polish-runtime reconciliation uses, so the page's
      // privacy line and the eviction rule cannot disagree about one model. An
      // unknown model answers `nil`, read here as NOT remote, which matches the
      // provider-only classification this replaced and never over-claims a
      // cloud upload the user did not make.
      // Three answers, passed through. `nil` means the daemon has not been
      // asked, which the page must not read as "runs here".
      // #2772: the IMPORT's polisher, not dictation's. This answers the privacy line on
      // the wizard's own page, so reading dictation's provider here would promise local
      // processing about an engine this import is not using. Same resolver the freeze
      // reads, so the line and the run cannot disagree.
      polishOllamaLocalityNow: { [settings, ollamaRemoteness] in
        settings.effectiveFileImportLLMProvider == .ollama
          ? ollamaRemoteness(settings.effectiveFileImportLLMModel) : false
      },
      refreshOllamaFacts: { [settings, ollamaSetup = setup.ollamaSetup] in
        // #5613: the AI polish page shows Ollama's row whatever is chosen, and only a detect
        // ends its launch `.detecting` ("Checking"). With Ollama chosen, the page's own
        // arming detects, and a second detect here would supersede it.
        if ollamaSetup.setupState == .detecting, settings.effectiveFileImportLLMProvider != .ollama
        {
          await ollamaSetup.detectState(trigger: "file_import")
        } else {
          await ollamaSetup.refreshDownloadedModels()
        }
      },
      // Shared with EnviousMeet's final pass (#4052); reasons at their definitions above.
      disarmEngineTimers: disarmEngineTimers,
      rearmEngineTimers: rearmEngineTimers,
      engineSelectionSettled: { [engineCoordinator] in engineCoordinator.isSelectedModelActive },
      // #4578: Transcribe a File asks the one decision first (fresh facts), then the shared
      // readiness drive; a missing engine is refused before any load, so nothing downloads.
      ensureEngineReady: {
        [weak engineCoordinator, weak speechModels, settings, asrManager] selectedModel in
        guard let engineCoordinator, let speechModels,
          settings.selectedSpeechModel == selectedModel
        else { return .notReady }
        let selected = selectedModel.family
        let installed = await speechModels.admits(.fileImport, model: selectedModel)
        guard settings.selectedSpeechModel == selectedModel else { return .notReady }
        guard installed else { return .notInstalled }

        let needsRetry = await engineCoordinator.confirmSelectedEngineRequiresRetry(selected)
        guard settings.selectedSpeechModel == selectedModel else { return .notReady }
        if needsRetry { return .requiresExplicitRetry }

        let readiness = await ensureSelectedEngineReady(selected)
        guard settings.selectedSpeechModel == selectedModel else { return .notReady }
        if readiness == .notInstalled { return .notInstalled }
        return asrManager.activeBackendType == selected ? readiness : .notReady
      },
      dictationModel: { [settings] in settings.selectedSpeechModel },
      admitsModel: { [weak speechModels] model in
        await speechModels?.admits(.fileImport, model: model) ?? false
      },
      modelCopies: .init(
        selection: { [importedModelCatalog] in await importedModelCatalog.selection(for: $0) },
        engines: importedEngineCopies),
      // The same three retries a finished dictation fires
      // (`DictationLifecycleCoordinator` on its terminal), because an import
      // blocks the same three things: an engine switch deferred by gate 6b, an
      // Ollama eviction deferred by the pinned model, and an EG-1 deactivation
      // deferred by the pinned runtime. Without this a settings change made
      // during a long import stayed pending until something unrelated happened
      // to poke the same paths.
      onEngineReleased: {
        [
          weak engineCoordinator, weak recoveryCoordinatorForEngineMutationScope, settings,
          asrManager, localPolishRuntimes
        ] in
        // #3105: THIS run's server hold is taken synchronously, so a later
        // import's hold can never be the one released, and the forced reconcile
        // waits for the release rather than being deferred behind it.
        let releaseHold = localPolishRuntimes.releaseImportHold()
        // #3289: the job is over, so its cached checker selections go; the word check's model is
        // then held only by the runtime (idle timer) and by any late answer still returning.
        fileImportRunner.releaseCheckerSelections()
        engineCoordinator?.poke(.driverStateChanged)
        settingsSync.retryDeferredOllamaEviction(settings: settings)
        settingsSync.retryDeferredOutputClassifierRelease(settings: settings)
        settingsSync.onWordCheckWorkFinished()
        Task { @MainActor in
          await releaseHold?.value
          // #2772: FORCED. An import that started its own bundled polisher armed no
          // pending flag, so the unforced call returned without reconciling and the
          // import's engine stayed resident in place of dictation's.
          settingsSync.retryDeferredEGOneDeactivation(
            settings: settings, forceReconciliation: true)
        }
        // **Recovery needs its OWN wake.** A poke that finds the selected and
        // active engines already matching returns without reaching recovery, so
        // a scan that released its mutation gate because an import held the
        // engine would wait for an unrelated trigger, or for the next launch.
        // Same call the engine-mutation scope already uses as its wake. Found by
        // Codex; timing not reproduced, and fixed because it is one line and its
        // failure is silent.
        recoveryCoordinatorForEngineMutationScope?.requestRecoveryRecheck()
      },
      // The user's words, read LIVE at Start rather than held from launch: the
      // propagator is the one place that knows the current vocabulary, and an
      // import started after the user adds a word should use it.
      // The wizard's steps WRITE settings when the user picks, so freezing
      // settings here freezes exactly what the user chose on those screens.
      beginRun: {
        [settings, customWordsPropagator, localPolishRuntimes, drivers, modelDelivery] plan in
        let snapshot = FileImportSettingsFreeze.snapshot(settings: settings, choice: plan.choice)
        // #4353 D6: the list is captured here, with the settings, for the whole run.
        fileImportRunner.freeze(
          settings: snapshot, vocabulary: customWordsPropagator.corrector,
          cloudModelList: cloudModelList.snapshot?.list, openAIAuth: settings.openAIAuthMode)
        // #3289: Start and Clean it again both come through here, after the claim; preload the word
        // check now for a run whose FROZEN engine has no checker of its own, so the first part finds
        // it loading or ready. Opening the page or a refused claim never reaches this line.
        checkerEligibility.wordCheck?.fileImportStarted(
          needsWordCheck: snapshot.allowsLearnedFixes
            && !LearnedWordCheckerEngine.hasOwnChecker(
              LLMProvider(rawValue: snapshot.llmProvider) ?? .none)
        )
        var configuration = FileImportSettingsFreeze.configuration(
          for: snapshot,
          ollamaModelIsRemote: snapshot.llmProvider == LLMProvider.ollama.rawValue
            ? ollamaRemoteness(snapshot.llmModel) : false)
        // #3546 §3.7 T1: the frozen engine's serving model, read at the same freeze.
        // #5414: a run on its own copy names that copy's model.
        configuration.asrModel = plan.copy?.identity ?? FileImportSettingsFreeze.frozenASRModel(
          backend: configuration.backendType,
          parakeetServing: drivers.driver(for: .parakeet).servingModelAttribution,
          whisperServing: drivers.driver(for: .whisper).servingModelAttribution,
          whisperValidated: drivers.driver(for: .whisper).requestedModelAttribution,
          cohere: CohereDeliveryWiring.identity(of: plan.choice.model, in: modelDelivery))
        // #2772: **the import starts its OWN bundled polisher.**
        //
        // Since the import's polisher is chosen independently of dictation's, EG-1 can be
        // this run's engine while dictation is on Gemini — and `PipelineSettingsSync`
        // deliberately activates dictation's engine only, because these two servers compete
        // for one resource and starting both is the conflict its ordering exists to
        // prevent. Without this call the run would ask a stopped server to polish and every
        // part would come back raw, silently. Found by chunk-2 review; the first attempt
        // widened that reconciler to a union and only widened its STOP half, which bought
        // nothing.
        //
        // Ordered AFTER the freeze on purpose: the configuration names which server this
        // run depends on, `pinnedLocalProvider()` reports it for as long as the run holds
        // it, and `onEngineReleased` reconciles back to dictation's selection at the end.
        // Idempotent, so a run whose engine is already the resident one costs nothing.
        return configuration
      },
      // #2772: AWAITED, not fired and forgotten. `activateAndProbe` returns the task that
      // brings the server up; discarding it let the first part reach a server that was
      // still starting. Measured in Live UAT 2026-09-10: EG-1 requested, skipped `notReady`
      // after 0.2ms, `Local polish server ready` immediately afterwards, user got raw words
      // with nothing on screen saying why.
      //
      // Only the BUNDLED servers are prepared here. Ollama is the user's own process and
      // the cloud providers have nothing on this Mac to start, which is the same set
      // `localPolishProvider` already names for the eviction pin.
      prepareLocalPolish: { [localPolishRuntimes] configuration in
        guard let localPolish = configuration.localPolishModel else { return true }
        // A nil activation is a refusal before the server is even asked: another session
        // pins the engine, or an activation blocker stands. Red after the probe is the server
        // itself not coming up. Either way the cleanup is refused rather than run against a
        // missing endpoint, which the polish step would read as a silent skip.
        guard let runtime = localPolishRuntimes.runtime(for: localPolish),
          let activation = runtime.activateAndProbe()
        else { return false }
        await activation.value
        // The ENDPOINT, not `health`. The import already holds the engine lease here, so the
        // activation's probe sees the engine busy and skips on purpose, leaving `health` at
        // whatever the last probe said; a server that just came up after an earlier red
        // verdict would be refused on stale advice. The endpoint is what the run will use.
        guard await runtime.activeEndpoint() != nil else { return false }
        return await localPolishRuntimes.holdForImport(localPolish)
      },
      // #2772 finding 11: the third writer of History, beside dictation and crash replay.
      // Through the COORDINATOR rather than the store, so the row appears immediately —
      // writing to disk alone would leave History showing the old list until the next
      // launch, which is indistinguishable from not saving at all.
      saveToHistory: { [transcriptCoordinator] transcript in
        try await transcriptCoordinator.saveAndShow(transcript)
      },
      saveToHistoryWithTiming: { [transcriptCoordinator] transcript, timingSidecar in
        try await transcriptCoordinator.saveAndShow(transcript, timingSidecar: timingSidecar)
      },
      // The cleaned write, which may only update a row that is still there. History is
      // reachable throughout a cleanup, so a deletion between the two writes has to stand.
      updateHistoryRow: { [transcriptCoordinator] transcript in
        try await transcriptCoordinator.updateExistingRow(transcript)
      },
      // The speaker-fields write (#2810 addendum §3 E) — reads the row's CURRENT state at
      // call time, so it can never clobber a rename that landed while cleanup was running.
      // #3147 PR3: fenced by the import attempt the wizard's document came from.
      mergeSpeakerFields: { [transcriptCoordinator] id, attemptID, analysis, turns in
        try await transcriptCoordinator.mergeImportedSpeakerFields(
          id: id, expectedAttemptID: attemptID, analysis: analysis, turns: turns)
      },
      // The rename write (#2811, phase 4) — same underlying method, an explicit rename pair
      // this time.
      writeExplicitRename: { [transcriptCoordinator] id, analysis, turns, explicitRename in
        try await transcriptCoordinator.mergeSpeakerFields(
          id: id, analysis: analysis, turns: turns, explicitRename: explicitRename)
      },
      currentHistoryRow: { [transcriptCoordinator] id in transcriptCoordinator.currentRow(id: id) },
      historyRowExists: { [transcriptCoordinator] id in transcriptCoordinator.hasRow(id: id) },
      processParts: { [fileImportRunner] parts, language, onOutcome in
        try await fileImportRunner.process(
          parts: parts, engineLanguage: language, onOutcome: onOutcome)
      })
    // History announces a deleted row; the wizard drops the retry audio it holds for that
    // row (#2811, cloud review of PR #2846). Late-bound because History's coordinator is
    // built first.
    transcriptCoordinator.onRowDeleted = { [weak fileImportCoordinator] id in
      fileImportCoordinator?.noteHistoryRowDeleted(id)
    }
    // And History asks whether a row's import is still cleaning (#2851 §3 D): the detail
    // view discloses "Not fully polished" only on a finished document.
    transcriptCoordinator.isImportInProgress = { [weak fileImportCoordinator] id in
      fileImportCoordinator?.isSettlingTurns(of: id) ?? false
    }
    fileImportCoordinatorForGates = fileImportCoordinator
    self.fileImportCoordinator = fileImportCoordinator
    // #3242: the word check never idle-unloads while a dictation that uses it is in flight, and a
    // take keeps the check its FROZEN provider selects. The drivers' session config is the in-flight
    // authority: it lives from arming to the terminal, unlike the published pipeline state (an
    // external error can show `.error` while the kernel is still processing).
    // #3289: a file import holding the engine counts too, from its claim until its work exits (which
    // outlasts Stop), with the need read from the run's FROZEN provider. Wired here, after the
    // coordinator exists, so the closure can see it.
    checkerEligibility.wordCheck?.inFlightWorkNeedsWordCheck = {
      [
        weak drivers, weak fileImportCoordinator, weak fileImportRunner
      ] in
      WordCheckRuntime.workNeedsWordCheck(
        dictationProviders: (drivers?.all ?? []).compactMap(\.currentSessionConfig)
          .filter(\.fixLearnedWords).map(\.llmProvider),
        importHoldsEngine: fileImportCoordinator?.isEngineHeld == true
          || transcriptRetranscriptionForGates?.isEngineHeld == true
          || historyRepolishForGates?.heldRun != nil,
        importProvider: fileImportRunner?.frozenAllowsLearnedFixes == true
          ? fileImportRunner?.frozenLLMProvider : nil)
    }
    let setupOwners = OnboardingLiveOwners(
      settings: settings, modelDelivery: modelDelivery, whisperSetup: setup.whisperSetup,
      speechModels: speechModels,
      localPolish: localPolishRuntimes, engineCoordinator: engineCoordinator,
      aiAvailability: aiAvailability, llmDiscovery: llmDiscovery,
      savedKeyPresence: savedKeyPresence, permissions: permissions,
      egOneSizeCatalog: egOneSizeCatalog, cloudModelList: cloudModelList,
      dictationRuntime: dictationRuntime, application: presentationEffects.application,
      setupShortcutMonitor: setupShortcutMonitor,
      credentials: CredentialWriter(
        keychainManager: keychainManager, presence: savedKeyPresence,
        discovery: llmDiscovery),
      liveRecording: liveRecordingState, audioDevices: audioDeviceList)
    let setupSession = SetupSession.live(setupOwners, progress: onboardingProgress)
    self.setupSession = setupSession
    appWindowCoordinator.setupSession = setupSession
    setupSession.onCompleted = { [weak appWindowCoordinator, weak menuBarController] in
      menuBarController?.updateIcon()
      appWindowCoordinator?.finishSetup()
    }
    setupSession.onProgrammaticDismissal = { [weak appWindowCoordinator] in
      appWindowCoordinator?.refreshActivationPolicy(excluding: nil)
    }
    #if DEBUG
      self.debugImportDoor = DebugImportDoor(
        coordinator: fileImportCoordinator,
        // The screen's gate, composed from the same coordinators the screen reads; the
        // door has no editor and so no unsaved-key draft.
        polishReadiness: {
          [
            settings, keychainManager, llmDiscovery, localPolishRuntimes, aiAvailability, setup,
            savedKeyPresence, chatGPTAccount
          ] in
          let provider = settings.effectiveFileImportLLMProvider
          // The probes the screen runs on every appearance, through the same owner.
          await FileImportPolishGate.armImport(
            provider, trigger: "import_door", setup: setup, availability: aiAvailability)
          // The probe suspended; a provider changed underneath it would be judged with
          // another engine's facts. Re-read and defer rather than answer for the wrong one.
          guard provider == settings.effectiveFileImportLLMProvider else {
            return .blocked(.checking)
          }
          return FileImportPolishGate.readiness(
            provider: provider,
            savedKey: FileImportPolishGate.savedKey(
              for: provider, keychain: keychainManager, presence: savedKeyPresence),
            hasUnsavedKeyDraft: false,
            importOllamaModel: settings.fileImportLLMProvider == nil
              ? settings.ollamaModel : settings.fileImportOllamaModel,
            llmDiscovery: llmDiscovery, localPolishRuntimes: localPolishRuntimes,
            egOneSize: settings.preferredEGOneSize,
            aiAvailability: aiAvailability, setup: setup, savedKeyPresence: savedKeyPresence,
            chatGPTPlan: chatGPTAccount.planFact)
        })
      // #3765: every closure reads the app's own owner at request time; none caches.
      let driverFor: @MainActor (ASRBackendType) -> KernelDictationDriver = { [drivers] backend in
        drivers.driver(for: backend)
      }
      let devControlDictation = DevControlDictation(
        launchID: UUID(),
        control: DevControlDictation.Control(
          activeBackend: { [engineCoordinator] in engineCoordinator.status.active.family },
          driverState: { driverFor($0).state },
          readiness: { driverFor($0).engineReadiness },
          continuingTakeID: { driverFor($0).continuingSessionID },
          lastTakeID: { driverFor($0).lastTakeID },
          terminalFacts: { DevControlDictation.TerminalFacts.of(driverFor($0), takeID: $1) },
          start: { [dictationRuntime] in
            await dictationRuntime.toggleRecording(source: .programmatic)
          },
          stop: { [dictationRuntime] in await dictationRuntime.devControlUserStop() },
          cancel: { [dictationRuntime] in
            await dictationRuntime.cancelRecording(trigger: .cancelButton)
          },
          frontApp: .live))
      // Before the door can admit a start, so no take's terminal is missed.
      dictationLifecycleCoordinator.devControlSessionEndedWithoutSave = {
        [weak devControlDictation] backend, ending in
        devControlDictation?.sessionEndedWithoutSave(backend, ending)
      }
      dictationLifecycleCoordinator.devControlSessionTerminalAccepted = {
        [weak devControlDictation] backend, takeID in
        devControlDictation?.sessionTerminalAccepted(backend, takeID)
      }
      self.devControlDoor = DevControlDoor(
        dispatcher: DevControlDispatcher(
          settings: settings,
          writeContext: DevControlSettings.WriteContext(
            modelCatalog: { [llmDiscovery] in
              DevControlSettings.ModelCatalog(
                provider: llmDiscovery.stateProvider, models: llmDiscovery.discoveredModels)
            },
            loadCachedModelCatalog: { [llmDiscovery] provider in
              llmDiscovery.loadCachedModels(for: provider)
            },
            cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
            connectedInputUIDs: { AudioDeviceEnumerator.allInputDevices().map(\.uid) },
            inputChannelCounts: {
              Dictionary(
                AudioDeviceEnumerator.allInputDevices().map { ($0.uid, $0.inputChannelCount) },
                uniquingKeysWith: { first, _ in first })
            },
            pillWordsCapability: { [pillAppearance] in pillAppearance.wordsCapability }),
          status: DevControlDispatcher.StatusSources(
            engineStatus: { [engineCoordinator] in engineCoordinator.status },
            isSwitching: { [engineCoordinator] in engineCoordinator.isSwitching },
            driverState: { [drivers] backend in drivers.driver(for: backend).state },
            parakeetDelivery: { [modelDelivery] in modelDelivery.parakeetState },
            whisperSetup: { [setup] in setup.whisperSetup.setupState },
            isFileImportRunning: { [fileImportCoordinator] in fileImportCoordinator.isRunning },
            savedKeyState: { [savedKeyPresence] in savedKeyPresence.state(for: $0) }),
          history: DevControlDispatcher.HistorySource(
            visibleTranscripts: { [transcriptCoordinator] in
              try await transcriptCoordinator.savedHistoryForDiagnostics()
            },
            savedRow: { [transcriptCoordinator] id in
              try await transcriptCoordinator.savedRowForDiagnostics(id: id)
            },
            // #4798: the History card's own Delete (text and recordings).
            delete: { [transcriptCoordinator] id in
              await transcriptCoordinator.deleteHistoryItem(
                id: .transcript(id), kind: .textAndRecordings)
            }),
          models: DevControlDispatcher.ModelActions(
            parakeetDownload: { [modelDelivery] in modelDelivery.resumeParakeetDownload() },
            parakeetCancel: { [modelDelivery] in modelDelivery.cancelParakeetDownload() },
            whisperDownload: { [setup] in setup.whisperSetup.downloadModel() },
            whisperCancel: { [setup] in setup.whisperSetup.cancelDownload() },
            egOneDownload: { [egOneSizeActions] in egOneSizeActions.download($0) },
            egOneCancel: { [egOneSizeActions] in egOneSizeActions.cancel($0) },
            egOneRemove: { [egOneSizeActions, settings] size in
              egOneSizeActions.remove(
                size, settings: settings,
                recommendation: SetupAdvice.recommendedEGOneSize(
                  languageMode: settings.languageMode))
            },
            egOneState: { [egOneSizeActions] in egOneSizeActions.installState($0) },
            s1MiniDownload: { [localPolishRuntimes] in
              guard let runtime = localPolishRuntimes.runtime(for: .singleModel(for: .s1Mini)),
                runtime.installState.acceptsDownloadStart
              else { return false }
              runtime.startDownload()
              return true
            },
            s1MiniCancel: { [localPolishRuntimes] in
              localPolishRuntimes.runtime(for: .singleModel(for: .s1Mini))?.cancelDownload()
            },
            s1MiniState: { [localPolishRuntimes] in
              localPolishRuntimes.runtime(for: .singleModel(for: .s1Mini))?.installState
            },
            egmDownload: { [modelDelivery] in modelDelivery.startEGMDownload() },
            egmCancel: { [modelDelivery] in modelDelivery.cancelEGMDownload() },
            egmRemove: { [modelDelivery] in modelDelivery.removeEGMModel() },
            egmState: { [modelDelivery] in
              modelDelivery.egmHandle == nil ? nil : modelDelivery.egmState
            },
            cohereDownload: { [speechModels] model in speechModels.cohere.pressDownload(model) },
            cohereUse: { [speechModels, engineCoordinator] model in
              Task {
                await engineCoordinator.useAfterDownload(model) {
                  await speechModels.requestDownload(model: model)
                }
              }
            },
            cohereCancel: { [speechModels] model in speechModels.cohere.cancelDownload(model) },
            cohereRemove: { [speechModels] model in speechModels.cohere.remove(model) != nil },
            cohereState: { [speechModels] model in
              guard let facts = speechModels.cohere.facts[model] else { return nil }
              var reply = DevControlDispatcher.project(facts.delivery)
              reply["installed"] = facts.installed.map { $0 as Any } ?? NSNull()
              reply["removing"] = facts.isRemoving
              return reply
            }),
          dictation: devControlDictation,
          credentials: CredentialWriter(
            keychainManager: keychainManager, presence: savedKeyPresence,
            discovery: llmDiscovery),
          chatGPT: chatGPTSignIn,
          words: customWordsCoordinator,
          meetings: DevControlMeetings(
            sources: DevControlMeetings.Sources(
              coordinator: { [meetingBox] in meetingBox.coordinator },
              startFlow: { [meetingBox] in meetingBox.startFlow },
              transcripts: { [transcriptCoordinator] in transcriptCoordinator },
              egOneSlots: { [localPolishRuntimes] in
                await localPolishRuntimes.egOne.observeServerSlotsForDebug()
              },
              noteApps: { [meetingBox] in meetingBox.noteApps })),
          calls: DevControlCalls(
            sources: DevControlCalls.Sources(
              coordinator: { [meetingBox] in meetingBox.callDetection })),
          onboarding: .live(
            setupOwners, setupSession: setupSession),
          features: DevControlFeatures(
            snippets: snippetsCoordinator, packs: vocabularyPackManager,
            updates: { [updateCoordinatorHolder] in updateCoordinatorHolder.coordinator },
            pills: pillPreviewController,
            bluetooth: FastBluetoothMode(settings: settings, devices: audioDeviceList))))
    #endif
    // #3972 C4a: EnviousMeet, bootstrapped here so it lives independently of any view.
    engineCoordinator.onMintingEnded = { [meetingWakes] in meetingWakes.poke() }
    let meetingMemoryPressure = MeetingMemoryPressure()
    // #3973, #4105: EnviousMeet's live words run on the engine and language the user chose
    // (Apple's meeting module or the Universal engine), frozen at each Start, never a download
    // and never Apple's dictation module; each Universal decode waits while a dictation runs on a
    // streaming engine. One choice owner serves Start and the Live words row.
    let universalAdmitted = WhisperPreviewDeliveryWiring.makeUniversalAdmitted(
      modelDelivery: modelDelivery, settings: settings)
    let meetingLiveWordsChoice = MeetingLiveWordsChoice.Initializer(
      environment: .init(
        settings: settings,
        inventory: {
          await MeetingLiveWordsChoice.liveInventory(universalAdmitted: universalAdmitted)
        },
        appleEquivalent: MeetingLiveWordsChoice.liveAppleEquivalent))
    // #4355 PR C: the recording meeting's live speaker labels. The model is read once per meeting
    // through the delivery door; dictation (recording, transcribing or polishing on either engine)
    // goes first.
    let meetingLiveSpeakers = MeetingLiveSpeakers(
      dependencies: .init(
        admittedDirectory: { [modelDelivery] in
          await modelDelivery.admittedLiveSpeakerModelDirectory()
        },
        isDictationActive: { [liveRecordingState] in liveRecordingState.isDictationActive },
        modelRevision: { [modelDelivery] in
          modelDelivery.speakerLiveRegistration?.manifest.identity.revision
        }))
    let meetingLiveWords = MeetingLiveWords(
      dependencies: .init(
        resolveChoice: { [meetingLiveWordsChoice] forcing in
          let resolution =
            if let forcing {
              await meetingLiveWordsChoice.resolve(forcing: forcing)
            } else {
              await meetingLiveWordsChoice.materializeIfUnset()
            }
          await AppLogger.shared.log(
            "MEETING_LIVE_WORDS choice \(MeetingLiveWordsChoice.logDescription(resolution))"
              + (forcing.map { " forced=\($0.rawValue)" } ?? ""),
            category: "Meetings")
          return resolution
        },
        resolveApple: { tag in await ApplePreviewEngineResolver.resolveMeeting(languageTag: tag) },
        resolveUniversal: WhisperPreviewDeliveryWiring.makeMeetingResolver(
          modelDelivery: modelDelivery, settings: settings),
        // #4325: the installed Apple meeting tag that stands in for a Universal language whose
        // model is not downloaded, read from the same inventory and equivalence Start uses.
        resolveAppleStandIn: { [meetingLiveWordsChoice] code in
          await MeetingLiveWordsChoice.installedAppleStandIn(
            forUniversal: code, owner: meetingLiveWordsChoice)
        },
        isHeartStreaming: { [settings, liveRecordingState] in
          await MainActor.run {
            WhisperPreviewDeliveryWiring.meetingDecodeMustWait(
              settings: settings, dictationActive: liveRecordingState.isDictationActive)
          }
        }),
      choiceOwner: meetingLiveWordsChoice, speakers: meetingLiveSpeakers)
    // #3973: removing the Universal model lets dictation's preview and the meeting's live
    // words both go before the one residency wait and the delete.
    PreviewModelRemoval.install(
      on: modelDelivery, dictation: livePreview, meeting: meetingLiveWords)
    let noteAppsModel = NoteAppsModel(
      store: .live(bundleID: Bundle.main.bundleIdentifier ?? "com.enviouswispr.app"))
    var meetingInputs = MeetingWiring.Inputs(
      store: meetingStore,
      settings: settings, permissions: permissions, otherAudioHold: otherAudioHold,
      transcriptCoordinator: transcriptCoordinator,
      isDictationIdle: { [liveRecordingState, engineCoordinator] in
        // Paste runs inside `.polishing`, so `isDictationActive` covers it; the clipboard
        // restore after it is a pasteboard write, not compute, and is not waited for.
        !liveRecordingState.isDictationActive && !engineCoordinator.isMintingAnySession
      },
      dictationWakes: meetingWakes,
      sharedEngine: MeetingWiring.SharedEngine(
        admission: .live(lease: engineLease, as: .meeting),
        isSwitchSettled: { [weak engineCoordinator] in
          // A switch refused because the picked model is not downloaded never applies; the
          // pass then uses the running engine instead of waiting for it (#4052 review).
          guard let status = engineCoordinator?.status else { return true }
          return status.selected == status.active || !status.selectedInstalled
        },
        activeBackend: { [asrManager] in asrManager.activeBackendType },
        ensureReady: { [weak engineCoordinator, activeEngine] in
          await MeetingWiring.borrowedEngineReadiness(
            switchRefused: {
              guard let status = engineCoordinator?.status else { return false }
              return status.selected != status.active && !status.selectedInstalled
            },
            ensureSelected: {
              switch await ensureSelectedEngineReady(nil) {
              case .ready: .ready
              case .notInstalled: .notInstalled
              case .notReady, .requiresExplicitRetry: .notReady
              }
            },
            readyRunning: {
              guard (try? await activeEngine.load()) != nil else { return false }
              return await activeEngine.isLoaded()
            })
        },
        isModelLoaded: { [asrManager] in asrManager.isModelLoaded },
        isLoadOrUnloadInFlight: { [concreteASRManager] in concreteASRManager.isLoadOrUnloadInFlight
        },
        publishedSelection: { [concreteASRManager] in concreteASRManager.publishedSelection },
        transcribe: { [activeEngine] samples, language in
          // #4105: the meeting's transcript language, never dictation's setting.
          var options = TranscriptionOptions.default
          options.language = language
          return try await activeEngine.transcribe(samples, options, nil)
        },
        disarmEngineTimers: disarmEngineTimers,
        rearmEngineTimers: rearmEngineTimers,
        recoveryRecheck: {
          recoveryCoordinatorForEngineMutationScope?.requestRecoveryRecheck()
        }),
      memoryPressure: meetingMemoryPressure,
      offlineModeAdmission: concreteASRManager,
      meetingSelection: { [parakeetUpgrade] in await parakeetUpgrade.meetingSelection() },
      parakeet: MeetingWiring.ParakeetInstallation(
        installed: { [weak speechModels] in await speechModels?.freshInstalled(.parakeet) ?? false
        },
        installedNow: { [weak speechModels] in speechModels?.installedSnapshot(.parakeet) == true }),
      modelUseGate: modelDelivery.controller.meetingModelUseGate,
      isDeliveryEnabled: { [modelDelivery] in modelDelivery.parakeetHandle?.isEnabled() ?? false },
      // #3853: a final pass ending also rechecks Ollama residency (a Transcribe again starts no
      // summary, so no summary hook would).
      workChanged: { [weak engineCoordinator, weak settingsSync, settings] in
        engineCoordinator?.poke(.parakeetUpgradeOwed)
        settingsSync?.retryDeferredOllamaEviction(settings: settings)
      },
      log: { line in
        Task { await AppLogger.shared.log(line, level: .info, category: "Meetings") }
      },
      keychain: keychainManager,
      cloudModelList: { [cloudModelList] in cloudModelList.snapshot?.list },
      noteApps: noteAppsModel,
      detectedStartWanted: { [meetingBox] in
        await meetingBox.callDetection?.detectedStartStillWanted() ?? false
      },
      onPhaseChange: { [meetingBox, bluetoothFormat] in
        bluetoothFormat.meetingChanged(meetingBox.coordinator?.isCapturing ?? true)
        meetingBox.callDetection?.meetingPhaseChanged()
      })
    meetingInputs.noteDestinations[.appleNotes] = AppleNotesDestination(
      events: appleNotesSendEvents)
    // #5652: making these reads no Keychain and sends nothing. The first question does.
    let notionHTTP: NotionHTTP = LiveNotionHTTP().send
    let notionSession = NotionSession(store: .live, http: notionHTTP)
    let notionDestination = NotionDestination(
      session: notionSession, http: notionHTTP, appVersion: AppConstants.appVersion)
    meetingInputs.noteDestinations[.notion] = notionDestination
    meetingInputs.liveWords = meetingLiveWords
    meetingInputs.neuralSpeakersAvailable = { [modelDelivery] in
      let live = await modelDelivery.admittedLiveSpeakerModelDirectory()
      let final = await modelDelivery.admittedFinalSpeakerModelDirectory()
      return live != nil && final != nil
    }
    meetingInputs.analyzeNeuralSpeakers = { [modelDelivery, meetingLiveSpeakers] request in
      await MeetingSpeakerAnalyzer.analyzeNeural(
        request.audio, remainingBudgetSeconds: request.remainingBudgetSeconds,
        makeWork: { audio in
          Task {
            try Task.checkCancellation()
            // Join retired cleanup, but never wait for another recording's live model to end.
            guard await meetingLiveSpeakers.prepareForFinishedAnalysis() else {
              throw CancellationError()
            }
            try Task.checkCancellation()
            let finished: Bool
            switch request.preset {
            case .offline: finished = true
            case .low: finished = false
            }
            let segments = try await modelDelivery.withSpeakerModelUse(finished: finished) {
              directory in
              try await MeetingNeuralSpeakerAnalyzer.analyze(
                audio, directory: directory, preset: request.preset,
                canContinue: {
                  guard await request.canContinue() else { return false }
                  return await MainActor.run { meetingLiveSpeakers.modelState == nil }
                })
            }
            guard let segments else { throw CocoaError(.fileReadNoSuchFile) }
            return segments
          }
        })
    }
    let egmSummaryEngine = EGMSummaryEngine(
      customVocabulary: { [weak customWordsCoordinator] in
        guard let words = customWordsCoordinator?.customWords else { return "" }
        return EGMSummaryEngine.formatVocabularyHint(words)
      },
      modelDirectory: { [weak modelDelivery] in
        modelDelivery?.egmDirectory ?? EGMSummaryEngine.defaultModelDirectory
      },
      isAdmitted: { [weak modelDelivery] in
        guard let modelDelivery else { return false }
        return !modelDelivery.isRemovingEGM && modelDelivery.egmHandle != nil
          && modelDelivery.egmState == .admitted
      })
    self.egmSummaryEngine = egmSummaryEngine
    meetingInputs.egmSummaryEngine = egmSummaryEngine
    meetingInputs.isEGMWaitingForDownload = { [weak modelDelivery] in
      modelDelivery?.isEGMWaitingForDownload ?? false
    }
    meetingInputs.presentSummaryLimit = {
      [weak recordingOverlay, weak navigationCoordinator, weak appWindowCoordinator]
      failure, isCurrent in
      recordingOverlay?.present(
        .meetingSummaryLimit(
          provider: failure.provider, isStillWanted: isCurrent,
          onChooseEngine: {
            guard let navigationCoordinator, let appWindowCoordinator else { return }
            MeetingSummarySettingsLink.highlightChoice(navigationCoordinator)
            appWindowCoordinator.showWindow()
          }))
    }
    let refreshRules: @Sendable () -> Void = {
      Task.detached(priority: .utility) {
        // Independent stores: one document's failure never delays the other.
        async let talker = RemoteRules.talker.refreshIfDue()
        async let mute = RemoteRules.mute.refreshIfDue()
        _ = await (talker, mute)
      }
    }
    meetingInputs.refreshRules = refreshRules
    // The day's rules downloads at launch, off the launch path. Setup rules refresh on their own
    // (#4528 B2): a meeting start never triggers them.
    refreshRules()
    Task.detached(priority: .utility) { await SetupRulesStore.inForce.refreshIfDue() }
    let callDetectionNow: @MainActor () -> Date = {
      Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
    }
    // #4013 13B: one owner of the microphone watcher for call prompts and speaker capture.
    let callSources = CallSourceDiscovery(
      dependencies: .init(
        snapshot: { rule, pid, retained in
          await CallEvidenceRead.boundedSnapshot(rule: rule, pid: pid, retained: retained)
        }, now: callDetectionNow))
    meetingInputs.callSources = callSources
    meetingInputs.liveVocabulary = { [weak livePreview] in
      livePreview?.vocabularySnapshot()
        ?? LivePreviewVocabulary(lookups: nil, contextualPhrases: [], dictionaryEnabled: false)
    }
    // #3973 C3: the Whisper final engine: the shared delivery's model, dictation's backend for
    // the one-copy case, and the meeting's own copy otherwise.
    meetingInputs.whisper = MeetingWiring.WhisperEngine(
      modelPath: whisper.admittedModelPath,
      modelIdentity: { [identity = whisper.modelIdentity] in identity },
      isDeliveryEnabled: whisper.isDeliveryEnabled,
      transcribeShared: { [whisperBackend] samples, language in
        try await whisperBackend.transcribeForMeeting(audioSamples: samples, language: language)
      },
      ownLoad: { [meetingWhisperEngine] path in try await meetingWhisperEngine.load(modelPath: path)
      },
      ownTranscribe: { [meetingWhisperEngine] samples, language in
        try await meetingWhisperEngine.transcribe(samples: samples, language: language)
      },
      ownUnload: { [meetingWhisperEngine] in await meetingWhisperEngine.unload() },
      isReadyForMenu: { [setupService = whisper.setupService] in
        setupService.setupState == .ready
      })
    // #5414: the Cohere final engines, the same three parts.
    meetingInputs.cohere = MeetingWiring.CohereEngine(
      installed: { [weak speechModels] model in
        await speechModels?.admits(.meetingTranscript, model: model) ?? false
      },
      isDeliveryEnabled: { [weak speechModels] model in
        speechModels?.isDeliveryEnabled(model: model) ?? false
      },
      modelPath: { [weak modelDelivery] model in
        await CohereDeliveryWiring.admittedPath(of: model, in: modelDelivery)
      },
      modelIdentity: { [modelDelivery] model in
        CohereDeliveryWiring.registration(of: model, in: modelDelivery).map {
          "\($0.manifest.identity.name):\($0.manifest.identity.revision)"
        }
      },
      activeModel: { [asrManager] in
        activeCohereSize.activeModel(family: asrManager.activeBackendType)
      },
      transcribeShared: { [cohereBackend] model, samples, language in
        try await cohereBackend.transcribeForMeeting(
          model: model, audioSamples: samples, language: language)
      },
      ownLoad: { [meetingCohereEngine] model, path in
        try await meetingCohereEngine.load(model: model, modelPath: path)
      },
      ownTranscribe: { [meetingCohereEngine] samples, language in
        try await meetingCohereEngine.transcribe(samples: samples, language: language)
      },
      ownUnload: { [meetingCohereEngine] in await meetingCohereEngine.unload() },
      isReadyForMenu: { [weak speechModels] model in
        speechModels?.installedSnapshot(model: model) == true
      })
    let meetingCoordinator = MeetingWiring.make(meetingInputs)
    noteAppsModel.onChange = { [weak meetingCoordinator] in
      meetingCoordinator?.noteSender?.lookAtWaiting()
    }
    self.noteAppsModel = noteAppsModel
    self.notionAccess = NotionAccess(
      signIn: NotionSignInCoordinator(
        session: notionSession, http: notionHTTP,
        dependencies: .init(
          showSettings: { [weak navigationCoordinator, weak appWindowCoordinator] in
            navigationCoordinator?.request(.meetings(.noteApps))
            appWindowCoordinator?.showWindow()
          },
          signedIn: { [weak meetingCoordinator, weak noteAppsModel] workspace in
            noteAppsModel?.signedInToNotion(workspaceID: workspace.id)
            meetingCoordinator?.noteSender?.lookAtWaiting()
          })),
      session: notionSession, destination: notionDestination)
    #if DEBUG
      meetingBox.noteApps = noteAppsModel
    #endif
    // #3147: one now-playing owner for meeting and dictation recordings: starting one pauses
    // the other, and every deletion stops that recording's players before its files go.
    let playbackArbiter = PlaybackArbiter()
    meetingCoordinator.playbackArbiter = playbackArbiter
    transcriptCoordinator.recordings?.arbiter = playbackArbiter
    // #4799: retention never removes audio that History's Save audio is saving.
    let historyAudioExport = HistoryAudioExport()
    meetingCoordinator.isExportingAudio = { [weak historyAudioExport] in
      historyAudioExport?.isExporting(.meeting($0)) ?? false
    }
    transcriptCoordinator.recordings?.isExporting = { [weak historyAudioExport] in
      historyAudioExport?.isExporting(.dictation($0)) ?? false
    }
    // #3147 PR3: an import's original-file players stop before its link, content or row
    // changes (relink, Transcribe again with, deletion, Delete All).
    transcriptCoordinator.onImportedContentWillChange = { [weak playbackArbiter] rowID in
      playbackArbiter?.stopForDeletion(.transcript(rowID))
    }
    // #3147 PR3: the original files, read through the same arbiter the line above stops, so a
    // relink this owner writes is recognised as its own (`ImportedSources.afterSourceWrite`).
    let importedSources = ImportedSources(
      coordinator: transcriptCoordinator, arbiter: playbackArbiter)
    // #3147 PR3: Transcribe again with. Same `.fileImport` lease and the same cleanup runner and
    // polisher hold as Transcribe a File (the lease keeps the two from overlapping), the chosen
    // model on its own copy, and the wizard's release retries afterwards.
    let freezeHistoryCleanup:
      @MainActor (FileSpeechChoice, HistoryPolishChoice?, Bool) -> ImportedFileTranscriber.FrozenRun =
        {
          speech, choice, appliesDictionaryCleanup in
          let snapshot = FileImportSettingsFreeze.snapshot(
            settings: settings, choice: speech, polishOverride: choice,
            appliesDictionaryCleanup: appliesDictionaryCleanup)
          fileImportRunner.freeze(
            settings: snapshot, vocabulary: customWordsPropagator.corrector,
            cloudModelList: cloudModelList.snapshot?.list, openAIAuth: settings.openAIAuthMode)
          checkerEligibility.wordCheck?.fileImportStarted(
            needsWordCheck: snapshot.allowsLearnedFixes
              && !LearnedWordCheckerEngine.hasOwnChecker(
                LLMProvider(rawValue: snapshot.llmProvider) ?? .none)
          )
          let configuration = FileImportSettingsFreeze.configuration(
            for: snapshot,
            ollamaModelIsRemote: snapshot.llmProvider == LLMProvider.ollama.rawValue
              ? ollamaRemoteness(snapshot.llmModel) : false)
          return ImportedFileTranscriber.FrozenRun(settings: snapshot, configuration: configuration)
        }
    let historyCleanup = ImportedFileTranscriber.Cleanup(
      // #5414: the file's own language; the person's English spelling applies when it is English.
      freeze: { selection, language in
        freezeHistoryCleanup(
          FileSpeechChoice(
            model: selection.modelID, language: language, spelling: settings.englishSpelling),
          nil, true)
      },
      prepareLocalPolish: { [localPolishRuntimes] configuration in
        // The wizard's `prepareLocalPolish`, verbatim in behaviour.
        guard let localPolish = configuration.localPolishModel else { return true }
        guard let runtime = localPolishRuntimes.runtime(for: localPolish),
          let activation = runtime.activateAndProbe()
        else { return false }
        await activation.value
        guard await runtime.activeEndpoint() != nil else { return false }
        return await localPolishRuntimes.holdForImport(localPolish)
      },
      processParts: { [fileImportRunner] parts, language, onOutcome in
        try await fileImportRunner.process(
          parts: parts, engineLanguage: language, onOutcome: onOutcome)
      },
      release: {
        [
          weak engineCoordinator, weak settingsSync, settings, localPolishRuntimes,
          fileImportRunner
        ] in
        // The wizard's `onEngineReleased` retries, for the same deferred work.
        let releaseHold = localPolishRuntimes.releaseImportHold()
        fileImportRunner.releaseCheckerSelections()
        engineCoordinator?.poke(.driverStateChanged)
        settingsSync?.retryDeferredOllamaEviction(settings: settings)
        settingsSync?.retryDeferredOutputClassifierRelease(settings: settings)
        settingsSync?.onWordCheckWorkFinished()
        Task { @MainActor in
          await releaseHold?.value
          settingsSync?.retryDeferredEGOneDeactivation(
            settings: settings, forceReconciliation: true)
        }
        recoveryCoordinatorForEngineMutationScope?.requestRecoveryRecheck()
      })
    let importedFileTranscriber = ImportedFileTranscriber(
      admission: .live(lease: engineLease, as: .fileImport),
      engines: importedEngineCopies,
      cleanup: historyCleanup,
      captureASRFailure: { error, backend in
        SentryBreadcrumb.captureError(
          SentryCaptureBoundaryError.normalizingTranscriptionFailure(error),
          category: .asrFailed, stage: "file_import",
          extra: ["backend": backend.rawValue, "trigger": "transcribe_again"])
      },
      admits: { [weak speechModels] model in
        await speechModels?.admits(.importedFileRetranscribe, model: model) ?? false
      },
      // #4611: the wizard's speaker step, so Transcribe again with keeps speakers and gives a
      // one-voice file its paragraph times.
      speakerLabeler: { samples, durationSeconds in
        await SpeakerLabeler().run(samples: samples, durationSeconds: durationSeconds)
      })
    let transcriptRetranscription = TranscriptRetranscription(
      history: transcriptCoordinator, sources: importedSources,
      transcriber: importedFileTranscriber,
      models: { [importedModelCatalog] in importedModelCatalog.choices })
    transcriptRetranscriptionForGates = transcriptRetranscription
    let historyChoices = HistoryPolishChoices(
      settings: settings, monitor: polishSetupMonitorHolder, runtime: localPolishRuntimes,
      availability: aiAvailability, setup: setup, discovery: llmDiscovery,
      savedKeys: savedKeyPresence, chatGPT: chatGPTAccount,
      ollamaRemoteness: { ollamaRemoteness($0) },
      egmState: { [modelDelivery] in modelDelivery.egmHandle == nil ? nil : modelDelivery.egmState }
    )
    let historyRepolish = HistoryRepolishRunner(
      choices: historyChoices.available(for:),
      refreshAvailability: {
        await savedKeyPresence.readUnknown(using: keychainManager)
      },
      admission: .live(lease: engineLease, as: .fileImport),
      // Polish again reads saved text: no speech model runs, only the row's engine family counts.
      freeze: { backend, choice, appliesDictionaryCleanup in
        freezeHistoryCleanup(
          FileSpeechChoice(
            model: SpeechModelID.defaultModel(of: backend), language: settings.languageMode,
            spelling: settings.englishSpelling),
          choice, appliesDictionaryCleanup)
      },
      cleanup: historyCleanup,
      polishDictation: { try await fileImportRunner.polishSavedDictation($0, language: $1) },
      meetingInfo: { [weak meetingCoordinator] row in
        guard let id = row.meetingID, let record = meetingCoordinator?.record(id: id),
          !record.deletionRequested, MeetingWiring.isCommittedRow(row, of: record)
        else { return nil }
        return MeetingHistoryInfo.paired(with: record)
      },
      // #3853 (#4851): a Polish again with run may leave its Ollama model resident; the release
      // retry after the run (`historyCleanup.release`) pays the owed unload.
      ollamaModelUsed: { [weak settingsSync] model in
        settingsSync?.recordOllamaModelUsedByOneOffWork(model)
      })
    historyRepolishForGates = historyRepolish
    self.historyRepolish = historyRepolish
    // #3147: usage across both recording owners, and the one retention policy acting through
    // each owner's own removal. Starts after both owners exist; each sweep waits for their
    // launch work on its own task.
    let recordingUsage = RecordingUsage(archive: recordingArchive, meetingStore: meetingStore)
    let recordingRetention = transcriptCoordinator.recordings.map { recordings in
      RecordingRetention(
        RecordingRetention.Dependencies(
          settings: settings, recordings: recordings, archive: recordingArchive,
          savedDates: { [transcriptStore] ids in await transcriptStore.savedDates(of: ids) },
          meetings: { [weak meetingCoordinator] in meetingCoordinator },
          usage: recordingUsage, warningDefaults: .standard))
    }
    recordingRetentionForSettings = recordingRetention
    recordingRetention?.start()
    meetingSummariesForEviction = meetingCoordinator.summaries
    meetingCoordinatorForEviction = meetingCoordinator
    // #4287: an eviction deferred while a summary call used its Ollama model runs once the
    // call releases it, as dictation and file import retry theirs on completion.
    meetingCoordinator.summaries?.onOllamaModelReleased = { [weak settingsSync, settings] in
      settingsSync?.retryDeferredOllamaEviction(settings: settings)
    }
    // #3853 (#4360): a local summary reaching the queue for an Ollama model owes it an unload; an
    // attempt ending (finish, failure or cancel) rechecks whether anything still needs it.
    meetingCoordinator.summaries?.onOllamaSummaryWorkChanged = {
      [weak settingsSync, settings] model in
      if let model {
        if model.isEmpty { return }
        settingsSync?.recordOllamaModelUsedByOneOffWork(model)
      }
      settingsSync?.retryDeferredOllamaEviction(settings: settings)
    }
    // #4287 PR 3: both live dictation polish steps skip polish while a summary call runs on
    // the same local engine. File import, re-polish and recovery build their own steps and
    // keep the default (never skip).
    for polishStep in drivers.all.map(\.llmPolish) {
      // #4319: an EG-1 summary holds the server for its whole attempt, between calls too.
      polishStep.runningLocalSummary = {
        [weak summaries = meetingCoordinator.summaries, localPolishRuntimes] in
        localPolishRuntimes.summaryHeldProvider ?? summaries?.runningLocalSummaryProvider
      }
    }
    meetingBox.coordinator = meetingCoordinator
    self.meetingCoordinator = meetingCoordinator
    // #4355 PR C: live names read this meeting's call-app speaker log.
    meetingLiveWords.speakers?.currentCallLog = { [weak meetingCoordinator] meetingID in
      meetingCoordinator?.liveCallSpeakerLog(meetingID: meetingID)
    }
    meetingLiveWords.speakers?.currentAnchor = { [weak meetingCoordinator] meetingID in
      meetingCoordinator?.liveRecordingAnchor(meetingID: meetingID)
    }
    // #5123, #5167: once per launch, give back every Apple claim that is not a kept language (a
    // forced stop can leave one that survives even a Mac restart) and re-take missing kept claims.
    // Utility priority: previews and dictation never wait on it; Download and Remove do.
    if #available(macOS 26.0, *) {
      Task(priority: .utility) {
        await ApplePackCatalog.reconcileAtLaunch(
          claims: .shared, copies: Self.liveAppCopies,
          anyModuleInstalledTags: { await ApplePackCatalog.Dependencies.anyModuleInstalledTags() })
      }
    }
    self.meetingLiveWordsRow = MeetingLiveWordsRowModel(
      environment: .init(
        choice: meetingLiveWordsChoice, settings: settings,
        isMeetingActive: { [weak meetingCoordinator] in meetingCoordinator?.isMeetingActive ?? false
        },
        appleCatalog: MeetingLiveWordsRowModel.liveMeetingCatalog(),
        universalState: { [modelDelivery] in
          modelDelivery.whisperPreviewHandle == nil ? nil : modelDelivery.whisperPreviewState
        },
        // #4325: the one shared door; it queues during a meeting.
        startUniversalDownload: { [modelDelivery, weak meetingCoordinator] in
          modelDelivery.requestPreviewDownload(
            meetingActive: meetingCoordinator?.isMeetingActive ?? false) != .refused
        },
        universalDownloadRefused: { [modelDelivery] in modelDelivery.previewDownloadRefused },
        cancelUniversalDownload: { [modelDelivery] in modelDelivery.cancelPreviewDownload() },
        universalDownloadQueued: { [modelDelivery] in modelDelivery.previewDownloadQueued },
        previewChoiceChanged: { [modelDelivery, settings] in
          modelDelivery.previewChoiceChanged(
            dictationWantsUniversal: settings.livePreviewEngine == .universal,
            meetingWantsUniversal: settings.meetingLiveWordsEngine == .universal)
        },
        removeUniversal: { [modelDelivery] in modelDelivery.removePreviewModel() == .started }))
    // #4325: both Remove owners refuse while a meeting is active (recording, stopping or its final
    // pass), and a Universal request made during one starts when it ends. One authority for all
    // three: the coordinator's whole activity expression.
    let meetingIsActive: @MainActor () -> Bool = { [weak meetingCoordinator] in
      meetingCoordinator?.isMeetingActive ?? false
    }
    modelDelivery.isMeetingActive = meetingIsActive
    whisper.setupService.isMeetingActive = meetingIsActive
    // #4355 PR C: the Speaker labels card's model. Its load check releases the model before the
    // delivery home deletes files, stops when a meeting starts and runs again when it ends.
    let meetingSpeakerLabels = MeetingSpeakerLabelsModel(
      environment: .live(home: modelDelivery, isMeetingActive: meetingIsActive))
    self.meetingSpeakerLabels = meetingSpeakerLabels
    modelDelivery.drainLiveSpeakerHoldersBeforeRemoval = {
      [weak meetingSpeakerLabels, weak meetingLiveSpeakers = meetingLiveWords.speakers] in
      await meetingSpeakerLabels?.releaseForRemoval()
      await meetingLiveSpeakers?.waitForRelease()
    }
    meetingLiveWords.speakers?.waitForCheckRelease = { [weak meetingSpeakerLabels] in
      await meetingSpeakerLabels?.waitForCheckRelease()
    }
    meetingSpeakerLabels.waitForMeetingRelease = {
      [weak meetingLiveSpeakers = meetingLiveWords.speakers] in
      await meetingLiveSpeakers?.waitForRelease()
    }
    self.meetingIdleObserver = MeetingIdleObserver(
      isActive: meetingIsActive,
      onIdle: { [modelDelivery, weak meetingSpeakerLabels] in
        modelDelivery.meetingBecameIdle()
        meetingSpeakerLabels?.meetingBecameIdle()
      },
      onActive: { [weak meetingSpeakerLabels] in meetingSpeakerLabels?.meetingBecameActive() })
    // #4936: after the meeting activity and its end are bound.
    modelDelivery.startMissingFinalSpeakerModel(
      isSetUp: { [settings] in settings.meetingOnboardingComplete })
    modelDelivery.onEGMAdmitted = { [weak meetingCoordinator] in
      Task { @MainActor in
        await meetingCoordinator?.summaries?.resumeAfterModelDownload()
      }
    }
    modelDelivery.onEGMStateChanged = { [polishSetupMonitorHolder] in
      polishSetupMonitorHolder.summaryMonitor?.configurationOrEligibilityChanged()
    }
    modelDelivery.drainEGMHoldersBeforeRemoval = {
      [weak meetingCoordinator, weak egmSummaryEngine] in
      await meetingCoordinator?.summaries?.cancelEGMAttemptsForRemoval()
      return await egmSummaryEngine?.stopForRemoval() ?? true
    }
    modelDelivery.startEGMAutoDownload(
      isSetUp: { [settings] in settings.meetingOnboardingComplete },
      isSummaryProviderEGM: { [settings] in settings.effectiveMeetingSummaryLLMProvider == .egM })
    Task { await egmSummaryEngine.reapOrphansIfIdle() }
    self.meetingTranscriptEngineRow = MeetingTranscriptEngineRowModel(
      environment: .init(
        settings: settings, whisperSetup: whisper.setupService,
        isMeetingActive: { [weak meetingCoordinator] in meetingCoordinator?.isMeetingActive ?? false
        },
        installed: { [weak speechModels] in speechModels?.installedSnapshot(model: $0) },
        requestDownload: { [weak speechModels] in
          await speechModels?.requestDownload(model: $0) ?? .refused
        }))
    let meetingStartFlow = MeetingStartFlow(
      dependencies: .init(
        isSetUp: { [settings] in settings.meetingOnboardingComplete },
        captureCallSound: { [settings] in settings.meetingCaptureCallSound },
        isExplained: { [settings] in settings.meetingCallSoundExplained },
        markExplained: { [settings] in settings.meetingCallSoundExplained = true },
        canStart: { [weak meetingCoordinator] in meetingCoordinator?.phase == .idle },
        start: { [weak meetingCoordinator] entryPoint, captureCallSound, callApp in
          guard let meetingCoordinator else { return .notIdle }
          return await meetingCoordinator.start(
            from: entryPoint, captureCallSound: captureCallSound, callApp: callApp)
        },
        microphoneNeedsAsking: { [permissions] in permissions.cachedMicrophoneNeedsAsking },
        requestMicrophone: { [permissions] in
          await permissions.requestMicrophoneAccessOrOpenSettings()
        },
        // #4058: the call-sound explainer and setup are on the General tab.
        showMeetingPage: { [navigationCoordinator, appWindowCoordinator] in
          navigationCoordinator.request(.meetings(.general))
          appWindowCoordinator.showWindow()
        },
        acceptedStartNow: callDetectionNow,
        acceptedStart: { [weak meetingBox] request in
          meetingBox?.callDetection?.acceptedStart(request)
        },
        settledStart: { [weak meetingBox] request, recordingID in
          meetingBox?.callDetection?.settledStart(request, recordingID: recordingID)
        },
        // #4578: the meeting-start rule over fresh facts: any downloaded engine can write the
        // transcript (the meeting uses the other one when its own is missing).
        hasTranscriptionEngine: { [weak speechModels, settings] in
          guard let speechModels else { return false }
          let installed = await speechModels.freshInstalledEngines()
          return SpeechJobAdmission.decide(
            .meetingStart, requested: settings.meetingTranscriptEngine.backendType,
            installed: installed
          ).engine != nil
        },
        showNoTranscriptionEngine: {
          [weak meetingBox, navigationCoordinator, appWindowCoordinator] in
          if meetingBox?.callDetection?.showNoTranscriptionEngine() == true { return }
          navigationCoordinator.request(.meetings(.models))
          appWindowCoordinator.showWindow()
        },
        checkMicrophone: { [permissions] in
          await permissions.refreshMicrophoneStatusAsync(deadline: .now + .seconds(2))
        },
        promptMicrophone: { [permissions] in
          await permissions.requestMicrophoneAccess()
        },
        startChecked: {
          [weak meetingCoordinator] entryPoint, captureCallSound, callApp, micOutcome in
          guard let meetingCoordinator else { return .notIdle }
          return await meetingCoordinator.start(
            from: entryPoint, captureCallSound: captureCallSound, callApp: callApp,
            microphone: micOutcome)
        }))
    meetingBox.startFlow = meetingStartFlow
    self.meetingStartFlow = meetingStartFlow
    self.meetingOnboardingModel = MeetingOnboardingModel(
      dependencies: .init(
        microphoneStatus: { [permissions] in permissions.microphoneStatus },
        requestMicrophone: { [permissions] in
          await permissions.requestMicrophoneAccessOrOpenSettings()
        },
        callSoundStatus: { SystemAudioPermission.status() },
        requestCallSound: {
          SystemAudioPermission.isAvailable ? await SystemAudioPermission.request() : nil
        },
        calendarStatus: { [permissions] in permissions.calendarStatus },
        requestCalendar: { [permissions] in
          await permissions.requestCalendarAccess()
        },
        refreshMicrophoneStatus: { [permissions] in
          await permissions.refreshMicrophoneStatusAsync()
        },
        refreshCalendarStatus: { [permissions] in
          _ = await permissions.refreshCalendarStatusAsync()
        },
        openCallSoundSettings: { [permissions] in permissions.openSystemAudioRecordingSettings() },
        openCalendarSettings: { [permissions] in permissions.openCalendarSettings() },
        callSoundSupported: { CallMicrophoneWatcher.isSupported },
        settings: settings,
        emit: { TelemetryService.shared.trackMeetingSetup($0) },
        // #4355 PR C: the one speaker labels door, queued if a meeting is active.
        requestSpeakerLabelsModel: { [modelDelivery] in
          modelDelivery.requestLiveSpeakerModel(meetingActive: meetingIsActive())
        }))
    // #5613: one panel for the meeting cards and the finished-file card.
    let callPromptPanel = CallPromptPanel(
      anchor: { [menuBarControllerHolder] in menuBarControllerHolder.controller?.statusItemFrame },
      makePanel: overlayEffects.makePanel)
    let fileImportFinishedCard = FileImportFinishedCard(
      seat: callPromptPanel.files,
      isLookingAtPage: { [weak fileImportCoordinator, appWindowCoordinator] in
        NSApp.isActive && fileImportCoordinator?.isWizardPresented == true
          && appWindowCoordinator.mainWindowPresenter.onScreen.isOnScreen
      },
      open: openTranscribeFilePage,
      note: { [weak fileImportCoordinator] in fileImportCoordinator?.noteFinishedCard($0) })
    fileImportCoordinator.onRunNotice = { [weak fileImportFinishedCard] in
      fileImportFinishedCard?.handle($0)
    }
    fileImportFinishedCardForMenu = fileImportFinishedCard
    self.fileImportFinishedCard = fileImportFinishedCard
    let callDetection = CallDetectionCoordinator(
      dependencies: .init(
        settings: settings,
        meetingPhase: { [weak meetingCoordinator] in meetingCoordinator?.phase ?? .idle },
        stopMeeting: { [weak meetingCoordinator] reason in
          await meetingCoordinator?.stop(reason: reason)
        },
        requestStart: { [weak meetingStartFlow] family in
          await meetingStartFlow?.requestStart(from: .detected, callApp: family) ?? .notIdle
        },
        // The failed-switch card's Start recording is the user's own Start: the menu's route.
        startByUser: { [weak meetingStartFlow] family in
          await meetingStartFlow?.requestStart(from: .menu, callApp: family, fromCallPanel: true)
            ?? .notIdle
        },
        detectedStartIsBlocked: { [weak meetingStartFlow, weak meetingCoordinator] in
          (meetingStartFlow?.detectedStartIsBlocked() ?? true)
            || (meetingCoordinator?.startWouldBeRefused() ?? true)
        },
        refreshStartCapacity: { [weak meetingCoordinator] in
          await meetingCoordinator?.refreshStartCapacity()
        },
        dictationActive: { [liveRecordingState] in liveRecordingState.isDictationActive },
        // #4058: the prompt's Open settings and its turn-off-an-app tips point at Call Apps.
        showMeetingPage: { [navigationCoordinator, appWindowCoordinator] in
          navigationCoordinator.request(.meetings(.callApps))
          appWindowCoordinator.showWindow()
        },
        showMeetingModels: { [navigationCoordinator, appWindowCoordinator] in
          navigationCoordinator.request(.meetings(.models))
          appWindowCoordinator.showWindow()
        },
        emit: { TelemetryService.shared.trackMeetingCallPrompt($0) },
        now: callDetectionNow,
        makePresenter: { callPromptPanel },
        // #4232: the notes card follows one attempt; Open is the menu's Show in History.
        pendingAttemptID: { [weak meetingCoordinator] in
          meetingCoordinator?.pendingAttemptID(meetingID: $0)
        },
        notesFollowUp: { [weak meetingCoordinator] meetingID, attemptID in
          meetingCoordinator?.notesFollowUp(meetingID: meetingID, followedAttemptID: attemptID)
            ?? .ended
        },
        showMeeting: { [weak transcriptCoordinator] meetingID in
          transcriptCoordinator?.browser.showMeetings(meetingID: meetingID)
          navigationCoordinator.request(.history)
          appWindowCoordinator.showWindow()
        },
        callSoundCaptured: { [weak meetingCoordinator] in
          meetingCoordinator?.callSoundCaptured(meetingID: $0) ?? false
        },
        // #4249: far-side live words hold a microphone-release countdown.
        liveTranscript: { [weak meetingCoordinator] in meetingCoordinator?.liveTranscript },
        // #4249: call link, countdown trigger and Keep count for `meeting.ended`.
        noteCallFacts: { [weak meetingCoordinator] meetingID, facts in
          meetingCoordinator?.noteCallFacts(
            meetingID: meetingID, link: facts.link, endTrigger: facts.endTrigger,
            keepCount: facts.keepCount)
        },
        checkSwitchMicrophone: { [permissions] in
          await permissions.refreshMicrophoneStatusAsync(deadline: .now + .seconds(2))
        },
        switchStartIsBlockedIgnoringMicrophone: {
          [weak meetingStartFlow, weak meetingCoordinator] in
          (meetingStartFlow?.detectedStartIsBlocked(includingMicrophone: false) ?? true)
            || (meetingCoordinator?.startWouldBeRefused(includingMicrophone: false) ?? true)
        },
        requestConfirmedStart: { [weak meetingStartFlow] family, micOutcome in
          await meetingStartFlow?.requestStart(
            from: .detected, callApp: family, microphone: micOutcome) ?? .notIdle
        }),
      discovery: callSources)
    meetingBox.callDetection = callDetection
    self.callDetection = callDetection
    #if DEBUG
      self.callPopupPreviewController = CallPopupPreviewController(
        presenter: CallPromptPanel(
          anchor: { [menuBarControllerHolder] in menuBarControllerHolder.controller?.statusItemFrame
          },
          makePanel: overlayEffects.makePanel, capturable: true),
        realPopupIsShowing: { [callDetection, callPromptPanel] in
          callDetection.isPromptShowing || callPromptPanel.files.isShowing
        },
        // The real prompt's uptime clock: changing the Mac's clock never moves a card's lifetime.
        now: callDetectionNow)
    #endif
    self.meetingMemoryPressure = meetingMemoryPressure
    self.recordingUsage = recordingUsage
    self.recordingRetention = recordingRetention
    self.importedSources = importedSources
    self.importedModelCatalog = importedModelCatalog
    self.transcriptRetranscription = transcriptRetranscription
    self.transcriptCoordinator = transcriptCoordinator
    self.liveRecordingState = liveRecordingState
    self.lastRecordingResult = lastRecordingResult
    self.backendMetadata = backendMetadata
    self.engineCoordinator = engineCoordinator
    self.speechModels = speechModels
    self.dictationRuntime = dictationRuntime
    self.hotkeyService = hotkeyService
    self.appWindowCoordinator = appWindowCoordinator
    self.previousApplicationTracker = previousApplicationTracker
    self.historyPaste = historyPaste
    self.historyMenu = HistoryMenuPresenter(
      panels: presentationEffects.panels, scrollHold: wheelScrollSmoother)
    self.historyAudioExport = historyAudioExport
    self.menuBarController = menuBarController
    self.appLifecycleCoordinator = appLifecycleCoordinator
    self.stopAudioCaptureForTermination = { audioCaptureManager.stopForTermination() }
    self.drainDictationSpoolForTermination = {
      _ = audioCaptureManager.waitForTerminationSpoolFlush(deadline: $0)
    }

    // PR-C.1 of #763: the nine view-facing homes.
    self.settings = settings
    self.permissions = permissions
    self.asrManager = asrManager
    self.activeEngine = activeEngine
    self.customWordsCoordinator = customWordsCoordinator
    self.snippetsCoordinator = snippetsCoordinator
    self.contactsImportCoordinator = contactsImportCoordinator
    self.bulkImportEnrichmentCoordinator = bulkImportEnrichmentCoordinator
    self.setup = setup
    self.whisperMigration = whisperMigration
    self.localPolishRuntimes = localPolishRuntimes
    self.modelDelivery = modelDelivery
    self.checkerEligibility = checkerEligibility
    self.audioDeviceList = audioDeviceList
    self.pillAppearance = pillAppearance
    self.inputDevicePreferenceReconciler = inputDevicePreferenceReconciler
    self.aiAvailability = aiAvailability
    self.keychainManager = keychainManager
    self.llmDiscovery = llmDiscovery
    self.cloudModelList = cloudModelList
    self.cloudKeyLaunchCheck = cloudKeyLaunchCheck
    let polishSetupMonitor = PolishSetupMonitor(
      readInputs: {
        [
          settings, localPolishRuntimes, aiAvailability, setup, llmDiscovery, savedKeyPresence,
          chatGPTAccount
        ] in
        PolishSetupInputs.live(
          settings: settings, localPolishRuntimes: localPolishRuntimes,
          aiAvailability: aiAvailability, setup: setup, llmDiscovery: llmDiscovery,
          savedKeyPresence: savedKeyPresence, chatGPTPlan: chatGPTAccount.planFact,
          scope: .dictation)
      },
      ollamaRefresh: OllamaOffPageRefresh(
        requestOnce: { [weak setup] in setup?.requestOffPageOllamaRefresh() },
        cancel: { [weak setup] in setup?.cancelOffPageOllamaRefresh() }),
      appleRefresh: { [weak aiAvailability] in aiAvailability?.appleIntelligencePolishSucceeded() },
      // #1454: a missed Apple take the stored report did not confirm asks for a fresh check.
      appleMissed: { [weak aiAvailability] in aiAvailability?.appleIntelligencePolishMissed() },
      // A take that found no key in the Keychain is that read's answer; no second read.
      recordKeyEvidence: { [savedKeyPresence] provider, state, readAt in
        savedKeyPresence.recordRead(state, for: provider, readAt: readAt)
      },
      // #4353: a dictation's answer about its cloud model joins discovery's, newest wins.
      recordCloudModelOutcome: { [weak llmDiscovery] provider, model, observation in
        llmDiscovery?.recordCloudModelObservation(
          provider: provider, model: model, observation: observation)
      },
      // #4721: and its answer about the key joins the key verdict store, newest wins.
      recordCloudKeyOutcome: { [weak llmDiscovery] provider, revision, rejected, observedAt in
        llmDiscovery?.recordTakeKeyOutcome(
          provider: provider, credentialRevision: revision, rejected: rejected,
          observedAt: observedAt)
      },
      // #3988: the notice history lives in THIS build's own defaults domain, never the unified
      // settings suite, so the dev build and the shipped app never share a day or a quiet.
      noticeStore: OutsideStopNoticeStore(defaults: .standard))
    // #4321: the summary engine's own monitor. No Apple refresh (dictation's monitor owns it),
    // no take ingestion, no card. #4721: it asks for the same shared off-page Ollama refresh on
    // activation, since its warnings now show outside Settings; the refresh is single-flight.
    let summarySetupMonitor = PolishSetupMonitor(
      readInputs: {
        [
          settings, localPolishRuntimes, aiAvailability, setup, llmDiscovery, savedKeyPresence,
          chatGPTAccount, modelDelivery
        ] in
        PolishSetupInputs.live(
          settings: settings, localPolishRuntimes: localPolishRuntimes,
          aiAvailability: aiAvailability, setup: setup, llmDiscovery: llmDiscovery,
          savedKeyPresence: savedKeyPresence, chatGPTPlan: chatGPTAccount.planFact,
          scope: .meetingSummary,
          egmState: modelDelivery.egmHandle == nil ? nil : modelDelivery.egmState)
      },
      ollamaRefresh: OllamaOffPageRefresh(
        requestOnce: { [weak setup] in setup?.requestOffPageOllamaRefresh() },
        cancel: { [weak setup] in setup?.cancelOffPageOllamaRefresh() }))
    polishSetupMonitorHolder.monitor = polishSetupMonitor
    polishSetupMonitorHolder.summaryMonitor = summarySetupMonitor
    menuBarControllerHolder.controller = menuBarController
    savedKeyPresence.onChange = { [polishSetupMonitorHolder] in
      polishSetupMonitorHolder.savedKeysChanged()
    }
    chatGPTAccount.onChange = { [polishSetupMonitorHolder] in
      polishSetupMonitorHolder.savedKeysChanged()
    }
    // #3438 chunk 6: the card after a dictation, offered for a take the monitor took in, and
    // withdrawn in the same turn its episode stops applying.
    let polishSetupCard = PolishSetupCardPresenter(
      overlay: recordingOverlay, monitor: polishSetupMonitor,
      openAIPolish: { [weak navigationCoordinator, weak appWindowCoordinator] openModelMenu in
        navigationCoordinator?.request(.aiPolish)
        // #4353 D4: "Select a new cloud model" lands with dictation's model menu open.
        if openModelMenu { navigationCoordinator?.requestModelMenu(on: .dictation) }
        appWindowCoordinator?.showWindow()
      },
      // #1454: the Apple Intelligence card's macOS 26 button, the leave dialog's opener.
      openSystemSettings: { AppleIntelligenceSettings.openSystemSettings() })
    polishSetupMonitor.onEpisodeChange = { [weak polishSetupCard] in polishSetupCard?.reconcile() }
    // #3438 chunk 4: both dictation drivers freeze each take's AI polish setup, ask the monitor
    // to confirm a setup problem, write it on the take's terminal row, and hand the concluded
    // take's outcome back. One value for both, so the two backends cannot be wired apart.
    let polishSetupTakeHooks = PolishSetupTakeHooks(
      // A recording starting is where a pending or shown card stops applying.
      freeze: { [weak polishSetupMonitor, weak polishSetupCard] in
        polishSetupCard?.stop()
        return polishSetupMonitor?.freezeTakeContext()
      },
      classify: { [weak polishSetupMonitor] evidence, take in
        polishSetupMonitor?.confirmedSetupProblem(evidence, for: take)
      },
      recordTerminalProblem: { takeID, tag in
        TelemetryService.shared.recordPolishSetupProblem(takeID: takeID, tag: tag)
      },
      // One ingestion authority: the card is offered only for a take the monitor took in.
      // #5005: a held translation warning is written now whenever no card can be offered.
      ingest: {
        [weak polishSetupMonitor, weak polishSetupCard] outcome, mayOfferCard, translation in
        guard polishSetupMonitor?.ingest(outcome) == true, let polishSetupCard else {
          translation?.showFallbackWarning()
          return
        }
        polishSetupCard.offer(
          after: outcome, dataLossDisclosureScheduled: mayOfferCard == false,
          translation: translation)
      })
    for driver in drivers.all { driver.polishSetupHooks = polishSetupTakeHooks }
    // #4353 D6: each take reads the cloud model list once, at its start.
    let captureCloudModelList: @MainActor () -> CloudModelList? = { [cloudModelList] in
      cloudModelList.snapshot?.list
    }
    for driver in drivers.all { driver.captureCloudModelList = captureCloudModelList }
    self.polishSetup = PolishSetupWiring(
      savedKeyPresence: savedKeyPresence, monitor: polishSetupMonitor, card: polishSetupCard,
      summary: SummarySetupMonitorHolder(monitor: summarySetupMonitor),
      egOneSizeCatalog: egOneSizeCatalog, chatGPT: chatGPTSignIn)
    let remoteDesktopDiscovery = RemoteDesktopDiscoveryPresenter(
      overlay: recordingOverlay,
      isEligibleSettingState: { [weak settings] in
        guard let settings else { return false }
        return settings.remoteDesktopPasteMode == .off && settings.automaticDictationPasteEnabled
      },
      openSettings: { [weak navigationCoordinator, weak appWindowCoordinator] in
        navigationCoordinator?.requestExternalReveal(.remoteDesktopPaste)
        appWindowCoordinator?.showWindow()
      })
    remoteDesktopDiscoveryHolder.presenter = remoteDesktopDiscovery
    dictationLifecycleCoordinator.offerRemoteDesktopDiscovery = {
      [weak remoteDesktopDiscovery, weak recordingOverlay] appName in
      guard let presenter = remoteDesktopDiscovery else { return false }
      return presenter.offer(
        appName: appName,
        fallbackToCompactNotice: { [weak recordingOverlay] in
          recordingOverlay?.present(.remoteClipboardFallback)
        })
    }
    self.remoteDesktopDiscovery = remoteDesktopDiscovery
    let starParty = StarPartyPresenter.live(
      overlay: recordingOverlay, makePanel: overlayEffects.makePanel, settings: settings,
      transcriptStore: transcriptStore, isMeetingActive: meetingIsActive,
      isDictationIdle: { [liveRecordingState, engineCoordinator] in
        !liveRecordingState.isDictationActive && !engineCoordinator.isMintingAnySession
      })
    dictationLifecycleCoordinator.onDictationCompleted = { [weak starParty] transcript in
      starParty?.dictationCompleted(text: transcript.displayText)
    }
    dictationLifecycleCoordinator.onRecordingStarted = {
      [weak remoteDesktopDiscovery, weak starParty] in
      remoteDesktopDiscovery?.stop()
      starParty?.recordingStarted()
    }
    self.starParty = starParty
    self.vocabularyPackManager = vocabularyPackManager
    // #2381. Built from three collaborators this root already holds; it adds no new dependency of
    // its own and reaches nothing the root did not already have.
    self.quickAdd = quickAdd

    // #832/#913 PR8: App-owned output-safety classifier holder.
    self.outputClassifierHolder = outputClassifierHolder

    // #1173: App-owned settings-change telemetry observer.
    self.settingsChangeTelemetry = settingsChangeTelemetry

    // #1171 — launch the coordinator's reconcile worker + Whisper setup-state
    // observation and fire the initial reconcile. Wiring above (the picker /
    // recovery / driver-state pokes) is all set, so the worker drains correctly.
    // At boot active == selected (`setInitialBackendType` above), so the first
    // reconcile is a converged no-op.
    // 2c: the Remove refusal reads BOTH session authorities from their owners
    // (Codex 2c-r5 P2): the frozen-config read (PipelineSettingsSync, which
    // owns both drivers) AND the minting gate (EngineCoordinator, gate 5's
    // owner) — a start that has committed but not yet frozen its config would
    // otherwise read as "no session" and let Remove delete under it. nil
    // either way refuses, fail safe.
    // #2648: the lease term is the THIRD clause and the general one.
    //
    // **Enumerated rather than patched, because this is the third seam an import
    // needed.** Every place the composition root answers "may I mutate, unload
    // or delete the shared engine or a polish runtime right now" is:
    //
    // | seam | who answers | import covered by |
    // |---|---|---|
    // | `EngineCoordinator` gate 5 / 6 / 6b | recording, recovery, import | `isFileImportRunning` → `isEngineHeld` |
    // | `egOneRuntime.isPinnedInFlight` (+ S1-mini) | `pinnedLocalProvider()` | `importPinnedLocalProvider` (summary: `summaryPinnedLocalProvider`, #4319) |
    // | `isBlockedByOtherPinnedSession` (+ S1-mini) | `pinnedLocalProvider()` | same |
    // | `isSharedEngineBusy` (+ S1-mini) | `EngineLease.isBusy` | the lease itself (summary: coordinator reservation + `summaryAdmissionEpoch`, #4319) |
    // | `isOllamaModelPinnedInFlight` | the two session configs | `importPinnedOllamaModel` |
    // | the ASR idle-unload timer | `cancelIdleTimer` / `noteTranscriptionComplete` | bracketed around the hold |
    // | THIS one, Whisper Remove | dictation config + minting flag | the lease term below |
    //
    // Sweeping that list found exactly one gap, this seam: an All Languages
    // import held the engine while Remove deleted the model out from under it,
    // because the closure asked only about DICTATION. `isBusy` is the universal
    // answer — every workload that can occupy the one inference slot takes the
    // claim — and it stays true after Stop until the cancelled work has
    // physically exited, which is the window the refusal most needs to cover.
    // Found by Codex; the sweep is mine.
    setup.whisperSetup.isDictationInFlight = {
      [weak settingsSync, weak engineCoordinator, weak engineLease] in
      (settingsSync?.isWhisperDictationInFlight() ?? true)
        || (engineCoordinator?.isMintingWhisperSession ?? true)
        || (engineLease?.isBusy ?? true)
    }
    engineCoordinator.onInstalledFactsChanged = { [weak modelDelivery] in
      modelDelivery?.speechModelUsabilityMayHaveChanged()
    }
    engineCoordinator.start()
    // #4578: an installation fact changed (a read settled, a removal or install finished):
    // the coordinator re-reads its status and switch gate.
    speechModels.onInstallationChanged = { [weak engineCoordinator, weak modelDelivery] in
      engineCoordinator?.poke(.setupStateChanged)
      modelDelivery?.speechModelUsabilityMayHaveChanged()
    }
    speechModels.onModelRemoved = {
      [weak engineCoordinator, weak meetingTranscriptEngineRow] model in
      engineCoordinator?.personRemovedModel(model)
      meetingTranscriptEngineRow?.personRemovedModel(model)
    }
    speechModels.onPersonPausedDownload = {
      [weak engineCoordinator, weak meetingTranscriptEngineRow, weak fileImportCoordinator] model in
      engineCoordinator?.personPausedDownload(model)
      meetingTranscriptEngineRow?.personPausedDownload(model)
      fileImportCoordinator?.personPausedDownload(model)
    }
    // #5414: an idle engine holding the Cohere size being removed frees it first; the other size
    // stays loaded. The refusal is the library's own.
    speechModels.cohere.finishRemoval = { [meetingCohereEngine, importCohereEngine] in
      await meetingCohereEngine.reopenAfterRemoval()
      await importCohereEngine.reopenAfterRemoval()
    }
    speechModels.cohere.unloadForRemoval = {
      [weak drivers, meetingCohereEngine, importCohereEngine] model in
      // EnviousMeet's and a file's copies go first, whichever size they hold.
      await meetingCohereEngine.closeForRemoval()
      await importCohereEngine.closeForRemoval()
      guard activeCohereSize.model == model, let driver = drivers?.driver(for: .cohere) else {
        return
      }
      driver.cancelPendingEngineUnload()
      await driver.unloadEngine()
    }
    // #4578: Parakeet Remove refuses, before any work, whatever may be using Parakeet now: a
    // dictation on either engine (Parakeet's own config, a session being made, the live
    // recording), any workload holding the one inference slot (file import, Transcribe again,
    // benchmark, recovery, a meeting's shared pass, an abandoned decode), recovery, an engine
    // switch, and an active meeting (its final pass may still need Parakeet, own copy or
    // shared). With those refused, the dictation engine is the only resident copy left.
    speechModels.parakeetRemoval.refusal = {
      [
        weak drivers, weak engineCoordinator, weak engineLease,
        liveRecordingState, weak recoveryCoordinator, weak diagnosticsCoordinator,
        meetingIsActive
      ] in
      let busy =
        drivers?.all.contains { $0.currentSessionConfig != nil } == true
        || (engineCoordinator?.isMintingAnySession ?? true)
        || (engineCoordinator?.isSwitching ?? true)
        || liveRecordingState.isDictationActive
        || (engineLease?.isBusy ?? true)
        || (recoveryCoordinator?.isRecovering ?? true)
        || (diagnosticsCoordinator?.benchmark.isRunning ?? true)
      if busy { return .refusedDictationInFlight }
      if meetingIsActive() { return .refusedMeetingActive }
      return nil
    }
    // #4859: Remove waits for a load that is running before it records anything.
    speechModels.parakeetRemoval.settleLoad = { [concreteASRManager] in
      await concreteASRManager.awaitInFlightLoad()
    }
    speechModels.parakeetRemoval.unloadForRemoval = { [weak drivers, asrManager] in
      // The idle-unload timer must not race the unload; the same order as the Ultra
      // activation's unload.
      drivers?.driver(for: .parakeet).cancelPendingEngineUnload()
      await asrManager.unloadModel()
      // Freed only when no Parakeet model stays loaded (an unload refused mid-stream).
      return !(asrManager.activeBackendType == .parakeet && asrManager.isModelLoaded)
    }
    speechModels.parakeetRemoval.finishRemoval = { [weak engineCoordinator] in
      engineCoordinator?.poke(.setupStateChanged)
    }

    // Initialize observability (PostHog + Sentry) unconditionally at launch.
    // #919: same timing as before — the shell's `App.init()` constructs this
    // bootstrapper synchronously, before any NSApplicationDelegate callback.
    // #3269: the stored switches decide whether PostHog starts and Sentry's mode for this run.
    ObservabilityBootstrap.initialize(
      usageMetrics: settings.shareUsageMetrics, crashReports: settings.sendCrashReports)
    // #3849: the previous quit's model-release timeout note, if any: removed, and reported only
    // when crash reports are on (this build's namespace only).
    ModelReleaseTimeoutNote.consumeAtLaunch(crashReportsEnabled: settings.sendCrashReports)
    // #3269: the local diagnostics diary records whatever the switches say; it never uploads.
    TelemetryService.shared.activateDiagnosticsDiary()
    // #3269: saved bug reports are delivered on their own, independent of both switches.
    Task { await FeedbackReporter.startDelivery() }
    // #3275: Send Feedback checks the help center first. Whether it runs for anyone is the
    // server's kill switch; the app always asks and sends the report unchanged when told to.
    HelpCheckWiring.install(on: FeedbackSubmission.shared, settings: settings)

    // #832/#913 PR8: prewarm the output-safety classifier off the heart path.
    // #3853: only while a consumer needs it (dictation's or Transcribe a File's provider is
    // Apple Intelligence); later provider changes load or release it through the same owner.
    // Never blocks launch, recording, ASR, or paste.
    settingsSync.reconcileOutputClassifierDemand(settings: settings, reason: "launch")
  }

  /// Load the on-device output-safety classifier in the background and publish
  /// it into `holder`. Idempotent (no-op if already loaded); whether it is needed is
  /// `PipelineSettingsSync.reconcileOutputClassifierDemand`'s call (#3853). Every failure
  /// fails open (the polish path keeps
  /// #996: Debug builds mirror the learn events into app.log for Live UAT;
  /// Release emits to the vendors only.
  private static func learnFromEditsTelemetrySink() -> any LearnFromEditsRuntimeTelemetrySink {
    #if DEBUG
      return LearnFromEditsLoggingSink(TelemetryService.shared)
    #else
      return TelemetryService.shared
    #endif
  }

  /// working without the extra safety net). Static so the settings sync's load
  /// closure can call it without capturing a not-yet-initialized `self`.
  /// #832/#913 PR8.
  private static func prewarmOutputClassifier(holder: OutputClassifierHolder) {
    // #3853: stamped now, not when the task runs, so a release in between refuses this load.
    let requestedAt = holder.releaseGeneration
    Task {
      let start = DispatchTime.now()
      let outcome = await holder.beginLoadIfNeeded(requestedAt: requestedAt) {
        guard let resourceURL = Bundle.main.resourceURL else {
          throw OutputClassifierError.disabled(.missingFile)
        }
        return try await CoreMLOutputClassifier.load(resourceURL: resourceURL)
      }
      let elapsedMs = Int(
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
      let plan = OutputClassifierEmissionPolicy.forOutcome(outcome)
      if let logMessage = plan.logMessage {
        await AppLogger.shared.log(logMessage, level: .info, category: "LLM")
      }
      if let category = plan.postHogErrorCategory {
        // #1177 (Telemetry Bible Phase 8): the polish path silently lost its safety
        // net. Population event for the aggregate fail-open rate, tagged by which
        // of the three observation units this is (#1452 — see
        // `OutputClassifierEmissionPolicy`). @MainActor static → direct emit.
        TelemetryService.shared.limbFailureObserved(
          limb: "output_safety", operation: "classifier_prewarm", result: "fell_open",
          errorCategory: category, durationMs: plan.attemptedRealLoad ? elapsedMs : nil)
      }
      if let sentryReason = plan.sentryReason {
        // #1452: at most one alert per process per disablement — repeated
        // provider-switch triggers after this point return
        // `.skippedPermanentlyDisabled` and never reach this branch again.
        SentryBreadcrumb.captureError(
          OutputClassifierError.disabled(sentryReason), category: .outputClassifierLoadFailed,
          stage: "llm", fingerprintDetail: sentryReason.rawValue)
      }
    }
  }

  // MARK: - Lifecycle (forwarded by the shell `AppDelegate`)
  // #919: preserves the exact pre-split timing — `startUpdater()` runs in
  // `applicationWillFinishLaunching`, before the first SwiftUI scene body
  // evaluates (issue #739 / SparkleUpdateController contract).

  package func applicationWillFinishLaunching() {
    // #4842: the main window's content, installed before any launch presentation can run. Weak:
    // a strong capture would cycle bootstrapper → coordinator → presenter → closure.
    appWindowCoordinator.mainWindowPresenter.makeContent = { [weak self] in
      guard let self else { return AnyView(EmptyView()) }
      return AnyView(MainWindowRoot(b: self))
    }
    // #2480: regular before any scene or Sparkle window exists, so the launch window
    // opens with the app menu, Dock icon and Cmd-Tab entry.
    appWindowCoordinator.beginLaunch()
    sparkleUpdateController.startUpdater()
    // #1019, #3194: the install affordances (menu item / notification) refuse while a relaunch
    // would lose work, by the same owner as the language relaunch: dictation, a file
    // transcription or speaker retry, a recovery replay or a recording starting.
    sparkleUpdateController.updateCoordinator?.workInFlightProvider = { [weak self] in
      guard let self else { return false }
      return AppRelauncher.workInFlight(
        dictationActive: liveRecordingState.isDictationActive, fileImport: fileImportCoordinator)
        || AppRelauncher.backgroundWorkInFlight()
    }
    // #2197: same refusal while clipboard cleanup is pending (why: its own doc).
    sparkleUpdateController.updateCoordinator?
      .clipboardCleanupPendingProvider = { ClipboardCleanup.hasPending }
    // #5480: busy and open-user-window gates for silent idle apply & 2+-behind prompts.
    sparkleUpdateController.updateCoordinator?.extraBusyProvider = { [weak self] in
      guard let self else { return false }
      return otherRelaunchWorkBusy || settings.onboardingState != .completed
    }
    sparkleUpdateController.updateCoordinator?.hasOpenUserWindowProvider = { [weak self] in
      guard let self else { return true }
      return appWindowCoordinator.hasPresentedUserWindow
    }
    // #3142 5B: the language relaunch also refuses mid recovery replay or recording start (why:
    // its own doc).
    AppRelauncher.backgroundWorkInFlight = AppRelauncher.backgroundWork(
      isRecovering: { [weak self] in self?.recoveryCoordinator.isRecovering ?? false },
      isMinting: { [weak self] in self?.engineCoordinator.isMintingAnySession ?? false },
      meetings: meetingCoordinator)
    // #4532 W2'': Grant while the shortcut is stuck restarts the app once, through the same safe
    // relaunch. While a dictation, a file import or Setup is busy it waits and then restarts
    // (founder 2026-12-04), unless the shortcut recovers first. #4923: a limited restart may close
    // the Setup window (Setup reopens on its saved Permissions step); every other guard applies.
    // #5503: the committed restart also tells Setup, so its quit is not counted as abandonment.
    permissions.requestRepairRelaunch = Self.makeRepairRelaunchRequest(
      isBusy: { [weak self] kind, stillWanted in
        guard let self else { return true }
        Self.prepareRepairRelaunch(
          kind: kind, stillWanted: stillWanted,
          setupCompleted: settings.onboardingState == .completed,
          saveSetup: { [weak self] in self?.setupSession.saveForLimitedRestart() })
        return repairRelaunchBusy(kind)
      },
      noteRestartCommitted: { [weak self] in self?.setupSession.noteRepairRestartCommitted() })
    AppLanguagePreference.live.forgetUnshippedOverride()
    // #1029: install the notification tap delegate eagerly at launch (decoupled
    // from posting) so a tap on an already-delivered "update ready" notification —
    // or a cold launch from it — always routes, even when the once-per-version
    // guard suppresses a fresh post on rehydrate.
    sparkleUpdateController.updateCoordinator?.activateNotificationTapRouting()
    // #958: proactive launch check, right after startUpdater per Sparkle guidance.
    sparkleUpdateController.updateCoordinator?.checkForUpdatesProactively(trigger: "launch")
    // #1019: begin observing wake / network for an always-on, windowless user.
    updateTriggerCoordinator.start()
  }

  package func applicationDidFinishLaunching() {
    // #1413 / #4971: opens the launch gate synchronously on `@MainActor` before `runDidFinishLaunching`
    // starts the dictation hotkey, then claims and restores orphans off-main without blocking UI.
    dictationRuntime.otherAudioHold.adoptOrphans()
    transcriptCoordinator.catalogSession?.didRecoverSources = { [weak meetingCoordinator] in
      meetingCoordinator?.discoverRestoredMeetings()
    }
    // #3972 R3/R15: meetings recover after the orphaned hold is restored, before any take.
    meetingMemoryPressure.start()
    meetingCoordinator.launch()
    transcriptCoordinator.startHistoryCatalog()
    callDetection.start()
    fastBluetooth?.start()
    appLifecycleCoordinator.runDidFinishLaunching()
    // #4842: the launch's first window (Setup or the main window), after the close observer is
    // installed above; the window that opens brings the app to the front. On a relocation launch
    // this runs in `LaunchSequencer.startNormally()`'s replay, while the phase is `.starting`.
    #if DEBUG
      let automaticallyOpenSetup = !DevControlOnboarding.holdsAutomaticPresentation
    #else
      let automaticallyOpenSetup = true
    #endif
    let suppressMainWindow =
      sparkleUpdateController.updateCoordinator?.consumeSilentRelaunchSuppression() ?? false
    appWindowCoordinator.openFirstSurfaceAtLaunch(
      automaticallyOpenSetup: automaticallyOpenSetup,
      suppressMainWindow: suppressMainWindow
    )
    // #2381.
    quickAdd.install()
    // #3438: the setup warnings watch dictation's chosen model from launch, Settings open or not;
    // #4321: the summary engine's monitor watches its own.
    polishSetup.start()
    // #4721: the saved cloud keys both AI engines use are checked once, without a Settings
    // visit; returns at once.
    cloudKeyLaunchCheck.start()
    // #5394: after the monitors, so the first answer about the ChatGPT account reaches them.
    polishSetup.chatGPT.account.follow(.shared)
    // #4353 D6: the launch fetch of the cloud model list; returns at once.
    cloudModelList.start()
    // #1063 PR2: recover orphan crash-recovery spools behind the blocking
    // "recovering" pill. Strict limb, single-flight, one attempt per orphan.
    Task { await recoveryCoordinator.scanAndRecover() }
    // #2186: deletion must not depend on a view mounting. Its OWN task, NO
    // ordering against the scan — the sweep refuses to delete a row whose spool
    // survives, so it is safe whenever it runs. Chaining it was tried and cloud
    // review refuted both halves. Bound by `EscapeRecoveryDiskExpiryTests`.
    Task { await transcriptCoordinator.sweepExpiredPending() }
    // #2377 Phase 6 C4: registers a one-shot idle observer and returns
    // immediately — root construction happens later, at the main run loop's
    // next `.beforeWaiting`, not here. No outer `DispatchQueue.main.async`:
    // that would add a second hop without establishing idleness, which is
    // the whole reason this call exists instead of the demand-driven path's
    // existing `DispatchQueue.main.async` default.
    recordingOverlay.prewarmFirstRender()
    // #5673: the files of a retired dictionary model. Only here: the defaults point at the real
    // user data, and no test runs this method.
    Task { await RetiredModelCleanup().runAtLaunch() }
    #if DEBUG
      // #2885: after launch, like `quickAdd.install()` above, and after the coordinator
      // exists, which the initializer guarantees.
      debugImportDoor.install()
      // #3765: same moment. A door that cannot listen logs why and leaves the app as it is.
      devControlInstall = Task { [devControlDoor] in
        let result = await devControlDoor.install()
        guard result != .ready else { return }
        await AppLogger.shared.log(
          "[DevControl] not installed: \(result)", level: .info, category: "Debug")
      }
    #endif
  }

  /// #2480: a Dock-icon click (or a double-click on the running app). Returns what
  /// AppKit's `applicationShouldHandleReopen` expects: `false` when handled.
  /// AppKit's own `hasVisibleWindows` is deliberately not consulted: it counts the
  /// recording pill and the Quick Add panel, so it can be true with Settings closed.
  package func applicationShouldHandleReopen() -> Bool {
    !appWindowCoordinator.reopenFromDock()
  }

  package func applicationDidBecomeActive() {
    appLifecycleCoordinator.runDidBecomeActive()
    setupSession.components?.runtime.appDidBecomeActive()
    // #3438: after the pane-scoped probe above, so a visible watch is never doubled.
    polishSetup.monitor.applicationDidBecomeActive()
    polishSetup.summary.monitor.applicationDidBecomeActive()
    // #5005 §3.9: an Ollama model the cached list does not know is asked about once, off-page.
    dictationRuntime.translateKeyEligibility?.applicationDidBecomeActive()
    // #958: proactive foreground check (post-sleep freshness), strict >=3600 gated.
    sparkleUpdateController.updateCoordinator?.checkForUpdatesProactively(trigger: "foreground")
  }

  /// #4086: dictionary saves already queued finish before the app quits. #4930 phase 2: so does
  /// an admitted live History commit, for at most two seconds.
  package func applicationShouldTerminate(reply: @escaping @MainActor (Bool) -> Void) -> Bool {
    // #4930 phase 2: the History wait selects its commit, closes new takes and starts its
    // deadline HERE, when Quit is asked, before any await below (the DEBUG witness write).
    #if DEBUG
      // #4254 runtime checkpoint: the meeting speech detections running when Quit was asked,
      // written before the quit proceeds.
      let (tokens, uptime) = MeetingSpeechDetectionActivity.snapshot()
      let list = tokens.isEmpty ? "none" : tokens.map(String.init).joined(separator: ",")
      let line =
        "whisper_meeting_vad_active request=quit id=none tokens=\(list) uptime_raw_ns=\(uptime)"
      return requestQuitAfterHistoryCommit(reply: reply) { [self] answer in
        quitWitnessGate.request(
          line: line, forward: { self.customWordsCoordinator.requestQuit(reply: $0) },
          reply: answer)
      }
    #else
      return requestQuitAfterHistoryCommit(reply: reply) { [customWordsCoordinator] answer in
        customWordsCoordinator.requestQuit(reply: answer)
      }
    #endif
  }

  /// #4930 phase 2: closes new takes and waits (bounded) for the admitted live History commit,
  /// then runs `afterHistory` (the DEBUG witness and the dictionary's quit). Phase 6: the same
  /// first request closes the dictionary and the learning memory, and the wait covers the
  /// memory's accepted writes too, against the one deadline.
  private func requestQuitAfterHistoryCommit(
    reply: @escaping @MainActor (Bool) -> Void,
    afterHistory: @escaping @MainActor (@escaping @MainActor (Bool) -> Void) -> Bool
  ) -> Bool {
    liveCommitQuitWait.request(
      observeFinish: { [transcriptCoordinator] in transcriptCoordinator.observeLiveCommitFinish($0)
      },
      observeMemory: { [customWordsCoordinator] in
        customWordsCoordinator.learnMemory.observeAcceptedTail($0)
      },
      observeSnippets: { [snippetsCoordinator] in snippetsCoordinator.observeAcceptedTail($0) },
      closeAdmission: {
        [dictationRuntime, customWordsCoordinator, snippetsCoordinator] deadline, now in
        AudioUnitLane.shared.bluetoothFormat.closeAdmission()
        dictationRuntime.closeDictationRequests()
        customWordsCoordinator.closeForQuit()
        customWordsCoordinator.learnMemory.closeAdmission(deadline: deadline, now: now)
        snippetsCoordinator.closeAdmission()
      },
      reopenAdmission: { [dictationRuntime, customWordsCoordinator, snippetsCoordinator] in
        AudioUnitLane.shared.bluetoothFormat.reopenAdmission()
        dictationRuntime.reopenDictationRequestsAfterDeniedQuit()
        customWordsCoordinator.reopenAfterDeniedQuit()
        customWordsCoordinator.learnMemory.reopenAdmission()
        snippetsCoordinator.reopenAdmission()
      },
      expire: { [customWordsCoordinator] in customWordsCoordinator.learnMemory.releaseWaiters() },
      forward: afterHistory,
      confirm: { [dictationRuntime] deadline, finish in
        dictationRuntime.otherAudioHold.confirmedQuit(until: deadline, reply: finish)
      },
      reply: reply)
  }

  /// #4532 W2'': a repair restart now would lose work. Enumerated from what quitting stops
  /// (`applicationWillTerminate`) and what holds a draft only in memory: dictation, a meeting, a
  /// file import from choosing the file until its words are saved (`externalImportBlock`, which
  /// includes a finished transcript History did not save), a History audio export, Setup, the
  /// shortcut box, an open sheet or modal, and Quick Add. Not detected: half-typed text in an
  /// inline field or popover (title rename, summary editor, Feedback), which an ordinary quit loses
  /// the same way, and a model download, which the user resumes after the restart. A focused text
  /// field is not a busy signal: a search field keeps focus and would block the restart the user
  /// just asked for. Founder 2026-12-04: Fix Now while busy is already rare, so this list is the
  /// accepted coverage; the waiting restart shows no waiting state and has no cancel, and other
  /// work is not tracked (subtitle and text exports, History Transcribe again and Polish again).
  /// Listed in the #4532 PR's Known limits.
  private func repairRelaunchBusy(_ kind: PermissionsService.RepairRelaunchKind) -> Bool {
    Self.repairRelaunchBusy(
      kind: kind,
      setupWindowShown: NSApp.windows.contains {
        OnboardingWindowIdentity.matches($0) && ($0.isVisible || $0.isMiniaturized)
      },
      otherWorkBusy: repairRelaunchOtherWorkBusy)
  }

  /// #4923: before every limited restart check, unfinished Setup is saved on Permissions, so the
  /// restart reopens it there whether Setup is running, dormant or never opened this launch. A
  /// request that is no longer wanted writes nothing; completed Setup builds nothing.
  static func prepareRepairRelaunch(
    kind: PermissionsService.RepairRelaunchKind, stillWanted: () -> Bool, setupCompleted: Bool,
    saveSetup: () -> Void
  ) {
    guard kind == .limited, !setupCompleted, stillWanted() else { return }
    saveSetup()
  }

  /// Test-only replacements for `AppRelauncher.relaunchWhenIdle`'s shared guards and final relaunch.
  struct RepairRelaunchSeams {
    var sharedBusy: @MainActor () -> Bool
    var relaunch:
      @MainActor (
        _ stillBusy: @escaping @MainActor () -> Bool, _ commit: @escaping @MainActor () -> Void,
        _ notRelaunched: @escaping @MainActor (AppRelauncher.NotRelaunched) -> Void
      ) -> Void
  }

  /// #4532 W2'' / #5503: the repair restart request the app installs on `PermissionsService`. It
  /// waits through `AppRelauncher.relaunchWhenIdle`; the termination commit, which runs only once
  /// AppKit commits the quit, first tells Setup (`noteRestartCommitted`), then runs the
  /// permission owner's commit. `isBusy` also prepares Setup for a limited restart. `seams` is nil
  /// in the app.
  static func makeRepairRelaunchRequest(
    isBusy: @escaping @MainActor (
      _ kind: PermissionsService.RepairRelaunchKind, _ stillWanted: @escaping @MainActor () -> Bool
    ) -> Bool,
    noteRestartCommitted: @escaping @MainActor () -> Void,
    seams: RepairRelaunchSeams? = nil
  ) -> @MainActor (
    PermissionsService.RepairRelaunchKind, @escaping @MainActor () -> Void,
    @escaping @MainActor (Bool) -> Void, @escaping @MainActor () -> Bool
  ) -> Void {
    { kind, commit, notRelaunched, stillWanted in
      let busy: @MainActor () -> Bool = { isBusy(kind, stillWanted) }
      let onCommit: @MainActor () -> Void = {
        noteRestartCommitted()
        commit()
      }
      let onNotRelaunched: @MainActor (AppRelauncher.NotRelaunched) -> Void = {
        notRelaunched($0 == .notWanted)
      }
      if let seams {
        AppRelauncher.relaunchWhenIdle(
          isBusy: busy, stillWanted: stillWanted, onTerminationCommit: onCommit,
          onNotRelaunched: onNotRelaunched, sharedBusy: seams.sharedBusy, relaunch: seams.relaunch)
      } else {
        AppRelauncher.relaunchWhenIdle(
          isBusy: busy, stillWanted: stillWanted, onTerminationCommit: onCommit,
          onNotRelaunched: onNotRelaunched)
      }
    }
  }

  /// #4923: the one place the Setup-window clause differs by kind; every other guard is shared.
  static func repairRelaunchBusy(
    kind: PermissionsService.RepairRelaunchKind, setupWindowShown: Bool, otherWorkBusy: Bool
  ) -> Bool {
    switch kind {
    case .stuck: return otherWorkBusy || setupWindowShown
    case .limited: return otherWorkBusy
    }
  }

  private var otherRelaunchWorkBusy: Bool {
    meetingCoordinator.isMeetingActive
      || fileImportCoordinator.externalImportBlock != nil
      || !historyAudioExport.inFlight.isEmpty
      // The shortcut box is recording a new binding (it suspends hotkeys while open).
      || hotkeyService.isSuspended
      // A sheet or modal holds a draft until Save (custom word edit, for one); a queued restart
      // that fires after the work above ends must not discard it.
      || NSApp.modalWindow != nil
      || NSApp.windows.contains { $0.attachedSheet != nil }
      // Quick Add is a nonactivating panel, not a sheet: its draft word lives in its model.
      || quickAdd.isOpen
  }

  private var repairRelaunchOtherWorkBusy: Bool {
    AppRelauncher.workInFlight(
      dictationActive: liveRecordingState.isDictationActive, fileImport: fileImportCoordinator)
      || otherRelaunchWorkBusy
  }

  /// Wire `PasteService`'s Sticky Keys modifier allowance to this bootstrapper's `HotkeyService`
  /// (#5060). Called only from `LiveApplication` so unit tests never mutate process-global
  /// `PasteService` state.
  package func installLiveStickyPasteProvider() {
    let box = hotkeyService.stickyPasteAllowanceBox
    PasteService.setStickyIgnoredModifierFlagsProvider { [weak box] in
      box?.ignoredFlags() ?? []
    }
  }

  /// Clear `PasteService`'s Sticky Keys modifier allowance on termination (#5060).
  package static func clearLiveStickyPasteProvider() {
    PasteService.clearStickyIgnoredModifierFlagsProvider()
  }

  package func applicationWillTerminate() {
    // #4532 W2'': AppKit committed the quit; persist a requested repair restart before teardown.
    AudioUnitLane.shared.bluetoothFormat.closeAdmission()
    fastBluetooth?.stop()
    AppRelauncher.runTerminationCommit()
    #if DEBUG
      // #2885: stop answering, and stop watching, before anything below tears down.
      debugImportDoor.uninstall()
      // #3765: close admission before any owner the door reads is torn down. Uninstall
      // also covers an install that has not started yet: it then refuses.
      devControlInstall?.cancel()
      devControlDoor.uninstall()
    #endif
    // #1413 / #4971: clean up any deferred/unapplied hold intent without blocking on HAL calls.
    dictationRuntime.otherAudioHold.finishForTermination()
    // #3973 C1: before the meeting below gives the engine back, so no waiting press takes it.
    dictationRuntime.closeDictationRequests()
    // #3972 R18, #4934: stop dictation capture (0 ms native wait, preserving any unfed spool tail
    // as `.interrupted`), shut down call detection BEFORE starting the one-second meeting save
    // deadline (so a slow CoreAudio listener removal in call discovery never eats the meeting save
    // budget), then complete meeting closes + durable saves, drain the dictation spool flush, and
    // wait on ONE process-wide audio-unit retirement barrier against that shared one-second
    // deadline (running even without an active meeting).
    TerminationAudioSequence.run(
      deadline: .now() + 1,
      stopDictation: {
        stopAudioCaptureForTermination()
      },
      beforeDeadline: {
        callDetection.shutDown()
        callDetection.discovery.shutDown()
      },
      prepareMeeting: { quitDeadline in
        meetingCoordinator.prepareForTermination(deadline: quitDeadline)
      },
      drainDictationSpool: { remainingDeadline in
        drainDictationSpoolForTermination(remainingDeadline)
      },
      waitLane: { remainingDeadline in
        AudioUnitLane.shared.retireAndWait(deadline: remainingDeadline)
        AudioUnitLane.shared.bluetoothFormat.waitForStandbyStop(until: remainingDeadline)
      })
    // #4799: History's Save audio stops without publishing; the quit does not wait for it.
    historyAudioExport.cancelAll()
    meetingMemoryPressure.stop()
    // #3147: no retention pass starts after this.
    recordingRetention?.stop()
    // #3438, #4321: stop observing before the owners they read are torn down.
    polishSetup.stop()
    // #5073: drop any pending or shown remote desktop discovery card before teardown.
    remoteDesktopDiscovery.stop()
    starParty.stop()
    // #3269: best effort; the process may exit first, and every outbox write is atomic anyway.
    Task { await FeedbackReporter.stopDelivery() }
    // #1271: kill the EG-1 child SYNCHRONOUSLY — `Process` children survive
    // parent exit (Codex r1 proved empirically); crash orphans are reaped by
    // the stale-sweep in LocalPolishProcessManager.start on next launch.
    localPolishRuntimes.egOne.terminateServerForAppQuit()
    egmSummaryEngine.beginTermination()
    // #3853: children first, then native runtimes. Drop the word check's MLX model without
    // waiting (its cleanup runs off this thread), before the lifecycle flush and the
    // transcribe.cpp release below.
    checkerEligibility.wordCheck?.releaseForTermination()
    // #5480: attribute install-on-quit only when parked silent update did not
    // already trigger a silent idle relaunch.
    sparkleUpdateController.updateCoordinator?.recordInstallOnQuitBeforeTerminationIfNeeded()
    // #1019: tear down the network path monitor + wake observer.
    updateTriggerCoordinator.stop()
    // #1176: a Cocoa quit during onboarding is an abandon (best-effort — kill -9
    // bypasses this). Capture BEFORE the Phase-1 flush in runWillTerminate so it is
    // durable. Deduped by the box's terminal guard (a clean finish or a prior
    // window-close abandon suppresses it).
    setupSession.stop(reason: "app_quit")
    // #5498: a committed quit ends an open Transcribe a File attempt; queued before the
    // lifecycle flush below so it is delivered with it (best effort, like every quit row).
    fileImportCoordinator.flushJourney()
    appLifecycleCoordinator.runWillTerminate()
    // #3849: LAST, synchronously, after every step above: free every transcribe.cpp model
    // (Whisper, Universal Live Preview) so the Metal device destructor at exit finds none
    // alive. Returns when all are freed; a native call stuck past the 2 s bound ends the
    // process here instead, after a note the next launch reports.
    TranscribeCppProcessExit.releaseBeforeExit()
  }

  package func openSharedMedia(_ claim: SharedMediaTransfer.Claim) {
    guard settings.onboardingState == .completed else {
      SharedMediaNotice.finishSetup.present()
      appWindowCoordinator.openOnboardingWindow()
      return
    }
    guard fileImportCoordinator.externalImportBlock == nil,
      navigationCoordinator.requestSharedMedia(claim)
    else {
      SharedMediaNotice.importInUse.present()
      return
    }
    appWindowCoordinator.showWindow()
  }

  /// #4842: the Window menu's EnviousWispr command (through `LiveApplication`).
  package func showMainWindow() {
    appWindowCoordinator.showWindow()
  }

  // MARK: - Root content
  // Homes are injected here, INSIDE the kit — the shell injects nothing, so no
  // home type crosses the module boundary (keeps the public surface tiny).

  /// #3147 PR3: one detached transcript window's content.
  package func transcriptWindowContent(rowID: UUID) -> some View {
    TranscriptWindowRoot(b: self, rowID: rowID)
  }
}

// MARK: - Other copies of this app (#5167)

extension WisprBootstrapper {
  /// Other running processes with this app's bundle ID, for `LocaleClaims`: they share this app's
  /// Apple claim list, so no claim changes while one runs. The relocation handoff starts one
  /// (`LiveRelocationRelauncher`), and the parent can stay alive after a failed handoff.
  ///
  /// Exits are observed before anything counts copies (the reconcile subscribes first). This
  /// process is excluded by pid. An unknown bundle ID counts as "another copy may run": fail
  /// towards changing nothing.
  nonisolated static let liveAppCopies = AppCopies(
    otherCopyRunning: { await copyExitWatch?.otherCopyRunning() ?? true },
    observeExits: { await copyExitWatch?.observeExits($0) })

  /// Lives for the process; `LocaleClaims` subscribes once. Nil when the bundle ID is unknown.
  @MainActor private static let copyExitWatch = Bundle.main.bundleIdentifier.map {
    AppCopyExitWatch(bundleIdentifier: $0)
  }
}

// MARK: - Engine switch sequence (#3849)

extension WisprBootstrapper {
  /// #3849: the switch `EngineCoordinator` performs at step 7 (`performSwitch`). An engine that
  /// parks (Whisper, Cohere) parks and its model is physically freed before anything else, so
  /// the replacement's warm (coordinator step 8) never runs beside it. An engine being switched
  /// to stays parked while the manager unloads the outgoing one, and is unparked only once it is
  /// the active engine, before this returns. #5414: a Cohere size change is the same sequence
  /// inside one family; the size is picked while Cohere is parked. No time limit: the switch
  /// waits for physical cleanup (quit has its own bound).
  static func switchEngine(
    to model: SpeechModelID,
    activeModel: () -> SpeechModelID,
    park: (ASRBackendType) async -> UnloadReceipt?,
    switchManager: (ASRBackendType) async -> Void,
    selectCohereSize: (SpeechModelID) async -> Void,
    unpark: (ASRBackendType) async -> Void,
    log: (String) async -> Void
  ) async {
    let leaving = activeModel()
    // Exhaustive (#5414): a new engine must say here whether it parks before it is replaced.
    switch leaving.family {
    case .whisper, .cohere:
      guard leaving != model else { break }
      let name = leaving.family.displayName
      if let receipt = await park(leaving.family) {
        await log(
          "\(name) model released for engine switch freed=\(receipt.freed) "
            + "remaining=\(receipt.remaining)")
      } else {
        await log("\(name) model release for engine switch: no \(name) engine to park")
      }
    case .parakeet:
      // The manager unloads it.
      break
    }
    await switchManager(model.family)
    guard activeModel().family == model.family else { return }
    switch model.family {
    case .cohere:
      await selectCohereSize(model)
      await unpark(.cohere)
    case .whisper:
      await unpark(.whisper)
    case .parakeet:
      break
    }
  }
}

/// Every App-owned home the app's windows read, injected the same way into the main window and
/// each transcript window (#3147 PR3), so both see the very same objects.
private struct AppHomesEnvironment: ViewModifier {
  let b: WisprBootstrapper

  func body(content: Content) -> some View {
    content
      .environment(b.navigationCoordinator)
      .environment(b.diagnosticsCoordinator)
      #if DEBUG
        .environment(b.pillPreviewController)
        .environment(b.callPopupPreviewController)
      #endif
      .environment(b.languageSuggestionPresenter)
      .environment(b.updateCoordinatorHolder)
      .environment(\.settingsKeyMonitor, b.settingsKeyMonitor)
      .environment(\.pasteCompletionRegistry, b.pasteCompletionRegistry)
      .environment(\.historyScrollMonitor, b.historyScrollMonitor)
      .environment(\.historyClickMonitor, b.historyClickMonitor)
      .environment(\.appleNotesSetupEvents, b.appleNotesSetupEvents)
      .environment(\.notionAccess, b.notionAccess)
      .environment(b.transcriptCoordinator)
      .environment(b.fileImportCoordinator)
      .environment(b.fileImportFinishedCard)
      .environment(b.historyRepolish)
      .environment(b.meetingCoordinator)
      .environment(b.noteAppsModel)
      .environment(b.meetingCoordinator.noteSender)
      // #3147: Recordings settings and History's storage warning.
      .environment(b.recordingRetention)
      .environment(b.recordingUsage)
      .environment(b.meetingStartFlow)
      .environment(b.meetingOnboardingModel)
      .environment(b.meetingLiveWordsRow)
      .environment(b.meetingSpeakerLabels)
      .environment(b.meetingTranscriptEngineRow)
      .environment(b.liveRecordingState)
      .environment(b.lastRecordingResult)
      .environment(b.backendMetadata)
      .environment(b.engineCoordinator)
      .environment(b.modelDelivery)
      // #4578: the speech-model owner the Settings engine rows read and command.
      .environment(b.speechModels)
      .environment(b.checkerEligibility)
      .environment(b.dictationRuntime)
      .environment(b.appWindowCoordinator)
      .environment(b.previousApplicationTracker)
      .environment(b.historyPaste)
      .environment(b.historyMenu)
      .environment(b.historyAudioExport)
      // The nine view-facing homes (epic #763).
      .environment(b.settings)
      .environment(b.pillAppearance)
      .environment(b.permissions)
      .environment(b.customWordsCoordinator)
      .environment(b.snippetsCoordinator)
      .environment(b.contactsImportCoordinator)
      .environment(b.setup)
      .environment(\.egOneSizeCatalog, b.polishSetup.egOneSizeCatalog)
      // #2649: both engines are `LocalPolishRuntime`, and `@Environment` keys by TYPE,
      // so injecting the second directly would silently replace the first. The
      // set names them instead.
      .environment(b.localPolishRuntimes)
      .environment(b.audioDeviceList)
      // Only the microphone status view invokes this reader and observes capture changes.
      // No second state owner or capture command; the diagnostic UID survives stop.
      .environment(
        \.microphoneCapturePresentation,
        {
          MicrophoneCapturePresentation(
            isCapturing: b.liveRecordingState.audioCapture.isCapturing,
            boundDeviceUID:
              b.liveRecordingState.audioCapture.zeroSignalDiscriminatorDevice?.deviceUID)
        }
      )
      .environment(b.aiAvailability)
      .environment(b.llmDiscovery)
      // #4353 D6: the cloud model list the model menus and labels read.
      .environment(b.cloudModelList)
      .environment(b.polishSetup.savedKeyPresence)
      .environment(b.polishSetup.chatGPT)
      .environment(b.polishSetup.chatGPT.account)
      .environment(b.polishSetup.monitor)
      .environment(b.polishSetup.summary)
      .environment(b.vocabularyPackManager)
      // #996: the Learning row's enabled state (auto-learn, 2026-09-21 plan).
      .environment(b.learnFromEdits.availability)
      .environment(\.asrManager, b.asrManager)
      .environment(\.activeEngine, b.activeEngine)
      .environment(\.keychainManager, b.keychainManager)
      // #3147 PR3: the transcript owners.
      .environment(b.importedSources)
      .environment(b.transcriptRetranscription)
      .environment(b.importedModelCatalog)
  }
}

extension View {
  func appHomes(_ b: WisprBootstrapper) -> some View {
    modifier(AppHomesEnvironment(b: b))
  }
}

/// Injects the App-owned homes into the main window.
private struct MainWindowRoot: View {
  let b: WisprBootstrapper

  var body: some View {
    UnifiedWindowView()
      .appHomes(b)
  }
}

/// Pure mapping from a classifier-load outcome to what `WisprBootstrapper`
/// should log, count, and alert. Colocated with the sole caller
/// (`prewarmOutputClassifier`); stateless and dependency-free (no
/// `TelemetryService`/`SentryBreadcrumb` import) so the outcome→emission
/// decision — the actual alert-dedup contract — is independently unit-testable
/// without touching Sentry or PostHog. #1452.
struct OutputClassifierEmissionPolicy: Equatable {
  let logMessage: String?
  let postHogErrorCategory: String?
  let sentryReason: OutputClassifierDisabledReason?
  /// True only when this call actually attempted a load (so `elapsedMs` is a
  /// real, meaningful duration) — false for suppressed repeats, which measure
  /// nothing because no load was attempted. Kept as an explicit field rather
  /// than inferring it from `sentryReason == nil`, which is also nil for
  /// `.failedRetryable` (a real attempt that just isn't alert-worthy).
  let attemptedRealLoad: Bool

  static func forOutcome(_ outcome: OutputClassifierAttemptOutcome) -> Self {
    switch outcome {
    case .skippedAlreadyReady, .skippedLoadInProgress, .discardedAfterRelease:
      // #3853: a load abandoned by `release()` is the demand going away, not a failure.
      return .init(
        logMessage: nil, postHogErrorCategory: nil, sentryReason: nil, attemptedRealLoad: false)
    case .succeeded:
      return .init(
        logMessage: "[OutputClassifier] preWarm complete", postHogErrorCategory: nil,
        sentryReason: nil, attemptedRealLoad: true)
    case .skippedPermanentlyDisabled(let reason):
      // Suppressed repeat: counted (unit = "provider-triggered observation of an
      // already-disabled classifier"), never re-alerted — this IS the fix.
      return .init(
        logMessage: nil, postHogErrorCategory: "suppressed_repeat:\(reason.rawValue)",
        sentryReason: nil, attemptedRealLoad: false)
    case .failedFirstTime(let reason):
      return .init(
        logMessage: "[OutputClassifier] preWarm failed reason=\(reason.rawValue) — fail open",
        postHogErrorCategory: "attempted_load:\(reason.rawValue)", sentryReason: reason,
        attemptedRealLoad: true)
    case .failedRetryable(let category):
      // Not the classifier's fault (cancellation / unknown transient error) — counted,
      // never alerted, and the holder itself already allows a later retry.
      return .init(
        logMessage: nil, postHogErrorCategory: "retryable:\(category)", sentryReason: nil,
        attemptedRealLoad: true)
    }
  }
}

/// Lets owners built before EnviousMeet's coordinator read it (#3972 C4a). Set once.
@MainActor
final class MeetingCoordinatorBox {
  weak var coordinator: MeetingCoordinator?
  weak var startFlow: MeetingStartFlow?
  /// Call detection receives accepted-start observations and the DEBUG `call.simulate` command.
  weak var callDetection: CallDetectionCoordinator?
  #if DEBUG
    /// #5652: the DEBUG `meeting.noteApps` commands.
    weak var noteApps: NoteAppsModel?
  #endif

  /// #4069: whether "Turn off dictation during meetings" refuses a dictation start now: the
  /// switch is on and a meeting is starting, recording or stopping. No coordinator, no meeting.
  func refusesDictation(turnedOff: Bool) -> Bool {
    turnedOff && (coordinator?.isCapturing ?? false)
  }
}

/// #4934: Single production owner of audio-termination ordering inside
/// `WisprBootstrapper.applicationWillTerminate()`.
///
/// Order: (1) stop dictation capture with 0 ms native wait (preserving any unfed recovery spool
/// tail as `.interrupted`), (2) close meeting capture, echo, audio files, and durable saves
/// (record, notes, speaker log) within the shared `deadline`, (3) wait briefly within the
/// remaining `deadline` for the queued dictation recovery spool's `F_FULLFSYNC` + close, (4) wait
/// on ONE process-wide `AudioUnitLane` retirement barrier using whatever remains of that same
/// `deadline`, even when no meeting is active.
@MainActor
enum TerminationAudioSequence {
  static func continuousDeadline(
    from dispatchDeadline: DispatchTime,
    continuousNow: ContinuousClock.Instant? = nil,
    dispatchNow: DispatchTime? = nil
  ) -> ContinuousClock.Instant {
    // Sample `continuousNow` BEFORE `dispatchNow` so any scheduling pause between the two reads
    // shrinks (never extends) the remaining budget handed to the retirement barrier.
    let cNow = continuousNow ?? .now
    let dNow = dispatchNow ?? .now()
    let endNs = dispatchDeadline.uptimeNanoseconds
    let nowNs = dNow.uptimeNanoseconds
    let remainingNs = endNs > nowNs ? endNs - nowNs : 0
    return cNow + .nanoseconds(Int64(min(remainingNs, UInt64(Int64.max))))
  }

  static func run(
    deadline: @autoclosure () -> DispatchTime = .now() + 1,
    stopDictation: () -> Void,
    beforeDeadline: () -> Void = {},
    prepareMeeting: (DispatchTime) -> Void,
    drainDictationSpool: (DispatchTime) -> Void = { _ in },
    waitLane: (ContinuousClock.Instant) -> Void
  ) {
    stopDictation()
    beforeDeadline()
    let quitDeadline = deadline()
    prepareMeeting(quitDeadline)
    drainDictationSpool(quitDeadline)
    waitLane(continuousDeadline(from: quitDeadline))
  }
}
