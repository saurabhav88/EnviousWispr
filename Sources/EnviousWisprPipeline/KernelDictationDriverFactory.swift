import AppKit
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// Composition root for `KernelDictationDriver` (epic #827, PR-4b.2; PR-5 Rung 4
/// added the second-engine branch; PR-5 Rung 5 narrowed the factory surface
/// from `public` to `package` and added the shared VAD signal source seam).
///
/// The App layer needs a `KernelDictationDriver` but cannot construct one
/// directly: `RecordingSessionKernel`, `ParakeetEngineAdapter`,
/// `WhisperEngineAdapter`, `KernelHeartPathTelemetryObserver`, `LimbSteps`,
/// `KernelFinalizationOutcome`, `KernelSessionContext`, `KernelFinalizationWiring`,
/// `HeartPathTelemetryEmitter`, `KernelLifecycleTelemetrySink`, and
/// `CaptureVADSignalSource` are all module-internal-or-package by design (epic
/// placement — none of those types are App-visible as public surface). This
/// factory builds the full stack from package-typed inputs and returns the
/// public driver.
///
/// PR-4b.4 swapped the App's the old Parakeet pipeline construction site for a
/// call to `KernelDictationDriverFactory.makeForParakeet(inputs:)`. PR-5 Rung 5
/// flipped the App's WhisperKit construction site onto the WhisperKit branch
/// and added `makeSharedVADSignalSource(audioCapture:)` so the App owns the
/// single `CaptureVADSignalSource` shared between both drivers — preventing
/// the second factory call from overwriting the first driver's
/// `audioCapture.onVADAutoStop` binding.
@MainActor
public enum KernelDictationDriverFactory {

  /// The delivery policy every production dictation runs under (#2652).
  ///
  /// **Release is a literal baseline with no path to anything else.** The bake-off's
  /// other policies do not exist in a release binary — their enum cases are compiled
  /// out — so this is not a switch a user could flip, an environment variable they could
  /// set, or a string an artifact scan could find.
  ///
  /// Resolved ONCE, lazily, and held for the process lifetime. Resolving per delivery
  /// would let a variant change mid-run and make a scored row describe two policies;
  /// resolving once means the harness's "relaunch to change variant" rule is enforced by
  /// construction rather than by the harness remembering to.
  ///
  /// A rejection is LOGGED rather than swallowed. A bake-off that quietly ran the
  /// baseline while the harness believed it was measuring V2 would produce a scorecard
  /// full of confident rows about a policy that never ran, and nothing downstream could
  /// tell. That is the one failure the whole control plane exists to prevent.
  static let pasteDeliveryPolicy: PasteDeliveryPolicy = {
    #if DEBUG
      let resolved = PasteDeliveryPolicy.resolve(environment: ProcessInfo.processInfo.environment)
      PasteCascadeExecutor.bakeoffRunID = resolved.runID
      if let rejection = resolved.rejection {
        Task {
          await AppLogger.shared.log(
            "PASTE_BAKEOFF_CONTROL rejected: \(rejection)", level: .info,
            category: "PipelineTiming")
        }
      } else if !resolved.policy.isBaseline, let runID = resolved.runID {
        Task { [id = resolved.policy.id] in
          await AppLogger.shared.log(
            "PASTE_BAKEOFF_CONTROL run_id=\(runID) variant=\(id)", level: .info,
            category: "PipelineTiming")
        }
      }
      return resolved.policy
    #else
      return .baseline
    #endif
  }()

  /// Heart-path infrastructure-error sink. Defaults to the global
  /// `SentryBreadcrumb.captureError` so production behavior is byte-identical;
  /// tests inject a per-instance spy/no-op closure so a pipeline-under-test
  /// never touches the process-global `SentryBreadcrumb.captureErrorDelegate`.
  /// That global is the cross-test pollution vector behind the release-config
  /// one-per-run flake (#875): a `@MainActor` test suspended at an `await`
  /// yields the main actor to a sibling test whose pipeline fires
  /// `captureError` into whatever delegate is currently installed. Injecting
  /// the sink removes pipelines-under-test from that path entirely.
  /// Carries the optional `RecordingSnapshot` so this one sink can stand in for
  /// EVERY heart-path `captureError` route under the driver — the emitter
  /// (always `snapshot: nil`), `KernelLifecycleTelemetrySink`'s plain and
  /// snapshot-carrying variants, and the driver's direct `.asrInterrupted`
  /// emit. A single injected sink therefore observes all of them, so the
  /// cancellation "zero Sentry errors" test catches a regression through any
  /// path — not only the emitter (Codex review #875).
  package typealias HeartPathCaptureErrorSink =
    @MainActor (
      _ error: any Error & StableSentryErrorIdentity,
      _ category: SentryBreadcrumb.ErrorCategory,
      _ stage: String,
      _ extra: [String: Any]?,
      _ snapshot: SentryBreadcrumb.RecordingSnapshot?
    ) -> Void

  /// The production default — forwards to the global `SentryBreadcrumb`,
  /// including the snapshot (nil collapses to the no-snapshot call, so every
  /// consumer stays byte-identical to its prior in-line default). Named once
  /// here so both inputs structs share one source of truth.
  package static let defaultCaptureErrorSink: HeartPathCaptureErrorSink = {
    error, category, stage, extra, snapshot in
    // #2021: same promotion as the emitter's default sink. Both forward to the
    // one `SentryBreadcrumb.captureError`, so both need the tags or the fleet
    // sees them on only half the capture errors — which is worse than neither,
    // because a partial tag makes an aggregate look complete.
    SentryBreadcrumb.captureError(
      error, category: category, stage: stage, extra: extra, snapshot: snapshot,
      tags: SentryAudioExtras.promotedTags(from: extra))
  }

  /// Package-typed inputs for the Parakeet engine branch. Narrowed from
  /// `public` to `package` in PR-5 Rung 5: the only consumers are the
  /// `EnviousWispr` App target and `EnviousWisprTests`, both in the same
  /// Swift package, so `package` is the right access level for these inputs
  /// after `CaptureVADSignalSource` (a stored field below) widened to
  /// `package` to be shareable across drivers.
  /// #3106 PR B: a checked cleanup kept `takeID`'s dictation (board count `retainedChangeCount`).
  /// The receiver must call `reportShown` exactly once with the overlay's verdict for the notice.
  package typealias RetainedCallback =
    @MainActor (
      _ takeID: String, _ retainedChangeCount: Int,
      _ reportShown: @escaping @MainActor (Bool) -> Void
    ) -> Void

  package struct ParakeetInputs {
    package let audioCapture: any AudioCaptureInterface
    package let asrManager: any ASRManagerInterface
    package let vadSignalSource: CaptureVADSignalSource
    package let historyCommit: HistoryCommit
    package let keychainManager: KeychainManager
    /// #4473: the bundled models' connectors, supplied by the composition root.
    package let localPolishers: BundledLocalPolisherFactories
    package let captureTelemetry: CaptureTelemetryState
    package let pasteCompletionRegistry: PasteCompletionRegistry
    /// Heart-path error sink (defaulted to the production global). See
    /// `HeartPathCaptureErrorSink`.
    package let captureErrorSink: HeartPathCaptureErrorSink
    /// App-owned output-safety classifier holder (#832/#913 PR8). Optional —
    /// nil when no classifier (tests, or before prewarm). Read lazily at polish
    /// time by `LLMPolishStep`.
    package let outputClassifierHolder: OutputClassifierHolder?
    /// #3147: whether saved recordings are on; the kernel reads it once per take, at acceptance.
    package let recordingPreference: @MainActor () -> Bool
    /// #3147: receives each successfully saved dictation's audio (History's recordings).
    package let recordingSink: (any DictationRecordingSink)?
    /// #2549 / #4973: bounded off-main mic-permission check, forwarded into the kernel's own
    /// `checkMicrophonePermissionDenied` init parameter. See that property's
    /// doc comment on `RecordingSessionKernel`.
    package let checkMicrophonePermissionDenied:
      @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
    /// #1271: EG-1 runtime handle for `LLMPolishStep` — same
    /// composition-root threading as `keychainManager`. Nil (tests,
    /// pre-wiring) means every `.egOne` polish silently skips.
    package let egOneRuntime: (any EGOneEndpointProviding)?
    /// #4473: the runtime handles of further local models (the other EG-1 sizes), by exact model.
    package let additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding]
    /// #2649: S1-mini's runtime handle, SEPARATE from EG-1's. Both resolve
    /// through the one server coordinator, which refuses an endpoint to a model
    /// that is not the resident one — sharing a handle would throw that answer
    /// away and let a polish be served by other weights.
    package let s1MiniRuntime: (any EGOneEndpointProviding)?
    /// #3546: the Parakeet selection-policy owner. It holds the #1348 Phase 2
    /// delivery handle (nil inside it — tests, or a failed bundled-manifest
    /// load, which a unit test makes can't-happen in release — means the
    /// legacy in-service download path) and writes the request provider that
    /// MUST be the same instance `ASRManager` was built with. Required, no
    /// default, so a missing wiring fails to compile rather than making every
    /// load throw `ParakeetModelDirectoryUnsetError`.
    package let parakeetUpgrade: ParakeetUpgradeCoordinator
    /// #1707 Phase 2: DEBUG fault-injection oracle (§11.1/§3.2a-i) — nil in
    /// every existing test call site.
    package let batchDecodeFaultController: BatchDecodeFaultController?
    /// #1741 Chunk 9 — the shared `EngineMutationScope` constructed once by
    /// the composition root, threaded into the driver and kernel this
    /// factory builds. Required — no default.
    package let engineMutationScope: EngineMutationScope
    /// #2087: writes the crash-provenance marker that tells the next launch this
    /// spool was a cancelled-but-kept dictation. Defaults to "cannot prepare", so
    /// a call site that never wires it gets today's destructive cancel rather
    /// than a spool with no provenance.
    package let escapeRecovery: PrepareEscapeRecovery

    /// #2787: the persisted stage checkpoint sink. Defaulted to a no-op so
    /// every test construction site is untouched; the composition root wires
    /// the real `TranscriptionCheckpointStore`.
    package let transcriptionCheckpoint: @MainActor (TranscriptionCheckpointEvent) -> Void

    /// #3106 PR B: told the take id of every accepted session, right after the lifecycle sink
    /// accepts it, so AppKit knows which take is the latest. Defaulted to a no-op for test
    /// construction sites; the composition root wires the real one.
    package let onTakeAccepted: @MainActor (String) -> Void

    /// #3106 PR B: told once when a checked clipboard cleanup kept a missed paste's dictation on
    /// the board, with that take and the board's change count at that moment. Defaulted like
    /// `onTakeAccepted`.
    package let onRetained: RetainedCallback
    /// #4930 phase 6: the snippet store's startup, awaited (bounded) once per finalization.
    /// Required: production passes the coordinator's gate; a fixture passes `.alreadyReady`.
    package let snippetStartup: SnippetStartupGate
    /// #5331: the app's record-chord release gate, set once the hotkey owner exists.
    package let chordModifierClear: ChordModifierClearRelay?
    /// #5556: the app's checks of names on screen. Empty in tests: only sure names change.
    package let screenChecks: ScreenChecks

    /// #4426: the shared per-app paste patience. Required, no default: one instance from the
    /// composition root, shared with the other engine and Escape Recovery Undo.
    package let revealPatience: PasteRevealPatience

    /// #4052: true while EnviousMeet's transcript holds the shared engine lease. Required, no
    /// default: the adapter's wedge recovery must not unload a model a meeting is decoding on.
    package let isSharedEngineHeldByOtherWorkload: @MainActor () -> Bool
    /// #4841: the #900 clock seam, passed through to `KernelFinalizationWiring` so
    /// a factory-built test can advance logical time past the too-short gate
    /// instead of sleeping. Defaults to the live clock; production never sets it.
    package let currentTime: @MainActor () -> TimeInterval

    /// Explicit package init: Swift's synthesized memberwise init is `internal`
    /// and would prevent App callers from constructing this struct. `@MainActor`
    /// because `captureErrorSink`'s default is a main-actor-isolated value;
    /// every caller (App init, `@MainActor` test suites) is already on the
    /// main actor.
    @MainActor
    package init(
      audioCapture: any AudioCaptureInterface,
      asrManager: any ASRManagerInterface,
      parakeetUpgrade: ParakeetUpgradeCoordinator,
      vadSignalSource: CaptureVADSignalSource,
      historyCommit: @escaping HistoryCommit,
      keychainManager: KeychainManager,
      localPolishers: BundledLocalPolisherFactories,
      captureTelemetry: CaptureTelemetryState,
      pasteCompletionRegistry: PasteCompletionRegistry,
      engineMutationScope: EngineMutationScope,
      captureErrorSink: @escaping HeartPathCaptureErrorSink = defaultCaptureErrorSink,
      outputClassifierHolder: OutputClassifierHolder? = nil,
      recordingPreference: @escaping @MainActor () -> Bool = { false },
      recordingSink: (any DictationRecordingSink)? = nil,
      checkMicrophonePermissionDenied:
        @escaping @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<
          Bool
        > = { _ in .value(false) },
      egOneRuntime: (any EGOneEndpointProviding)? = nil,
      additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:],
      s1MiniRuntime: (any EGOneEndpointProviding)? = nil,
      batchDecodeFaultController: BatchDecodeFaultController? = nil,
      escapeRecovery: @escaping PrepareEscapeRecovery = { _, _, _ in false },
      transcriptionCheckpoint: @escaping @MainActor (TranscriptionCheckpointEvent) -> Void = { _ in
      },
      onTakeAccepted: @escaping @MainActor (String) -> Void = { _ in },
      revealPatience: PasteRevealPatience,
      onRetained: @escaping RetainedCallback = { _, _, report in report(false) },
      snippetStartup: SnippetStartupGate,
      isSharedEngineHeldByOtherWorkload: @escaping @MainActor () -> Bool,
      currentTime: @escaping @MainActor () -> TimeInterval =
        KernelFinalizationWiring.InsertionSeams.live.currentTime,
      chordModifierClear: ChordModifierClearRelay? = nil,
      screenChecks: ScreenChecks = ScreenChecks()
    ) {
      self.chordModifierClear = chordModifierClear
      self.screenChecks = screenChecks
      self.isSharedEngineHeldByOtherWorkload = isSharedEngineHeldByOtherWorkload
      self.currentTime = currentTime
      self.audioCapture = audioCapture
      self.asrManager = asrManager
      self.parakeetUpgrade = parakeetUpgrade
      self.vadSignalSource = vadSignalSource
      self.historyCommit = historyCommit
      self.keychainManager = keychainManager
      self.localPolishers = localPolishers
      self.captureTelemetry = captureTelemetry
      self.pasteCompletionRegistry = pasteCompletionRegistry
      self.engineMutationScope = engineMutationScope
      self.captureErrorSink = captureErrorSink
      self.outputClassifierHolder = outputClassifierHolder
      self.recordingPreference = recordingPreference
      self.recordingSink = recordingSink
      self.checkMicrophonePermissionDenied = checkMicrophonePermissionDenied
      self.egOneRuntime = egOneRuntime
      self.additionalLocalRuntimes = additionalLocalRuntimes
      self.s1MiniRuntime = s1MiniRuntime
      self.batchDecodeFaultController = batchDecodeFaultController
      self.escapeRecovery = escapeRecovery
      self.transcriptionCheckpoint = transcriptionCheckpoint
      self.onTakeAccepted = onTakeAccepted
      self.onRetained = onRetained
      self.snippetStartup = snippetStartup
      self.revealPatience = revealPatience
    }
  }

  /// Package-typed inputs for the Whisper engine branch (PR-5 Rung 4;
  /// access narrowed in Rung 5). Carries the Whisper-flavored dependencies:
  /// the model-owning backend actor and the LID actor.
  package struct WhisperInputs {
    package let audioCapture: any AudioCaptureInterface
    /// #3735: transcribe.cpp; `WhisperKitBackend` no longer serves this route.
    package let whisperBackend: LiveTranscribeCppWhisperBackend
    package let languageDetector: LanguageDetector
    package let vadSignalSource: CaptureVADSignalSource
    package let historyCommit: HistoryCommit
    package let keychainManager: KeychainManager
    /// #4473: the bundled models' connectors, supplied by the composition root.
    package let localPolishers: BundledLocalPolisherFactories
    package let captureTelemetry: CaptureTelemetryState
    package let pasteCompletionRegistry: PasteCompletionRegistry
    /// Heart-path error sink (defaulted to the production global). See
    /// `HeartPathCaptureErrorSink`.
    package let captureErrorSink: HeartPathCaptureErrorSink
    /// App-owned output-safety classifier holder (#832/#913 PR8). See
    /// `ParakeetInputs.outputClassifierHolder`.
    package let outputClassifierHolder: OutputClassifierHolder?
    /// #3147: see `ParakeetInputs.recordingPreference`.
    package let recordingPreference: @MainActor () -> Bool
    /// #3147: see `ParakeetInputs.recordingSink`.
    package let recordingSink: (any DictationRecordingSink)?
    /// #2549 / #4973: bounded off-main mic-permission check. See `ParakeetInputs.checkMicrophonePermissionDenied`.
    package let checkMicrophonePermissionDenied:
      @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
    /// #1271: EG-1 runtime handle. See `ParakeetInputs.egOneRuntime`.
    package let egOneRuntime: (any EGOneEndpointProviding)?
    /// #4473: the runtime handles of further local models (the other EG-1 sizes), by exact model.
    package let additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding]
    /// #2649: S1-mini's runtime handle, SEPARATE from EG-1's. Both resolve
    /// through the one server coordinator, which refuses an endpoint to a model
    /// that is not the resident one — sharing a handle would throw that answer
    /// away and let a polish be served by other weights.
    package let s1MiniRuntime: (any EGOneEndpointProviding)?
    /// #1707 Phase 2: DEBUG fault-injection oracle (§11.1/§3.2a-i) — nil in
    /// every existing test call site.
    package let batchDecodeFaultController: BatchDecodeFaultController?
    /// #1741 Chunk 9 — the shared `EngineMutationScope` constructed once by
    /// the composition root, threaded into the driver, kernel, and
    /// `WhisperEngineAdapter` this factory builds. Required — no default.
    package let engineMutationScope: EngineMutationScope
    /// #2787: the ONE occupancy counter the composition root owns
    /// (`ASRManager.vendorDecodeOccupancy`). Whisper's live batch decode
    /// does not go through `ASRManager.transcribe`, so the adapter counts its
    /// own vendor call against this. Required — no default — so the production
    /// site cannot leave Whisper invisible to the engine hold.
    package let vendorDecodeOccupancy: VendorDecodeOccupancy
    /// #3546 §3.7 T1: the delivered dictation model's identity, read by AppKit
    /// from the Whisper turbo manifest; `nil` when no manifest loaded.
    /// Required, so the production site cannot leave Whisper unattributed.
    package let whisperModelIdentity: ASRModelIdentity?
    /// #2087: writes the crash-provenance marker that tells the next launch this
    /// spool was a cancelled-but-kept dictation. Defaults to "cannot prepare", so
    /// a call site that never wires it gets today's destructive cancel rather
    /// than a spool with no provenance.
    package let escapeRecovery: PrepareEscapeRecovery

    /// #2787: the persisted stage checkpoint sink. Defaulted to a no-op so
    /// every test construction site is untouched; the composition root wires
    /// the real `TranscriptionCheckpointStore`.
    package let transcriptionCheckpoint: @MainActor (TranscriptionCheckpointEvent) -> Void

    /// #3106 PR B: told the take id of every accepted session, right after the lifecycle sink
    /// accepts it, so AppKit knows which take is the latest. Defaulted to a no-op for test
    /// construction sites; the composition root wires the real one.
    package let onTakeAccepted: @MainActor (String) -> Void

    /// #3106 PR B: told once when a checked clipboard cleanup kept a missed paste's dictation on
    /// the board, with that take and the board's change count at that moment. Defaulted like
    /// `onTakeAccepted`.
    package let onRetained: RetainedCallback
    /// #4930 phase 6: the snippet store's startup, awaited (bounded) once per finalization.
    /// Required: production passes the coordinator's gate; a fixture passes `.alreadyReady`.
    package let snippetStartup: SnippetStartupGate
    /// #5331: the app's record-chord release gate, set once the hotkey owner exists.
    package let chordModifierClear: ChordModifierClearRelay?
    /// #5556: the app's checks of names on screen. Empty in tests: only sure names change.
    package let screenChecks: ScreenChecks

    /// #4426: the shared per-app paste patience. Required, no default: one instance from the
    /// composition root, shared with the other engine and Escape Recovery Undo.
    package let revealPatience: PasteRevealPatience

    /// Explicit package init — same reasoning as `ParakeetInputs.init`.
    /// `languageDetector` is intentionally non-optional (no default) so the
    /// production caller in Rung 5 must explicitly pass the `LanguageDetector`
    /// it already constructs with `onLanguageFlip` telemetry wiring
    /// (epic plan §3.4, council consensus 2026-05-27). `@MainActor` for the
    /// same reason as `ParakeetInputs.init` — the `captureErrorSink` default
    /// is main-actor-isolated.
    @MainActor
    package init(
      audioCapture: any AudioCaptureInterface,
      whisperBackend: LiveTranscribeCppWhisperBackend,
      languageDetector: LanguageDetector,
      vadSignalSource: CaptureVADSignalSource,
      historyCommit: @escaping HistoryCommit,
      keychainManager: KeychainManager,
      localPolishers: BundledLocalPolisherFactories,
      captureTelemetry: CaptureTelemetryState,
      pasteCompletionRegistry: PasteCompletionRegistry,
      engineMutationScope: EngineMutationScope,
      vendorDecodeOccupancy: VendorDecodeOccupancy,
      whisperModelIdentity: ASRModelIdentity?,
      captureErrorSink: @escaping HeartPathCaptureErrorSink = defaultCaptureErrorSink,
      outputClassifierHolder: OutputClassifierHolder? = nil,
      recordingPreference: @escaping @MainActor () -> Bool = { false },
      recordingSink: (any DictationRecordingSink)? = nil,
      checkMicrophonePermissionDenied:
        @escaping @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<
          Bool
        > = { _ in .value(false) },
      egOneRuntime: (any EGOneEndpointProviding)? = nil,
      additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:],
      s1MiniRuntime: (any EGOneEndpointProviding)? = nil,
      batchDecodeFaultController: BatchDecodeFaultController? = nil,
      escapeRecovery: @escaping PrepareEscapeRecovery = { _, _, _ in false },
      transcriptionCheckpoint: @escaping @MainActor (TranscriptionCheckpointEvent) -> Void = { _ in
      },
      onTakeAccepted: @escaping @MainActor (String) -> Void = { _ in },
      revealPatience: PasteRevealPatience,
      onRetained: @escaping RetainedCallback = { _, _, report in report(false) },
      snippetStartup: SnippetStartupGate,
      chordModifierClear: ChordModifierClearRelay? = nil,
      screenChecks: ScreenChecks = ScreenChecks()
    ) {
      self.chordModifierClear = chordModifierClear
      self.screenChecks = screenChecks
      self.whisperModelIdentity = whisperModelIdentity
      self.audioCapture = audioCapture
      self.whisperBackend = whisperBackend
      self.vendorDecodeOccupancy = vendorDecodeOccupancy
      self.languageDetector = languageDetector
      self.vadSignalSource = vadSignalSource
      self.historyCommit = historyCommit
      self.keychainManager = keychainManager
      self.localPolishers = localPolishers
      self.captureTelemetry = captureTelemetry
      self.pasteCompletionRegistry = pasteCompletionRegistry
      self.engineMutationScope = engineMutationScope
      self.captureErrorSink = captureErrorSink
      self.outputClassifierHolder = outputClassifierHolder
      self.recordingPreference = recordingPreference
      self.recordingSink = recordingSink
      self.checkMicrophonePermissionDenied = checkMicrophonePermissionDenied
      self.egOneRuntime = egOneRuntime
      self.additionalLocalRuntimes = additionalLocalRuntimes
      self.s1MiniRuntime = s1MiniRuntime
      self.batchDecodeFaultController = batchDecodeFaultController
      self.escapeRecovery = escapeRecovery
      self.transcriptionCheckpoint = transcriptionCheckpoint
      self.onTakeAccepted = onTakeAccepted
      self.onRetained = onRetained
      self.snippetStartup = snippetStartup
      self.revealPatience = revealPatience
    }
  }

  /// #5414: package-typed inputs for the Cohere engine branch. The same shared dependencies as
  /// `WhisperInputs`, with the one Cohere backend (both sizes) in place of Whisper's backend and
  /// language detector (Cohere runs no language detection).
  package struct CohereInputs {
    package let audioCapture: any AudioCaptureInterface
    /// The one Cohere backend; the engine switch selects its size.
    package let cohereBackend: any CohereBackendDriving
    package let vadSignalSource: CaptureVADSignalSource
    package let historyCommit: HistoryCommit
    package let keychainManager: KeychainManager
    package let localPolishers: BundledLocalPolisherFactories
    package let captureTelemetry: CaptureTelemetryState
    package let pasteCompletionRegistry: PasteCompletionRegistry
    package let captureErrorSink: HeartPathCaptureErrorSink
    package let outputClassifierHolder: OutputClassifierHolder?
    package let recordingPreference: @MainActor () -> Bool
    package let recordingSink: (any DictationRecordingSink)?
    package let checkMicrophonePermissionDenied:
      @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
    package let egOneRuntime: (any EGOneEndpointProviding)?
    package let additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding]
    package let s1MiniRuntime: (any EGOneEndpointProviding)?
    package let batchDecodeFaultController: BatchDecodeFaultController?
    /// Required, no default: the shared scope the composition root owns.
    package let engineMutationScope: EngineMutationScope
    /// Required, no default: Cohere's decode does not go through `ASRManager.transcribe`, so the
    /// adapter counts its own vendor call against the shared occupancy (#2787).
    package let vendorDecodeOccupancy: VendorDecodeOccupancy
    /// #3546 §3.7 T1: each Cohere size's delivered identity, read by AppKit from its manifest;
    /// nil when none is known. Required, so the production site cannot leave Cohere unattributed.
    package let cohereModelIdentity: @MainActor (SpeechModelID) -> ASRModelIdentity?
    package let escapeRecovery: PrepareEscapeRecovery
    package let transcriptionCheckpoint: @MainActor (TranscriptionCheckpointEvent) -> Void
    package let onTakeAccepted: @MainActor (String) -> Void
    package let onRetained: RetainedCallback
    package let snippetStartup: SnippetStartupGate
    package let chordModifierClear: ChordModifierClearRelay?
    /// #5556: the app's checks of names on screen. Empty in tests: only sure names change.
    package let screenChecks: ScreenChecks
    package let revealPatience: PasteRevealPatience

    /// Explicit package init with `WhisperInputs.init`'s defaults.
    @MainActor
    package init(
      audioCapture: any AudioCaptureInterface,
      cohereBackend: any CohereBackendDriving,
      vadSignalSource: CaptureVADSignalSource,
      historyCommit: @escaping HistoryCommit,
      keychainManager: KeychainManager,
      localPolishers: BundledLocalPolisherFactories,
      captureTelemetry: CaptureTelemetryState,
      pasteCompletionRegistry: PasteCompletionRegistry,
      engineMutationScope: EngineMutationScope,
      vendorDecodeOccupancy: VendorDecodeOccupancy,
      cohereModelIdentity: @escaping @MainActor (SpeechModelID) -> ASRModelIdentity?,
      captureErrorSink: @escaping HeartPathCaptureErrorSink = defaultCaptureErrorSink,
      outputClassifierHolder: OutputClassifierHolder? = nil,
      recordingPreference: @escaping @MainActor () -> Bool = { false },
      recordingSink: (any DictationRecordingSink)? = nil,
      checkMicrophonePermissionDenied:
        @escaping @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<
          Bool
        > = { _ in .value(false) },
      egOneRuntime: (any EGOneEndpointProviding)? = nil,
      additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:],
      s1MiniRuntime: (any EGOneEndpointProviding)? = nil,
      batchDecodeFaultController: BatchDecodeFaultController? = nil,
      escapeRecovery: @escaping PrepareEscapeRecovery = { _, _, _ in false },
      transcriptionCheckpoint: @escaping @MainActor (TranscriptionCheckpointEvent) -> Void = { _ in
      },
      onTakeAccepted: @escaping @MainActor (String) -> Void = { _ in },
      revealPatience: PasteRevealPatience,
      onRetained: @escaping RetainedCallback = { _, _, report in report(false) },
      snippetStartup: SnippetStartupGate,
      chordModifierClear: ChordModifierClearRelay? = nil,
      screenChecks: ScreenChecks = ScreenChecks()
    ) {
      self.audioCapture = audioCapture
      self.cohereBackend = cohereBackend
      self.vadSignalSource = vadSignalSource
      self.historyCommit = historyCommit
      self.keychainManager = keychainManager
      self.localPolishers = localPolishers
      self.captureTelemetry = captureTelemetry
      self.pasteCompletionRegistry = pasteCompletionRegistry
      self.engineMutationScope = engineMutationScope
      self.vendorDecodeOccupancy = vendorDecodeOccupancy
      self.cohereModelIdentity = cohereModelIdentity
      self.captureErrorSink = captureErrorSink
      self.outputClassifierHolder = outputClassifierHolder
      self.recordingPreference = recordingPreference
      self.recordingSink = recordingSink
      self.checkMicrophonePermissionDenied = checkMicrophonePermissionDenied
      self.egOneRuntime = egOneRuntime
      self.additionalLocalRuntimes = additionalLocalRuntimes
      self.s1MiniRuntime = s1MiniRuntime
      self.batchDecodeFaultController = batchDecodeFaultController
      self.escapeRecovery = escapeRecovery
      self.transcriptionCheckpoint = transcriptionCheckpoint
      self.onTakeAccepted = onTakeAccepted
      self.onRetained = onRetained
      self.snippetStartup = snippetStartup
      self.chordModifierClear = chordModifierClear
      self.screenChecks = screenChecks
      self.revealPatience = revealPatience
    }
  }

  /// #5393: the kernel, bound after it is built, for the text steps' Escape Recovery check.
  @MainActor
  private final class KernelRef {
    weak var kernel: RecordingSessionKernel?
  }

  /// #5393: an Escape-recovered take keeps its text for later, so nobody waits on it and it
  /// polishes at standard speed. Every other take keeps the switch its start froze.
  @MainActor
  static func polishAtStandardSpeedIfEscapeRecovery(
    _ step: LLMPolishStep, disposition: FinalizationDisposition?
  ) {
    if disposition?.isEscapeRecovery == true { step.fasterPolish = false }
  }

  @MainActor
  private final class TelemetryRelay {
    var kernel: RecordingSessionKernel?
    var recordingStopped: (@MainActor (Int) -> Void)?
    /// #1846: set after the lifecycle sink exists (the kernel is built first),
    /// then called synchronously from `start(config:)` on every accepted session.
    var sessionAccepted: (@MainActor (String, ASRModelAttribution?) -> Void)?

    /// #1884: set after the lifecycle sink exists, for the same construction-order
    /// reason as `sessionAccepted` above. Called from `finishTerminal`'s `defer`
    /// with an immutable snapshot, exactly once per accepted terminal.
    var sessionTerminal: (@MainActor (KernelTerminalTelemetrySnapshot) -> Void)?

    func emitRecordingStopped(sampleCount: Int) {
      recordingStopped?(sampleCount)
    }

    func establishTakeID(_ takeID: String, model: ASRModelAttribution?) {
      sessionAccepted?(takeID, model)
    }

    func deliverSessionTerminal(_ snapshot: KernelTerminalTelemetrySnapshot) {
      sessionTerminal?(snapshot)
    }

    func modelLoadWedgeTelemetry() -> KernelModelLoadWedgeTelemetry? {
      kernel?.modelLoadWedgeTelemetry
    }
  }

  /// PR-5 Rung 5 (#827): construct the App-owned shared VAD signal source.
  /// Called exactly once by `EnviousWisprApp.init` after `audioCapture` exists
  /// and BEFORE either `makeForParakeet` / `makeForWhisper` runs. The
  /// returned source is passed into both inputs structs so the two drivers
  /// share a single binding to `audioCapture.onVADAutoStop` — preventing the
  /// second driver's construction from silently overwriting the first
  /// driver's VAD callback (Codex r2 new defect 1).
  ///
  /// `architecture/vadSignalSourceHasSingleConstructionSite` enforces that
  /// the VAD-source type's constructor only appears here in `Sources/`.
  package static func makeSharedVADSignalSource(
    audioCapture: any AudioCaptureInterface
  ) -> CaptureVADSignalSource {
    let vad = CaptureVADSignalSource()
    vad.bind(audioCapture: audioCapture)
    return vad
  }

  /// #5556: the small models that answer questions about names on screen. Nil: no question is answered, so
  /// only sure names change and no code name is written.
  package struct ScreenChecks: Sendable {
    package var names: ScreenNameCheck?
    package var codeNames: CodeNameCheck?

    package init() {}
  }

  /// #5556: one pair for all three engines, so each model is in memory once. Made here because the app shell
  /// does not import PostProcessing, which knows how names sound. Nothing loads until a dictation looks at a
  /// window.
  ///
  /// None on macOS 14: a small Core ML model can break memory there on the processor (#4376), and on the
  /// graphics chip it can stop the whole app.
  package static func makeScreenChecks(
    macOS: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
  ) -> ScreenChecks {
    var checks = ScreenChecks()
    guard macOS > 14 else { return checks }
    let resources = Bundle.main.resourceURL
    checks.names = ScreenNameCheck(resourceURL: resources, sound: ScreenNameSound.compare)
    checks.codeNames = CodeNameCheck(resourceURL: resources)
    return checks
  }

  /// Build the driver stack for the Parakeet engine and arm both observation
  /// arms before returning. Live App caller in `EnviousWisprApp`.
  package static func makeForParakeet(inputs: ParakeetInputs) -> KernelDictationDriver {
    // Resolve the delivery policy HERE, while the driver is being built, not lazily on
    // the first paste. A `static let` is lazy, so without this touch the control line
    // that proves which policy a process resolved would not appear until a dictation had
    // already been delivered — and the harness that waits for it before running any
    // trial would time out on a perfectly healthy launch. Measured 2026-09-04: the
    // environment variables reached the process and the line still never came.
    //
    // Resolving at construction also makes "immutable for the process lifetime" true at
    // the moment the harness checks it, rather than true eventually.
    _ = Self.pasteDeliveryPolicy

    // PR-6 (#827): concrete adapter construction is owned by
    // `KernelAdapterFactory` (the single construction site). This file no
    // longer names a concrete adapter type in code (EngineIdentityFreezeTests
    // Test B); it assembles around the opaque `any ASREngineAdapter` returned.
    let adapter = KernelAdapterFactory.makeParakeetAdapter(
      asrManager: inputs.asrManager, parakeetUpgrade: inputs.parakeetUpgrade,
      batchDecodeFaultController: inputs.batchDecodeFaultController,
      isSharedEngineHeldByOtherWorkload: inputs.isSharedEngineHeldByOtherWorkload)
    return assembleDriver(
      adapter: adapter,
      audioCapture: inputs.audioCapture,
      vadSignalSource: inputs.vadSignalSource,
      historyCommit: inputs.historyCommit,
      keychainManager: inputs.keychainManager,
      localPolishers: inputs.localPolishers,
      captureTelemetry: inputs.captureTelemetry,
      pasteCompletionRegistry: inputs.pasteCompletionRegistry,
      engineMutationScope: inputs.engineMutationScope,
      captureErrorSink: inputs.captureErrorSink,
      outputClassifierHolder: inputs.outputClassifierHolder,
      recordingPreference: inputs.recordingPreference,
      recordingSink: inputs.recordingSink,
      checkMicrophonePermissionDenied: inputs.checkMicrophonePermissionDenied,
      currentTime: inputs.currentTime,
      egOneRuntime: inputs.egOneRuntime,
      additionalLocalRuntimes: inputs.additionalLocalRuntimes,
      s1MiniRuntime: inputs.s1MiniRuntime,
      batchDecodeFaultController: inputs.batchDecodeFaultController,
      escapeRecovery: inputs.escapeRecovery,
      transcriptionCheckpoint: inputs.transcriptionCheckpoint,
      onTakeAccepted: inputs.onTakeAccepted,
      revealPatience: inputs.revealPatience, onRetained: inputs.onRetained,
      snippetStartup: inputs.snippetStartup, chordModifierClear: inputs.chordModifierClear,
      screenChecks: inputs.screenChecks)
  }

  /// Build the driver stack for the Whisper engine. PR-5 Rung 5 flips the
  /// App caller from the legacy `WhisperKitPipeline` to this entry point;
  /// the deleted `EngineIdentityFreezeTests.makeForWhisperKitHasNoProductionCaller`
  /// invariant inverts to `makeForWhisperHasExactlyOneProductionCaller`
  /// (locked in the same architecture freeze file).
  package static func makeForWhisper(inputs: WhisperInputs) -> KernelDictationDriver {
    // Resolve the delivery policy HERE, while the driver is being built, not lazily on
    // the first paste. A `static let` is lazy, so without this touch the control line
    // that proves which policy a process resolved would not appear until a dictation had
    // already been delivered — and the harness that waits for it before running any
    // trial would time out on a perfectly healthy launch. Measured 2026-09-04: the
    // environment variables reached the process and the line still never came.
    //
    // Resolving at construction also makes "immutable for the process lifetime" true at
    // the moment the harness checks it, rather than true eventually.
    _ = Self.pasteDeliveryPolicy

    // PR-5 Rung 4.5 (#827): plumb the audio-capture session-id source to the
    // adapter so it can snapshot at `beginSession` (race-safe for delayed LID
    // perf signposts like `t_clipboard_write`).
    // PR-6 (#827): concrete adapter construction is owned by
    // `KernelAdapterFactory`; this file names no concrete adapter type in code.
    let captureSource = inputs.audioCapture
    let adapter = KernelAdapterFactory.makeWhisperAdapter(
      backend: inputs.whisperBackend,
      languageDetector: inputs.languageDetector,
      audioCaptureSessionIDSource: { captureSource.currentCaptureSessionID },
      engineMutationScope: inputs.engineMutationScope,
      vendorDecodeOccupancy: inputs.vendorDecodeOccupancy,
      deliveredModelIdentity: inputs.whisperModelIdentity,
      batchDecodeFaultController: inputs.batchDecodeFaultController)
    return assembleDriver(
      adapter: adapter,
      audioCapture: inputs.audioCapture,
      vadSignalSource: inputs.vadSignalSource,
      historyCommit: inputs.historyCommit,
      keychainManager: inputs.keychainManager,
      localPolishers: inputs.localPolishers,
      captureTelemetry: inputs.captureTelemetry,
      pasteCompletionRegistry: inputs.pasteCompletionRegistry,
      engineMutationScope: inputs.engineMutationScope,
      captureErrorSink: inputs.captureErrorSink,
      outputClassifierHolder: inputs.outputClassifierHolder,
      recordingPreference: inputs.recordingPreference,
      recordingSink: inputs.recordingSink,
      checkMicrophonePermissionDenied: inputs.checkMicrophonePermissionDenied,
      egOneRuntime: inputs.egOneRuntime,
      additionalLocalRuntimes: inputs.additionalLocalRuntimes,
      s1MiniRuntime: inputs.s1MiniRuntime,
      batchDecodeFaultController: inputs.batchDecodeFaultController,
      escapeRecovery: inputs.escapeRecovery,
      transcriptionCheckpoint: inputs.transcriptionCheckpoint,
      onTakeAccepted: inputs.onTakeAccepted,
      revealPatience: inputs.revealPatience, onRetained: inputs.onRetained,
      snippetStartup: inputs.snippetStartup, chordModifierClear: inputs.chordModifierClear,
      screenChecks: inputs.screenChecks)
  }

  /// #5414: build the driver stack for the Cohere engine (both sizes, one driver).
  package static func makeForCohere(inputs: CohereInputs) -> KernelDictationDriver {
    // Resolve the delivery policy at construction, as `makeForWhisper` does.
    _ = Self.pasteDeliveryPolicy
    let adapter = KernelAdapterFactory.makeCohereAdapter(
      backend: inputs.cohereBackend,
      engineMutationScope: inputs.engineMutationScope,
      vendorDecodeOccupancy: inputs.vendorDecodeOccupancy,
      modelIdentity: inputs.cohereModelIdentity,
      batchDecodeFaultController: inputs.batchDecodeFaultController)
    return assembleDriver(
      adapter: adapter,
      audioCapture: inputs.audioCapture,
      vadSignalSource: inputs.vadSignalSource,
      historyCommit: inputs.historyCommit,
      keychainManager: inputs.keychainManager,
      localPolishers: inputs.localPolishers,
      captureTelemetry: inputs.captureTelemetry,
      pasteCompletionRegistry: inputs.pasteCompletionRegistry,
      engineMutationScope: inputs.engineMutationScope,
      captureErrorSink: inputs.captureErrorSink,
      outputClassifierHolder: inputs.outputClassifierHolder,
      recordingPreference: inputs.recordingPreference,
      recordingSink: inputs.recordingSink,
      checkMicrophonePermissionDenied: inputs.checkMicrophonePermissionDenied,
      egOneRuntime: inputs.egOneRuntime,
      additionalLocalRuntimes: inputs.additionalLocalRuntimes,
      s1MiniRuntime: inputs.s1MiniRuntime,
      batchDecodeFaultController: inputs.batchDecodeFaultController,
      escapeRecovery: inputs.escapeRecovery,
      transcriptionCheckpoint: inputs.transcriptionCheckpoint,
      onTakeAccepted: inputs.onTakeAccepted,
      revealPatience: inputs.revealPatience, onRetained: inputs.onRetained,
      snippetStartup: inputs.snippetStartup, chordModifierClear: inputs.chordModifierClear,
      screenChecks: inputs.screenChecks)
  }

  /// Engine-agnostic assembler. The two package entry points construct their
  /// engine-specific adapter and hand it here; every step below reads identity
  /// through `adapter.engineIdentity.backendType` (PR-5 Rung 1) so this body
  /// stays engine-agnostic and `EngineIdentityFreezeTests` keeps catching any
  /// reintroduction of a hard-coded engine-identity case literal here.
  private static func assembleDriver(
    adapter: any ASREngineAdapter,
    audioCapture: any AudioCaptureInterface,
    vadSignalSource: CaptureVADSignalSource,
    historyCommit: @escaping HistoryCommit,
    keychainManager: KeychainManager,
    localPolishers: BundledLocalPolisherFactories,
    captureTelemetry: CaptureTelemetryState,
    pasteCompletionRegistry: PasteCompletionRegistry,
    engineMutationScope: EngineMutationScope,
    captureErrorSink: @escaping HeartPathCaptureErrorSink,
    outputClassifierHolder: OutputClassifierHolder? = nil,
    recordingPreference: @escaping @MainActor () -> Bool = { false },
    recordingSink: (any DictationRecordingSink)? = nil,
    checkMicrophonePermissionDenied:
      @escaping @MainActor (_ deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<
        Bool
      > = { _ in .value(false) },
    currentTime: @escaping @MainActor () -> TimeInterval =
      KernelFinalizationWiring.InsertionSeams.live.currentTime,
    egOneRuntime: (any EGOneEndpointProviding)? = nil,
    additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:],
    s1MiniRuntime: (any EGOneEndpointProviding)? = nil,
    batchDecodeFaultController: BatchDecodeFaultController? = nil,
    escapeRecovery: @escaping PrepareEscapeRecovery = { _, _, _ in false },
    transcriptionCheckpoint: @escaping @MainActor (TranscriptionCheckpointEvent) -> Void = { _ in },
    onTakeAccepted: @escaping @MainActor (String) -> Void = { _ in },
    revealPatience: PasteRevealPatience,
    onRetained: @escaping RetainedCallback = { _, _, report in report(false) },
    snippetStartup: SnippetStartupGate,
    chordModifierClear: ChordModifierClearRelay?,
    screenChecks: ScreenChecks
  ) -> KernelDictationDriver {
    // #1803: prepare the English word oracle off the heart path. Its one-time
    // setup measures 105.6 ms cold — language resolution plus a tag-scheme
    // probe — and would otherwise land on the FIRST paste after every launch;
    // warmed, a decision costs 0.30 ms. Idempotent, so building both drivers
    // prepares it once.
    //
    // `prewarm()` is `@concurrent` deliberately: a plain `Task { }` from a
    // `@MainActor` caller inherits that actor and would run the setup on it,
    // moving the stall from paste to launch rather than removing it.
    //
    // Owned HERE, not in the app shell: neither `WisprBootstrapper` nor
    // `AppLifecycleCoordinator` should import PostProcessing — the layer that
    // consumes the oracle should be the layer that prepares it.
    Task { await SeamCasingOracleRuntime.prewarm() }

    // 1. LimbSteps — same instances driver + wiring hold by reference.
    // #832/#913 PR8: the live-dictation LLMPolishStep receives the app-owned
    // output-safety classifier holder (read lazily at polish time).
    let llmPolish = LLMPolishStep(keychainManager: keychainManager, localPolishers: localPolishers)
    llmPolish.outputClassifierHolder = outputClassifierHolder
    // #1271: EG-1 runtime handle (nil-safe — a missing handle means `.egOne`
    // polishes silently skip, never crash or surface).
    llmPolish.egOneRuntime = egOneRuntime
    for (model, runtime) in additionalLocalRuntimes { llmPolish.localRuntimes[model] = runtime }
    // #2649: same nil-safe contract — a missing handle means `.s1Mini` polishes
    // silently skip, exactly as EG-1's does.
    llmPolish.s1MiniRuntime = s1MiniRuntime
    // #761: `emojiRestore` is the final limb, always-on and data-driven (it
    // no-ops when no emoji were dropped) — NOT gated on the converter toggle, so
    // a mid-dictation toggle flip can never strand an already-inserted glyph.
    let limbSteps = LimbSteps(
      snippetExpansion: SnippetExpansionStep(),
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: llmPolish,
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep()
    )

    // 2. Shared mutable holders.
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.screenReader = ScreenReader()
    context.screenNameCheck = screenChecks.names
    context.prepareScreenNameCheck = { screenChecks.names?.prepare() }
    context.codeNameCheck = screenChecks.codeNames
    if let check = screenChecks.codeNames {
      context.prepareCodeNameCheck = { check.prepare() }
    }
    context.chordModifierClear = chordModifierClear
    let telemetryState = KernelTelemetryState()

    // 3. VAD signal source — App-owned and shared across drivers. The single
    //    construction of the source type lives in
    //    `makeSharedVADSignalSource(audioCapture:)`. Two-driver safety:
    //    `audioCapture.onVADAutoStop` is bound exactly once when the App
    //    builds the shared source, so the second factory call cannot
    //    overwrite the first driver's binding (Codex r2 new defect 1).
    let vad = vadSignalSource

    // 4a. Polish-step backend stamp — sourced from the adapter's self-declared
    // identity so this site never hard-codes engine identity (PR-5 Rung 1).
    // Late-assigned after limbSteps construction because `LLMPolishStep` is
    // class-typed and nothing between step 1 and here reads `llmPolish.backend`.
    limbSteps.llmPolish.backend = adapter.engineIdentity.backendType
    // PR-4b.4 of #827: a non-nil `onToken` callback is the discriminant that
    // tells `GeminiConnector` to use `streamGenerateContent?alt=sse` instead
    // of batch `generateContent`. The old Parakeet pipeline set this to a
    // no-op closure for the same purpose; preserve that behavior so Gemini
    // polish stays on the streaming endpoint post-cutover. Live token UI is
    // a separate follow-up; this callback intentionally discards tokens.
    limbSteps.llmPolish.onToken = { _ in }

    // 5. Telemetry emitter (factory-internal; App never sees it). The
    //    capture-error sink is threaded from inputs (defaulted to the global
    //    `SentryBreadcrumb.captureError`), so production is byte-identical and
    //    tests inject a per-instance sink to stay off the process-global
    //    delegate (#875 cross-test pollution fix).
    let emitter = HeartPathTelemetryEmitter(
      backend: adapter.engineIdentity.backendType,
      captureTelemetry: captureTelemetry,
      // The emitter never carries a snapshot — adapt the unified sink down to
      // its snapshot-less shape.
      captureError: { error, category, stage, extra in
        captureErrorSink(error, category, stage, extra, nil)
      }
    )

    let telemetryRelay = TelemetryRelay()

    // 6. Finalization wiring (closures over store + paste).
    let textProcessingRunner = TextProcessingRunner()
    let wiring = KernelFinalizationWiring(
      outcome: outcome,
      context: context,
      adapter: adapter,
      steps: limbSteps,
      textProcessingRunner: textProcessingRunner,
      save: { transcript, disposition in
        // #1167 Live-UAT seam: force a storage failure so the best-effort save
        // path is exercised end-to-end (paste still lands, pill shows). DEBUG
        // only — never compiled into release.
        #if DEBUG
          if let fault = KernelDictationDriverFactory.injectedSaveFault() { throw fault }
        #endif
        // #2087: the ONE place that decides which namespace a finished take
        // lands in. Exhaustive on purpose — a new disposition must come here
        // and choose, rather than defaulting into permanent History, which is
        // the failure this feature cannot have.
        let pending: Bool
        switch disposition {
        case .ordinary: pending = false
        case .escapeRecovery, .abandonedEscapeRecovery: pending = true
        }
        // #4930 phase 2: both backends write through the app's History command (admitted in
        // order with Delete All, on History's storage worker) instead of a main-thread save.
        switch await historyCommit(transcript, pending) {
        case .saved(let publication), .savedPending(let publication): return publication
        case .failed(let error): throw error
        }
      },
      // #2170 — the ONE place the real board is handed to the paste cascade.
      // Required rather than defaulted so a test can never inherit it by
      // omission; this is the production wiring, so here it is passed
      // explicitly. Same shape as the required seam two hundred lines above.
      deliverPaste: { request in
        // #2652. SNAPSHOT the take id BEFORE the await. `KernelTelemetryState.takeID` is mutable
        // and reset per accepted session, so reading it after the observation's settle window
        // could attribute this delivery's copies to the NEXT dictation.
        let takeIDAtDelivery = telemetryState.takeID
        let result = await PasteCascadeExecutor(
          pasteboard: .general, policy: Self.pasteDeliveryPolicy, revealPatience: revealPatience,
          onRetained: onRetained,
          chordModifierClear: { [context] token in
            await context.chordModifierClear?.gate?.awaitReceipt(for: token, mayRetry: true)
          }
        ).deliver(request)
        // Scheduled AFTER delivery has returned and its latency is finalised, so the
        // observation's own work cannot land inside a delivery metric. It reports and returns
        // nothing: there is no caller decision to make on a measurement.
        if let takeIDAtDelivery {
          PasteCopiesObserver.schedule(
            evidence: result.copiesEvidence,
            targetBundleID: request.targetApp?.bundleIdentifier,
            gate: .shared
          ) { observation in
            // The measurement is finished before this hop, so nothing accessibility-related runs
            // on the main actor. Only the reporting does, because `TelemetryService` is
            // main-actor isolated.
            Task { @MainActor in
              TelemetryService.shared.pasteCopiesObserved(
                takeID: takeIDAtDelivery,
                copiesEstimate: observation.estimate.rawValue,
                status: observation.status.rawValue,
                detectorVersion: observation.detectorVersion,
                settleMs: PasteCopiesObserver.settleMilliseconds,
                tier: result.pasteTierLabel,
                targetApp: request.targetApp?.bundleIdentifier,
                tier1ReachedSetter: result.copiesSetterReached)
            }
          }
        }
        return result
      },
      pasteCompletionRegistry: pasteCompletionRegistry,
      currentTime: currentTime,
      // #950 — share the SAME telemetry state the kernel stamps so the metrics
      // builder reads the tail-trim diagnostic for `dictation.completed`.
      telemetryState: telemetryState,
      snippetStartup: snippetStartup,
      // #2146 — the ONE place the real clipboard is written from the delivery
      // path. Required rather than defaulted so a test can never inherit it by
      // omission; this is the production wiring, so here it is passed explicitly.
      copyToClipboard: { text, kind in
        let board = NSPasteboard.general
        let previous = board.changeCount
        let receipt = PasteService.copyToClipboard(text, to: board, kind: kind)
        return receipt.ownsBoard(on: board, previousCount: previous)
      }
    )

    // 7. Kernel.
    // #5393: an Escape-recovered take polishes at standard speed. The kernel sets that
    // disposition at the cancel, before it runs the text steps, so it is read here, at the
    // moment the steps start. `applyLLMConfigToPolishStep` sets the take's own value again at
    // the next start.
    let kernelRef = KernelRef()
    let processText:
      @MainActor (_ raw: String, _ onPolishStarted: @escaping @MainActor () -> Void)
        async throws -> String = { [limbSteps] raw, onPolishStarted in
          let disposition = kernelRef.kernel?.finalizationDisposition
          Self.polishAtStandardSpeedIfEscapeRecovery(limbSteps.llmPolish, disposition: disposition)
          context.holdsText = disposition?.isEscapeRecovery == true
          return try await wiring.processText(raw, onPolishStarted)
        }
    let kernel = RecordingSessionKernel(
      adapter: adapter,
      audioCapture: audioCapture,
      vad: vad,
      currentTick: wiring.currentTick,
      sleepTicks: wiring.sleepTicks,
      processText: processText,
      store: wiring.store,
      deliver: wiring.deliver,
      // #2087: storage injection, alongside the other three. Reached only from
      // the kernel's cancel branch, which the frozen setting gates.
      prepareEscapeRecovery: escapeRecovery,
      // #2087: the funnel's first event, routed the same way every other
      // kernel-side telemetry closure is.
      // #2087 Q4: injected from the composition root, exactly as the marker
      // writer is — the factory owns no UI.
      escapeRecoveryStartedTelemetry: { backend, provider, durationMs, takeID, model in
        TelemetryService.shared.escapeRecoveryStarted(
          asrBackend: backend, polishProvider: provider,
          recordingDurationMs: durationMs, takeID: takeID, model: model)
      },
      // #1946 chunk 2: the retry-deadline observation, routed the same way.
      asrRetryDeadlineStartedTelemetry: { takeID, backend, budgetMs, model in
        TelemetryService.shared.asrRetryDeadlineStarted(
          takeID: takeID, asrBackend: backend, budgetMs: budgetMs, model: model)
      },
      asrRetryDeadlineResolvedTelemetry: {
        takeID, backend, budgetMs, resolution, disposition, operationReturnMs, callerResumeMs,
        acceptedAfterCutoff, model in
        TelemetryService.shared.asrRetryDeadlineResolved(
          takeID: takeID, asrBackend: backend, budgetMs: budgetMs, resolution: resolution,
          disposition: disposition, operationReturnMs: operationReturnMs,
          callerResumeMs: callerResumeMs, acceptedAfterCutoff: acceptedAfterCutoff,
          model: model)
      },
      engineMutationScope: engineMutationScope,
      transcriptionCheckpoint: transcriptionCheckpoint,
      // Production wedge-stall window — `RecordingSessionKernel` defaults
      // to 2 ticks (test-only value); with the wiring's 100ms tick clock
      // that would cancel cold model loads after ~200ms instead of the
      // documented 10-tick / 1000ms production window. Pass the production
      // constant explicitly so cold loads don't get false-positive wedged.
      wedgeStallTicks: KernelFinalizationWiring.wedgeStallTicks,
      // #3834: passed explicitly (it is also the default) so the production
      // advisory bar is visible at the composition root.
      deadAirAdvisoryMinimumTicks: KernelFinalizationWiring.deadAirAdvisoryMinimumTicks,
      zombieZeroPeakTelemetry: { ctx in
        emitter.zombieZeroPeak(ctx: ctx)
      },
      // Heartpath 5b (#1520): the SAME shared capture-telemetry state the
      // lifecycle sink holds — the kernel arms the dead-mic recovery watch on a
      // real retire, the sink resolves it on a later success. Both dead-mic
      // closures route to the same emitter method the sink uses.
      captureTelemetry: captureTelemetry,
      deadMicRetireAttemptTelemetry: { ctx in
        emitter.deadMicRetireAttempted(ctx: ctx)
      },
      deadMicRecoveryTelemetry: { outcome in
        emitter.deadMicRecovered(outcome: outcome)
      },
      // #1317 §3.6 N4: the kernel's STOP-time classification (the only one
      // since #4841) does not traverse the WedgeRecoveryRouter funnel, so it
      // submits its own event through this closure to the emitter authority.
      stopTimeZeroSignalTelemetry: { ctx in
        emitter.stallFired(ctx: ctx, isActivelyCapturing: false)
      },
      // #1578: the ONLY route a zero-signal refusal has to the emitter (since
      // #4841, a STOP-time refusal for an ineligible whole-zero take). Without
      // THIS line everything upstream still works and production emits nothing,
      // with every other test green, because every other test drives the sink
      // directly.
      //
      // One call per context, in order.
      zeroSignalRefusalSink: { contexts in
        for context in contexts {
          emitter.zeroSignalRefused(context)
        }
      },
      recordingStoppedTelemetry: { sampleCount in
        telemetryRelay.emitRecordingStopped(sampleCount: sampleCount)
      },
      finalSilenceTelemetry: { takeID, startMs, lengthMs in
        TelemetryService.shared.recordFinalSilence(
          takeID: takeID, startMs: startMs, lengthMs: lengthMs)
      },
      reloadedTakeTelemetry: { takeID in
        TelemetryService.shared.recordReloadedDuringCapture(takeID: takeID)
      },
      // #1846 cloud review: routed through the relay for the same reason as the
      // line above — the kernel is constructed BEFORE the lifecycle sink.
      sessionAcceptedTelemetry: { takeID, model in
        telemetryRelay.establishTakeID(takeID, model: model)
      },
      // #1884: same relay, same reason — the kernel is constructed before the
      // lifecycle sink, so the terminal callback cannot reference it directly.
      sessionTerminalTelemetry: { snapshot in
        telemetryRelay.deliverSessionTerminal(snapshot)
      },
      markPipelineTimingStart: {
        outcome.pipelineStartedAtSeconds = CFAbsoluteTimeGetCurrent()
      },
      markASRTimingStart: { streaming in
        outcome.asrStartedAtSeconds = CFAbsoluteTimeGetCurrent()
        outcome.streamingMode = streaming
      },
      markASRTimingEnd: {
        outcome.asrEndedAtSeconds = CFAbsoluteTimeGetCurrent()
      },
      telemetryState: telemetryState,
      recordingPreference: recordingPreference,
      recordingSink: recordingSink,
      // #3147: this take\'s ordinary permanent save, bound to the row id the kernel minted.
      permanentSaveReceipt: { [outcome] rowID in outcome.permanentSaveRowID == rowID },
      checkMicrophonePermissionDenied: checkMicrophonePermissionDenied,
      batchDecodeFaultController: batchDecodeFaultController,
      // #3195 PR B: key-up Apple session preparation on the SAME retained step the
      // driver polishes with. Weak: the kernel must not keep the step alive.
      prepareAFMSessionAtStop: { [weak llmPolish] takeID, language in
        llmPolish?.beginAFMPrewarm(takeID: takeID, expectedDetectedLanguage: language)
      },
      clearAFMSession: { [weak llmPolish] takeID in
        llmPolish?.clearAFMPrewarm(for: takeID)
      }
    )
    telemetryRelay.kernel = kernel
    kernelRef.kernel = kernel

    // 8. Lifecycle sink (r6) — emits the PR-1 §B.7.2 kernel-owned events
    //     when the observer's lifecycle-event callback fires. Reads
    //     `context.config`, `audioCapture.currentAudioRoute`, and
    //     `captureTelemetry`. Internal type; never appears in inputs.
    let lifecycleSink = KernelLifecycleTelemetrySink(
      backend: adapter.engineIdentity.backendType,
      audioCapture: audioCapture,
      context: context,
      outcome: outcome,
      captureTelemetry: captureTelemetry,
      telemetryState: telemetryState,
      modelLoadWedgeTelemetry: { telemetryRelay.modelLoadWedgeTelemetry() },
      // #1846: the ONLY production wiring of the per-dictation take key, so this
      // line is what makes the feature exist at all —
      // `KernelLifecycleTelemetrySinkTests.productionFactoryWiresTheTakeKey` fails
      // if it is removed.
      //
      // The sink defaults this seam to inert, unlike its sibling scope seams. That
      // keeps DIRECT sink constructions in unit tests off the real Sentry scope,
      // which the new terminal postamble would otherwise drag them onto. It does
      // NOT mean no test reaches the real scope: a test that builds a driver
      // through this factory gets the full production wiring by design, and
      // already did for `breadcrumb`, `updateRecordingState`, `updateAudioRoute`,
      // `dictationInvoked` and `modelLoadWedged`, all of which default to the real
      // SDK here. The take key is the sixth, not a new exposure.
      updateTakeID: { takeID in
        SentryBreadcrumb.updateTakeID(takeID)
      },
      // Route both lifecycle captureError variants through the same injected
      // sink so a test observing one sink sees every error this sink can emit
      // (Codex review #875). Production stays byte-identical: the default sink
      // forwards (error, …, snapshot) to `SentryBreadcrumb.captureError`.
      captureError: { error, category, stage, extra in
        captureErrorSink(error, category, stage, extra, nil)
      },
      captureErrorWithSnapshot: { error, category, stage, extra, snapshot in
        captureErrorSink(error, category, stage, extra, snapshot)
      },
      // Div 6 of seam audit (TP:273-291): route `.noAudioCaptured` through
      // the emitter so the rich payload (sourceType, isActivelyCapturing,
      // device IDs) AND the stall/XPC-failure dedup contract reach Sentry —
      // both were lost when the sink shipped the basic-error fallback.
      noAudioCapturedRich: { [emitter] ctx in emitter.noAudioCaptured(ctx: ctx) },
      // Heartpath 5b (#1520): later-success recovery resolution → same emitter
      // method the kernel's later-retire resolution uses.
      deadMicRecovered: { [emitter] outcome in emitter.deadMicRecovered(outcome: outcome) }
    )
    telemetryRelay.recordingStopped = { [lifecycleSink] sampleCount in
      lifecycleSink.emitRecordingStopped(sampleCount: sampleCount)
    }
    // #1846: the sink stays the SINGLE writer of `dictation.take_id`; this only
    // gives the kernel a synchronous way to reach it at session acceptance.
    // #1884: acceptance now activates BOTH effects through one sink method — the
    // Sentry take tag (unchanged single writer) and the `dictation.started`
    // denominator. One identity, no second callback.
    telemetryRelay.sessionAccepted = { [lifecycleSink] takeID, model in
      lifecycleSink.acceptSession(takeID: takeID, model: model)
      // #3106 PR B: after the sink, so the take AppKit learns is the one telemetry now names.
      onTakeAccepted(takeID)
    }
    telemetryRelay.sessionTerminal = { [lifecycleSink] snapshot in
      lifecycleSink.emitTerminal(snapshot)
    }

    // 9. Observer (constructed AFTER kernel — needs the kernel ref). The
    //    lifecycle callback closes over the internal sink so the observer's
    //    emit-side stays decoupled from Sentry / PostHog wiring.
    let observer = KernelHeartPathTelemetryObserver(
      kernel: kernel,
      audioCapture: audioCapture,
      emitter: emitter,
      emitLifecycleEvent: { [lifecycleSink] event in lifecycleSink.emit(event) }
    )

    // 10. Driver.
    let driver = KernelDictationDriver(
      kernel: kernel,
      observer: observer,
      outcome: outcome,
      context: context,
      steps: limbSteps,
      adapter: adapter,
      engineMutationScope: engineMutationScope
    )
    driver.start()  // arms driver-side state observation (PR-4a)

    // #2648: re-point the relay's terminal hook now that the driver exists, so
    // ONE kernel signal reaches both consumers. Assigned here rather than at
    // `:789` for the same construction-order reason that line documents — the
    // driver does not exist yet up there.
    //
    // Telemetry stays FIRST and the second call cannot displace it: both are
    // synchronous, and the snapshot is complete at this point by the kernel's
    // own contract.
    telemetryRelay.sessionTerminal = { [lifecycleSink, weak driver] snapshot in
      lifecycleSink.emitTerminal(snapshot)
      // #2787: the recovery ending BEFORE the engine claim is handed back, in
      // the same synchronous turn, so a `.stoppedWaitingForDecode` retention is
      // registered before `AbandonedDecodeHold` can exist to settle it.
      driver?.fireSessionEndedWithoutSaveIfNeeded()
      driver?.onSessionTerminalAccepted?(snapshot.takeID)
    }

    // Observer's `observeKernelState()` is the PR-4b.1 split of the old
    // `observer.start()` — the factory drives it after construction since
    // the App-side `start()` shim no longer exists.
    observer.observeKernelState()

    return driver
  }

  #if DEBUG
    /// #1167 Live-UAT seam. When the app is launched with `EW_FAULT_INJECTION=1`
    /// (the existing fault master switch) AND `EW_FAULT_SAVE` names a storage
    /// error class, return the matching `NSError` so the production `save`
    /// closure throws it — exercising the best-effort save path end-to-end
    /// (delivery still runs, the history-save-failed pill shows, and the spool
    /// is destroyed, #1740). Returns `nil` (no fault) otherwise. DEBUG-only.
    static func injectedSaveFault() -> Error? {
      let env = ProcessInfo.processInfo.environment
      guard env["EW_FAULT_INJECTION"] == "1", let kind = env["EW_FAULT_SAVE"] else {
        return nil
      }
      // Mirror the POSIX errno shape the real `TranscriptStore.save` open-guard
      // throws, so Live UAT exercises the actual classification path.
      switch kind {
      case "out_of_space":
        return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
      case "no_permission":
        return NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
      case "read_only":
        return NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))
      default:
        return nil
      }
    }
  #endif
}
