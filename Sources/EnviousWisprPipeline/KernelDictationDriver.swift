import AppKit
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation

// MARK: - KernelDictationDriver (epic #827, PR-4 §3.1)
//
// Adapts `RecordingSessionKernel` to the recording-driver surface the App
// layer consumes. The App calls the active engine through this concrete driver
// and reads `state` / `overlayIntent` / `currentTranscript` / `lastPolishError`
// / the four limb-step accessors / `onStateChange` / DEBUG `forceCancelNow()`
// off it. The kernel exposes none of that — it has synchronous triggers and
// its own `RecordingSessionState` vocabulary.
//
// The driver translates: `PipelineEvent` -> kernel triggers, `RecordingSessionState`
// -> `PipelineState` / `OverlayIntent`. It carries real behavior (event
// translation, state mapping, the limb-step home, the external-error surface)
// and is NOT a forwarding shim — the old Parakeet pipeline path is gone. PR-9
// of #827 deleted the `DictationPipeline` protocol; this is the single concrete
// driver and the App holds it directly (`KernelOwnershipFreezeTests`).
//
// PR-4a ships this production-unwired: no App-layer caller constructs it.
// PR-4b re-points the 13 App files at this type.

/// Why a warm-up was requested (#879). Tags telemetry so the warm-up duration
/// and outcome can be attributed to the launch primer, onboarding, an engine
/// swap, or a raced cold press. Carries no behavior — `ensureEngineWarm` drives
/// the same single-flighted load regardless of reason.
public enum EngineWarmupReason: Sendable {
  case launch
  case onboarding
  case engineSwap
  case coldPress
  /// #3546 row T: Settings' Try again after the Parakeet upgrade policy
  /// stopped loading.
  case explicitRetry
  /// #4837: the load that follows an admitted Parakeet download (Settings' Set up model and
  /// Resume, the dev door), while the app keeps running.
  case afterDownload

  var telemetryToken: String {
    switch self {
    case .launch: return "launch"
    case .onboarding: return "onboarding"
    case .engineSwap: return "engine_swap"
    case .coldPress: return "cold_press"
    case .explicitRetry: return "explicit_retry"
    case .afterDownload: return "after_download"
    }
  }
}

/// The outcome of an `ensureEngineWarm` call. The helper never throws into its
/// callers (a warm-up failure must not crash the heart-path press), so it
/// reports the result as a value. Most callers discard it (they re-read live
/// readiness); onboarding consumes `.failed` to drive its "download failed →
/// Retry" UX, which needs the underlying error. Does not declare `Sendable`
/// conformance; produced and consumed on the `@MainActor`.
///
/// #1388: `.cancelled` is a user-chosen terminal, NOT a failure. A user's
/// Cancel during the onboarding install (or a task cancellation of the
/// surrounding warm-up) must never surface the error UI, emit
/// `coldstart.warmup_failed`, or block the onboarding step. Classification
/// order is contractual: a wedge-guard fire (`didFire`) wins as
/// `WedgeError`/`.failed` FIRST — a guard teardown resumes the load via the
/// same cancellation error a user Cancel does, but a detector verdict is a
/// failure, a user cancel is a choice.
public enum EngineWarmupOutcome {
  case ready
  case failed(any Error)
  case cancelled
}

/// Resume-once latch for `KernelDictationDriver.awaitKernelTerminal`. A
/// reference type so the closure passed to `withObservationTracking`'s
/// `onChange` and the recursive re-arm method share the same instance.
/// `@MainActor`-isolated — single writer (the main-actor Task that handles
/// each state-change tick). `Sendable` because `@MainActor` isolation acts
/// as the synchronization boundary.
@MainActor
private final class TerminalResumeLatch: Sendable {
  var resumed = false
}

/// The text-processing limb steps the App configures and the kernel's
/// `processText` closure runs. Created once, shared by the driver (which
/// exposes the accessors) and `KernelFinalizationWiring` (whose `processText`
/// consumes them). `inverseTextNormalization` runs before `llmPolish` as the
/// always-on raw-fallback floor (#145); `emojiRestore` runs AFTER `llmPolish` as
/// the final step, re-inserting emoji the on-device polish stripped (#761).
@MainActor
struct LimbSteps {
  /// #628. Listed first because it runs first: a snippet trigger is matched literally, so it
  /// must read the raw ASR surface before the fuzzy corrector can alter one of its words.
  /// Its partner is NOT in this struct — `SnippetFinalizer` is not a step, and its own header
  /// says why.
  let snippetExpansion: SnippetExpansionStep
  let wordCorrection: WordCorrectionStep
  let learnedWordCheck: LearnedWordCheckStep
  let fillerRemoval: FillerRemovalStep
  let emojiFormatter: EmojiFormatterStep
  let inverseTextNormalization: InverseTextNormalizationStep
  /// #5716: a learned name's letter marks, after ITN has written the addresses.
  let learnedAccents = LearnedAccentStep()
  /// #3124: American to British spelling on the deterministic text (the no-polish floor).
  let englishSpelling: EnglishSpellingStep
  let llmPolish: LLMPolishStep
  /// #3124: the same conversion on the polish output, so polish cannot revert it.
  let englishSpellingAfterPolish: EnglishSpellingStep
  let emojiRestore: EmojiRestoreStep
  /// #3737 Casual mode: leaves off the final full stop. Last, so no later step re-adds one.
  let casualEnding: CasualEndingStep

  /// The post-ASR chain, in order, and the ONLY place that order is written (#628).
  ///
  /// Before this existed, the live path and the recovery path each spelled the array out for
  /// themselves. Two lists that must agree and nothing making them agree is a defect waiting on
  /// whoever adds the next step and updates one of them — which is exactly what adding the
  /// snippet step surfaced. One property means a new limb is added once, and the paths cannot
  /// drift.
  ///
  /// `snippetExpansion` is first because a snippet trigger is matched literally and must read
  /// the raw ASR surface before the fuzzy corrector can alter one of its words. The learned-word
  /// check follows deterministic word correction so it sees the corrected text. `llmPolish` sits
  /// after `inverseTextNormalization` so ITN doubles as the raw-fallback floor (#145), and
  /// `emojiRestore` sits after polish because it repairs what polish dropped (#761).
  /// `learnedAccents` follows ITN so that a name inside a finished address stays plain (#5716).
  /// `englishSpelling` follows ITN so the floor is British (#3124);
  /// `englishSpellingAfterPolish` follows polish so a model cannot revert it, and precedes
  /// `emojiRestore` so the restorer aligns two British texts. `casualEnding` (#3737) is last so
  /// no later step can put back the final full stop it removed.
  ///
  /// The chain is NOT the last thing that touches the text: `SnippetFinalizer` runs after the
  /// runner in both paths, and `CursorInsertionRepair` runs after that on the live path.
  @MainActor
  var orderedChain: [any TextProcessingStep] {
    [
      snippetExpansion, wordCorrection, learnedWordCheck, fillerRemoval, emojiFormatter,
      inverseTextNormalization, learnedAccents, englishSpelling, llmPolish,
      englishSpellingAfterPolish, emojiRestore, casualEnding,
    ]
  }

  /// #2648 — the chain a FILE IMPORT runs: `orderedChain` minus snippet
  /// expansion.
  ///
  /// **Snippet expansion is excluded because an imported recording is not the
  /// user typing.** A literal trigger word spoken by somebody in a meeting would
  /// be replaced with the user's saved text, silently putting words into a
  /// transcript of someone else's speech.
  ///
  /// **Derived from `orderedChain`, never spelled out again.** Writing the list
  /// a second time is precisely the defect the property above exists to prevent,
  /// and the one that adding the snippet step surfaced: a new limb would reach
  /// dictation and recovery and quietly skip every imported file.
  @MainActor
  var orderedChainForFileImport: [any TextProcessingStep] {
    orderedChain.filter { !($0 is SnippetExpansionStep) }
  }

  /// #4930 phase 6: the chain a LIVE take runs. `orderedChain` itself, or `orderedChain` minus
  /// snippet expansion when the snippet store's startup was not published within the take's
  /// readiness wait. Derived from `orderedChain`, never spelled out again.
  @MainActor
  func orderedChainForLiveTake(expandingSnippets: Bool) -> [any TextProcessingStep] {
    expandingSnippets ? orderedChain : orderedChain.filter { !($0 is SnippetExpansionStep) }
  }

  /// The configured polish INSTANCE is the boundary, not a second list of step names. Retaining
  /// the same instances keeps each part's step-owned outcomes attached when execution resumes.
  @MainActor
  var fileImportStages: (
    beforePolish: [any TextProcessingStep], polish: LLMPolishStep,
    afterPolish: [any TextProcessingStep]
  ) {
    let chain = orderedChainForFileImport
    let before = Array(chain.prefix { ($0 as? LLMPolishStep) !== llmPolish })
    return (before, llmPolish, Array(chain.dropFirst(before.count + 1)))
  }
}

/// Issue #1339: sessionless model-load wedge guard for `ensureEngineWarm`.
///
/// The record-press path runs the kernel's session-scoped wedge detection
/// inside `RecordingSessionKernel.warmUp(sid)`. The sessionless warm-up
/// entries (onboarding / launch / engineSwap / coldPress prewarm) previously
/// had NO consumer at all — a first-run listing stall hung "Preparing
/// download..." forever with no Retry and no telemetry (the r/macapps P0).
///
/// One guard is armed per sessionless warm-up attempt (single-flighted by the
/// driver's `sessionlessWedgeGuard` slot). It feeds a `LoadProgressWatcher`
/// from an 8Hz poll of the shared progress file — the same signal source the
/// host proxy polls. Reading the file here (instead of consuming
/// `adapter.loadProgress`) avoids contending for that single-consumer
/// AsyncStream, which a mid-attempt record-press session may claim for the
/// kernel's own detector.
///
/// On a wedge it emits the existing `.modelLoadWedged` captured event +
/// PostHog `wedge_detected` (same payload fields as the session path), then
/// drives the existing heavy recovery (`adapter.recoverFromWedge()` →
/// `cancelInFlightLoad` → XPC invalidation). #1388 step 1 made that teardown
/// actually complete the parked load: `cancelInFlightLoad` resumes the
/// pending continuation with `ASRLoadCancelledError` (before #1388 nothing
/// resumed it — the await hung, the guard slot leaked, and 119 of 126
/// production fires reached no terminal outcome). `ensureEngineWarm`'s
/// classification then maps `didFire` to `WedgeError` — a detector verdict
/// stays a failure; only a user-initiated cancel maps to `.cancelled`.
///
/// #1388 also removed gate (B) — the post-signal silence gate — from this
/// guard's watcher: the CoreML install phase has ~20x-heterogeneous work
/// units, so the self-calibrated ratio was trained on the wrong distribution
/// and the 15s floor was the sole trigger on all 126 production fires, every
/// one a false positive on a healthy compile. Gate (A) survives: no signal
/// whatsoever inside `listingStallDeadlineSeconds` is a real, unambiguous
/// dead-service condition.
///
/// Stale-file trap (mirrors the host proxy's 2026-05-07 Codex finding): the
/// guard arms BEFORE `loadModel()` clears the progress file, so early reads
/// may see a PREVIOUS load's file. The mtime observed at arm time is a
/// baseline, not a signal — the watcher sees `nil` until the mtime changes.
@MainActor
package final class SessionlessLoadWedgeGuard {
  private let watcher: LoadProgressWatcher
  private let adapter: any ASREngineAdapter
  private let reasonToken: String
  private var pollTask: Task<Void, Never>?
  private var fireTask: Task<Void, Never>?
  private let staleBaselineMtime: Date?
  private(set) var didFire = false

  init(adapter: any ASREngineAdapter, reasonToken: String) {
    self.adapter = adapter
    self.reasonToken = reasonToken
    self.staleBaselineMtime = ProgressFile.shared.modificationTime()
    self.watcher = LoadProgressWatcher(
      listingPhase: ModelLoadStallPolicy.listingPhase,
      listingStallDeadlineSeconds: ModelLoadStallPolicy.listingStallDeadlineSeconds,
      // #1388: gate (B) OFF for the model-load application — its work-progress
      // stream has ~20x-heterogeneous units (CoreML compile), so the
      // post-signal silence gate false-fired on every healthy cold install.
      // Gate (A) — the listing deadline above — is this guard's only detector.
      postSignalSilenceGateEnabled: false,
      // Observation only: install duration + longest internal silence for the
      // warm-up success telemetry (the distribution gate (B) used to truncate).
      installPhase: ModelLoadStallPolicy.installPhase,
      // #1405 parking, RETAINED through #1388 (Codex r2 P1) and widened to
      // ALL delivery-owned phases (Codex r4 P2): delivery ticks — download,
      // cache validation, SHA verify — must not count as load signals, or
      // gate (A)'s pre-first-signal deadline is satisfied by delivery work
      // and a service that hangs before its first LOAD signal becomes
      // undetectable. The transition reset restarts the deadline at the
      // delivery→load boundary. The listing phase stays JUDGED (its
      // single-signal deadline is gate (A)'s listing variant). (First cut
      // deleted parking as "gate-B-only plumbing" — wrong: it protects
      // gate (A) too.)
      downloadOwnedPhases: ModelLoadStallPolicy.deliveryParkedPhases
    )
  }

  /// #1388: install-phase observation for the warm-up success telemetry.
  /// Read by `ensureEngineWarm` at completion (before disarm).
  var installObservation: InstallPhaseObservation? { watcher.installObservation }

  func arm() {
    watcher.start()
    Task { @MainActor [reasonToken] in
      await AppLogger.shared.log(
        "[WedgeGuard] armed reason=\(reasonToken)", level: .debug, category: "ASR")
    }
    pollTask = Task { @MainActor [weak self] in
      while let self, !Task.isCancelled {
        let raw = ProgressFile.shared.modificationTime()
        let mtime = (raw == self.staleBaselineMtime) ? nil : raw
        let phase = ProgressFile.shared.read()?.phase ?? ""
        self.watcher.observeTick(observedMtime: mtime, observedPhase: phase)
        try? await Task.sleep(nanoseconds: 125_000_000)
      }
    }
    fireTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.watcher.wedged()
      guard self.watcher.hasFired, !Task.isCancelled else { return }
      // Same-tick completion race: a load that just finished is healthy —
      // never tear down a ready engine (mirrors the kernel loop's check).
      guard self.adapter.readiness != .ready else { return }
      let snap = self.watcher.snapshot
      let backend = self.adapter.engineIdentity.rawValue
      // Live-UAT + field-diagnosis evidence line (verdicts read app.log).
      await AppLogger.shared.log(
        "[WedgeGuard] sessionless wedge fired reason=\(self.reasonToken) backend=\(backend) "
          + "phase=\(snap.lastObservedPhase) silence_ms=\(snap.silenceMs) "
          + "signals=\(snap.signalCountTotal) total_ms=\(snap.totalAttemptDurationMs)",
        level: .info, category: "ASR")
      // Deadline-edge race (cloud review, PR #1345): the log await above is a
      // suspension point — the load can complete and `disarm()` cancel this
      // task while it is parked. Cancellation does not stop a running task,
      // so re-check both signals here. Everything from this guard to
      // `recoverFromWedge()` is synchronous on MainActor, so a ready engine
      // can no longer be torn down and no wedge telemetry is emitted for a
      // load that actually finished.
      guard !Task.isCancelled, self.adapter.readiness != .ready else {
        await AppLogger.shared.log(
          "[WedgeGuard] fire aborted — load completed during fire reason=\(self.reasonToken)",
          level: .info, category: "ASR")
        return
      }
      self.didFire = true
      SentryBreadcrumb.captureError(
        ModelLoadWatchdog.WedgeError(),
        category: .modelLoadWedged,
        stage: "asr",
        extra: [
          "backend": backend,
          "silence_ms": snap.silenceMs,
          "observed_max_gap_ms": snap.maxGapMs,
          "observed_phase": snap.lastObservedPhase,
          "signal_count_total": snap.signalCountTotal,
          "first_signal_latency_ms": snap.firstSignalLatencyMs ?? -1,
          "total_attempt_duration_ms": snap.totalAttemptDurationMs,
          "warmup_reason": reasonToken,
          "sessionless": true,
        ])
      TelemetryService.shared.modelLoadWedged(
        backend: backend,
        stage: "sessionless_warmup",
        silenceMs: snap.silenceMs,
        observedMaxGapMs: snap.maxGapMs,
        observedPhase: snap.lastObservedPhase,
        signalCountTotal: snap.signalCountTotal,
        firstSignalLatencyMs: snap.firstSignalLatencyMs,
        totalAttemptDurationMs: snap.totalAttemptDurationMs)
      await self.adapter.recoverFromWedge()
    }
  }

  func disarm() {
    watcher.stop()
    pollTask?.cancel()
    pollTask = nil
    fireTask?.cancel()
    fireTask = nil
  }
}

/// #5414: the engines whose driver can free their model on Remove and park it for an engine
/// switch (Whisper, Cohere). The driver reaches them through this capability, never by adapter
/// type; Parakeet's unload belongs to `ASRManager` and does not adopt it.
@MainActor
protocol ASREngineParking: AnyObject {
  /// Remove: cancels session and load work, then awaits a full unload. Loading stays open.
  func unloadModel() async
  /// Engine switch away: refuses later loads until `unparkEngine()`, frees the model and
  /// returns the backend's receipt.
  func parkEngine() async -> UnloadReceipt
  /// The engine is active again; the next warm may load.
  func unparkEngine() async
}

/// Wraps `RecordingSessionKernel` as the App layer's recording driver.
@MainActor
@Observable
public final class KernelDictationDriver: HeartPathTelemetryTarget {

  private let kernel: RecordingSessionKernel
  private let observer: KernelHeartPathTelemetryObserver
  private let outcome: KernelFinalizationOutcome
  private let steps: LimbSteps

  /// PR-5 Rung 5 (#827): the adapter the kernel drives. Held by the driver so
  /// `ensureEngineWarm(reason:)` can read its live readiness and drive
  /// `adapter.warmUp()`. Package-scoped — the only reader outside this file is
  /// internal-test code in the same module.
  package let adapter: any ASREngineAdapter

  /// 2c: the explicit user-Remove unload, reached through the driver so the
  /// adapter TYPE stays module-internal. No-op for engines without one
  /// (Parakeet's removal story is not this PR's).
  package func unloadEngine() async {
    await (adapter as? any ASREngineParking)?.unloadModel()
  }

  /// #3849: engine switch away from this engine. An engine that parks (Whisper, Cohere) frees
  /// its model and returns the receipt; nil for engines without it (Parakeet's switch unload is
  /// `ASRManager`'s).
  package func parkEngine() async -> UnloadReceipt? {
    await (adapter as? any ASREngineParking)?.parkEngine()
  }

  /// #3849: this engine is active again and may load. No-op for engines without a park.
  package func unparkEngine() async {
    await (adapter as? any ASREngineParking)?.unparkEngine()
  }

  /// The per-session context the wiring's closures read (PR-4 §3.3 — "captured
  /// by the driver and threaded into the wiring"). PR-4a holds it; PR-4b's
  /// `handle(.toggleRecording)` is the writer — it records the frozen config
  /// and the frontmost app / focused element at recording start.
  private let context: KernelSessionContext

  /// External-error surface (PR-4 §3.7; #1558 typed). `kernel.cancel()` alone
  /// maps to a `.hidden` overlay, so the driver owns the terminal reason pushed
  /// in from outside (`setTerminalReason`). Carries a TYPED
  /// `TerminalNoticeReason`, never authored English — the AppKit presenter
  /// speaks the sentence. Cleared on the next start / reset.
  private var lastTerminalReason: TerminalNoticeReason?

  /// Fired by the kernel-state observer whenever the mapped `PipelineState`
  /// changes. The App's `DictationLifecycleCoordinator` is the consumer.
  @ObservationIgnored
  public var onStateChange: ((PipelineState) -> Void)?

  /// The last mapped state `onStateChange` fired for — so a re-armed
  /// observation that fires without a mapped-state change stays quiet.
  @ObservationIgnored
  private var lastFiredState: PipelineState

  /// #1063 PR2 — fires when the kernel reaches a NON-`.completed` terminal,
  /// carrying this session's `recoverySessionID` (captured from `context.config`
  /// BEFORE the terminal cleanup nulls it) and the terminal KIND (discard vs
  /// failure). The App's `DictationLifecycleCoordinator` routes it to
  /// `RecoveryCoordinator`, which under the #1755 discard doctrine requests
  /// best-effort deletion for every represented live ending. Distinct
  /// from `onStateChange` (which fires the externalError-pinnable public
  /// `PipelineState`): this keys off the RAW kernel terminal, so it never fires
  /// for `.completed` (a durable save already ran) and the error pin can't
  /// trigger it. `@MainActor` closure, off the collaborator cap; default no-op
  /// keeps the Pipeline recovery-unaware. The first param is the optional
  /// `recoverySessionID` (nil when recovery was off for the take).
  @ObservationIgnored
  public var onSessionEndedWithoutSave: (@MainActor (String?, RecordingRecoveryEnding) -> Void)?

  /// #2648 — fired exactly once per ACCEPTED terminal, carrying that take's id.
  ///
  /// **This is the raw kernel signal, NOT the published state.** Every other
  /// "the dictation ended" hook on this type is driven by `state`, which applies
  /// an external terminal reason on top of the kernel's own — so an error pinned
  /// during finalization publishes a terminal while the kernel is still
  /// finalizing and `RecordingSessionKernel.cancel()` is deliberately ignoring
  /// cancellation (`RecordingSessionKernel.swift:1309`). A consumer that must
  /// not act until the take is genuinely finished cannot use those.
  ///
  /// Wired by `KernelDictationDriverFactory` to the same `finishTerminal` defer
  /// that delivers the terminal telemetry snapshot: set-once, after the guards,
  /// unreachable from a stale or losing terminal. `@MainActor`, defaulted to
  /// nil, so nothing in this module knows who consumes it.
  @ObservationIgnored
  public var onSessionTerminalAccepted: (@MainActor (String) -> Void)?

  /// #1707 Phase 3 (§3.4 wake-up table) — fired whenever this driver's
  /// dictation ends (from BOTH `fireStateChangeIfNeeded()`'s transition out
  /// of an active phase and `fireSessionEndedWithoutSaveIfNeeded()`): may
  /// unblock a recovery pass that previously yielded because a live
  /// dictation was active. Bound by the composition root to
  /// `RecoveryCoordinator.requestRecoveryRecheck` — never referenced by name
  /// here (`EnviousWisprPipeline` cannot import the AppKit-level type).
  /// Firing from both sites is harmless: the underlying recheck coalesces.
  @ObservationIgnored
  public var onDictationEndedForRecovery: (@MainActor () -> Void)?

  /// #4537: fired once whenever an `ensureEngineWarm` call returns, whoever started it (launch
  /// preload, cold press, Setup's warm-up, explicit retry, the engine coordinator's own warm).
  /// The composition root binds it to the engine coordinator's status refresh: a warm-up the
  /// coordinator did not start otherwise settles without republishing its status snapshot.
  @ObservationIgnored
  public var onEngineWarmSettled: (@MainActor () -> Void)?

  /// #1707 Phase 3 (§3.2) / #1741 Chunk 9 — the shared `EngineMutationScope`
  /// constructed once by the composition root, injected exactly like
  /// `onStateChange` above. Guards this driver's own `ensureEngineWarm(_:)`
  /// claim (row 4/12/13/15/16/18's single shared choke point). The owned
  /// `RecordingSessionKernel` (row 21's `preWarm()` guard) and, when this
  /// driver's adapter is Whisper's or Cohere's (row 6's idle-unload
  /// guard), the adapter itself now each receive the SAME shared value
  /// directly at THEIR OWN construction, via the factories — no more
  /// post-construction forwarding through this property.
  @ObservationIgnored
  package let engineMutationScope: EngineMutationScope

  /// Fire-once latch for `onSessionEndedWithoutSave` (#1548 D1). Tracks the
  /// `currentSessionID` the ended-without-save check last fired for, so a
  /// re-armed observation can't double-fire for one concluded session while two
  /// consecutive sessions each fire (each has a distinct `SessionID`). Keyed by
  /// session identity, NOT state — a conclusion now lands on `.idle` with the
  /// ending on `recordingOutcome` (r1 Q1.1). `nil` until the first conclusion.
  @ObservationIgnored
  private var lastEndedWithoutSaveSessionID: SessionID?

  /// #2087 — the one-shot handoff for a concluded Escape Recovery.
  ///
  /// It exists because the route the pill has to travel is hostile to it.
  /// `clearContextConfigIfTerminalOrIdle()` nils `context.config`,
  /// `context.targetApp` and `context.targetElement` on its `.idle` arm, and it
  /// runs BEFORE `onStateChange` fires; anything reading them during the
  /// callback finds nothing. So the completion is frozen on this side of the
  /// clear and read synchronously on the other, and `onStateChange` keeps its
  /// signature.
  ///
  /// **Nothing writes it in production yet**, and the sentence above is the
  /// ordering whoever writes it must satisfy: capture before
  /// `clearContextConfigIfTerminalOrIdle()`, not after. `.saved` is written only
  /// once the pending row is durable. A `.saved` completion in
  /// particular cannot be built until a durable row exists to point at, so its
  /// producer lands with the storage path rather than with the cancel branch.
  ///
  /// Consumed with `take()`, never read: the callback can fire more than once
  /// per session, and a plain read would offer the user their text again on
  /// every later notification.
  @ObservationIgnored
  private let escapeRecoveryCompletion = EscapeRecoveryCompletionSlot()
  /// Dedupes the production capture, which the state observation re-runs on
  /// every transition. Separate from the CLEAR latch: they answer different
  /// questions and sharing one would make the first capture clear itself.
  private var escapeRecoveryCaptureSessionID: SessionID?

  /// The session the slot's contents belong to, so a completion nobody consumed
  /// cannot surface against a later, unrelated dictation. Tracked here rather
  /// than reusing `lastEndedWithoutSaveSessionID`: that one latches at a
  /// CONCLUSION, and this must clear at a session's START.
  ///
  /// Seeded from the kernel at construction rather than left `nil`, so the guard
  /// means exactly "the session changed" from the first observation onward. A
  /// `nil` seed would count construction itself as a change and spend the first
  /// clear on nothing.
  @ObservationIgnored
  private var escapeRecoveryCompletionSessionID: SessionID

  /// Fired by the finalizing-sub-status observer (`observeDisplayOnlyOverlay`)
  /// whenever the overlay's intent should refresh because of a `.transcribing`
  /// → `.polishing` flip that does NOT change the public `PipelineState` (both
  /// collapse to `.polishing`, so `onStateChange` never sees it). Display-only
  /// enrichment: carries NO lifecycle authority and MUST be wired only to the
  /// overlay show path — never to anything that mutates recording state,
  /// schedules warnings, or appends transcripts. Distinct from `onStateChange`,
  /// which carries the public `PipelineState` for lifecycle/menu/window
  /// consumers (#930).
  @ObservationIgnored
  public var onOverlayIntentChange: ((OverlayIntent) -> Void)?

  /// Fired at most once per recording when the recording approaches the
  /// max-duration cap (#1060), carrying remaining seconds and the take key this
  /// warning belongs to (#1846). Display-only, like `onOverlayIntentChange`:
  /// carries NO lifecycle authority; wire ONLY to the overlay banner path, never
  /// to anything that mutates recording state. The App layer owns the
  /// user-facing copy.
  @ObservationIgnored
  public var onApproachingMaxDuration: ((TimeInterval, String) -> Void)?

  /// #1339 — the single active sessionless load-wedge guard, or nil when no
  /// sessionless warm-up attempt is in flight. The driver-level single-flight
  /// slot: exactly one guard per underlying load attempt, asserted by the
  /// topology test. Package-visible for that test only.
  @ObservationIgnored
  package private(set) var sessionlessWedgeGuard: SessionlessLoadWedgeGuard?

  init(
    kernel: RecordingSessionKernel,
    observer: KernelHeartPathTelemetryObserver,
    outcome: KernelFinalizationOutcome,
    context: KernelSessionContext,
    steps: LimbSteps,
    adapter: any ASREngineAdapter,
    engineMutationScope: EngineMutationScope
  ) {
    self.kernel = kernel
    self.observer = observer
    self.outcome = outcome
    self.context = context
    self.steps = steps
    self.adapter = adapter
    self.engineMutationScope = engineMutationScope
    self.lastFiredState = Self.pipelineState(
      for: kernel.state, outcome: kernel.recordingOutcome, externalReason: nil)
    self.lastEndedWithoutSaveSessionID = nil
    self.escapeRecoveryCompletionSessionID = kernel.currentSessionID
  }

  /// Cold-boot warm-up coordinator (#879). The SINGLE shared entry every warm-up
  /// site routes through — launch (`WisprBootstrapper` for Parakeet,
  /// `SetupCoordinator` for Whisper), Setup, engine
  /// swap (`PipelineSettingsSync`), and the cold press (`RecordingStarter`) — so
  /// the readiness-check + single-flight + telemetry live in one place and can't
  /// drift. Reads the live `adapter.readiness` (the ONLY gate — no persisted
  /// OS-build stamp, which would be an unsafe cache key per #879 §3); if the
  /// engine is already ready it no-ops. Otherwise it drives the engine's normal
  /// model load via `adapter.warmUp()` — idempotent and single-flighted by the
  /// backend (`TranscribeCppWhisperBackend`'s load state / `ASRManager.inFlightLoadTask`), so a
  /// press landing during a launch/onboarding warm-up JOINS the in-flight load
  /// rather than starting a second compile. This drives the normal load only
  /// — no `prewarm` (it would load twice). #1275: the earlier "loaded already
  /// means first press instant, no dummy-transcribe" claim here (measured
  /// 2026-06-01) turned out to be path-dependent — a warm-cache relaunch
  /// showed a real first-decode penalty, contradicting that cold-load
  /// measurement. The Whisper backend now runs its own silent warm-up
  /// inference inside `loadFromPath` before flipping `isReady`, so "loaded"
  /// now genuinely means "first press instant" regardless of load path; see
  /// `whisperkit-research.md` for the full finding.
  ///
  /// Never throws into callers (a warm-up failure must not crash the heart-path
  /// press); it returns an `EngineWarmupOutcome` instead. Most callers discard
  /// it and re-read live readiness; onboarding consumes `.failed` to drive its
  /// "download failed → Retry" UX. For the `.launch` reason it also emits the
  /// existing `launch.model_preload_completed` metric (already_loaded /
  /// joined_in_flight / success / failed) so that dashboard keeps continuity
  /// after this became the launch warm-up entry (replacing `loadModelSilently`).
  @discardableResult
  /// Disarms this driver's engine's pending model-unload timer. See
  /// `RecordingSessionKernel.cancelPendingEngineUnload()`.
  public func cancelPendingEngineUnload() { kernel.cancelPendingEngineUnload() }

  /// Re-arms it. The other half; call both or neither.
  public func applyEngineUnloadPolicy(_ policy: ModelUnloadPolicy) {
    kernel.applyEngineUnloadPolicy(policy)
  }

  /// #5626: see `RecordingSessionKernel.isEngineHeldByOtherWorkload`.
  package var isEngineHeldByOtherWorkload: @MainActor () -> Bool {
    get { kernel.isEngineHeldByOtherWorkload }
    set { kernel.isEngineHeldByOtherWorkload = newValue }
  }

  /// #3546 §3.7 T1: the model this engine was asked to load, as a not-loaded
  /// attribution, or nil while undecided. For sessionless telemetry (a blocked
  /// press); a take's own attribution lives in the kernel.
  public var requestedModelAttribution: ASRModelAttribution? {
    Self.requestedAttribution(adapter)
  }

  /// #3546 §3.7 T1: the model loaded right now, or nil when none is.
  public var servingModelAttribution: ASRModelAttribution? {
    adapter.servingModelIdentity.map {
      ASRModelAttribution(identity: $0, loaded: true, inferenceReached: false)
    }
  }

  public func ensureEngineWarm(reason: EngineWarmupReason) async -> EngineWarmupOutcome {
    defer { onEngineWarmSettled?() }
    let engine = adapter.engineIdentity.rawValue
    if adapter.readiness == .ready {
      if reason == .launch {
        TelemetryService.shared.launchModelPreloadCompleted(
          backend: engine, result: "already_loaded", durationMs: 0)
      }
      return .ready
    }
    let warmupInFlight = adapter.readiness == .warming
    let start = ContinuousClock.now
    // #3546 §3.7 T1: the model this warm-up was asked to load, when that is
    // already decided (nil while a selection is still pending; never a guess).
    TelemetryService.shared.coldStartWarmupStarted(
      engine: engine, reason: reason.telemetryToken, warmupInFlight: warmupInFlight,
      model: Self.requestedAttribution(adapter))
    // #1339: arm the sessionless load-wedge guard — exactly one per attempt.
    // Gated to file-backed signal sources (`warmupStallGuardEligible`:
    // Parakeet-over-XPC yes; Whisper and the in-process debug manager are
    // signal-free for the guard's poll and stay uncovered — Codex r1 P2) and
    // to the driver-level single-flight slot (a concurrent second warm-up
    // joins the same underlying load; the first caller's guard covers it).
    // The record-press session path never enters here — the kernel runs its
    // own detector.
    var wedgeGuard: SessionlessLoadWedgeGuard?
    if adapter.warmupStallGuardEligible, sessionlessWedgeGuard == nil {
      let armed = SessionlessLoadWedgeGuard(
        adapter: adapter, reasonToken: reason.telemetryToken)
      sessionlessWedgeGuard = armed
      wedgeGuard = armed
      armed.arm()
    }
    // Joined callers (armed slot taken) must still CLASSIFY a wedge fire:
    // capture the live guard — theirs or the armer's — before awaiting, so
    // the catch below reads `didFire` from the guard that actually covered
    // this load (Codex r1 P2 #2). The reference outlives the armer's disarm.
    let observedGuard = wedgeGuard ?? sessionlessWedgeGuard
    defer {
      if let wedgeGuard {
        wedgeGuard.disarm()
        sessionlessWedgeGuard = nil
      }
    }
    // #1707 Phase 3 (§3.2) / #1741 Chunk 9 — the SINGLE shared choke point
    // every warm-up site routes through (per this method's own doc comment
    // above), so gating here closes rows 2/9/10/12/13/15/16/18 at once rather
    // than at each caller separately. Hold the claim for the FULL awaited
    // `warmUp()`, not a point-in-time check. A denied claim (recovery holds
    // the engine) is reported as `.cancelled` — a deliberate system choice,
    // not a failure — so callers never surface the error UI for it; the next
    // genuine poke/press re-attempts.
    //
    // `EngineWarmupOutcome` does not declare `Sendable` conformance, so it
    // cannot be `withClaim`'s generic `T` directly — the operation closure
    // mutates this local instead of returning through T, then the claim's
    // own outcome (never the local's stale initial value) decides the final
    // return.
    var warmResult: EngineWarmupOutcome = .cancelled
    let claimOutcome = await engineMutationScope.withClaim(site: "ensureEngineWarm") {
      // #3546 §3.7 T1: this call's own model outcome, written inside the warm-up.
      let modelReceipt = WarmUpModelReceipt()
      do {
        try await adapter.warmUp(modelReceipt: modelReceipt)
        let ms = Self.elapsedMs(since: start)
        // #1388: un-truncated install-phase observation. With gate (B) removed
        // there is no auto-abort at 15s, so the success event finally records
        // what real installs look like (duration + longest internal silence).
        // Nil when no guard covered this warm-up (Whisper, in-process debug).
        let install = observedGuard?.installObservation
        TelemetryService.shared.coldStartWarmupCompleted(
          engine: engine, reason: reason.telemetryToken, durationMs: ms,
          model: modelReceipt.attribution,
          inferenceWarmupMs: adapter.lastWarmupInferenceMs,
          installDurationMs: install?.durationMs,
          installSilenceMaxMs: install?.silenceMaxMs)
        if reason == .launch {
          TelemetryService.shared.launchModelPreloadCompleted(
            backend: engine, result: warmupInFlight ? "joined_in_flight" : "success",
            durationMs: ms)
        }
        warmResult = .ready
      } catch {
        let ms = Self.elapsedMs(since: start)
        switch Self.classifyWarmupThrow(error, guardFired: observedGuard?.didFire == true) {
        case .wedge:
          // A guard fire is a detector VERDICT — with gate (B) removed this can
          // only be gate (A): the service reported nothing whatsoever inside
          // the deadline. Classified as the wedge it actually is so onboarding
          // shows the setup-failure copy + Retry, not a raw transport string.
          let classified: any Error = ModelLoadWatchdog.WedgeError()
          TelemetryService.shared.coldStartWarmupFailed(
            engine: engine, reason: reason.telemetryToken,
            error: SentryBreadcrumb.structuredDescriptor(classified),
            model: modelReceipt.attribution)
          if reason == .launch {
            TelemetryService.shared.launchModelPreloadCompleted(
              backend: engine, result: "failed", durationMs: ms)
          }
          warmResult = .failed(classified)
        case .cancelled:
          // A deliberate cancel (user Cancel via `cancelInFlightLoad`, or a
          // cancelled surrounding task / delivery download cancel) is a CHOICE:
          // never `warmup_failed`, never the error UI. `install_cancelled` is
          // the population signal for how often users bail out of the wait.
          TelemetryService.shared.installCancelled(
            engine: engine, reason: reason.telemetryToken, durationMs: ms)
          if reason == .launch {
            TelemetryService.shared.launchModelPreloadCompleted(
              backend: engine, result: "cancelled", durationMs: ms)
          }
          warmResult = .cancelled
        case .failure:
          // Everything else is a genuine failure with the true underlying
          // error (typed transport error on service death — step 1 made that
          // path actually resume; before #1388 it hung with no outcome).
          TelemetryService.shared.coldStartWarmupFailed(
            engine: engine, reason: reason.telemetryToken,
            error: SentryBreadcrumb.structuredDescriptor(error),
            model: modelReceipt.attribution)
          if reason == .launch {
            TelemetryService.shared.launchModelPreloadCompleted(
              backend: engine, result: "failed", durationMs: ms)
          }
          warmResult = .failed(error)
        }
      }
    }
    if case .refused = claimOutcome { return .cancelled }
    return warmResult
  }

  /// #3546 §3.7 T1: the decided request as a not-loaded attribution, for rows emitted
  /// BEFORE a warm-up runs (its start, a blocked press). Outcomes use the warm-up call's
  /// own `WarmUpModelReceipt`, never this live read.
  @MainActor
  private static func requestedAttribution(_ adapter: any ASREngineAdapter)
    -> ASRModelAttribution?
  {
    adapter.requestedModelIdentity().map {
      ASRModelAttribution(identity: $0, loaded: false, inferenceReached: false)
    }
  }

  /// #1388: how a warm-up throw maps to a terminal outcome.
  package enum WarmupThrowClassification: Equatable {
    case wedge
    case cancelled
    case failure
  }

  /// #1388: pure classification for a warm-up throw. The ORDER is contractual
  /// (plan §4/§9): (1) a wedge-guard fire wins — a guard teardown resumes the
  /// load via the same cancellation error a user Cancel uses (shared resume
  /// vehicle, so the auto transport-retry can never resurrect either), but a
  /// detector verdict is a failure while a user cancel is a choice; (2) only
  /// then does the cancellation error (or a cancelled surrounding task) map
  /// to `.cancelled`; (3) everything else is a genuine failure. Static + pure
  /// so the boundary matrix is unit-testable without a live guard (the
  /// guard's fire path needs real time + the shared progress file; the
  /// mid-load service-kill fault drill covers that integration).
  package static func classifyWarmupThrow(
    _ error: any Error, guardFired: Bool
  ) -> WarmupThrowClassification {
    if guardFired { return .wedge }
    if error is ASRLoadCancelledError || error is CancellationError { return .cancelled }
    return .failure
  }

  /// #1388 step 3: cancel the in-flight sessionless warm-up (the onboarding
  /// install Cancel button's seam). Engines with a cancellable delivery stage
  /// (Parakeet) cancel BOTH halves — the download fetch and the in-flight
  /// load; others fall back to the plain model-preserving discard.
  /// `cancelInFlightLoad()` resumes the pending load with the dedicated
  /// cancellation error, which the classification above maps to `.cancelled`
  /// (the guard did not fire). Safe against a just-completed load — the
  /// adapter's in-flight gate and the delivery controller's
  /// completion-wins-the-race handling both make it a no-op then.
  public func cancelSessionlessWarmup() async {
    if let cancelling = adapter as? ASREngineWarmupCancelling {
      await cancelling.cancelSessionlessWarmup()
    } else {
      await adapter.cancel()
    }
  }

  private static func elapsedMs(since instant: ContinuousClock.Instant) -> Int {
    let (s, a) = (ContinuousClock.now - instant).components
    return Int(s) * 1000 + Int(a / 1_000_000_000_000_000)
  }

  /// Begin observing the kernel for `onStateChange` fan-out and overlay
  /// sub-status flips.
  func start() {
    observeKernelState()
    observeDisplayOnlyOverlay()
    // #1846: forward the take key unchanged. The driver also exposes
    // `lastTakeID`, but that is the CONCLUDED key and is cleared when a new
    // session starts. A cap warning fires before the terminal stamps it, so
    // substituting it here would emit no take key.
    kernel.onApproachingMaxDuration = { [weak self] remaining, takeID in
      self?.onApproachingMaxDuration?(remaining, takeID)
    }
  }

  // MARK: Limb-step accessors (read by `PipelineSettingsSync` + custom-words)

  public var wordCorrection: WordCorrectionStep { steps.wordCorrection }
  public var learnedWordCheck: LearnedWordCheckStep { steps.learnedWordCheck }
  /// #628. Exposed for the same reason as `wordCorrection`: the App layer owns the store and
  /// must hand this driver its frozen vocabulary, and there are TWO drivers, so a caller that
  /// seeds one has done half the job.
  public var snippetExpansion: SnippetExpansionStep { steps.snippetExpansion }
  public var fillerRemoval: FillerRemovalStep { steps.fillerRemoval }
  public var emojiFormatter: EmojiFormatterStep { steps.emojiFormatter }
  /// #3737 Casual mode. A narrow value, like `spokenPunctuation` below, so the internal step type
  /// does not cross the module boundary. `package` because only first-party targets consume it.
  package var casualModeEnabled: Bool {
    get { steps.casualEnding.casualModeEnabled }
    set { steps.casualEnding.casualModeEnabled = newValue }
  }
  public var llmPolish: LLMPolishStep { steps.llmPolish }

  /// Spoken-punctuation setting (#1794, #2450). A narrow value rather than an
  /// `InverseTextNormalizationStep` accessor like its siblings above: those work only
  /// because their step types are `public`, and `InverseTextNormalizationStep` is
  /// internal. Widening the whole type across a module boundary to pass one setting would
  /// violate `architecture-rules.md` RULE: minimize-visibility, so AppKit gets the
  /// settings value and nothing else. `package` because only first-party targets consume it.
  package var spokenPunctuation: SpokenPunctuationSettings {
    get { steps.inverseTextNormalization.spokenPunctuation }
    set { steps.inverseTextNormalization.spokenPunctuation = newValue }
  }

  // MARK: Caller-visible signals

  /// Is an Escape Recovery transcription running right now (#2087)?
  ///
  /// The ONLY thing AppKit learns about the kernel's `FinalizationDisposition`.
  /// A capability, not an identity: callers ask "may the cancel affordance stay
  /// live", never "which disposition is this" or "which backend is running".
  /// Publishing the disposition itself would widen the public surface for no
  /// consumer, and would invite policy code to branch on a literal.
  ///
  /// **`.abandonedEscapeRecovery` answers `false`, and that is the whole point of
  /// asking a capability rather than an identity.** A decode is still running
  /// then, so the identity question "is this an escape recovery" would say yes —
  /// but there is no longer anything to recover, and the affordance this gates
  /// must be gone. A caller branching on the disposition itself would have to
  /// remember that; a caller asking this cannot get it wrong.
  ///
  /// `false` for every take the setting is off for, which is the default: the
  /// disposition only leaves `.ordinary` when a cancel takes the recovery
  /// branch, and that branch reads the frozen setting.
  public var isEscapeRecoveryTranscribing: Bool {
    guard case .escapeRecovery = kernel.finalizationDisposition else { return false }
    return kernel.deliveringPhase == .transcribing
  }

  /// The kernel's `RecordingSessionState` mapped to the legacy `PipelineState`.
  public var state: PipelineState {
    Self.pipelineState(
      for: kernel.state, outcome: kernel.recordingOutcome,
      deliveringPhase: kernel.deliveringPhase,
      externalReason: lastTerminalReason,
      interruptionCause: kernel.lastAudioInterruptionCause)
  }

  /// #1631 — the id of the session still genuinely continuing, or `nil`. The one
  /// fact the hands-free publication gate needs: `nil` covers both "no session"
  /// and "a session whose exit is already latched". `package` because the only
  /// consumer is `HotkeyController` in this package.
  package var continuingSessionID: String? { kernel.continuingSessionID }

  /// #4601 §5: whether a recording session exists at all (the kernel left `.idle` the moment it
  /// accepted the start, synchronously). False during a sessionless pre-warm, which is the start
  /// a release or cancel must abandon directly because no session will hear its stop.
  package var hasSession: Bool { kernel.state != .idle }

  /// #1393: the pipeline's own single source of truth for monotonic elapsed
  /// recording time. `nil` outside an active/just-finished session.
  public var recordingElapsedSeconds: TimeInterval? { kernel.recordingElapsedSeconds }

  /// The transcript the `store` closure built for the last completed session.
  public var currentTranscript: Transcript? { outcome.transcript }

  /// The polish notice from the last session, or `nil`. Its tone decides the completion
  /// warning (#3142).
  public var lastPolishNotice: PolishNotice? { outcome.polishNotice }

  /// The last session's polish notice text, for readers that only show it.
  public var lastPolishError: String? { outcome.polishNotice?.text }

  /// #1167: whether the last session's durable history save succeeded. `false`
  /// ⟺ the save threw but delivery still proceeded (best-effort save). The App
  /// layer gates the recovery-spool cleanup, the in-memory history append, and
  /// the history-save-failed pill on this.
  public var lastHistorySaved: Bool { outcome.historySaved }

  /// #4930 phase 2: the publication the last take's History commit made, nil when the save
  /// failed or never ran. Delivery refreshes and the Escape offer are valid only for it.
  package var lastHistoryPublication: FinishedTakePublication? { outcome.historyPublication }

  /// #4930 phase 2: the commit intervals of the take that wrote row `transcriptID`; nil when
  /// unmeasured or when the outcome belongs to another row.
  package func historyCommitTiming(forTranscriptID transcriptID: UUID) -> HistoryCommitTiming? {
    outcome.transcript?.id == transcriptID ? outcome.historyCommitTiming : nil
  }

  /// #5073: non-nil when the last dictation copied only because a recognized third-party remote
  /// desktop app was targeted while `remoteDesktopPasteMode == .off`. Empty string when the app's
  /// localized name was unavailable.
  public var lastRemoteDesktopDiscoveryAppName: String? {
    outcome.pasteResult?.remoteDesktopDiscoveryAppName
  }

  /// #1167: the privacy-safe history-save-failed pill sentence, or `nil` on a successful save.
  /// A whole translated sentence (#3142); the pill shows it as is.
  public var lastHistorySaveReason: String? {
    outcome.historySaveError.map { HistorySaveErrorClass(storageError: $0).userMessage }
  }

  /// #1167: normalized error class for the `dictation.completed` telemetry
  /// dimension, or `nil` on a successful save. No raw error strings / paths.
  public var lastHistorySaveErrorClass: String? {
    outcome.historySaveError.map { HistorySaveErrorClass(storageError: $0).rawValue }
  }

  /// PR-7 (#827): the active engine adapter's normalized readiness, exposed
  /// read-only so the App layer can stamp the cold-start cohort
  /// (`engineReadinessAtPTT`) onto the `PTT-to-recording` log line at trigger
  /// entry. `adapter` is package-scoped; this is the only App-visible window
  /// onto its readiness. Sourcing the cohort here (not `asrManager.isModelLoaded`)
  /// is correct for both engines: Whisper's live driver uses a separate
  /// in-process backend, so the shared ASR manager's flag does not reflect it.
  public var engineReadiness: ASREngineReadiness { adapter.readiness }

  /// #5622: a press on a model the app freed records at once and the model loads beside the take,
  /// so the press gates let it through although the engine is not ready.
  public var canRecordWhileReloading: Bool { adapter.canRecordWhileReloading }

  /// The active engine's user-facing display name (e.g. "Parakeet" /
  /// "Whisper"). Exposed read-only so the App layer can label the cold-boot
  /// warm-up pill (#879) without reaching into the package-scoped `adapter`.
  public var engineDisplayName: String { adapter.engineIdentity.displayName }

  /// Whether the active engine can detect spoken language. Exposed read-only so
  /// the App layer can capture it into the crash-recovery settings snapshot at
  /// record start (#1063 PR1) without reaching into the package-scoped `adapter`
  /// — and so recovery gates on the CAPABILITY, never an engine-identity literal
  /// (`gate-on-capability-not-identity-literal`). Mirrors `engineReadiness`.
  public var supportsLanguageDetection: Bool { adapter.capabilities.supportsLanguageDetection }

  // MARK: PR-4b.2 — direct methods + property (mirror old Parakeet pipeline App surface)

  /// Async cancel request. Wraps `kernel.cancel()` for App callers
  /// (`RecordingFinalizer.swift`) that `async`-call `pipeline.cancelRecording()`.
  /// Awaits the kernel reaching a terminal state before returning — callers rely
  /// on this to fully tear down capture before starting again. `kernel.cancel()`
  /// on its own is fire-and-latch: it triggers the recording-exit path or sets
  /// `cancelRequested`, but the actual transition to `.cancelled` /
  /// `.discarded` happens on the forward path's next yield.
  /// `disposition` (#1063 PR2 / #1464 / #1755) attributes a `.cancelled`
  /// terminal's PROVENANCE for crash recovery: `.user(_)` (genuine USER cancel,
  /// carrying WHICH control per #2087) vs the default `.systemOrFault`. Both
  /// delete under the #1755 discard doctrine — the origin is diagnostics/copy,
  /// not a retain/delete fork. The user path passes `.user(trigger)` explicitly.
  public func cancelRecording(disposition: RecordingCancelOrigin = .systemOrFault) async {
    kernel.cancel(origin: disposition)
    await awaitKernelTerminal()
  }

  /// Abandon an in-flight Escape Recovery, returning immediately (#2087).
  ///
  /// Not waiting is the whole point: an abandonment has no terminal until its
  /// decode returns, and the caller must disarm the cancel shortcut NOW —
  /// because an abandonment publishes no state change, so no LIFECYCLE
  /// transition will disarm it. (The bare-modifier dispatch in `HotkeyService`
  /// already disarms synchronously before invoking the callback, for its own
  /// two-key reason; the caller's disarm is what covers the Carbon chord path,
  /// and is a shared backstop for both.) The ordinary cancel path must never
  /// behave this way; returning early there would let a new recording start
  /// before the old one released the engine.
  ///
  /// **Two narrowings, and only the second is enforcement.** Taking no argument
  /// means an unsafe ORIGIN cannot be supplied — abandonment is shortcut-only,
  /// so it is fixed here. That narrows what a caller can express, not what the
  /// method does: an earlier draft stopped there, and a package caller could
  /// still invoke it during an ordinary recording. The `guard` is what makes
  /// MISUSE INERT, and it is the reason the contract is a property rather than a
  /// warning label. `abandonmentRequestIsInertOutsideARecovery` writes the
  /// misuse deliberately and proves nothing happens — not even a latched cancel
  /// origin.
  ///
  /// Redundant with `RecordingFinalizer`'s own check, deliberately. That one
  /// decides whether the user asked for an abandonment; this one decides whether
  /// this driver can honour it, and a boundary that trusts its callers is a
  /// boundary in name only.
  ///
  /// `package`: the sole caller is `RecordingFinalizer` in this package.
  package func requestEscapeRecoveryAbandonment() {
    guard isEscapeRecoveryTranscribing else { return }
    kernel.cancel(origin: .user(.shortcut))
  }

  /// Sync reset. Wraps `kernel.reset()` + driver-side cleanup. Mirrors the
  /// existing `handle(.reset)` body for `RecordingFinalizer.swift:117`'s
  /// sync call site.
  ///
  /// Bridge matrix #5 — History's status-pane "Try Again" reset path was removed
  /// with the split shell in #3147 PR2; `reset()` still matters when the driver's
  /// `pipelineState` is `.error`. Most `.error` mappings come from
  /// terminal kernel states (`.failed`, `.audioInterrupted`,
  /// `.asrInterrupted`), but `lastTerminalReason` can also surface
  /// `.error` while the kernel is still in an active state — the mic
  /// disconnect / ASR crash paths route through `setTerminalReason(...)`
  /// from `.preparing`, `.warmingUp`, `.stopping`, `.transcribing`, and
  /// `.finalizing` (see `handleEngineInterruption` / `handleASRServiceInterruption`).
  /// Active-state `reset()` is therefore a real production path, not a
  /// test-only seam.
  ///
  /// Seam audit Div 2 (2026-05-26): the old Parakeet pipeline allowed
  /// active-state `reset()` to synchronously land `.idle`. In the kernel
  /// path that is best-effort only — `kernel.cancel()` is fire-and-latch,
  /// so the actual transition happens on the forward path's next yield,
  /// which a sync caller cannot await (Codex review #11 r5). When called
  /// from an active state, this method requests cancellation; the kernel
  /// converges to a terminal on its own, and the next sync `reset()` (or
  /// terminal-state observation) will land at `.idle`. For deterministic
  /// completion from an active state, use `cancelRecording()` + `reset()`
  /// (async-then-sync), or wait for the kernel-state observer to fire
  /// with the terminal state. The external-error surface that "Try Again"
  /// re-enters from is cleared synchronously here via `lastTerminalReason =
  /// nil`, so the user-visible `.error` resolves immediately even when the
  /// kernel itself takes another tick to reach `.idle`.
  public func reset() {
    lastTerminalReason = nil
    if !Self.isTerminal(kernel.state) {
      // Best-effort: request cancellation. Caller-visible state will not
      // reach `.idle` synchronously from `.recording` / `.transcribing` —
      // see doc-comment.
      kernel.cancel()
    }
    // From terminal (the typical caller state), this transitions to `.idle`.
    // From a state that cancel just latched, kernel.reset() refuses and
    // returns false; the kernel's forward path eventually reaches
    // `.cancelled`, at which point the App must call reset() again or rely
    // on a fresh `.toggleRecording` to mint a new session.
    kernel.reset()
    // Clear the last-session transcript only after the kernel has actually
    // landed at idle — matching the old Parakeet pipeline's `reset()` clear
    // (TP:1081-1102) without breaking the finalizing safe-point window. If
    // `kernel.cancel()` + `kernel.reset()` were no-ops because the kernel
    // sits in `.finalizing` (transcript saved, paste still completing), the
    // in-flight session can still legitimately deliver and `.completed`
    // must still see `currentTranscript` for history + completion telemetry
    // (Codex review #11 r3 / `PipelineStateChangeHandler` guard).
    if kernel.state == .idle {
      outcome.transcript = nil
      // Clear the post-recording polish error alongside the transcript — both
      // are last-session outcome fields surfaced publicly (`currentTranscript`
      // / `lastPolishError`). Idle-gated (not unconditional like
      // `lastTerminalReason`) for the same reason as the transcript: a `reset()`
      // that no-ops because the kernel sits in `.finalizing` must leave the
      // in-flight outcome intact for completion telemetry. Without this, a
      // prior session's "AI polish failed" surface lingered into the next
      // dictation (#859).
      outcome.polishNotice = nil
    }
    fireStateChangeIfNeeded()
  }

  /// Stop-and-await-finalize. Old `pipeline.stopAndTranscribe()` awaits the
  /// full flow; `AudioEventRouter.swift:115` does
  /// `Task { await pipeline.stopAndTranscribe() }` and the `await` is
  /// load-bearing for downstream sequencing. The driver method requests stop
  /// AND awaits the kernel reaching a terminal state.
  ///
  /// Bridge matrix #1 — guard for the active-non-recording states
  /// (`.preparing`, `.warmingUp`, `.stopping`, `.transcribing`, `.finalizing`).
  /// Old TP's `stopAndTranscribe()` (old Parakeet pipeline)
  /// only acted on `.recording`. Without the guard, the driver would force
  /// an inappropriate stop request mid-warm-up or duplicate a stop already
  /// in flight.
  public func stopAndTranscribe() async {
    guard kernel.state == .live else { return }
    kernel.requestStop()
    await awaitKernelTerminal()
  }

  /// External engine-interruption entry — bridges App-routed
  /// audio-engine-interruption signals into the kernel FSM and the
  /// telemetry emitters.
  ///
  /// `kernel.externalEngineInterrupted()` only acts on `.live` (its documented
  /// contract). For every other active state (`.arming`, `.stopping`,
  /// `.delivering`) the kernel silently drops the signal, which at PR-4b.4
  /// cutover would leave the UI stuck. Old TP's
  /// `handleEngineInterruption()` (old Parakeet pipeline)
  /// was state-agnostic: emit Sentry+PostHog state change, cancel cleanup,
  /// flip UI to the mic-disconnect error. Bridge matrix #4 ports the old
  /// behavior for those states via `setTerminalReason`.
  public func handleEngineInterruption(_ cause: EngineInterruptionCause) {
    switch kernel.state {
    case .live:
      kernel.externalEngineInterrupted(cause)
    case .arming, .stopping, .delivering:
      // Direct PostHog state update — the kernel won't reach
      // `.audioInterrupted` from here (§5.2 parity), so the lifecycle sink's
      // `.audioInterrupted` handler never fires.
      SentryBreadcrumb.updateRecordingState(active: false)
      setTerminalReason(Self.terminalNoticeReason(for: cause))
    case .idle:
      // Already idle / concluded — no useful action. Router-stale calls
      // land here.
      break
    }
  }

  /// The frozen per-session config, or `nil` when no session is in flight.
  /// Mirrors old Parakeet pipeline's `currentSessionConfig`.
  /// `PipelineSettingsSync.swift:272` reads this across both pipelines as the
  /// "recording in flight" signal. The driver's terminal handler clears
  /// `context.config = nil` to honor the "nil when idle" contract (§3.4).
  public var currentSessionConfig: DictationSessionConfig? {
    context.config
  }

  /// #1060: stop reason + wall-clock length of the most recent recording, for
  /// the App layer's `dictation.completed` telemetry. LIVE pass-through from the
  /// kernel; never persisted. Reason strings only, never user content.
  public var lastStopReason: String? { kernel.lastStopReason }
  /// The kernel's identity is assigned at admission, before its first active phase.
  package var practiceTakeID: String { kernel.currentSessionID.raw.uuidString }

  /// Read a terminal only when its identity agrees with the active or just-concluded take.
  package var practiceTakeEvidence: PracticeTakeEvidence? {
    guard let result = kernel.recordingOutcome, lastTakeID == practiceTakeID else { return nil }
    switch result {
    case .completed:
      guard kernel.deliveredTranscript != nil else { return .failed }
      let polish = outcome.polishTakeOutcome.flatMap { $0.takeID == lastTakeID ? $0 : nil }
      return .delivered(
        verifiedEditor: outcome.practiceVerifiedEditor,
        copied: outcome.practiceCopiedToClipboard,
        polished: polish?.result == .polished,
        waitedForModel: PracticeTakeEvidence.waitedForModel(polish))
    case .discarded, .noSpeech, .asrEmptyDespiteAudio, .noTransport: return .noSpeech
    case .cancelled: return .cancelled
    case .failed, .audioInterrupted, .asrInterrupted: return .failed
    }
  }

  /// #1846: the id of the take that most recently CONCLUDED, for `dictation.completed`
  /// and its three sibling completion events. LIVE pass-through of a value the kernel
  /// FROZE at the accepted terminal — not a live read of the in-flight take key, which
  /// would name the next take once the user started talking again. Rationale and the
  /// absent-vs-wrong argument live on `RecordingSessionKernel.lastTakeID`.
  public var lastTakeID: String? { kernel.lastTakeID }

  /// #3546 §3.7 T1: the model attribution of the take `takeID` names, frozen at its
  /// accepted terminal; nil when that take is not the one the kernel froze, or its
  /// model was unknown. Keyed by take id so a report can never name another take's model.
  /// #3546 §3.7 T1: the take id and model attribution of the transcript row `transcriptID`,
  /// recorded when the kernel wrote it; nil when the row is not among the recent ones.
  public func concludedTake(forTranscriptID transcriptID: UUID)
    -> (takeID: String, model: ASRModelAttribution?, polishIntent: DictationPolishIntent?)?
  {
    kernel.concludedModels.last { $0.transcriptID == transcriptID }.map {
      ($0.takeID, $0.model, $0.polishIntent)
    }
  }

  public func concludedModelAttribution(forTakeID takeID: String?) -> ASRModelAttribution? {
    guard let takeID, let pair = kernel.lastTakeModel, pair.takeID == takeID else { return nil }
    return pair.model
  }

  /// #3195: `hit` / `miss_key` / `none` for the concluded take's live Apple polish,
  /// or nil. Reported only when the outcome belongs to `lastTakeID`, so a value can
  /// never be attributed to a different take.
  public var lastAFMPrewarm: String? {
    guard let takeID = outcome.afmPrewarmTakeID, takeID == lastTakeID else { return nil }
    return outcome.afmPrewarmOutcome?.rawValue
  }

  /// #3438: the app's AI polish setup hooks. Set once by the composition root for BOTH drivers;
  /// nil (tests, early launch) means takes freeze, classify and record nothing.
  public var polishSetupHooks: PolishSetupTakeHooks?

  /// #4353 D6: reads the cloud model list in use now (`CloudModelListHolder.snapshot`). Called
  /// once per take, at the start dispatch beside the session config, so the take polishes
  /// under the list it started with; a stop toggle never calls it. Nil (unwired) gives the
  /// take no list, so every id is unlisted. Set by the composition root like
  /// `polishSetupHooks`.
  public var captureCloudModelList: (@MainActor () -> CloudModelList?)?
  /// The take whose polish outcome was already handed on.
  private var deliveredPolishTakeID: String?

  /// #3438: hands the concluded take's polish outcome to the app's `ingest` hook ONCE. Nothing
  /// before the take concluded (its ID must be `lastTakeID`), nothing for another take, and
  /// nothing on a later call for the same take, so repeated state notifications cannot deliver
  /// it twice. Called from `PipelineStateChangeDispatch.run` for both backends.
  /// `mayOfferCard` is false when this completion schedules a data-loss disclosure: the
  /// outcome is still taken in, but its card is not offered for this take.
  /// #5005 §9: `translation` is the translation warning a setup-blocked Record and translate
  /// take held for its card; it travels with the outcome to the card's owner. When nothing can
  /// receive it (no hooks, or no concluded take of this driver's own), its warning is written
  /// now. A repeated notification for a take already handed on drops it: the first hand-off
  /// owns that take's disclosure.
  public func deliverPolishTakeOutcome(
    mayOfferCard: Bool = true, translation: SetupCardTranslationNotice? = nil
  ) {
    guard let hooks = polishSetupHooks else {
      translation?.showFallbackWarning()
      return
    }
    guard
      let polish = Self.deliverablePolishOutcome(
        outcome.polishTakeOutcome, concludedTakeID: lastTakeID,
        alreadyDelivered: deliveredPolishTakeID)
    else {
      // Not deliverable means either no concluded take of this driver's own (nothing will
      // offer a card for it, so the warning is written now) or the concluded take was already
      // handed on (a repeat: that hand-off owns the disclosure, so this copy is dropped).
      if concludedPolishTake == nil { translation?.showFallbackWarning() }
      return
    }
    deliveredPolishTakeID = polish.takeID
    hooks.ingest(polish, mayOfferCard, translation)
  }

  /// #3438: whether the CONCLUDED take's polish was skipped by a confirmed unfinished setup.
  /// Read for that take only (its ID must be `lastTakeID`), never another take's outcome.
  public var lastPolishSetupBlocked: Bool { concludedPolishTake?.setupProblem != nil }

  package var concludedPolishTake: PolishTakeOutcome? {
    guard let polish = outcome.polishTakeOutcome, polish.takeID == lastTakeID else { return nil }
    return polish
  }

  /// Nil for the ordinary paste route, false for a selected clipboard route with no confirmed write.
  package var intentionalClipboardCopy: Bool? {
    guard case .intentionalClipboard(let copied) = kernel.deliveryOutcome else { return nil }
    return copied
  }

  /// #5582: the last take completed, but its words reached neither the field nor the clipboard.
  package var lastDeliveryWroteNowhere: Bool { kernel.deliveryOutcome?.wroteNowhere ?? false }

  /// The rule `deliverPolishTakeOutcome` applies: only the concluded take's own outcome, and
  /// only once.
  static func deliverablePolishOutcome(
    _ polish: PolishTakeOutcome?, concludedTakeID: String?, alreadyDelivered: String?
  ) -> PolishTakeOutcome? {
    guard let polish, let concludedTakeID, polish.takeID == concludedTakeID,
      polish.takeID != alreadyDelivered
    else { return nil }
    return polish
  }
  public var lastRecordingDurationSeconds: Double? { kernel.lastRecordingDurationSeconds }
  /// #1408: non-nil when the most recent recording's capture was interrupted
  /// mid-flight (device died, cap reached). Drives the disconnect disclosure pill
  /// and `dictation.completed.interrupted_by`. LIVE pass-through from the kernel;
  /// never persisted; a low-cardinality reason string, no user content.
  public var lastAudioInterruptionCause: EngineInterruptionCause? {
    kernel.lastAudioInterruptionCause
  }
  /// #1707: non-nil when the most recent recording's `.live`-time ASR
  /// interruption triggered a salvage attempt, distinguishing whether it
  /// succeeded, failed to reconnect, failed to decode, or was superseded.
  /// LIVE pass-through from the kernel; never persisted.
  public var lastASRSalvageOutcome: ASRSalvageOutcome? {
    kernel.lastASRSalvageOutcome
  }
  /// #1707 Phase 2: non-nil when this session started a post-capture-decode
  /// retry — distinguishing an attempt left unresolved by a preempting
  /// interruption from one this session actually accepted as succeeded or
  /// exhausted. LIVE pass-through from the kernel; feeds the success-side
  /// `dictation.completed` reporting chain (§3a) and the exhausted-retry
  /// spool-deletion projection (`recoveryEnding(for:retryOutcome:)`).
  public var asrRetryOutcome: ASRRetryOutcome? {
    kernel.asrRetryOutcome
  }
  /// #1376: the resolved-route transports for the most recent recording, for
  /// the App layer's `dictation.completed` telemetry. LIVE pass-through from the
  /// kernel; never persisted. Low-cardinality transport/reason strings only.
  public var lastResolvedRoute: ResolvedRouteTransports? { kernel.lastResolvedRoute }
  /// #1714: WHY this session's microphone was chosen — `pinned_uid`,
  /// `system_default` or `list_fallback`. A direct read-through of the kernel's
  /// frozen value, following `lastResolvedRoute`'s precedent; the App layer
  /// reads it after completion OR failure for terminal telemetry.
  public var lastInputResolutionSource: String? { kernel.lastInputResolutionSource }
  /// #1434: non-nil when the most recent completion was a degraded-lead
  /// SALVAGE (the transcript was recovered by trimming a poisoned opening) —
  /// drives the post-completion disclosure pill and `dictation.completed`
  /// salvage fields. LIVE pass-through; never persisted; a number, no content.
  public var lastSalvagedLeadTrimMs: Int? { kernel.lastSalvagedLeadTrimMs }
  /// #1434: the capture-health record for the most recent recording (native
  /// rate, drop/error counters, stabilization flags). LIVE pass-through for
  /// the App layer's `dictation.completed` telemetry; hardware-class facts
  /// only, no identifiers.
  public var lastCaptureHealth: CaptureHealthTransports? { kernel.lastCaptureHealth }

  // MARK: Caller-facing event + overlay surface

  /// #1060/#1064/#1564: the transcribing phase as a TYPED fact. After a
  /// max-duration auto-stop the pill prefixes the cap notice (#1064) — the words
  /// are authored by `DictationNarrator`, not here. E2 (#1564) replaced the
  /// pre-authored String label with this typed `ProcessingPhase`.
  private var transcribingProcessingPhase: ProcessingPhase {
    kernel.lastStopReason == "max_duration"
      ? .transcribingMaxDurationReached
      : .transcribing
  }

  public var overlayIntent: OverlayIntent {
    if let lastTerminalReason {
      return .error(reason: lastTerminalReason)
    }
    // A concluded session carries its ending category on `recordingOutcome`
    // (state has returned to `.idle`, #1548 D1). The ending pill reads from the
    // outcome, not an FSM terminal state.
    if let outcome = kernel.recordingOutcome {
      // #1891: same classifier as the `state` projection above. These are two
      // INDEPENDENT projections — the original design changed only the other
      // one and would have displayed nothing at all.
      if let advisory = Self.advisoryReason(for: outcome) {
        return .advisory(reason: advisory)
      }
      switch outcome {
      // #1920: `.asrEmptyDespiteAudio` is hidden. The engine ran and found no
      // words while audio was arriving; that is not an event to announce.
      // #2087: a cancel that MEANT to keep the take and could not is the one
      // cancel with something to say. It rides the terminal rather than
      // preceding it, which is the only way it survives — the planner hides the
      // overlay for every non-`.complete` activity and cancels pending
      // warnings, so a notice pushed before this point is already gone.
      case .cancelled where kernel.escapeRecoveryUnavailable:
        return .warning(reason: .escapeRecoveryUnavailable)
      case .completed, .cancelled, .discarded, .noSpeech, .asrEmptyDespiteAudio:
        return .hidden
      case .failed(let reason):
        // #5622: this take recorded while its model loaded, so the audio was fine and the pill
        // names transcription (#1558). Telemetry and `state` keep `model_load_failed`.
        if reason == .modelLoadFailed, kernel.takeLoadsBesideRecording {
          return .error(reason: .asrFailed)
        }
        // #1558: emit the TYPED reason; the raw detail stays owned by the
        // producer's Sentry site and never reaches the pill.
        return .error(reason: Self.terminalNoticeReason(for: reason))
      case .noTransport:
        // No audio transport arrived — same "no audio to turn into text"
        // outcome as an empty buffer (parity with the prior "No audio captured").
        return .error(reason: .noAudioCaptured)
      case .audioInterrupted:
        return .interruption(
          reason: Self.terminalNoticeReason(for: kernel.lastAudioInterruptionCause))
      case .asrInterrupted:
        return .error(reason: .asrInterrupted)
      }
    }
    switch kernel.state {
    case .idle:
      return .hidden
    case .arming:
      // Immediate acknowledgement (#1548 D2): the moment the press is accepted,
      // show the recording pill when the model is already warm. A cold model
      // load (`adapter.readiness != .ready`) surfaces the honest caching pill, except when the
      // take records while the model loads beside it (#5622).
      return adapter.readiness == .ready || kernel.takeLoadsBesideRecording
        ? .recording(audioLevel: 0)
        : .cachingModel(engineLabel: adapter.engineIdentity.displayName)
    case .live:
      // The real level is supplied by `AudioCaptureManager` downstream — the
      // pipeline returns 0 here, exactly as the old Parakeet pipeline did.
      return .recording(audioLevel: 0)
    case .stopping:
      // #5636: the stop waits here for a model that loads beside the take. Say so: a long
      // "Transcribing..." reads as a stuck app.
      if kernel.takeLoadsBesideRecording, !kernel.takeReloadSucceeded {
        return .processing(
          phase: .loadingModel(engineLabel: adapter.engineIdentity.displayName))
      }
      return .processing(phase: transcribingProcessingPhase)
    case .delivering:
      // The transcribing/polishing phase comes from the delivering sub-phase
      // (nested `FinalizingSubStatus`), replacing the old `finalizingSubStatus`.
      switch kernel.deliveringPhase {
      case .transcribing, .finalizing(.transcribing):
        return .processing(phase: transcribingProcessingPhase)
      case .finalizing(.polishing):
        return .processing(phase: .polishing)
      }
    }
  }

  public func handle(event: PipelineEvent) async throws {
    try await handle(event: event, stopToken: nil)
  }

  /// `stopToken` (#5331): the Carbon press behind a Toggle event; bound to the take only when this
  /// event is the stop the kernel accepts.
  package func handle(event: PipelineEvent, stopToken: ModifierReleaseGate.StopToken?) async throws
  {
    switch event {
    case .preWarm(let microphoneStartBudget):
      // PR-4.5 #1 + Codex r4: capture pre-warm is awaited end-to-end so the
      // PTT-flow caller (`RecordingStarter.start()` awaits `handle(.preWarm)`
      // and then immediately sends `.toggleRecording`) does not see the
      // recording start before BT codec negotiation completes.
      //
      // PR-4b.4 of #827: rethrow on `audioCapture.preWarm()` failure so the
      // starter's catch{} branch fires the "Microphone unavailable" overlay.
      try await kernel.preWarm(microphoneStartBudget: microphoneStartBudget)
    case .toggleRecording(let config, let microphoneStartBudget):
      switch kernel.state {
      case .idle:
        // Start: clear the prior session's surfaces, capture finalization
        // context AT RECORDING START (PR-4.5 #6, parity with old
        // the old Parakeet pipeline), then mint a new session. `.idle` is also
        // where a concluded session rests (its outcome is cleared by `start`).
        //
        // The frontmost app + focused AX element are captured here so that a
        // polish step taking seconds — during which focus may shift to the
        // app's own window or another app — does not lose the original paste
        // target. The frozen `DictationSessionConfig` lands in
        // `context.config` for the wiring's `processText` / `deliver`
        // closures to read at finalize time (the wiring's optional-chained
        // reads were always-nil in production until this PR — finding #6).
        lastTerminalReason = nil
        outcome.transcript = nil
        outcome.polishNotice = nil
        // #5331: a new take inherits no stop press and no clear receipt.
        context.stopToken = nil
        outcome.chordModifierClear = nil
        // #3438: a new take never sees the last take's polish outcome (also take-keyed).
        outcome.polishTakeOutcome = nil
        outcome.rawText = nil
        outcome.polishedText = nil
        outcome.llmProvider = nil
        outcome.llmModel = nil
        outcome.polishMetadata = nil
        outcome.afmPrewarmOutcome = nil
        outcome.afmPrewarmTakeID = nil
        outcome.pipelineFellBackToRaw = false
        outcome.pipelineStartedAtSeconds = nil
        outcome.pipelineEndedAtSeconds = nil
        outcome.asrStartedAtSeconds = nil
        outcome.asrEndedAtSeconds = nil
        outcome.streamingMode = false
        outcome.polishDurationSeconds = 0
        outcome.pasteDurationSeconds = 0
        outcome.pasteResult = nil
        outcome.practiceVerifiedEditor = nil
        outcome.practiceCopiedToClipboard = false
        // #1785: these are written only inside the auto-paste branch, so without
        // clearing them here an auto-copy or no-copy recording would file the
        // PREVIOUS recording's insertion facts as its own.
        outcome.smartInsertionEnabled = nil
        outcome.caretContextOutcome = nil
        outcome.repairRules = nil
        outcome.screenRead = nil
        outcome.emailLayoutApplied = nil
        outcome.screenFileNames = nil
        outcome.screenCodeNames = nil
        outcome.screenCodeNameCheck = nil
        outcome.screenNames = nil
        outcome.screenNameCheck = nil
        outcome.caretCaptureRetried = nil
        outcome.caretCaptureRetryMs = nil
        // #1946: same hazard, eight more fields. These are written ONLY when the
        // casing deadline actually fired, so without clearing them one timeout
        // would file its evidence against every later healthy recording — in
        // stored metrics AND in `dictation.completed`. Caught by whole-diff review;
        // the comment above had already named the class.
        outcome.casingDeadlinePhase = nil
        outcome.casingLanguageMs = nil
        outcome.casingOracleFetchMs = nil
        outcome.casingRepairMs = nil
        outcome.casingOracleClosure = nil
        outcome.casingOracleInflightMs = nil
        outcome.casingOracleClosuresCompleted = nil
        outcome.casingOracleClosureMaxMs = nil
        // #1167: a fresh session starts assuming the save will succeed; the
        // best-effort `store` closure flips these only on a real save throw.
        outcome.historySaved = true
        outcome.historySaveError = nil
        // #3147: no take starts with a save receipt.
        outcome.permanentSaveRowID = nil
        outcome.historyPublication = nil
        outcome.historyCommitTiming = nil
        context.config = config
        // #3438: freeze the AI polish setup at the same boundary as `config`, and only when it
        // describes the same provider and model this recording will ask for.
        context.polishSetupHooks = polishSetupHooks
        context.polishSetupContext = polishSetupHooks?.freeze().flatMap {
          $0.provider == config.llmProvider && $0.model == config.llmModel ? $0 : nil
        }
        // #3304: when no field is captured, the app's focused window is recorded instead. Reset
        // BEFORE the field capture below runs, so the last recording's window never outlives it.
        context.targetWindow = nil
        context.targetFieldWindow = nil
        let front = NSWorkspace.shared.frontmostApplication
        let ownerBundleID = context.recordStartTarget(
          front: front, focus: PasteService.captureKeyboardFocus(), trusted: AXIsProcessTrusted(),
          captureWindow: { PasteService.captureFocusedStandardWindow(pid: $0) },
          captureFieldWindow: { PasteService.captureFieldWindow(of: $0) })
        // #3423: one line per take; the state is metadata only, never content.
        let targetFocusLine =
          "TARGET_FOCUS state=\(context.focusOwnerState?.rawValue ?? "nil") "
          + "front=\(front?.bundleIdentifier ?? "<nil>") owner=\(ownerBundleID ?? "<nil>")"
        Task { await AppLogger.shared.log(targetFocusLine, level: .info, category: "AXDiag") }
        applyLLMConfigToPolishStep(config)
        // GAP 1 of seam audit (TP:708-713): warm the polish provider as
        // the session starts so the polish step's cold-start latency is
        // hidden behind ASR. AppLifecycleCoordinator already warms at
        // launch + foreground; this is the per-session refresh that
        // covers long-idle paths between recordings.
        steps.llmPolish.preWarm()
        kernel.start(config: config, microphoneStartBudget: microphoneStartBudget)
        // #5556: after the start, so looking at the screen never delays the microphone.
        beginScreenRead(
          of: context.targetApp.map {
            ScreenReader.Target(
              pid: $0.processIdentifier, bundleID: $0.bundleIdentifier,
              isRemoteDesktop: SelectionAcquisition.isKeystrokeForwarding($0.bundleIdentifier))
          }, for: config)
      case .live:
        bindStop(accepted: kernel.requestStop(), stopToken)
      case .arming:
        // A stop toggle during Arming (while capture is still being established —
        // a cold model load can make this window last seconds) is a REAL stop: the
        // user pressed to stop before recording was even established. Dropping the
        // toggle here would leave the mic recording against the user's explicit
        // intent (Codex code-diff P1). `requestStop()` latches the stop, which the
        // forward path's checkpoint concludes `.discarded(.releasedBeforeRecording)`
        // (#1548 D2 — the kernel handles the `.arming` case).
        bindStop(accepted: kernel.requestStop(), stopToken)
      case .stopping, .delivering:
        // Mid-session — don't interrupt processing past the point of no return
        // (PR-1 §B.1.2 safe point: a transcript is being produced/delivered).
        break
      }
    case .requestStop:
      bindStop(accepted: kernel.requestStop(), stopToken)
    case .cancelRecording:
      kernel.cancel()
    case .reset:
      lastTerminalReason = nil
      kernel.reset()
      // Same guard as the sync `reset()` method above — only clear once the
      // kernel actually lands at idle, so a `.reset` event arriving during
      // the finalizing safe-point does not erase the transcript before
      // `.completed` is observed.
      if kernel.state == .idle {
        outcome.transcript = nil
        // Mirror the sync `reset()` method: clear the stale polish-error
        // surface alongside the transcript (#859). Both reset entry points
        // intentionally parallel each other (doc-comment at the sync method).
        outcome.polishNotice = nil
      }
      // PR-4.5 #9 (Codex r5): when the kernel is already idle, `reset()` is a
      // no-op, so the kernel-state observation does NOT fire. After
      // `setTerminalReason` parked the observer on `.error`, that observer
      // would stay stuck. Driving the fan-out directly mirrors the #9 fix on
      // the error-set side.
      fireStateChangeIfNeeded()
    }
  }

  /// External-error sink (PR-4 §3.7). Cancels the kernel session and holds
  /// the message so `state` / `overlayIntent` surface `.error` until the next
  /// start / reset clears it.
  ///
  /// PR-4.5 #9: also fires `onStateChange` directly with the mapped `.error`
  /// state. The state mapper reads `lastTerminalReason`, so the *driver's*
  /// public state did change; but the kernel-state observer at
  /// `observeKernelState` only fires when `kernel.state` itself changes. When
  /// `kernel.cancel()` is a no-op (kernel already idle / terminal — common
  /// for pre-warm / mic failures routed through here), the observer never
  /// runs and the lifecycle coordinator never learns about the error. Direct
  /// fire-through ensures the error reaches the overlay / hotkey teardown
  /// path regardless of kernel-state movement.
  public func setTerminalReason(_ reason: TerminalNoticeReason) {
    kernel.cancel()
    outcome.transcript = nil
    lastTerminalReason = reason
    fireStateChangeIfNeeded()
  }

  /// #1925: whether the current start produced any terminal result, by
  /// either mechanism (`lastTerminalReason`, set directly by driver-level
  /// fallback paths, or a concluded `kernel.recordingOutcome`, set by the FSM
  /// itself). The single source of truth for "did something happen," so a
  /// start-path postcondition can tell a genuine wedge from any real
  /// conclusion without re-deriving it from `state` case by case — a check
  /// that enumerated cases (`.error`, `.advisory`, ...) would need to grow
  /// every time a new terminal shape is added; this does not.
  package var hasTerminalResult: Bool {
    lastTerminalReason != nil || kernel.recordingOutcome != nil
  }

  // MARK: HeartPathTelemetryTarget — forwards to the observer (PR-4 §3.9)

  public func handleCaptureStall(_ ctx: CaptureStallContext) {
    // Two-arm fan-out:
    //   1. observer.handleCaptureStall — routes the telemetry via
    //      `HeartPathTelemetryEmitter.stallFired(ctx:)`. Since #1810
    //      (2026-09-03) that produces an alerting Sentry error ONLY for
    //      `stall_window_elapsed`; the two zero-sample shapes are recorded by
    //      `audio.dead_mic_retire_attempted` and its breadcrumb instead.
    //   2. kernel.externalCaptureStalled — flips the kernel FSM to
    //      `failed(.captureStalled)` so the session actually stops.
    // **The arms are independent and #1810 changed only arm 1.** A `.noBuffers`
    // stall still ends the take; since #4841 capture never reports the two
    // zero-sample shapes, which STOP classifies instead.
    // PR-4b.1 dropped the kernel's direct `audioCapture.onCaptureStalled`
    // subscription; PR-4b.2 closes the loop by fanning out from this
    // App-facing entry. Without the kernel call, a real stall would
    // leave the session stuck in `.recording` (Codex review #11 r3).
    observer.handleCaptureStall(ctx)
    kernel.externalCaptureStalled(ctx)
  }

  // MARK: DEBUG

  #if DEBUG
    /// Drives the kernel's cancel unwind — the kernel-era equivalent of
    /// the old Parakeet pipeline's `forceCancelNow()`. Callable from `DebugFaultEndpoint`.
    package func forceCancelNow() async {
      kernel.cancel()
    }

    /// Test-only kernel handle. Unit tests that need to drive the kernel into
    /// a specific FSM state (e.g. force `.finalizing` to assert `.polishing`
    /// state mapping or to pin a safe-point invariant) reach `testForceTransition`
    /// through this accessor.
    // periphery:ignore - test seam
    var kernelForTesting: RecordingSessionKernel { kernel }

    /// Test-only session-context handle. Used to verify the terminal-state
    /// cleanup clears `targetApp` + `targetElement` (Div 8 of seam audit /
    /// TP:998-1000, 1128-1129, 1221-1223). The context's properties are not
    /// otherwise observable from outside the driver.
    // periphery:ignore - test seam
    var contextForTesting: KernelSessionContext { context }

    /// Test-only writer for the Escape Recovery slot (#2087).
    ///
    /// Production writes through `captureEscapeRecoveryCompletionIfNeeded()`.
    /// This seam stays because it drives the slot's own guarantees — take-once,
    /// cleared on a new session — directly, without having to stage a whole
    /// recovery to reach them.
    // periphery:ignore - test seam
    func putEscapeRecoveryCompletionForTesting(_ completion: EscapeRecoveryCompletion) {
      escapeRecoveryCompletion.put(completion)
    }

    /// Whether the slot is empty. Emptiness only, never the value: a test that
    /// could read the completion without consuming it would be exercising a
    /// capability production must not have.
    // periphery:ignore - test seam
    var escapeRecoveryCompletionIsEmptyForTesting: Bool {
      escapeRecoveryCompletion.isEmptyForTesting
    }
  #endif

  // MARK: Kernel-state observation

  /// Arm `withObservationTracking` on the kernel lifecycle tuple; the `onChange`
  /// closure hops to `@MainActor` before re-reading and re-arming (PR-4 §3.7,
  /// Gemini concurrency premise — the explicit hop is the safe pattern). #1548
  /// D1: tracks `recordingOutcome` (a conclusion lands on `.idle`) and
  /// `deliveringPhase` (the public `.transcribing → .polishing` boundary is a
  /// phase change, not a state transition) in addition to `state`. Every
  /// downstream fire dedupes (public `PipelineState` for `fireStateChangeIfNeeded`,
  /// `currentSessionID` for the ended-without-save latch), so the extra wake-ups
  /// are safe.
  private func observeKernelState() {
    withObservationTracking {
      _ = kernel.state
      _ = kernel.recordingOutcome
      _ = kernel.deliveringPhase
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        // #2087 — before anything else: a new session invalidates a completion
        // the consumer never took. The ordering is a REQUIREMENT on the capture
        // site that lands later, not an observation about one: that site must run
        // on this session's terminal, so that clearing first can never discard a
        // completion frozen moments earlier.
        self.clearEscapeRecoveryCompletionOnNewSession()
        // #2087 chunk 12: freeze THIS session's completion while the target
        // handles are still live. Must sit after the new-session clear and
        // before the config clear below — the first would discard what this
        // writes, the second nils what it reads.
        self.captureEscapeRecoveryCompletionIfNeeded()
        // #1063 PR2 — FIRST, before `clearContextConfigIfTerminalOrIdle()` nulls
        // `context.config`: capture this session's recovery id off the still-live
        // config and fire the ended-without-save signal on a fresh non-`.completed`
        // terminal. Ordering is load-bearing — the id is gone after the clear.
        self.fireSessionEndedWithoutSaveIfNeeded()
        self.clearContextConfigIfTerminalOrIdle()
        self.fireStateChangeIfNeeded()
        self.observeKernelState()
      }
    }
  }

  /// Take this session's Escape Recovery completion, if one was frozen (#2087).
  ///
  /// Called from `PipelineStateChangeDispatch.run(_:driver:to:)`, synchronously
  /// inside `DictationLifecycleCoordinator`'s `onStateChange` handling — the only
  /// window where the completion is both present and still meaningful.
  /// Destructive: a second call returns nil, which is what stops one cancelled
  /// dictation being offered back twice.
  ///
  /// `package` rather than `public`: the consumer is a first-party target in
  /// this package, and `architecture-rules.md` RULE: minimize-visibility.
  package func takeEscapeRecoveryCompletion() -> EscapeRecoveryCompletion? {
    escapeRecoveryCompletion.take()
  }

  /// Freeze this session's Escape Recovery completion (#2087, chunk 12).
  ///
  /// **The production writer the slot waited five chunks for.** Until this
  /// existed the slot was written only by a DEBUG seam, so a saved recovery
  /// never appended a row, never raised a pill and never reported a completion —
  /// every consumer was wired to a producer that did not exist, and the whole
  /// chain compiled and passed its own tests regardless.
  ///
  /// Runs BEFORE `clearContextConfigIfTerminalOrIdle()` and after the
  /// new-session clear, which is the ordering the slot's contract demands: the
  /// target app and element are nil moments later, and freezing after the clear
  /// would capture the very emptiness the payload exists to prevent.
  ///
  /// Deduped by session id for the same reason `fireSessionEndedWithoutSaveIfNeeded`
  /// is: the observation re-runs on every transition, and a completion written
  /// twice for one take is a second pill for a dictation the user already
  /// answered.
  private func captureEscapeRecoveryCompletionIfNeeded() {
    guard kernel.finalizationDisposition.isEscapeRecovery else { return }
    guard let recordingOutcome = kernel.recordingOutcome else { return }
    guard kernel.currentSessionID != escapeRecoveryCaptureSessionID else { return }
    escapeRecoveryCaptureSessionID = kernel.currentSessionID

    // `.saved` requires a durably written row to point at. Everything else is a
    // recovery that produced nothing restorable, and must NOT be able to raise
    // a pill — which the enum enforces, since only `.saved` carries a target.
    //
    // `outcome.historySaved` is the third condition and the one that is easy to
    // miss: a `.completed` terminal whose pending write THREW still carries a
    // transcript, so reading the transcript alone would announce `.saved`,
    // append a row nothing persisted, and offer a pill pointing at a file that
    // does not exist. `nothingToRestoreReason` already maps `.completed` to
    // `.saveFailed` for exactly this case; before this condition existed,
    // nothing could reach that arm.
    guard case .completed = recordingOutcome, outcome.historySaved,
      let transcript = outcome.transcript
    else {
      escapeRecoveryCompletion.put(
        .nothingToRestore(Self.nothingToRestoreReason(for: recordingOutcome)))
      return
    }
    escapeRecoveryCompletion.put(
      .saved(
        CancelUndoPayload(
          transcriptID: transcript.id,
          targetApp: context.targetApp,
          targetElement: context.targetElement,
          targetWindow: context.targetWindow,
          targetFieldWindow: context.targetFieldWindow,
          // #3437: frozen here, while this take's context is still live. The language the engine
          // reported comes from the SAVED row, never a re-read of `adapter.lastResult`, which
          // nothing guarantees still describes this take by the time Undo is pressed.
          takeFacts: InsertionTakeFacts(
            snippetFired: context.snippetExpansionFired,
            lockedLanguageCode: outcome.acceptedTranslationTarget?.rawValue
              ?? context.config?.lockedLanguageCode,
            engineDetectsLanguage: adapter.capabilities.supportsLanguageDetection,
            engineReportedLanguage: transcript.language,
            protectedSpellings: context.protectedSpellings),
          // #5005: the completion keeps the Undo offer and drops the translation fact, so the
          // fact travels to the Undo delivery here. Only finalization's translation flag sets it.
          translationFailed: outcome.polishNotice?.isTranslationFailure == true)))
  }

  /// Why a recovery ended with nothing to restore.
  ///
  /// Exhaustive on the kernel's terminal so a new one is a compile error here
  /// rather than a silent `.empty` — the reason travels into the completion
  /// event, and a wrong label is a funnel that lies about which failure the
  /// feature has.
  private static func nothingToRestoreReason(
    for outcome: RecordingOutcome
  ) -> EscapeRecoveryCompletion.NothingToRestore {
    switch outcome {
    // `.completed` reaching here means the pipeline finished but no row was
    // written — the save failed. That is the only way a completed take arrives
    // with nothing to restore.
    case .completed: return .saveFailed
    // A recovery concludes `.cancelled` only via the abandonment path: the user
    // pressed the shortcut a second time and asked for the output to go.
    case .cancelled: return .abandoned
    // Both mean "we heard nothing usable", which is `.empty` from the user's
    // side. `.asrEmptyDespiteAudio` is a distinct DIAGNOSTIC — there was audio
    // and the engine still returned nothing — but the recovery outcome the user
    // experiences is the same, and the diagnostic detail already travels on the
    // ordinary terminal telemetry rather than needing a second label here.
    case .noSpeech, .asrEmptyDespiteAudio: return .empty
    case .failed, .audioInterrupted, .asrInterrupted, .discarded, .noTransport:
      return .transcriptionFailed
    }
  }

  /// Drop an unconsumed completion when the kernel moves to a different session.
  ///
  /// Keyed by session identity rather than by state: a completion is stale
  /// exactly when the take it describes is no longer the take in progress, and
  /// no single state marks that boundary.
  private func clearEscapeRecoveryCompletionOnNewSession() {
    guard kernel.currentSessionID != escapeRecoveryCompletionSessionID else { return }
    escapeRecoveryCompletionSessionID = kernel.currentSessionID
    escapeRecoveryCompletion.clear()
  }

  private func fireStateChangeIfNeeded() {
    let mapped = state
    guard mapped != lastFiredState else { return }
    lastFiredState = mapped
    onStateChange?(mapped)
    // #1707 Phase 3 (§3.4): a transition OUT of an active phase means this
    // dictation just ended (including the normal saved-completion case,
    // which `onSessionEndedWithoutSave` never fires for) — the engine may be
    // free for a recovery pass that previously yielded.
    if !mapped.isActive { onDictationEndedForRecovery?() }
  }

  /// #1063 PR2 — fire `onSessionEndedWithoutSave` when the kernel enters a fresh
  /// non-`.completed` terminal. Reads `context.config?.recoverySessionID` BEFORE
  /// the caller's `clearContextConfigIfTerminalOrIdle()` nulls it. The latch
  /// (`lastEndedWithoutSaveObservedState`) is updated on EVERY transition so a
  /// re-armed observation can't double-fire for one terminal, while back-to-back
  /// sessions ending at the same terminal still each fire (intervening states
  /// change the latch). `.completed` is never a signal here (its durable-save
  /// callback owns cleanup); `.idle` and the transient states map to nil.
  /// `package`, not `private` (#2787): ALSO called from the factory's terminal
  /// relay, synchronously on the accepted terminal and BEFORE
  /// `onSessionTerminalAccepted` hands the engine claim to `AbandonedDecodeHold`,
  /// so spool retention is registered before the hold exists and no suspension
  /// sits between the two. The observer-Task call below stays; the session-ID
  /// latch makes the second call a no-op.
  package func fireSessionEndedWithoutSaveIfNeeded() {
    // A concluded session carries its ending on `recordingOutcome`; fire once
    // per concluded session, deduped by `currentSessionID` (NOT by state — two
    // sessions may publish an outcome with idle between them, r1 Q1.1). #1548 D1.
    guard let outcome = kernel.recordingOutcome else { return }
    guard kernel.currentSessionID != lastEndedWithoutSaveSessionID else { return }
    lastEndedWithoutSaveSessionID = kernel.currentSessionID
    let ending: RecordingRecoveryEnding?
    if case .cancelled = outcome {
      // `.cancelled` carries per-cancel PROVENANCE (user vs system/fault). The
      // KERNEL is the single authority: it latches the origin of the cancel it
      // actually ACCEPTED, first-wins, and clears it per session.
      //
      // #2087 removed a second copy that lived here. The driver used to record
      // the origin on every `cancelRecording(disposition:)` call, last-write-
      // wins, which could disagree with the kernel — a cancel the kernel
      // IGNORED (idle, the safe point, a latched exit) still overwrote the
      // driver's copy, and a fault cancel arriving behind a genuine user cancel
      // replaced it. Reading the kernel makes the two impossible to diverge,
      // rather than keeping them in step by matching latch rules in two places.
      //
      // Both origins delete under #1755 — the disposition decision lives solely
      // in the coordinator's predicate; the driver only projects the origin.
      // #2787: EXCEPT when the vendor decode this session was awaiting was still
      // running AT THE TERMINAL — the user stopped waiting, not the engine.
      // Read from the kernel's terminal-time snapshot, never from the live
      // occupancy: this fires from the observer Task, by which time another
      // workload could have claimed the engine and made "busy" true for a
      // decode that is not this session's.
      ending =
        kernel.lastTerminalStoppedWaitingForDecode
        ? .stoppedWaitingForDecode : .cancelled(kernel.lastCancelOrigin)
    } else {
      ending = Self.recoveryEnding(for: outcome, retryOutcome: kernel.asrRetryOutcome)
    }
    guard let ending else { return }
    onSessionEndedWithoutSave?(context.config?.recoverySessionID, ending)
    // #1707 Phase 3 (§3.4) — see `fireStateChangeIfNeeded()`'s twin call.
    onDictationEndedForRecovery?()
  }

  /// Project the non-`.completed` terminal `RecordingOutcome` into the narrow
  /// public `RecordingRecoveryEnding` the crash-recovery cleanup signal crosses
  /// into AppKit with (#1464). The kernel has ALREADY floored an interrupted
  /// `.discarded`/`.noSpeech`/`.failed(.noAudioCaptured)` to `.audioInterrupted`
  /// upstream (`RecordingSessionKernel.interruptedTerminalFloor`), so those reach
  /// here already as `.audioInterrupted`. Payloads are dropped — the coordinator's
  /// predicate keys only on the terminal FAMILY, never `DiscardReason`/
  /// `NoSpeechSource`, keeping the internal enum inside Pipeline. `.cancelled` is
  /// EXCLUDED (returns nil) — resolved at the fire site from the kernel's latched
  /// `lastCancelOrigin`.
  /// Also nil for `.completed` (durable save ran). Exhaustive so a new
  /// `RecordingOutcome` forces a routing decision. Internal (not private) so the
  /// split is unit-tested directly (`matcher-set-adversarial-tests`).
  ///
  /// #1707 Phase 2: `retryOutcome` defaults to `nil` so every existing call
  /// site (16 across `KernelTerminalKindTests`/`RecordingSessionKernelSalvageTests`)
  /// compiles and behaves unchanged — none of them pass a retry outcome, and
  /// all continue to get plain `.failed`. Only the ONE production call site
  /// above passes `kernel.asrRetryOutcome` explicitly. A `.failed` outcome
  /// whose retry was exhausted projects to the distinct `.asrRetryExhausted`
  /// ending (§4) as a typed diagnostic — under #1755 it AGREES with plain
  /// `.failed` on deletion (a pre-capture or never-retried `.failed`,
  /// `retryOutcome == nil`, projects to plain `.failed` and deletes too). Codex r7:
  /// `.asrInterrupted` honors the same exhausted-retry distinction, since the
  /// kernel's `interruptedTerminalFloor` can raise an exhausted-retry `.failed`
  /// into `.asrInterrupted` when an ASR-interruption salvage attempt preceded it.
  static func recoveryEnding(
    for outcome: RecordingOutcome, retryOutcome: ASRRetryOutcome? = nil
  )
    -> RecordingRecoveryEnding?
  {
    switch outcome {
    case .discarded:
      return .discarded
    case .noSpeech:
      return .noSpeech
    // #1920: its OWN ending, not reused from `.noSpeech`. The two are different
    // observations, and `shouldDeleteOnLiveEnding` must decide this one
    // explicitly rather than inherit a no-speech decision.
    case .asrEmptyDespiteAudio:
      return .asrEmptyDespiteAudio
    case .failed:
      return retryOutcome == .retryExhausted ? .asrRetryExhausted : .failed
    case .audioInterrupted:
      return .audioInterrupted
    case .asrInterrupted:
      // #1707 Codex r7: `interruptedTerminalFloor` can raise a `.failed`
      // whose retry exhausted into `.asrInterrupted` (an ASR-interruption
      // salvage attempt AND the Phase 2 retry both failed in the same
      // session) — honor the same exhausted-retry distinction here so the
      // coordinator still deletes rather than replaying audio the retry
      // already definitively gave up on.
      return retryOutcome == .retryExhausted ? .asrRetryExhausted : .asrInterrupted
    case .noTransport:
      return .noTransport
    case .cancelled, .completed:
      return nil
    }
  }

  /// Arm a SECOND, separate `withObservationTracking` for the DISPLAY-ONLY
  /// overlay refreshes whose trigger the public `PipelineState` collapses, so
  /// `observeKernelState` / `onStateChange` never sees them. Two such cases:
  ///
  /// - `deliveringPhase` flip "Transcribing…" → "Polishing…" mid-`.delivering`
  ///   (`PipelineState` collapses both to `.polishing`, #930).
  /// - `didLoadModelThisSession` flip while `.arming`: a cold model load that
  ///   STARTS mid-Arming (adapter was `.ready` at first render, then went
  ///   not-ready before the readiness check) must morph the pill `.hidden` →
  ///   `.cachingModel`. Arming ALWAYS maps to `.loadingModel`, so no
  ///   `onStateChange` re-fires and the cold load would otherwise stay invisible
  ///   until Live or failure (Codex code-diff r3 P2). The kernel stamps the flag
  ///   BEFORE `warmUp` while `adapter.readiness != .ready` (`:970-974`), so
  ///   `overlayIntent` reads the cold pill at this fire.
  /// - `takeReloadSucceeded` flip while `.stopping` (#5636): the model that loaded beside the take
  ///   is ready, so the loading words change to "Transcribing...". `.stopping` and
  ///   `.delivering(.transcribing)` share one `PipelineState`, so `onStateChange` does not fire.
  ///
  /// Two deliberate shapes:
  /// 1. Re-arm UNCONDITIONALLY via `defer`, BEFORE the state guard. The tracked
  ///    fields reset during `resetSessionState()` at the START of the next
  ///    session, while the kernel is NOT in the pushing state; if the re-arm sat
  ///    behind the guard the observation would silently die after one session.
  /// 2. Push ONLY through `onOverlayIntentChange` — never `fireStateChangeIfNeeded`
  ///    / `onStateChange`. The `PipelineState` fan-out and `ASREventRouter`
  ///    routing stay byte-identical; this channel is display-only. Level-triggered
  ///    (re-reads the CURRENT `overlayIntent`), so a coalesced fire and a late
  ///    `@MainActor` hop both push the correct overlay, which the overlay dedups
  ///    (`show(intent:)`).
  private func observeDisplayOnlyOverlay() {
    withObservationTracking {
      _ = kernel.deliveringPhase
      _ = kernel.didLoadModelThisSession
      _ = kernel.takeReloadSucceeded
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        defer { self.observeDisplayOnlyOverlay() }
        switch self.kernel.state {
        case .delivering, .arming, .stopping:
          self.onOverlayIntentChange?(self.overlayIntent)
        case .idle, .live:
          break
        }
      }
    }
  }

  /// Apply the session's frozen LLM config to the polish step. Mirrors the
  /// LLM portion of old Parakeet pipeline's `applySessionConfig(_:)`
  /// (old Parakeet pipeline). VAD + device UID portions
  /// are already handled by `RecordingSessionKernel`.
  private func applyLLMConfigToPolishStep(_ config: DictationSessionConfig) {
    steps.llmPolish.setPolish(provider: config.llmProvider, model: config.polishModelID)
    steps.llmPolish.llmModel = config.llmModel
    steps.llmPolish.cloudModelList = captureCloudModelList?()
    steps.llmPolish.fasterPolish = config.fasterPolish
    steps.llmPolish.openAIAuth = config.openAIAuth
    steps.llmPolish.polishInstructions = config.polishInstructions
    steps.llmPolish.s1Control = config.s1Control
  }

  /// Clear `context.config` + paste-target references whenever the kernel is
  /// in a "no in-flight session" state. That's the union of the 7 terminal
  /// states (per `RecordingSessionState.isTerminal` — `.completed`,
  /// `.cancelled`, `.failed`, `.noSpeech`, `.discarded`, `.audioInterrupted`,
  /// `.asrInterrupted`) plus `.idle`. Honors the old TP "nil when idle"
  /// contract that `PipelineSettingsSync` relies on for its backend-switch
  /// guard (PR-4b.2 §3.4).
  ///
  /// Also clears `context.targetApp` + `context.targetElement` for parity
  /// with the old Parakeet pipeline (TP:998-1000 / 1128-1129 / 1221-1223 —
  /// cleared after success, audio interruption, and cancel). The kernel's
  /// finalize wiring consumes both during `.finalizing`; by the time the
  /// kernel reaches a terminal state, paste has already completed.
  /// Otherwise these references can linger across sessions and surface a
  /// stale `NSRunningApplication` / `AXUIElement` to any reader between
  /// sessions.
  /// #5331: the first accepted stop's press belongs to this take; any later or ignored stop binds
  /// nothing.
  private func bindStop(accepted: Bool, _ stopToken: ModifierReleaseGate.StopToken?) {
    guard accepted, let stopToken, context.stopToken == nil else { return }
    context.stopToken = stopToken
    context.chordModifierClear?.gate?.bind(stopToken)
  }

  /// #5556: how a take reads the pairs the user blocked.
  package var readBlockedScreenPairs: @MainActor () -> Set<String> {
    get { context.readBlockedScreenPairs }
    set { context.readBlockedScreenPairs = newValue }
  }

  /// #5556: starts looking at the screen for a take with this setup. The task is the reader's.
  @discardableResult
  func beginScreenRead(
    of target: ScreenReader.Target?, for config: DictationSessionConfig
  ) -> Task<Void, Never>? {
    context.blockedScreenPairs = context.readBlockedScreenPairs()
    return context.screenReader?.begin(
      target,
      // What it finds is part of AI polish: without it the app does not look at all.
      enabled: config.screenAwareness && config.llmProvider != .none,
      skippedApps: config.screenAwarenessSkippedApps,
      namesWanted: ScreenReader.canUseNames(config),
      willReadNames: context.prepareScreenNameCheck,
      didSeeCodeNames: context.prepareCodeNameCheck)
  }

  /// #5556: the setting went off or an app was skipped; a take in progress stops using the screen.
  public func screenAwarenessChanged(enabled: Bool, skippedApps: [String]) {
    context.screenReader?.settingsChanged(enabled: enabled, skippedApps: skippedApps)
    if context.screenReader?.spelling == nil { context.rememberedNameCheck = nil }
    if context.screenReader?.codeNames == nil { context.rememberedCodeNameCheck = nil }
  }

  private func clearContextConfigIfTerminalOrIdle() {
    switch kernel.state {
    case .idle:
      // #5331 L13: the take is over; its receipt and every receipt no take owns are retired.
      context.chordModifierClear?.gate?.finishTake(context.stopToken)
      context.stopToken = nil
      // `.idle` is both pre-start and post-conclusion (#1548 D1); clearing here
      // fires once per conclusion (state returns to `.idle`) and is idempotent
      // pre-start. Paste has already completed by the time the kernel concludes.
      // Stamp the bundle id into the recording snapshot BEFORE nulling
      // `targetApp` — the lifecycle sink's snapshot read
      // (`KernelLifecycleTelemetrySink:370`) falls back to `context.targetApp`,
      // and the driver-observer can race ahead of the lifecycle observer.
      // Codex review of the Div 8 patch caught this — without the stamp,
      // terminal Sentry events would drop `target_app_bundle_id`.
      kernel.stampRecordingSnapshotTargetApp(context.targetApp?.bundleIdentifier)
      context.config = nil
      context.targetApp = nil
      context.targetElement = nil
      context.targetWindow = nil  // #3304: the recorded window ends with the recording
      context.targetFieldWindow = nil  // #3961: so does the field's recorded window
      context.screenReader?.end()
      context.rememberedNameCheck = nil
      context.rememberedCodeNameCheck = nil
    case .arming, .live, .stopping, .delivering:
      break
    }
  }

  /// Suspend until `kernel.state` reaches a terminal state. Uses
  /// `withObservationTracking` + `withCheckedContinuation` with a
  /// reference-typed resume-once latch so concurrent kernel-state changes
  /// during the suspension cannot double-resume the continuation (which would
  /// crash). The latch is `@MainActor`-isolated; every re-arm path passes
  /// through it before any work.
  ///
  /// REVIEWED_OK(#827): the signal source is the kernel's observable terminal
  /// state transition. A hang here means a lower-level kernel await failed to
  /// produce its own transition signal; the driver has no separate recovery
  /// action beyond observing the kernel state it adapts.
  private func awaitKernelTerminal() async {
    if Self.isTerminal(kernel.state) { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let latch = TerminalResumeLatch()
      armTerminalObservation(continuation: continuation, latch: latch)
    }
  }

  /// Re-armable observation arm for `awaitKernelTerminal`. Split out so the
  /// `withObservationTracking` re-arm reaches a `@MainActor`-isolated method
  /// (matches the Swift 6 idiom used by `observeKernelState()`).
  private func armTerminalObservation(
    continuation: CheckedContinuation<Void, Never>, latch: TerminalResumeLatch
  ) {
    withObservationTracking {
      _ = kernel.state
    } onChange: { [weak self, latch] in
      Task { @MainActor [weak self, latch] in
        guard let self else { return }
        guard !latch.resumed else { return }
        if Self.isTerminal(self.kernel.state) {
          latch.resumed = true
          continuation.resume()
        } else {
          self.armTerminalObservation(continuation: continuation, latch: latch)
        }
      }
    }
  }

  /// `true` when the session is NOT in flight — `.idle` is both pre-start and
  /// post-conclusion (a conclusion returns to `.idle` with the ending on
  /// `recordingOutcome`, #1548 D1). Every active state carries a nil outcome, so
  /// `state == .idle` is the exact "done / resting" predicate the old
  /// `{idle + 7 terminals}` set expressed.
  private static func isTerminal(_ s: RecordingSessionState) -> Bool {
    s == .idle
  }

  // MARK: State mapping — total, mechanical (PR-4 §3.7)

  /// Map a kernel state to the legacy `PipelineState`. Total over all 14 kernel
  /// states. `state.isActive` is `true` for every active kernel state, which
  /// the `PipelineSettingsSync` backend-switch guard depends on (§3.13).
  ///
  /// #1558: `externalReason` and the outcome map now yield a TYPED
  /// `TerminalNoticeReason`; the AppKit presenter authors the sentence, so the
  /// raw underlying-error detail (once embedded here as
  /// "Model load failed: <detail>") never reaches a user surface — it stays
  /// owned by the producer's Sentry site. `interruptionCause` selects the
  /// audio-interruption reason (#1408): nil yields `.unknownInterruption` (the
  /// neutral "Recording interrupted." line), never a disconnect claim. Only the
  /// instance `state` getter has a kernel to read the real cause from.
  // Internal (was public): the signature now names the internal
  // `RecordingOutcome` / `DeliveringPhase` types. No App-layer caller exists
  // (only same-module `state` getter + `@testable` tests); the App reads the
  // public `state` getter's `PipelineState` (#1548 D1, §2.5).
  /// #1891 — the SINGLE authority deciding whether a concluded take is a
  /// user-setup advisory rather than our failure. Called by BOTH the public
  /// `state` projection and `overlayIntent`, which is the whole point: those
  /// are independent projections, and an earlier design that changed only one
  /// of them would have updated the state and displayed nothing.
  ///
  /// Exhaustive on purpose — no `default` anywhere. A future `RecordingOutcome`
  /// or `RecordingFailureReason` case must fail the build and be classified
  /// deliberately. Silence is the right ANSWER for unrelated outcomes; letting
  /// them inherit it without a decision is not.
  ///
  /// Founder model (#1876, 2026-07-31): capture endings get exactly two
  /// customer buckets, OUR SOFTWARE and YOUR SETUP. Only the three cases below
  /// are the second bucket. `.captureStalled` (a mid-take death) deliberately
  /// stays our-software until #1578 telemetry explains it — calling it the
  /// user's setup would be a guess.
  /// `nonisolated` because it is a pure function of the outcome value and
  /// touches no driver state. Both projections call it, and keeping it off the
  /// main actor means the truth table can be tested directly.
  nonisolated static func advisoryReason(for outcome: RecordingOutcome)
    -> TerminalAdvisoryReason?
  {
    switch outcome {
    case .failed(let reason):
      switch reason {
      case .zeroSignal:
        return .zeroSignal
      case .prepareFailed, .permissionDenied, .modelWedged, .modelLoadFailed,
        .captureStartFailed, .noMicrophoneFound, .micNotResponding, .noAudioCaptured, .asrEmpty,
        .asrFailed, .asrWedged, .emptyAfterProcessing, .captureStalled:
        return nil
      }
    case .noSpeech(let source):
      switch source {
      case .vadGate:
        return .vadGateNoSpeech
      // A working microphone and a user who said nothing. Stays SILENT — they
      // already know they did not speak (founder, 2026-07-31).
      // #3834: dead air below the advisory bar (a short take, or one whose
      // peak reached the bar) is the same moment for the user and stays silent
      // too (founder, 2026-10-16).
      case .asrEmptyNoSpeech, .emptyAfterProcessing, .vadGateSilent:
        return nil
      }
    // #1923/#1925: zero audio buffers ever arrived — the same "nothing to
    // transcribe" shape as `.zeroSignal`/`.vadGate` above, not a transcription
    // failure. Own advisory case (not reusing `.zeroSignal`) to keep its
    // `no_audio_captured` telemetry identity separate from `zero_signal`'s.
    case .noTransport:
      return .noTransport
    // #1920: `.asrEmptyDespiteAudio` gets NO advisory. Audio was arriving above
    // every dead-air floor, so there is nothing to tell the user to check — the
    // genuinely-absent-audio cases above (`.zeroSignal`, `.vadGate`, `.noTransport`)
    // keep the advisory, and they are the ones that should speak.
    case .completed, .cancelled, .discarded, .audioInterrupted,
      .asrInterrupted, .asrEmptyDespiteAudio:
      return nil
    }
  }

  static func pipelineState(
    for state: RecordingSessionState,
    outcome: RecordingOutcome?,
    deliveringPhase: DeliveringPhase = .transcribing,
    externalReason: TerminalNoticeReason?,
    interruptionCause: EngineInterruptionCause? = nil
  ) -> PipelineState {
    if let externalReason {
      return .error(externalReason)
    }
    // A concluded session's public state comes from `recordingOutcome` (state
    // has returned to `.idle`, #1548 D1).
    if let outcome {
      // #1891: the advisory classification wins over the error mapping below,
      // so `.failed(.zeroSignal)` and `.noSpeech(.vadGate)` present identically
      // instead of one being an error and the other silent.
      if let advisory = advisoryReason(for: outcome) {
        return .advisory(advisory)
      }
      switch outcome {
      case .completed:
        return .complete
      // #1920: back to idle with no error state published.
      case .cancelled, .discarded, .noSpeech, .asrEmptyDespiteAudio:
        return .idle
      case .failed(let reason):
        return .error(terminalNoticeReason(for: reason))
      case .noTransport:
        return .error(.noAudioCaptured)
      case .audioInterrupted:
        return .error(terminalNoticeReason(for: interruptionCause))
      case .asrInterrupted:
        return .error(.asrInterrupted)
      }
    }
    switch state {
    case .idle:
      return .idle
    case .arming:
      return .loadingModel
    case .live:
      return .recording
    case .stopping:
      return .transcribing
    case .delivering:
      // The transcribe → polish PUBLIC boundary is the delivering sub-phase
      // `.transcribing → .finalizing(_)`. Byte-parity with the old
      // `.transcribing`-state → `.transcribing` / `.finalizing`-state →
      // `.polishing` mapping. Seam audit Div 3 (2026-05-26): the old pipeline
      // set public `.polishing` only when the polish step fired; the kernel
      // collapses both the early-finalizing (transcript save) AND polish into
      // public `.polishing`, so "Polishing..." appears a few hundred ms early
      // in MainWindow (accepted cost). `observeKernelState` now tracks
      // `deliveringPhase`, so the public flip reaches `onStateChange`; the
      // `.finalizing(.transcribing) → .finalizing(.polishing)` flip dedupes to
      // no public change. The floating overlay refreshes live via
      // `observeDisplayOnlyOverlay` (#930).
      switch deliveringPhase {
      case .transcribing:
        return .transcribing
      case .finalizing:
        return .polishing
      }
    }
  }

  /// #1558: map a kernel `RecordingFailureReason` to the typed, presentation-
  /// neutral `TerminalNoticeReason`. PURE — no telemetry side effect (this map
  /// is read from BOTH the state and overlay projections, so emitting here
  /// would double-fire; the raw error is already captured at its producer's
  /// Sentry site).
  ///
  /// #1884: the switch itself moved to `RecordingFailureReason.terminalNoticeReason`
  /// (`KernelTerminalProjections.swift`) because terminal telemetry needs the SAME
  /// answer, and two copies of a 13-arm mapping disagree silently — both values
  /// look plausible in a dashboard. This stays as the driver's named entry point
  /// so its call sites read unchanged.
  ///
  /// The old comment here said "all 12 cases"; the switch had 13 arms and has
  /// since it was written. A count in a comment that nobody re-derives is how a
  /// wrong enumeration survives — the shared projection is exhaustive with no
  /// `default`, so the compiler holds the invariant the comment was claiming.
  nonisolated static func terminalNoticeReason(for reason: RecordingFailureReason)
    -> TerminalNoticeReason
  {
    reason.terminalNoticeReason
  }

  /// #1558: map a stamped `EngineInterruptionCause` (optional) to the typed
  /// interruption reason. `nil` → `.unknownInterruption` (neutral line), the
  /// same choice the retired `InterruptionMessages` made. Exhaustive.
  nonisolated static func terminalNoticeReason(for cause: EngineInterruptionCause?)
    -> TerminalNoticeReason
  {
    switch cause {
    case .some(.deviceRemoved): return .deviceRemoved
    case .some(.engineLost): return .engineLost
    case .none: return .unknownInterruption
    }
  }
}

/// #3438: what the app gives the live dictation path about AI polish setup. The pipeline never
/// reads settings or setup facts itself: it freezes the setup at recording start through
/// `freeze`, asks `classify` whether its typed evidence confirms an unfinished setup for that
/// frozen setup, and writes a confirmed problem on the take's terminal row through
/// `recordTerminalProblem` before the row closes. After the take concludes, `ingest` receives
/// its outcome once.
public struct PolishSetupTakeHooks {
  public let freeze: @MainActor () -> PolishSetupTakeContext?
  public let classify:
    @MainActor (PolishSetupEvidence, PolishSetupTakeContext) -> PolishSetupProblemTag?
  public let recordTerminalProblem: @MainActor (String, PolishSetupProblemTag) -> Void
  /// The concluded take's outcome, whether its card may be offered now, and (#5005) the
  /// translation warning a setup-blocked Record and translate take held for that card. The
  /// receiver owns that notice: it calls `showFallbackWarning()` once unless the card renders
  /// and stays valid.
  public let ingest: @MainActor (PolishTakeOutcome, Bool, SetupCardTranslationNotice?) -> Void
  public let now: @MainActor () -> ContinuousClock.Instant

  public init(
    freeze: @escaping @MainActor () -> PolishSetupTakeContext?,
    classify:
      @escaping @MainActor (PolishSetupEvidence, PolishSetupTakeContext) ->
      PolishSetupProblemTag?,
    recordTerminalProblem: @escaping @MainActor (String, PolishSetupProblemTag) -> Void,
    ingest: @escaping @MainActor (PolishTakeOutcome, Bool, SetupCardTranslationNotice?) -> Void,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    self.freeze = freeze
    self.classify = classify
    self.recordTerminalProblem = recordTerminalProblem
    self.ingest = ingest
    self.now = now
  }
}
