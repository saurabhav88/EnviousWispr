@preconcurrency import AVFoundation
import CoreAudio
import EnviousWisprCore
import os

/// Manages audio capture from the microphone — thin coordinator over AudioInputSource backends.
///
/// Owns app-facing state (capturedSamples, audioLevel, isCapturing) and the
/// `AudioCaptureInterface` contract. Delegates all hardware interaction to the
/// active `AudioInputSource` (always `HALDeviceInputSource`, the sole backend).
///
/// **Ownership boundaries:**
/// - Sources own hardware/session/engine lifecycle, conversion, tap logic, recovery
/// - Manager owns capture state exposed to the rest of the app
/// - Manager does NOT contain conversion logic, tap logic, or route-specific recovery
@MainActor
@Observable
public final class AudioCaptureManager: AudioCaptureInterface, BluetoothPressCapture {
  /// Current recording state. `internal(set)` (not `private(set)`) solely so
  /// the #1408 A3 backstop test can arm `ingestSamples` without real hardware;
  /// production writes stay inside this file.
  public internal(set) var isCapturing = false

  /// #1844: the device the active source ACTUALLY OPENED for this attempt — the
  /// value `prepare()` returned, adopted in `adoptBoundState(_:)`. It is no
  /// longer derived from settings, and it can no longer be adopted before the
  /// bind exists: the awaited call produces it (#1317's PR #1512 froze a
  /// settings-derived device one synchronous turn BEFORE `prepare()` committed,
  /// so a HAL fallback bind — the user's explicit microphone absent, HAL opening
  /// the system default instead — produced a health verdict about a microphone
  /// the session never recorded from, or none at all).
  ///
  /// Exposed via `AudioCaptureInterface.zeroSignalDiscriminatorDevice` so the
  /// pipeline layer's STOP-time backstop reads this SAME frozen value instead of
  /// independently re-resolving (which cannot see this class's retries) — it does
  /// so AFTER capture has already ended, on a normal `stopCapture()` OR any
  /// interruption teardown path, both of which run their own cleanup BEFORE the
  /// kernel's read happens (the kernel falls through a salvageable interruption
  /// into the SAME normal stop tail that reads this).
  ///
  /// INVARIANT: no teardown path may clear this field — the next
  /// `startEnginePhase()` overwrites it for the next session, and nothing ever
  /// reads a stale cross-session value in between, so clearing it early only ever
  /// loses the CURRENT session's read (cloud review round 6 P1 caught this in
  /// `stopCapture()`; round 7 P2 caught the same class in the interruption path —
  /// audit every write site against this invariant before adding a new one). The
  /// per-attempt invalidation in `startEnginePhase()` is the ONE exception and is
  /// not a teardown: it runs before the attempt, not after it.
  ///
  /// nil means "no attempt has succeeded yet" and fails closed. It can only come
  /// from that explicit invalidation, never from a source — a successful
  /// `prepare()` cannot answer "no device" (`BoundInputDevice` is non-optional).
  private var effectiveDiscriminatorDevice: BoundInputDevice?

  public var zeroSignalDiscriminatorDevice: BoundInputDevice? { effectiveDiscriminatorDevice }

  /// #1845: derived once in `adoptBoundState`, alongside the route refresh, so
  /// no consumer re-reads the bind to answer it. See the protocol requirement
  /// for why this is not a computed projection of the property above.
  public private(set) var boundInputDeviceKind: String?

  /// #5354: the latest level and its ingest time, as ONE stored value so the
  /// two cannot disagree. Every write below assigns it; `audioLevel` reads it.
  public private(set) var audioLevelSample: AudioLevelSample = .none

  /// Current audio level (0.0 - 1.0) for waveform visualization.
  public var audioLevel: Float { audioLevelSample.level }

  /// Accumulated audio samples from the current recording.
  public private(set) var capturedSamples: [Float] = []

  /// Optional callback to forward converted audio buffers (e.g., to streaming ASR).
  /// Called on the audio thread — must be @Sendable.
  public var onBufferCaptured: (@Sendable (AVAudioPCMBuffer) -> Void)?

  /// Called on the main actor when the audio engine is interrupted (e.g., device disconnect).
  /// The pipeline should transition to an error state when this fires.
  public var onEngineInterrupted: ((EngineInterruptionCause) -> Void)?

  /// Called when service-side VAD detects sustained silence after speech.
  /// No-op for in-process capture — VAD runs in the pipeline's monitorVAD() loop instead.
  public var onVADAutoStop: (() -> Void)?

  /// #1408 A3: called on the main actor when the hard sample-count backstop
  /// trips (a normal auto-stop, never a loss — it used to fire
  /// `onEngineInterrupted(.maxDurationReached)`). The manager has already
  /// stopped appending (`isCapturing = false`, its memory protection, which
  /// holds even with a dead host); the consumer routes this into the same typed
  /// `.maxDuration` stop the graceful wall-clock cap uses.
  public var onMaxDurationReached: (() -> Void)?

  /// #1408 A3: the backstop threshold, instance-scoped so tests can inject a
  /// tiny limit (the production value is 58,560,000 samples — unreachable in a
  /// unit test). Production never touches it.
  var maxRecordingSamplesLimit: Int = AudioCaptureManager.maxRecordingSamples

  /// Optional fine-grained lifecycle signal used by the XPC service to publish
  /// phase ticks while a proxy is waiting on a lifecycle reply.
  public var onLifecycleSignal: (@Sendable (String) -> Void)? {
    didSet {
      activeSource?.onLifecycleSignal = onLifecycleSignal
    }
  }

  // MARK: - Round-4 telemetry callbacks (issue #285)

  /// Stall watchdog callback. One producer since #4841: the HAL no-buffer
  /// watchdog (forwarded from `source.onCaptureStalled`), gated by the
  /// `captureStallReported` latch so the documented at-most-once-per-session
  /// contract holds. Exact zeros never fire it.
  public var onCaptureStalled: ((CaptureStallContext) -> Void)?

  /// Fired by `resolveSource()` — initial resolution + changed-only afterwards.
  public var onRouteResolved: ((CaptureRouteDecision, _ sourceTypeChanged: Bool) -> Void)?

  /// Manager-owned capture ID claimed before a start or prewarm can take over
  /// the source (#1854). A prewarm or retry may consume an ID without arming.
  /// The ID survives source replacement: HAL's per-source `captureGeneration`
  /// resets on a new source and would collide in per-session dedup (#1543).
  /// Zero before the first claim. Never persisted or compared across launches.
  public var currentCaptureSessionID: UInt64 { captureSessionCounter }
  private var captureSessionCounter: UInt64 = 0

  /// Delegates to the active source so the pipeline can attribute Sentry
  /// events to the concrete backend (HALDeviceInput).
  /// Falls back to the cached last-known value after stopCapture tears the
  /// source down (see `cachedSourceType` rationale at field declaration).
  public var captureSourceType: String {
    activeSource?.captureSourceType ?? cachedSourceType
  }

  /// Authoritative capture-active predicate.
  public var isActivelyCapturing: Bool { isCapturing }

  /// Persistent UID of the selected input device. Empty string means system default.
  public var selectedInputDeviceUID: String = ""

  /// User override for input device. Empty string means "Auto" (smart selection enabled).
  public var preferredInputDeviceIDOverride: String = ""

  /// #2664: per-device input-channel preference (device UID -> 0-based channel),
  /// mirrored from settings by `PipelineSettingsSync` exactly as the two device
  /// fields above are. Missing UID means channel 0. Copied onto every HAL source
  /// at construction for its cold prepare, and read LIVE by `resolveSource()`'s
  /// warm-reuse check, so changing the socket for the bound device rebuilds the
  /// next recording's capture source instead of reusing a unit on the old one.
  public var inputChannelByDeviceUID: [String: Int] = [:]

  /// Hard emergency recording-duration ceiling in seconds. Prevents unbounded
  /// memory growth. MUST stay strictly above the graceful soft cap
  /// (`TimingConstants.maxRecordingDuration`, 3600s) so the graceful stop+transcribe
  /// always wins; this 60s margin keeps the hard teardown a true backstop only
  /// reached if the soft stop wedges (#1060). Raised 600→3660.
  public nonisolated static let maxRecordingDurationSeconds: Double = 3660
  /// Maximum sample count derived from maxRecordingDurationSeconds at 16kHz.
  public nonisolated static let maxRecordingSamples: Int = Int(
    maxRecordingDurationSeconds * targetSampleRate)

  /// Target format: 16kHz, mono, Float32 — required by both Parakeet and Whisper.
  public nonisolated static let targetSampleRate: Double = 16000

  /// The active capture source. Created on startEnginePhase / preWarm.
  /// Always a HALDeviceInputSource — the sole capture backend.
  private var activeSource: (any AudioInputSource)?

  /// Heartpath 5b (#1520): the source object that captured the current session,
  /// RETAINED (not `ObjectIdentifier` — an address token can alias a freshly
  /// allocated source after the captured one deallocates). Compared by `===` in
  /// `retireCapturingSource` so a stale finish can only retire the exact source it
  /// captured, never a newer take's source. Cleared the moment that source is torn
  /// down or replaced, so no torn-down source is retained past its lifetime.
  private var captureSessionSource: (any AudioInputSource)?

  /// #4934: Stop metadata preserved across a mid-interruption teardown (e.g., CoreAudio restart,
  /// sleep/wake, or warm-policy teardown) before `stopCaptureNow(sessionID:)` collects the take,
  /// keyed to `captureSessionCounter` so later sessions never read stale metadata.
  private var pendingStopMetadata: (sessionID: UInt64, metadata: CaptureStopMetadata)?

  #if DEBUG
    /// #1317 proof-bench: the single DEBUG-only all-zero injector, handed to every
    /// source on install so it can substitute digital silence at the forwarder.
    /// Compiled out of release.
    let debugZeroFillController = DebugZeroFillController()

    /// #1317 proof-bench: monotonic, manager-owned resource generation — the
    /// freshness oracle for `fresh_pipe_proven`. NOT `ObjectIdentifier(activeSource)`
    /// (rebuild destroys resources while retaining the object) and NOT the
    /// capture-session id (which advances per capture even on warm reuse). Increments
    /// only on new-source install and destructive `rebuildEngine()`.
    private(set) var debugSourceIncarnation: UInt64 = 0

    /// #1844 test seam: when set, `resolveSource()` builds its source from this
    /// closure instead of constructing a real `HALDeviceInputSource`, so the
    /// bound-device adoption tests can drive `startEnginePhase()` against a stub
    /// with a controlled `prepare()` return. Installed via
    /// `installSourceFactoryForTesting`; nil in production, always.
    /// Takes the already-resolved route decision so an armed factory can honour
    /// the user's actual device choice instead of re-reading settings — a second
    /// read there would be the stale-selection defect this whole issue avoids.
    private var debugSourceFactory: ((CaptureRouteDecision) -> any AudioInputSource)?

    /// #2594 test seam: when set, `hasSufficientDiskSpace(forSpoolAt:)` answers
    /// from this closure instead of reading the volume. The spool-predecessor
    /// tests exercise retirement behaviour, not runner disk state, so they pin
    /// this input (the answer is per PATH, so one closure can say yes to one
    /// spool and no to another): a CI failure of all five within milliseconds, writer never
    /// created, matched the preflight returning false (runner capacity was not
    /// measured). Installed via `installDiskSpaceCheckForTesting`; nil in
    /// production, always.
    private var debugDiskSpaceOverride: ((String) -> Bool)?

    /// #1317 proof-bench (DEBUG only): arm the injector from the in-process
    /// DEBUG fault endpoint (#1543). Translates the Core wire enum into the
    /// controller's associated-value `Mode` here so the injector type stays
    /// module-internal. `package` access: reachable from `DebugFaultEndpoint` in
    /// `EnviousWisprAppKit` (same SPM package).
    /// `n` is intentionally NOT validated here: the controller's range math is
    /// provably safe for any `Int`, including negatives (`zeroAfter` short-circuits
    /// on `startSeen >= threshold`; `zeroNext` guards `startSeen < budget`), so a
    /// negative budget zeroes-all or nothing but never emits a negative range.
    /// Proven by `DebugZeroFillControllerTests.negativeBudgetIsSafe`. Do not re-add
    /// an `n >= 0` guard — a Codex round claimed a crash here that does not exist.
    package func debugArmZeroFill(mode: DebugZeroFillArm.Mode, n: Int, trialID: String) {
      let controllerMode: DebugZeroFillController.Mode
      switch mode {
      case .zeroFromStart: controllerMode = .zeroFromStart
      case .zeroAfterSamples: controllerMode = .zeroAfter(threshold: n)
      case .zeroNextSamples: controllerMode = .zeroNext(budget: n)
      case .disarmed:
        debugZeroFillController.disarm()
        return
      }
      debugZeroFillController.arm(mode: controllerMode, trialID: trialID)
    }

    /// #1317 proof-bench (DEBUG only): snapshot the injector status plus the
    /// manager's monotonic source-incarnation generation (the `fresh_pipe_proven`
    /// oracle). Combines both manager-owned facts in one atomic read.
    package func debugFaultStatusSnapshot() -> DebugFaultServiceStatus {
      let s = debugZeroFillController.status()
      return DebugFaultServiceStatus(
        armed: s.armed, hit: s.hit, trialID: s.trialID, mode: s.mode,
        zeroedSampleCount: s.zeroedSampleCount, sourceIncarnation: debugSourceIncarnation,
        captureSourceType: activeSource?.captureSourceType ?? "none")
    }
  #endif

  /// Issue #285 — mirror of `activeSource.captureSourceType` captured at session
  /// start, so pipeline Sentry extras still resolve a real backend tag after
  /// `stopCapture()` synchronously tears down the source (warmEnginePolicy ==
  /// .off). Without this cache, post-stop reads fall back to `"unknown"`. (The
  /// session id no longer needs a cache — it is the manager-owned
  /// `captureSessionCounter`, which persists across teardown, #1543.)
  private var cachedSourceType: String = "unknown"

  /// #1810 twin of `cachedSourceType`: the session's pre-roll drain, snapshotted
  /// before any teardown path can nil `activeSource`, so the kernel's STOP-time
  /// classification reads the same number the live `exactZeroRun` used.
  private var cachedDrainedPreRollSampleCount: Int = 0

  /// Route resolver — pure zero-HAL snapshot classifier (#4934).
  private var routeResolver = CaptureRouteResolver()
  /// #4934: cached HAL device snapshot state supplied by `AudioDeviceList` on `@MainActor`.
  package var deviceSnapshotProvider: (@MainActor () -> DeviceSnapshotState)?

  private var currentDeviceSnapshotState: DeviceSnapshotState {
    deviceSnapshotProvider?() ?? DeviceSnapshotState(snapshot: nil, freshness: .missing)
  }

  /// #4934: cached system-default input UID when the snapshot is `.current`, nil otherwise.
  public var cachedSystemDefaultInputDeviceUID: String? {
    let state = currentDeviceSnapshotState
    guard state.freshness == .current else { return nil }
    return state.snapshot?.defaultInputDeviceUID
  }

  /// #4601: where every audio-unit call of this manager's sources runs (shared with meetings).
  var lane: AudioUnitLane = .shared
  /// #4601 §5: the token of the lane read the current resolution is waiting on, so
  /// `abandonPendingStart()` resumes that read at once instead of waiting for it to answer.
  /// A fresh token per read; cleared when the read returns.
  private var pendingReadAttempt: AudioUnitLane.Attempt?
  /// #4601 §5: when `abandonPendingStart()` last ran. A start whose press came no later than this
  /// was given up, even if it had not reached this manager yet (it was still in an earlier await,
  /// such as the engine's cache warm-up): it opens nothing when it arrives.
  private var startsAbandonedAt: ContinuousClock.Instant?

  /// Throws `CancellationError` for a start whose press (`deadline` minus the budget) was given
  /// up before it arrived here.
  private func requireNotAbandoned(_ deadline: ContinuousClock.Instant) throws {
    if isStartAbandoned(startDeadline: deadline) { throw CancellationError() }
  }
  /// #4601 §3a: a start is abandoned when `abandonPendingStart()` ran at or after its press (the
  /// deadline's origin).
  public func isStartAbandoned(startDeadline: ContinuousClock.Instant) -> Bool {
    guard let abandonedAt = startsAbandonedAt else { return false }
    return startDeadline - MicrophoneStartBudget.duration <= abandonedAt
  }
  /// #4601 whole-diff review r3: starts (`startEnginePhase`, `preWarm`) still resolving or
  /// opening. While any is in flight the Keep engine warm policy never drops the source it is
  /// opening (that open would commit into a source the manager no longer holds, and its unit
  /// would never be released); the start's own end applies the policy instead (`stopCapture`,
  /// or `releaseUnstartedCapture` for a start that never captured).
  private var startsInFlight = 0
  /// #4601 §5: the ONE manager request owner. Each `resolveSource()` mints the next value; work
  /// that resumes from an await with an older value is superseded and changes nothing.
  private var resolveRequestID: UInt64 = 0
  /// #4934: monotonic lifecycle epoch bumped on sleep/lock, wake, audio-service restart, and
  /// termination so any in-flight resolution, pre-warm, prepare, or capture start across an await
  /// cannot commit or keep a stale unit.
  public private(set) var audioLifecycleGeneration: UInt64 = 0

  /// #4934: exact immutable ownership tuple of a prepared/reused unit used to fence BOTH
  /// activation (`beginCapturePhase`) AND stale cleanup (`preWarm` / `beginCapturePhase`).
  private struct PreparedCaptureIdentity: Equatable {
    let requestID: UInt64
    let captureSessionID: UInt64
    let lifecycleGeneration: UInt64
    let unitGeneration: UInt64?
  }

  /// #4934: explicit ownership of a freshly installed cold source before `prepare()` returns.
  private struct PendingPrepareOwnership: Equatable {
    let requestID: UInt64
    let captureSessionID: UInt64
    let sourceID: ObjectIdentifier
    let lifecycleGeneration: UInt64
  }

  private var preparedCaptureIdentity: PreparedCaptureIdentity?
  private var pendingPrepareOwnership: PendingPrepareOwnership?

  /// Idle teardown timer: shuts down the warm engine after inactivity.
  private var warmEngineTeardownTask: Task<Void, Never>?

  /// How long to keep the engine warm after recording stops.
  /// Setting this property automatically reconciles with the current engine state.
  public var warmEnginePolicy: WarmEnginePolicy = .seconds30 {
    didSet {
      guard oldValue != warmEnginePolicy else { return }
      reconcileWarmEnginePolicy()
    }
  }

  /// Fast Bluetooth keeps a disabled connection, never a real microphone
  /// between takes. Use the actual committed bind, including prewarm-only
  /// opens, so a fallback to a different device keeps its normal policy.
  /// The format session holds the one set, so readiness and the sound mode always agree.
  package var fastBluetoothInputUIDs: Set<String> {
    get {
      access(keyPath: \.fastBluetoothInputUIDs)
      return lane.bluetoothFormat.enrolled
    }
    set {
      guard newValue != lane.bluetoothFormat.enrolled else { return }
      withMutation(keyPath: \.fastBluetoothInputUIDs) { lane.bluetoothFormat.enrolled = newValue }
      if idleSince != nil { reconcileWarmEnginePolicy() }
    }
  }

  /// The enrolled headsets that have no two-way mode (#5416). A press on them opens directly.
  package var ordinaryBluetoothInputUIDs: Set<String> {
    get { lane.bluetoothFormat.ordinary }
    set { lane.bluetoothFormat.ordinary = newValue }
  }

  private var effectiveWarmPolicy: WarmEnginePolicy {
    guard let bound = (activeSource as? HALDeviceInputSource)?.currentBoundInputDevice,
      bound.transportLabel == "bluetooth", let uid = bound.deviceUID, !uid.isEmpty,
      fastBluetoothInputUIDs.contains(uid)
    else { return warmEnginePolicy }
    return .off
  }

  /// When the engine entered idle-warm state. Used to recalculate remaining
  /// timeout when the policy changes mid-idle.
  private var idleSince: ContinuousClock.Instant?
  private let clock = ContinuousClock()

  /// The last route decision — for telemetry and debugging.
  private var lastRouteDecision: CaptureRouteDecision?

  /// Low-cardinality audio route label derived from the last route decision.
  public var currentAudioRoute: String {
    lastRouteDecision?.reason.coarseAudioRouteLabel ?? "unknown"
  }

  /// The resolved-route transports for the current session (#1376). FROZEN at
  /// resolve time (mirrors the proxy) — NOT a computed property, so an in-flight
  /// input-device setting change (which `PipelineSettingsSync` applies for the
  /// NEXT recording while the current source keeps its old device) cannot make a
  /// later failure-terminal telemetry read report the wrong transport. Nil
  /// before the first resolution.
  ///
  /// Telemetry-only again since #4841 (#1788 had made `effective` choose the
  /// mid-take all-zero ceiling; exact zeros no longer end a take on any route).
  public private(set) var currentResolvedRoute: ResolvedRouteTransports?

  /// Adopt a fresh route decision: freeze it plus its derived transports (using
  /// the device selection that produced THIS decision), then fire
  /// `onRouteResolved` changed-only. The single write path so `lastRouteDecision`
  /// and `currentResolvedRoute` never disagree.
  private func resolvedRouteTransports(
    for decision: CaptureRouteDecision,
    preferred: String,
    snapshotState: DeviceSnapshotState,
    actualBoundTransport: String? = nil
  ) -> ResolvedRouteTransports {
    ResolvedRouteTransports.derive(
      decision: decision,
      preferredInputDeviceIDOverride: preferred,
      actualBoundTransport: actualBoundTransport,
      snapshotState: snapshotState
    )
  }

  /// #4601 §5 / #4934: the device preference and snapshot state the adopted decision was resolved
  /// from. Both travel with `lastRouteDecision` so a later projection never mixes an earlier route
  /// reason with a newer live setting or a refreshed snapshot.
  private var lastRoutePreferredOverride = ""
  private var lastRouteSnapshotState = DeviceSnapshotState(snapshot: nil, freshness: .missing)

  private func adoptRouteDecision(
    _ decision: CaptureRouteDecision,
    preferred: String,
    snapshotState: DeviceSnapshotState,
    prior: CaptureRouteDecision?,
    actualBoundTransport: String? = nil
  ) {
    lastRouteDecision = decision
    lastRoutePreferredOverride = preferred
    lastRouteSnapshotState = snapshotState
    currentResolvedRoute = resolvedRouteTransports(
      for: decision, preferred: preferred, snapshotState: snapshotState,
      actualBoundTransport: actualBoundTransport)
    guard CaptureRouteDecision.routeResolvedChanged(from: prior, to: decision) else { return }
    onRouteResolved?(decision, prior.map { $0.sourceType != decision.sourceType } ?? false)
  }

  private func refreshResolvedRoute(actualBoundTransport: String?) {
    guard let decision = lastRouteDecision else { return }
    currentResolvedRoute = resolvedRouteTransports(
      for: decision, preferred: lastRoutePreferredOverride,
      snapshotState: lastRouteSnapshotState, actualBoundTransport: actualBoundTransport)
  }

  // MARK: - Exact-zero observation (#1317, observation-only since #4841)

  /// Per-capture-generation exact-zero counter. Fed the authoritative captured
  /// samples (drained pre-roll first) on the MainActor via `ingestSamples`, so
  /// it is never mutated from the HAL consumer thread. Reset at every fresh
  /// `beginCapturePhase`. #4841: it only observes; exact zeros never end a take.
  private var deadAirDetector = DeadAirStreamingDetector()

  /// #4841: the live exact-zero run for the silent-mic notice. Drained pre-roll
  /// is excluded from both the run length and the since-start test, so a warm
  /// microphone's ring cannot shift which threshold applies (#1810's live-capture
  /// rule, applied here).
  public var exactZeroRun: ExactZeroRun? {
    guard isCapturing else { return nil }
    return Self.exactZeroRun(
      totalSampleCount: deadAirDetector.totalSampleCount,
      consecutiveExactZeroSuffix: deadAirDetector.consecutiveExactZeroSuffix,
      drainedPreRollSampleCount: drainedPreRollSampleCount)
  }

  /// Pure so the pre-roll boundary cases unit-test without opening hardware. `package`:
  /// the kernel applies the same pre-roll rule to the complete recording at stop (#5606).
  nonisolated package static func exactZeroRun(
    totalSampleCount: Int, consecutiveExactZeroSuffix: Int, drainedPreRollSampleCount: Int
  ) -> ExactZeroRun {
    let liveCount = max(0, totalSampleCount - max(0, drainedPreRollSampleCount))
    let liveSuffix = min(consecutiveExactZeroSuffix, liveCount)
    return ExactZeroRun(
      sampleCount: liveSuffix, sinceTakeStart: liveCount > 0 && liveSuffix == liveCount)
  }

  /// Clamped pre-roll drain for this capture session, and the clamp is the point.
  /// `AudioInputSource.drainedPreRollSampleCount` is typed `Int`, so a stub or a
  /// future conformer can return a negative; a negative would count pre-roll as
  /// live capture, which is the one direction #1810 promises is impossible. Read
  /// through this property, never the source's raw value.
  ///
  /// Falls back to `cachedDrainedPreRollSampleCount` for the same reason
  /// `captureSourceType` falls back to `cachedSourceType`: `stopCapture()`'s
  /// `activeSource == nil` early return, and the `warmEnginePolicy == .off` teardown,
  /// both leave the STOP-time reader with no source to ask.
  public var drainedPreRollSampleCount: Int {
    max(0, activeSource?.drainedPreRollSampleCount ?? cachedDrainedPreRollSampleCount)
  }

  #if DEBUG
    /// One-shot per capture generation so the zero-prefix line is emitted once,
    /// not on every subsequent batch. Reset in `beginCapturePhase`.
    private var didLogZeroPrefixThisSession = false
  #endif

  /// The latch the HAL no-buffer watchdog checks-and-sets before calling
  /// `onCaptureStalled`, so the callback's documented at-most-once-per-session
  /// contract holds. Reset per session in `beginCapturePhase`. #4841: the only
  /// remaining stall producer; exact zeros never report a stall.
  private var captureStallReported = false

  // MARK: - Crash-recovery spool state (#1063; ported in-process at C1 #1543)

  /// The live spool writer, built from the recovery directive at
  /// `beginCapturePhase` and fed the authoritative captured samples on a poll
  /// loop. nil when recovery is off / failed to arm. MainActor-confined.
  private var recoverySpoolWriter: RecoverySpoolWriter?
  private var terminationSpoolFlushDone: DispatchSemaphore?
  /// #1807 — the SAME session's plain id, captured at writer-creation time and
  /// cleared alongside `recoverySpoolWriter`. Read at finalize time instead of
  /// re-deriving "whichever session is current" — closes the stale-completion
  /// hazard where a late ack must resolve against the writer it actually
  /// belonged to, never the manager's current session.
  private var recoverySpoolWriterSessionID: String?
  /// #1807 — fired exactly once per take that ever reached
  /// `startRecoverySpooling`, meaning "this session's writer (if any) can never
  /// write to its spool again." Fires for the no-writer cases too (decode
  /// failure, disabled directive, low-disk refusal), not only after a real
  /// writer finalizes. Set by the composition root; nil in every existing
  /// caller and test, so unwired behavior is unchanged.
  public var onRecoveryWriterQuiescent: (@MainActor @Sendable (String) -> Void)?
  /// Poll task feeding new captured samples to the writer. Cancelled on stop.
  private var recoveryFeedTask: Task<Void, Never>?
  /// High-water mark of `capturedSamples` already handed to the writer, so the
  /// clean-stop tail is `captureResult.samples[recoveryFedSampleCount...]`.
  private var recoveryFedSampleCount: Int = 0
  /// Single-finalize guard across the clean-stop vs low-disk race (the writer
  /// is also idempotent; this avoids even queuing the second call).
  private var recoveryFinalized: Bool = false
  private var volumeSpaceCache = VolumeSpaceCache.shared
  private var recoveryMinDiskGeneration: UInt64?

  public init() {}

  package func registerSpeakerIntent(takeID: String, permission: RevocableStartPermission?) {
    lane.bluetoothFormat.speakerStarted(takeID, permission: permission)
  }

  package func endSpeakerIntent(takeID: String) {
    lane.bluetoothFormat.speakerHandedOff(takeID)
  }

  #if DEBUG
    package func armBluetoothCancellationTrial() -> Bool {
      !isCapturing && activeSource?.hasCommittedUnit != true &&
        lane.bluetoothFormat.armCancellationTrial()
    }
  #endif

  // MARK: - AudioCaptureInterface

  public func startEnginePhase(startDeadline: ContinuousClock.Instant) async throws {
    try await startEnginePhase(startDeadline: startDeadline, permission: nil)
  }

  package func startEnginePhase(
    startDeadline: ContinuousClock.Instant, permission: RevocableStartPermission?
  ) async throws {
    // #1844: invalidate FIRST, so a throwing `prepare()` cannot leave a prior
    // session's device observable. Safe against the #1317 round-6 invariant
    // because a new `startEnginePhase()` requires the kernel to be `.idle`,
    // reached only through `finishTerminal` — after the stop-time read.
    effectiveDiscriminatorDevice = nil
    // #4601 whole-diff review r3: this attempt's attribution starts empty BEFORE the first wait,
    // so a start that fails in resolution (an unanswered route read, a stuck lane) reports an
    // unknown source, never the previous take's.
    latestInputResolutionAttempt = nil
    currentInputResolutionSource = nil
    // #4601 whole-diff review r3: a start is in flight until this returns or throws (see
    // `startsInFlight`).
    startsInFlight += 1
    defer { startsInFlight -= 1 }
    // Re-evaluate route on every recording start — BT state may have changed.
    onLifecycleSignal?("manager_resolve_source_entered")
    try requireNotAbandoned(startDeadline)
    let resolved = try await resolveSource(deadline: startDeadline)
    let source = resolved.source
    source.onLifecycleSignal = onLifecycleSignal
    onLifecycleSignal?("manager_prepare_entered")
    let warmIdentityBeforePrepare = resolved.reusedWarm ? preparedCaptureIdentity : nil
    let expectedPending =
      resolved.reusedWarm
      ? nil
      : PendingPrepareOwnership(
        requestID: resolved.request,
        captureSessionID: resolved.captureSessionID,
        sourceID: ObjectIdentifier(source),
        lifecycleGeneration: resolved.lifecycleGeneration)
    let bound: BoundInputDevice
    do {
      // The awaited call PRODUCES the value adopted below: the ordering #1844
      // existed to fix is now a data dependency, not a convention. #4601: it returns only while
      // `request` is still current, and the adoption is synchronous after it.
      bound = try await prepareAndAttribute(
        source, request: resolved.request, lifecycleGeneration: resolved.lifecycleGeneration,
        permission: resolved.reusedWarm ? nil : permission)
    } catch {
      if let expectedPending, pendingPrepareOwnership == expectedPending {
        pendingPrepareOwnership = nil
        if activeSource === source, audioLifecycleGeneration != resolved.lifecycleGeneration {
          activeSource = nil
          clearCaptureSessionSource(ifMatching: source)
        }
      }
      throw error
    }
    if resolved.reusedWarm {
      let returnedUnitGen = (source as? HALDeviceInputSource)?.liveGeneration
      guard let expected = warmIdentityBeforePrepare, preparedCaptureIdentity == expected else {
        throw CancellationError()
      }
      if activeSource === source, audioLifecycleGeneration != expected.lifecycleGeneration {
        // #4934: retire the ACTUAL unit `prepare()` returned (which may be a newly cold-opened
        // replacement if the warm unit died between `resolveSource` and `prepare()`).
        (source as? HALDeviceInputSource)?.retireIfMatching(unitGeneration: returnedUnitGen)
        preparedCaptureIdentity = nil
        activeSource = nil
        clearCaptureSessionSource(ifMatching: source)
        throw CancellationError()
      }
      guard activeSource === source,
        resolveRequestID == expected.requestID,
        captureSessionCounter == expected.captureSessionID
      else {
        throw CancellationError()
      }
      if returnedUnitGen != expected.unitGeneration {
        preparedCaptureIdentity = PreparedCaptureIdentity(
          requestID: expected.requestID,
          captureSessionID: expected.captureSessionID,
          lifecycleGeneration: expected.lifecycleGeneration,
          unitGeneration: returnedUnitGen)
      }
    } else {
      _ = try confirmColdPrepareOwnership(
        source: source,
        request: resolved.request,
        captureSessionID: resolved.captureSessionID,
        lifecycleGeneration: resolved.lifecycleGeneration)
    }
    // #4934: publish returned bind attribution ONLY after ownership & lifecycle confirmation.
    currentInputResolutionSource = bound.resolutionSource
    adoptBoundState(bound)
    onLifecycleSignal?("manager_prepare_completed")
  }

  /// #4934: confirms ownership of a freshly cold-prepared source before stabilization or
  /// bound-state publication. Retires the exact returned unit if sleep/lock/wake/ServiceRestarted
  /// advanced `audioLifecycleGeneration` while `prepare()` was parked and this attempt still owns
  /// it; exits without retiring if a newer request already superseded or adopted the source.
  private func confirmColdPrepareOwnership(
    source: any AudioInputSource,
    request: UInt64,
    captureSessionID: UInt64,
    lifecycleGeneration: UInt64
  ) throws -> PreparedCaptureIdentity {
    let returnedUnitGen = (source as? HALDeviceInputSource)?.liveGeneration
    let expectedPending = PendingPrepareOwnership(
      requestID: request,
      captureSessionID: captureSessionID,
      sourceID: ObjectIdentifier(source),
      lifecycleGeneration: lifecycleGeneration)
    let ownsReturnedUnit = activeSource === source && pendingPrepareOwnership == expectedPending
    guard ownsReturnedUnit else {
      throw CancellationError()
    }
    pendingPrepareOwnership = nil
    if audioLifecycleGeneration != lifecycleGeneration {
      (source as? HALDeviceInputSource)?.retireIfMatching(unitGeneration: returnedUnitGen)
      preparedCaptureIdentity = nil
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      throw CancellationError()
    }
    let identity = PreparedCaptureIdentity(
      requestID: request,
      captureSessionID: captureSessionID,
      lifecycleGeneration: lifecycleGeneration,
      unitGeneration: returnedUnitGen)
    preparedCaptureIdentity = identity
    return identity
  }

  // MARK: - #1714: input-resolution attribution

  /// The latest COLD attempt, kept because a THROWING prepare returns no bind at
  /// all — without this, a resolution or bind failure could never be attributed.
  private var latestInputResolutionAttempt: FinalizedInputResolutionAttempt?

  /// #1714: the outbound observer, installed once by the composition root so
  /// this module never imports Services. Separate from the SOURCE-level
  /// callback above, which the manager consumes for its own state — one
  /// callback cannot serve both without the manager losing ownership.
  ///
  /// Synchronous, nonthrowing, observation-only.
  package var onFinalizedInputResolutionAttempt:
    (@MainActor (InputResolutionAttemptTelemetry) -> Void)?

  /// #1714: forward the RETAINED attempt, never the callback argument.
  ///
  /// Reading `latestInputResolutionAttempt` rather than the parameter is
  /// deliberate: it makes the manager's own state the single authority for what
  /// gets reported, so an emitted event can never describe an attempt the
  /// manager did not itself record.
  private func forwardLatestInputResolutionAttempt() {
    guard let attempt = latestInputResolutionAttempt else { return }
    onFinalizedInputResolutionAttempt?(InputResolutionAttemptTelemetry(attempt))
  }

  /// WHY the current session's microphone was chosen. Manager-owned writes only.
  public private(set) var currentInputResolutionSource: String?

  /// The ONE place a source is prepared (#1714). Both production call sites —
  /// recording start and pre-warm — route through here so the clear, the
  /// callback wiring, retention across a throw, and successful-bind adoption
  /// cannot drift apart.
  ///
  /// Ordering is the whole point, and it is this:
  ///   1. clear BOTH prior facts, so a failure can never expose a previous
  ///      session's answer;
  ///   2. install the callback, which stores the attempt SYNCHRONOUSLY — that is
  ///      what survives a throw;
  ///   3. on success, the RETURNED BIND wins over the callback's provisional
  ///      value (`RULE: read-the-bind-prepare-returned-never-re-derive-it`), and
  ///      it is also the only source of truth on the warm path, which fires no
  ///      callback at all.
  private func prepareAndAttribute(
    _ source: any AudioInputSource,
    request: UInt64,
    lifecycleGeneration: UInt64, permission: RevocableStartPermission?
  ) async throws -> BoundInputDevice {
    // #4601 §5 / #4934: `request` and `lifecycleGeneration` are carried from the resolution that
    // produced `source`. A superseded or lifecycle-invalidated attempt reports its own telemetry
    // row once, but never adopts stale attribution into current manager state.
    try requireCurrent(request)
    guard lifecycleGeneration == audioLifecycleGeneration else { throw CancellationError() }
    latestInputResolutionAttempt = nil
    currentInputResolutionSource = nil
    let sourceID = ObjectIdentifier(source)
    source.onInputResolutionAttemptFinalized = { [weak self] attempt in
      guard let self else { return }
      // Capture `sourceID` by value (never strong `source`) to avoid a retain cycle on `source`.
      let stillCurrentOwner =
        request == self.resolveRequestID
        && lifecycleGeneration == self.audioLifecycleGeneration
        && self.activeSource.map({ ObjectIdentifier($0) }) == sourceID
      guard stillCurrentOwner else {
        // Superseded or lifecycle-invalidated: report its own row once, adopt nothing.
        self.onFinalizedInputResolutionAttempt?(InputResolutionAttemptTelemetry(attempt))
        return
      }
      self.latestInputResolutionAttempt = attempt
      // Provisional: nil when resolution selected nothing, which is honest —
      // there is no device to attribute. The confirmed returned bind overwrites this in the caller.
      self.currentInputResolutionSource = attempt.resolution?.resolutionSource?.rawValue
      // The manager's own state is stored FIRST, so an external observer can
      // never see the manager mid-update.
      self.forwardLatestInputResolutionAttempt()
    }
    let bound: BoundInputDevice
    do {
      (source as? HALDeviceInputSource)?.formatPermission = permission
      bound = try await source.prepare()
    } catch {
      // #4934: if sleep, lock, wake, ServiceRestarted, or a newer start invalidated this pending
      // open before `prepare()` failed or timed out, normalize the stale error to cancellation so
      // neither Toggle nor PTT surfaces a false microphone error.
      if request != resolveRequestID || lifecycleGeneration != audioLifecycleGeneration {
        throw CancellationError()
      }
      throw error
    }
    guard request == resolveRequestID else { throw CancellationError() }
    return bound
  }

  /// #1844: the ONE place the manager adopts post-bind facts. Takes the value, not
  /// the source, so there is nothing to downcast and no way to read a stale bind.
  private func adoptBoundState(_ bound: BoundInputDevice) {
    effectiveDiscriminatorDevice = bound
    boundInputDeviceKind = AudioDeviceEnumerator.builtInInputKind(forUID: bound.deviceUID)
    refreshResolvedRoute(actualBoundTransport: bound.transportLabel)
  }

  /// In-process capture path. `recoveryPayload` is an opaque encoded
  /// `RecoverySpoolDirective`; when present and enabled it arms the
  /// crash-recovery spool limb (ported in-process at the C1 XPC collapse,
  /// #1543 — the helper used to own this). Fail-open: any decode/preflight
  /// failure leaves recovery off and capture byte-identical.
  public func beginCapturePhase(recoveryPayload: Data?) async throws
    -> AsyncStream<AVAudioPCMBuffer>
  {
    try await beginCapturePhase(recoverySessionID: nil, recoveryPayload: recoveryPayload)
  }

  /// #1807 — real implementation, overriding the protocol's forwarding
  /// default. `recoverySessionID` is the plain id the kernel mints alongside
  /// `recoveryPayload` from the same arm; threading it in separately lets
  /// `startRecoverySpooling` acknowledge "no writer will ever exist" even when
  /// the payload fails to decode.
  public func beginCapturePhase(
    recoverySessionID: String?, recoveryPayload: Data?
  ) async throws -> AsyncStream<AVAudioPCMBuffer> {
    // #1807 round 2: this function has two exits before `startRecoverySpooling`
    // below — the `activeSource` guard right here, and `source.startCapture()`
    // throwing further down. A `defer` covers both (and any future one) without
    // needing to touch each site: if we leave this function having never
    // reached `startRecoverySpooling`, and the coordinator armed this id, tell
    // it directly rather than leaving its join waiting on an ack that can now
    // never arrive from inside `startRecoverySpooling` itself.
    var reachedRecoverySpooling = false
    defer {
      if !reachedRecoverySpooling, let recoverySessionID {
        recoveryCaptureDidNotStart(recoverySessionID: recoverySessionID)
      }
    }
    guard let source = activeSource else {
      throw AudioError.formatCreationFailed(
        source: "AudioCaptureManager.beginCapturePhase.no_active_source")
    }
    // #4934: capture exact immutable ownership tuple BEFORE `await source.startCapture()` and
    // verify it matches live manager & unit state before mutating samples or starting capture.
    guard let expected = preparedCaptureIdentity,
      expected.requestID == resolveRequestID,
      expected.captureSessionID == captureSessionCounter,
      expected.lifecycleGeneration == audioLifecycleGeneration
    else {
      throw CancellationError()
    }
    if let halSource = source as? HALDeviceInputSource,
      expected.unitGeneration != halSource.liveGeneration
    {
      // #4934: never drop a live unit unretired if generation diverged unexpectedly.
      halSource.retireIfMatching(unitGeneration: halSource.liveGeneration)
      preparedCaptureIdentity = nil
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      throw AudioError.formatCreationFailed(
        source: "AudioCaptureManager.beginCapturePhase.unit_stopped")
    }

    // #1579: retire any predecessor spool FIRST — before the sample reset below
    // and before the `await source.startCapture()` further down. Two reasons, and
    // the order matters for both. During that await an unstopped predecessor's
    // feed still sees `isCapturing == true` and could reach the new take's
    // buffer; and `capturedSamples` is cleared on the very next line, so anything
    // the predecessor's 1s poll had not yet consumed would be unrecoverable if
    // this ran afterwards (cloud review P2 — the previous placement was below the
    // reset while its own comment claimed otherwise).
    retirePredecessorRecoverySpool()

    // Pre-allocate sample buffer
    capturedSamples = []
    capturedSamples.reserveCapacity(16000 * 30)
    audioLevelSample = .none

    // Reset per-session exact-zero + stall-latch state (#1317 / #1543).
    deadAirDetector = DeadAirStreamingDetector()
    // #1810: the previous session's drain must not count as this one's pre-roll.
    cachedDrainedPreRollSampleCount = 0
    pendingStopMetadata = nil
    captureStallReported = false
    #if DEBUG
      didLogZeroPrefixThisSession = false
    #endif

    // Wire source callbacks → manager state.
    // Source identity check prevents stale callbacks from a replaced source
    // (e.g., pre-warm source replaced by startEnginePhase) from modifying state.
    let sourceID = ObjectIdentifier(source)
    source.onSamples = { [weak self] samples, level in
      Task { @MainActor in
        guard let self, self.isCapturing,
          self.activeSource.map({ ObjectIdentifier($0) }) == sourceID
        else { return }
        self.ingestSamples(samples, level: level)
      }
    }
    source.onBufferCaptured = onBufferCaptured
    // (The `ingestSamples` body lives below `stopCapture()` — extracted so the
    // #1408 A3 backstop is unit-testable with an injected `maxRecordingSamplesLimit`.)
    // #1408: the SOURCE names the cause; the manager only forwards it. This used
    // to be inferred from the source's class, which cannot distinguish a device
    // that was verified gone (`.deviceRemoved`) from a source that merely failed
    // to recover (`.engineLost`). Only the source runs the
    // `kAudioDevicePropertyDeviceIsAlive` check, so only the source can answer.
    // Passing the cause as a parameter also means the closure captures no
    // `source` reference at all.
    source.onInterrupted = { [weak self] cause in
      guard let self,
        self.activeSource.map({ ObjectIdentifier($0) }) == sourceID
      else { return }
      self.isCapturing = false
      // #1317 (cloud review P2, round 7): NOT cleared here — see the
      // field's doc comment. A teardown-time clear here can race the
      // kernel's STOP-time read the same way `stopCapture()` did (round 6
      // P1): the kernel falls through interruption exits into the SAME
      // normal stop tail when the interruption's audio is salvageable.
      self.audioLevelSample = .none
      self.onEngineInterrupted?(cause)
    }

    // Forward heart-path telemetry callbacks (issue #285) — direct capture
    // mode must surface the same stall signals
    // the XPC proxy already exposes. Stale callbacks from a replaced source
    // are rejected via the sourceID guard.
    source.onCaptureStalled = { [weak self] ctx in
      guard let self,
        self.activeSource.map({ ObjectIdentifier($0) }) == sourceID,
        !self.captureStallReported
      else { return }
      self.captureStallReported = true
      // #1543 (Codex review P2): the HAL source stamps its per-instance
      // generation and a coarse `route: "hal_device_input"`. Overlay the
      // manager's app-lifetime session id (so dedup + `isCurrentSession` see the
      // manager's unique id) and the frozen route decision
      // (so built-in vs Bluetooth stalls bucket correctly with transport detail).
      self.onCaptureStalled?(self.enrichStallContext(ctx))
    }

    source.onLifecycleSignal = onLifecycleSignal
    onLifecycleSignal?("manager_start_capture_entered")
    let stream: AsyncStream<AVAudioPCMBuffer>
    do {
      stream = try await source.startCapture()
    } catch {
      if preparedCaptureIdentity == expected, activeSource === source, !source.hasCommittedUnit {
        preparedCaptureIdentity = nil
        activeSource = nil
        clearCaptureSessionSource(ifMatching: source)
      }
      throw error
    }
    // #4934: separate lifecycle cleanup vs activation predicates after `await source.startCapture()`:
    // 1) Lifecycle cleanup: ONLY if nobody else adopted the unit (`preparedCaptureIdentity == expected`
    //    and `activeSource === source`) AND a lifecycle event invalidated it, retire the exact unit
    //    generation — even if a newer request had bumped counters while probing and abandoned before
    //    adopting. If a newer request adopted the unit (`preparedCaptureIdentity != expected`), never
    //    retire it!
    if preparedCaptureIdentity == expected, activeSource === source,
      audioLifecycleGeneration != expected.lifecycleGeneration
    {
      if let halSource = source as? HALDeviceInputSource {
        halSource.retireIfMatching(unitGeneration: expected.unitGeneration)
      } else {
        source.rebuild()
      }
      preparedCaptureIdentity = nil
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      throw CancellationError()
    }
    // 2) Activation: requires BOTH unchanged `preparedCaptureIdentity == expected` AND matching live
    //    counters (`resolveRequestID`, `captureSessionCounter`), unchanged `audioLifecycleGeneration`,
    //    and same `activeSource` (else stale/reset → CancellationError). If the current request's own
    //    prepared unit stopped abnormally in the meantime, surface a real capture-start failure.
    guard preparedCaptureIdentity == expected,
      resolveRequestID == expected.requestID,
      captureSessionCounter == expected.captureSessionID,
      audioLifecycleGeneration == expected.lifecycleGeneration,
      activeSource === source
    else {
      throw CancellationError()
    }
    if let halSource = source as? HALDeviceInputSource,
      expected.unitGeneration != halSource.liveGeneration
    {
      // #4934: never drop a live unit unretired if generation diverged unexpectedly.
      halSource.retireIfMatching(unitGeneration: halSource.liveGeneration)
      preparedCaptureIdentity = nil
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      throw AudioError.formatCreationFailed(
        source: "AudioCaptureManager.beginCapturePhase.unit_stopped")
    }
    onLifecycleSignal?("manager_start_capture_completed")
    isCapturing = true
    captureSessionSource = source  // heartpath 5b: retain the object that owns this session
    // Crash-recovery limb: arm the spool from the directive AFTER capture is
    // live (the feed loop guards on `isCapturing`). Fail-open — never throws,
    // never gates the returned stream (heart path is byte-identical).
    reachedRecoverySpooling = true
    startRecoverySpooling(recoverySessionID: recoverySessionID, payload: recoveryPayload)
    #if DEBUG
      // Bake-off manager-side evidence companion (#1377 §3.5): pairs the app's
      // REQUEST (backend + requested device) with each source's own
      // `CAPTURE_EVIDENCE` (actual bound device). Capture is in-process, so
      // `captureSourceType` is always the real backend.
      // #1844 instance 3: the REQUESTED device is the one HAL was actually
      // handed — `CaptureRouteResolver`'s `effectiveDeviceUID`, written on both
      // `resolveSource()` branches. The old expression read the raw settings
      // pair, which is not what the source receives, so the manager's evidence
      // line could disagree with the source's own on the very fallback case
      // this issue is about.
      let requestedUID = lastRouteDecision?.effectiveDeviceUID ?? ""
      Self.btRouteLog(
        "CAPTURE_EVIDENCE [manager] backend=\(source.captureSourceType) requestedUID=\(requestedUID.isEmpty ? "auto" : requestedUID) generation=\(source.captureGeneration)"
      )
    #endif
    // Mirror source backend tag so pipeline-layer Sentry extras still resolve
    // after stopCapture tears `activeSource` down synchronously.
    cachedSourceType = source.captureSourceType
    cachedDrainedPreRollSampleCount = max(0, source.drainedPreRollSampleCount)
    return stream
  }

  // periphery:ignore - protocol conformance (AudioCaptureInterface); convenience for single-phase callers
  public func startCapture() async throws -> AsyncStream<AVAudioPCMBuffer> {
    guard !isCapturing else {
      return AsyncStream { $0.finish() }
    }
    // #4601 §3a: a single-phase caller has no earlier press, so its start begins here.
    try await startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
    return try await beginCapturePhase()
  }

  public func stopCapture(sessionID: UInt64) async -> CaptureResult {
    stopCaptureNow(sessionID: sessionID)
  }

  private func stopCaptureNow(sessionID: UInt64) -> CaptureResult {
    // #1579/#1854: check ownership before touching samples or the source.
    // Preparation claims the ID before arming, so a prepared take can stop
    // its own source and a stale stop cannot deactivate it.
    guard sessionID == captureSessionCounter else {
      Self.btRouteLog("Stop skipped: stale capture session")
      return CaptureResult(samples: [])
    }

    guard let source = activeSource else {
      let stopMetadata =
        pendingStopMetadata?.sessionID == sessionID ? pendingStopMetadata?.metadata : nil
      pendingStopMetadata = nil
      let samples = capturedSamples
      capturedSamples = []
      // #1579 (defect 1c): finalize the spool HERE too. This early return used to
      // skip `stopRecoverySpooling` entirely, leaving an armed spool with no
      // terminal marker. Reachable in production: an engine interruption clears
      // `isCapturing` without clearing `activeSource`, the user then switches
      // "Keep engine warm" off, reconciliation is now permitted and tears the
      // source down — and the kernel's stop lands here. `RecoverySpoolStore`
      // scans every file without requiring a marker and the replayer accepts a
      // truncated prefix, so the leftover could be replayed as a real recording.
      // Only best-effort deletion on the live ending masked it, and that does not
      // run if the process dies first. Reached only after the identity fence, so
      // this is always THIS session's spool. Idempotent via `recoveryFinalized`.
      stopRecoverySpooling(tail: samples)
      return CaptureResult(samples: samples, metadata: stopMetadata)
    }

    // Snapshot the backend tag BEFORE any teardown path so the pipeline's
    // post-stop Sentry extras still resolve when warmEnginePolicy == .off nils
    // activeSource synchronously (#285).
    cachedSourceType = source.captureSourceType
    cachedDrainedPreRollSampleCount = max(0, source.drainedPreRollSampleCount)
    // #1434: capture-health snapshot must ALSO precede teardown — with
    // warmEnginePolicy == .off, scheduleWarmEngineTeardown() below destroys
    // the render context this reads from.
    let fallbackMetadata =
      pendingStopMetadata?.sessionID == sessionID ? pendingStopMetadata?.metadata : nil
    pendingStopMetadata = nil
    let stopMetadata = source.captureStopMetadata ?? fallbackMetadata

    if let run = exactZeroRun, run.sampleCount >= AudioConstants.minimumTranscriptionSamples {
      lane.bluetoothFormat.dictationEndedSilent()
    }
    isCapturing = false
    // #1317 (cloud review P1, round 6): do NOT clear `effectiveDiscriminatorDevice`
    // here — the kernel's STOP-time backstop reads `zeroSignalDiscriminatorDevice`
    // AFTER this `stopCapture()` call returns. The next `startEnginePhase()`
    // already invalidates and re-adopts it for the next session.
    audioLevelSample = .none

    // Deactivate capture but keep engine warm. The tap stays installed and the
    // pre-roll ring buffer continues capturing audio. On the next recording,
    // prepare() sees the engine is already running and skips startup.
    // This eliminates first-word clipping by ensuring the ring buffer has
    // audio from before the user pressed the key.
    onLifecycleSignal?("manager_deactivate_capture_entered")
    source.deactivateCapture()
    onLifecycleSignal?("manager_deactivate_capture_completed")

    // Keep activeSource alive — resolveSource() will reuse it if still running.
    // BT state changes are handled by resolveSource() re-evaluating the route.

    // Schedule full teardown after idle period. Engine stays warm for rapid-fire
    // dictation but doesn't run indefinitely.
    scheduleWarmEngineTeardown()

    // Samples accumulated via onSamples callback -> manager.capturedSamples.
    // In-process path returns empty vadSegments; pipeline owns its own SilenceDetector.
    let samples = capturedSamples
    capturedSamples = []

    // Crash-recovery limb (AFTER the authoritative result is frozen so it never
    // delays delivery): append the tail beyond what the poll loop fed, then
    // finalize with the clean marker. Uses `samples`, never the now-cleared
    // live buffer. Fail-open. (#1543)
    stopRecoverySpooling(tail: samples)
    return CaptureResult(samples: samples, metadata: stopMetadata)
  }

  /// Append a batch of converted samples and enforce the hard sample-count
  /// backstop (#1408 A3). Extracted from the `onSamples` wiring so the backstop
  /// is unit-testable with an injected `maxRecordingSamplesLimit`; the wiring
  /// closure owns the source-identity check, this owns the state change.
  ///
  /// The backstop is the LAST-DITCH memory protection behind the graceful
  /// 3600s wall-clock cap (`VADMonitorLoop`, host-side): it stops appending
  /// locally (`isCapturing = false` — the closure's guard goes quiet, so the
  /// callback fires at most once) even when the host that would drive a normal
  /// stop is gone, then signals a NORMAL `.maxDuration` stop through
  /// `onMaxDurationReached` — never an engine interruption; no cause is
  /// stamped, no loss is claimed. A later `stopCapture()` still returns the
  /// accumulated samples (it has no `isCapturing` guard).
  func ingestSamples(_ samples: [Float], level: Float) {
    guard isCapturing else { return }
    audioLevelSample = AudioLevelSample(
      level: level, capturedAt: ProcessInfo.processInfo.systemUptime)
    capturedSamples.append(contentsOf: samples)
    // #1317 (#1543), observation-only since #4841: the exact-zero counter runs
    // on the same MainActor-isolated authoritative samples that accumulate above.
    feedDeadAirDetector(samples)
    if capturedSamples.count >= maxRecordingSamplesLimit {
      isCapturing = false
      audioLevelSample = .none
      Task {
        await AppLogger.shared.log(
          "Max recording duration reached (\(Self.maxRecordingDurationSeconds)s) — auto-stopping",
          level: .info, category: "Audio"
        )
      }
      onMaxDurationReached?()
    }
  }

  public func rebuildEngine() {
    guard let source = activeSource else { return }
    rebuildActiveSource(source)
  }

  /// Heartpath 5b (#1520): retire the source that captured `sessionID` so the next
  /// press opens a fresh one (re-establishing a dead Bluetooth link). Fenced three
  /// ways and idempotent — a no-op unless this is still the current capture session
  /// AND the retained captured source is still the running active source, so a
  /// stale finish from an older take can never tear down a newer take's source.
  /// Whether the take was silent is decided by the kernel; this method is
  /// device-blame-free.
  @discardableResult
  public func retireCapturingSource(sessionID: UInt64) -> ZeroSignalRetireResult {
    guard sessionID == captureSessionCounter else {
      Self.btRouteLog("Zero-signal retire skipped: stale capture session")
      return .staleSession
    }
    guard let capturedSource = captureSessionSource else {
      Self.btRouteLog("Zero-signal retire skipped: captured source already gone")
      return .capturedSourceGone
    }
    defer { clearCaptureSessionSource(ifMatching: capturedSource) }
    guard let source = activeSource else {
      Self.btRouteLog("Zero-signal retire skipped: active source already gone")
      return .activeSourceGone
    }
    guard source === capturedSource else {
      Self.btRouteLog("Zero-signal retire skipped: source was replaced")
      return .sourceReplaced
    }
    // #4601 §5: committed state, not a HAL query, so this stays synchronous and its fences hold.
    guard source.hasCommittedUnit else {
      Self.btRouteLog("Zero-signal retire skipped: source already torn down")
      return .sourceNotRunning
    }
    rebuildActiveSource(source)
    Self.btRouteLog("Zero-signal source retired")
    return .retired
  }

  /// The single destructive teardown of the active source, shared by
  /// `rebuildEngine()` and `retireCapturingSource`. Only a real rebuild advances
  /// the incarnation: with no active source nothing is destroyed, so a bump here
  /// would falsely satisfy `fresh_pipe_proven`.
  private func rebuildActiveSource(_ source: any AudioInputSource) {
    // #4601 §5: an open still pending on this source is given up first, so it cannot commit a unit
    // into a source that is being torn down (PR #4628 cloud review).
    source.abandonPendingStart()
    // #4934: clear prepared & pending identities in the exact same turn the unit is rebuilt,
    // preserving stop metadata if this source owns an uncollected interrupted take.
    preserveStopMetadataIfCurrentSession(source)
    preparedCaptureIdentity = nil
    pendingPrepareOwnership = nil
    source.rebuild()
    clearCaptureSessionSource(ifMatching: source)
    #if DEBUG
      debugSourceIncarnation += 1  // destructive rebuild of the active source's resources
    #endif
  }

  private func preserveStopMetadataIfCurrentSession(_ source: any AudioInputSource) {
    guard captureSessionSource === source else { return }
    cachedSourceType = source.captureSourceType
    cachedDrainedPreRollSampleCount = max(0, source.drainedPreRollSampleCount)
    if let metadata = source.captureStopMetadata {
      pendingStopMetadata = (sessionID: captureSessionCounter, metadata: metadata)
    }
  }

  /// Drop the retained capture-session source once it is torn down or replaced, so
  /// no torn-down source is retained for the rest of the app's life. Matches by
  /// reference so an older teardown never clears a newer session's retained source.
  private func clearCaptureSessionSource(ifMatching source: any AudioInputSource) {
    guard let captured = captureSessionSource, captured === source else { return }
    captureSessionSource = nil
  }

  #if DEBUG
    /// Test seam (heartpath 5b): install `captured` as the retained capture source
    /// for session `sessionID`, with `active` (defaulting to `captured`) as the
    /// live active source — without real hardware. Mirrors the `isCapturing`
    /// internal(set) "arm without hardware" pattern the other manager unit tests
    /// use, because `beginCapturePhase` needs a real device format a stub cannot
    /// provide. Lets `AudioCaptureManagerRetireFenceTests` exercise the retire
    /// fence against the REAL manager state, not a `FakeAudioCapture`.
    func installCapturedSourceForTesting(
      _ captured: any AudioInputSource, active: (any AudioInputSource)? = nil, sessionID: UInt64
    ) {
      let installed = active ?? captured
      captureSessionSource = captured
      activeSource = installed
      // #1810: mirror the production snapshot. `stopCapture()` caches the drain from
      // the source BEFORE any teardown path can nil `activeSource`; a seam that
      // installed a source without it would let a test read a fallback that
      // production always populates.
      cachedDrainedPreRollSampleCount = max(0, captured.drainedPreRollSampleCount)
      captureSessionCounter = sessionID
      pendingPrepareOwnership = nil
      preparedCaptureIdentity = PreparedCaptureIdentity(
        requestID: resolveRequestID,
        captureSessionID: sessionID,
        lifecycleGeneration: audioLifecycleGeneration,
        unitGeneration: (installed as? HALDeviceInputSource)?.liveGeneration)
    }

    /// Test seam (#1810): drop the active source WITHOUT touching the cached
    /// per-session facts, which is the state `stopCapture()`'s documented
    /// `activeSource == nil` early return and the `warmEnginePolicy == .off` teardown
    /// both leave behind. A stub cannot reach it through `stopCapture()`, which needs
    /// a real device format. Exists so the PR #2200 cloud-review finding has a guard
    /// rather than a promise.
    func tearDownActiveSourceForTesting() {
      activeSource = nil
    }

    /// Test seam (#1844): force `resolveSource()` to build its source from
    /// `factory` instead of a real `HALDeviceInputSource`, so the adoption tests drive
    /// `startEnginePhase()` with a stub whose `prepare()` returns a controlled
    /// bind — no hardware, no real AUHAL unit. nil restores normal resolution.
    /// Consumed in `resolveSource()`; production never sets it.
    func installSourceFactoryForTesting(
      _ factory: ((CaptureRouteDecision) -> any AudioInputSource)?
    ) {
      debugSourceFactory = factory
    }

    /// #1714 Live UAT seam: force the resolver to see NO system default, so the
    /// list-fallback rung — the whole point of this issue — actually runs on a
    /// real build with real hardware.
    ///
    /// Recording a normal dictation proves nothing about the fallback: with a
    /// working default present, resolution returns at the unchanged default rung
    /// and the new code never executes. This is the only way the Live UAT can
    /// reach its own subject.
    ///
    /// Everything except the default lookup stays REAL — a real
    /// `HALDeviceInputSource`, real enumeration, real AUHAL binding. Only the
    /// one question "what is the default input device?" is forced to nil.
    ///
    /// Returns `false` and changes nothing while capture is active. Otherwise it
    /// tears down any idle warm source SYNCHRONOUSLY before returning, because
    /// `warmReuseBind` returns before resolution — an armed-but-warm source
    /// would skip the branch entirely and the UAT would report a pass having
    /// tested nothing.
    @discardableResult
    package func debugSetDefaultInputAbsent(_ absent: Bool) -> Bool {
      guard !isCapturing else { return false }
      warmEngineTeardownTask?.cancel()
      warmEngineTeardownTask = nil
      if let existing = activeSource {
        rebuildActiveSource(existing)
        activeSource = nil
      }
      debugSourceFactory =
        absent
        ? { decision in
          let source = HALDeviceInputSource()
          source.targetDeviceUID = decision.effectiveDeviceUID
          source.inputDeviceResolver = InputDeviceResolver(
            defaultInputDeviceID: { nil },
            inputDeviceSnapshot: AudioDeviceEnumerator.inputDeviceSnapshot
          )
          return source
        } : nil
      return true
    }

    /// #1714 test seam: build a source from a GIVEN decision.
    ///
    /// Lets the arming tests observe the factory by its EFFECT — does the built
    /// source have its default lookup forced? — rather than by peeking at a
    /// stored closure. A test that only checked the closure was stored would
    /// pass even if nothing ever consumed it.
    ///
    /// Deliberately NOT a wrapper around `resolveSource()`: that runs
    /// `CaptureRouteResolver.resolve()`, which reads the live default OUTPUT
    /// device. On a CI runner with no audio hardware those tests could pass
    /// vacuously or fail for reasons unrelated to arming. Taking the decision as
    /// an argument keeps the seam to exactly the construction step under test.
    func buildSourceForTesting(_ decision: CaptureRouteDecision) -> any AudioInputSource {
      buildSource(for: decision, channelMap: inputChannelByDeviceUID)
    }

    /// #2664 test seam: run the REAL `resolveSource()` — warm-reuse decision
    /// included — and return the source it settled on, so a test can assert
    /// identity (`===` the installed warm source means reused; anything else
    /// means rebuilt) without going on to `prepare()` real hardware. Install the
    /// warm source with `installCapturedSourceForTesting` first.
    func resolveSourceForTesting(
      deadline: ContinuousClock.Instant = MicrophoneStartBudget.deadline(from: .now)
    ) async throws -> any AudioInputSource {
      try await resolveSource(deadline: deadline).source
    }

    /// Test seam (heartpath 5b): drop the live active source while KEEPING the
    /// retained capture-session source, so `retireCapturingSource` reaches the
    /// `.activeSourceGone` branch. The installer's optional `active` argument
    /// treats nil as "use captured" and cannot construct this state directly.
    func clearActiveSourceForTesting() {
      activeSource = nil
    }

    /// Test seams (#3878): the warm-engine state `releaseUnstartedCapture()` changes.
    var hasActiveSourceForTesting: Bool { activeSource != nil }
    /// #4601: stands in for a previous take's attribution.
    func setCurrentInputResolutionSourceForTesting(_ source: String?) {
      currentInputResolutionSource = source
    }
    var hasPendingWarmTeardownForTesting: Bool { warmEngineTeardownTask != nil }
    var isIdleTrackedForTesting: Bool { idleSince != nil }
    /// Test seam: waits until every release this manager's sources queued has run.
    func awaitAudioUnitLaneForTesting() async -> Bool { await lane.drainForTesting() }

    /// Test seam: fired with each request ID the moment `resolveSource()` mints it, so a test
    /// can release a gated older read only after the newer request exists.
    var onResolveRequestMintedForTesting: ((UInt64) -> Void)?

    /// Test seam (#1579): arm the recovery spool directly. `startRecoverySpooling`
    /// is private and only reachable through `beginCapturePhase`, which needs a
    /// real device format a stub cannot provide — the same constraint that forced
    /// `installCapturedSourceForTesting`. Lets the predecessor-retirement tests
    /// assert against the REAL spool files rather than manager internals.
    func armRecoverySpoolingForTesting(recoverySessionID: String? = nil, payload: Data?) {
      startRecoverySpooling(recoverySessionID: recoverySessionID, payload: payload)
    }

    /// Test seam (#2594): pin the low-disk preflight's answer. `nil` restores the
    /// real volume read. Consumed by `hasSufficientDiskSpace(forSpoolAt:)` at both
    /// its call sites — arm-time preflight and the feed loop's periodic re-check —
    /// so one seam governs both.
    func installDiskSpaceCheckForTesting(_ check: ((String) -> Bool)?) {
      debugDiskSpaceOverride = check
    }
    func installVolumeSpaceCacheForTesting(_ cache: VolumeSpaceCache) {
      volumeSpaceCache = cache
    }
    func stepRecoveryFeedFlushForTesting(spoolPath: String) {
      guard let writer = recoverySpoolWriter else { return }
      flushRecoveryFeedAndCheckDisk(writer: writer, spoolPath: spoolPath)
    }

    /// Test oracle (#1579): whether a live feed task is currently retained. A
    /// retired predecessor must leave none.
    var debugHasLiveRecoveryFeedTask: Bool {
      guard let task = recoveryFeedTask else { return false }
      return !task.isCancelled
    }

    /// Test oracle (#1579): the currently armed writer, so a test can hold a
    /// reference across the action under test and then barrier on its write queue.
    /// The manager clears its own reference on every finalize path, so a test that
    /// grabs the writer afterwards would get nil and silently assert nothing.
    var debugRecoverySpoolWriter: RecoverySpoolWriter? { recoverySpoolWriter }
  #endif

  public func preWarm(startDeadline: ContinuousClock.Instant) async throws {
    try await preWarm(startDeadline: startDeadline, permission: nil)
  }

  package func preWarm(
    startDeadline: ContinuousClock.Instant, permission: RevocableStartPermission?
  ) async throws {
    let preWarmStart = ContinuousClock.now
    startsInFlight += 1
    defer { startsInFlight -= 1 }
    try requireNotAbandoned(startDeadline)
    let resolved = try await resolveSource(deadline: startDeadline)
    let source = resolved.source
    let resolveMs = Self.ms(ContinuousClock.now - preWarmStart)
    guard !resolved.reusedWarm else {
      Self.btRouteLog(
        "COLD-START preWarm(): engine already running (warm hit) resolveSource=\(resolveMs)ms")
      return
    }
    let expectedPending = PendingPrepareOwnership(
      requestID: resolved.request,
      captureSessionID: resolved.captureSessionID,
      sourceID: ObjectIdentifier(source),
      lifecycleGeneration: resolved.lifecycleGeneration)
    let bound: BoundInputDevice
    do {
      // #1844: pre-warm runs OUTSIDE any session, so it must not adopt a
      // health-check snapshot — the discarded bind is a visible decision.
      //
      // #1714: but it MUST still attribute. Pre-warm is where cold resolution
      // normally happens; the recording that follows usually takes warm reuse,
      // so attributing only on the recording's own prepare would report almost
      // nothing. The bind is discarded for HEALTH purposes only — the shared
      // helper still retains the attempt and exposes its source.
      bound = try await prepareAndAttribute(
        source, request: resolved.request, lifecycleGeneration: resolved.lifecycleGeneration,
        permission: resolved.reusedWarm ? nil : permission)
    } catch {
      if pendingPrepareOwnership == expectedPending {
        pendingPrepareOwnership = nil
        if activeSource === source, audioLifecycleGeneration != resolved.lifecycleGeneration {
          activeSource = nil
          clearCaptureSessionSource(ifMatching: source)
        }
      }
      Task {
        await AppLogger.shared.log(
          "Audio pre-warm failed: \(error.localizedDescription)",
          level: .info, category: "Audio"
        )
      }
      // Issue #289: propagate so callers can abort the start cleanly.
      throw error
    }
    // #4934: confirm ownership BEFORE publishing attribution or entering stabilization so a
    // sleep/lock/wake/ServiceRestarted during cold `prepare()` retires the owned unit immediately
    // without publishing stale attribution or stranding it warm.
    let identity = try confirmColdPrepareOwnership(
      source: source,
      request: resolved.request,
      captureSessionID: resolved.captureSessionID,
      lifecycleGeneration: resolved.lifecycleGeneration)
    currentInputResolutionSource = bound.resolutionSource
    let prepareMs = Self.ms(ContinuousClock.now - preWarmStart)
    let stabStart = ContinuousClock.now
    let stabilized = await source.waitForFormatStabilization(maxWait: 1.5, pollInterval: 0.2)
    // #4934: revalidate exact immutable ownership AFTER stabilization. If a newer request adopted
    // the warm unit (even with the same `unitGeneration`), `preparedCaptureIdentity != identity`
    // and this stale pre-warm exits WITHOUT retiring the adopted unit.
    if preparedCaptureIdentity != identity {
      throw CancellationError()
    }
    if activeSource === source, audioLifecycleGeneration != identity.lifecycleGeneration {
      (source as? HALDeviceInputSource)?.retireIfMatching(unitGeneration: identity.unitGeneration)
      preparedCaptureIdentity = nil
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      throw CancellationError()
    }
    guard activeSource === source,
      resolveRequestID == identity.requestID,
      captureSessionCounter == identity.captureSessionID
    else {
      throw CancellationError()
    }
    let stabMs = Self.ms(ContinuousClock.now - stabStart)
    let totalMs = Self.ms(ContinuousClock.now - preWarmStart)
    Self.btRouteLog(
      "COLD-START preWarm(): total=\(totalMs)ms | resolve=\(resolveMs)ms prepare=\(prepareMs)ms formatStab=\(stabMs)ms stabilized=\(stabilized)"
    )
  }

  /// Convert Duration to milliseconds for logging.
  nonisolated private static func ms(_ d: Duration) -> Int {
    let (seconds, attoseconds) = d.components
    return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
  }

  public func abortPreWarm() {
    abandonPendingStart()
    activeSource?.abortPrepare()
  }

  /// #4601 §5: the in-flight resolution is given up (nothing it resumes to installs, adopts or
  /// prepares), the lane read it waits on resumes now with `.abandoned`, and the source's cold
  /// attempt is abandoned on the lane. A committed idle unit stays (no teardown here).
  public func abandonPendingStart() {
    startsAbandonedAt = .now
    resolveRequestID &+= 1
    let read = pendingReadAttempt
    pendingReadAttempt = nil
    read?.cancel()
    activeSource?.abandonPendingStart()
  }

  /// #3878: `resolveSource()` cancelled the idle timer when this take began preparing; a take
  /// that ends before capture must re-apply the policy, or the source stays open indefinitely.
  public func releaseUnstartedCapture() {
    guard !isCapturing, activeSource != nil else { return }
    scheduleWarmEngineTeardown()
  }

  public func waitForFormatStabilization(maxWait: TimeInterval, pollInterval: TimeInterval) async
    -> Bool
  {
    guard let source = activeSource else { return true }
    return await source.waitForFormatStabilization(maxWait: maxWait, pollInterval: pollInterval)
  }

  // MARK: - Warm Engine Management

  /// Schedule engine teardown based on the current warm engine policy.
  /// Called after every recording stops. Cancelled if a new recording starts.
  private func scheduleWarmEngineTeardown() {
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil

    // #4934: if sleep, lock, wake, or CoreAudio restart arrived while this take was live, retire
    // the pre-event unit immediately instead of retaining it warm under Keep Engine Warm.
    if let identity = preparedCaptureIdentity,
      identity.lifecycleGeneration != audioLifecycleGeneration
    {
      performEngineTeardown()
      return
    }

    let policy = effectiveWarmPolicy
    switch policy {
    case .off:
      performEngineTeardown()
      return
    case .always:
      idleSince = clock.now
      return
    case .seconds10, .seconds30, .seconds60:
      break
    }

    let timeout = policyTimeout(policy)
    idleSince = clock.now
    warmEngineTeardownTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self, !self.isCapturing, self.startsInFlight == 0 else {
        return
      }
      self.performEngineTeardown()
    }
  }

  /// #4934: cancel any queued/in-grace lane probe or cold open on lifecycle invalidation without
  /// touching `startsAbandonedAt` (so a user press after wake or CoreAudio restart is not rejected).
  /// When a committed idle unit is already installed (e.g., PTT `preWarm` in format stabilization),
  /// retire it immediately and withdraw its stabilization probe/sleep instead of waiting up to 1.5 s.
  private func cancelInFlightStartForLifecycleReset() {
    let read = pendingReadAttempt
    pendingReadAttempt = nil
    read?.cancel()
    if preparedCaptureIdentity != nil {
      warmEngineTeardownTask?.cancel()
      warmEngineTeardownTask = nil
      performEngineTeardown()
    } else {
      activeSource?.abandonPendingStart()
    }
  }

  /// #4934: System sleep, display sleep, or screen lock. Always increments
  /// `audioLifecycleGeneration` (invalidating any pending open even on display-only sleep with no
  /// subsequent wake), withdraws any in-flight lane open/probe, and tears down an idle warm AUHAL
  /// unit; never interrupts live capture.
  public func tearDownWarmEngineForSystemSleep() {
    lane.bluetoothFormat.invalidate()
    audioLifecycleGeneration &+= 1
    guard !isCapturing else { return }
    if startsInFlight > 0 {
      cancelInFlightStartForLifecycleReset()
      return
    }
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil
    performEngineTeardown()
  }

  /// #4934: System wake reconciliation. Increments `audioLifecycleGeneration`, withdraws any
  /// in-flight lane open/probe, and tears down any idle warm AUHAL unit so the next recording opens
  /// fresh against post-wake hardware.
  public func reconcileAfterSystemWake() {
    lane.bluetoothFormat.invalidate()
    audioLifecycleGeneration &+= 1
    guard !isCapturing else { return }
    if startsInFlight > 0 {
      cancelInFlightStartForLifecycleReset()
      return
    }
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil
    performEngineTeardown()
  }

  /// #4934: CoreAudio daemon restarted (`kAudioHardwarePropertyServiceRestarted`).
  /// Live capture runs `teardownUnit()` BEFORE `onInterrupted?(.engineLost)` (keeping
  /// `activeSource` non-nil so stop metadata, recovery spool finalization, and salvage survive);
  /// idle warm units tear down immediately; in-flight starts withdraw their pending lane attempt
  /// and are fenced by `audioLifecycleGeneration`.
  public func handleAudioServiceRestarted() {
    lane.bluetoothFormat.invalidate()
    audioLifecycleGeneration &+= 1
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil
    if isCapturing {
      if let halSource = activeSource as? HALDeviceInputSource {
        halSource.handleLiveServiceRestarted()
      } else {
        activeSource?.rebuild()
        isCapturing = false
        audioLevelSample = .none
        onEngineInterrupted?(.engineLost)
      }
      return
    }
    if startsInFlight > 0 {
      cancelInFlightStartForLifecycleReset()
      return
    }
    performEngineTeardown()
  }

  /// #4934: Synchronous app-termination stop (0 ms native wait). Closes pending starts, preserves
  /// any unfed crash-recovery spool tail with `.interrupted` via `retirePredecessorRecoverySpool()`
  /// BEFORE clearing `capturedSamples`, and queues AUHAL teardown onto `retireQueue` for the
  /// process-wide cutoff barrier in `WisprBootstrapper.applicationWillTerminate()`.
  public func stopForTermination() {
    audioLifecycleGeneration &+= 1
    abandonPendingStart()
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil
    idleSince = nil
    retirePredecessorRecoverySpool(trackFlushForTermination: true)
    isCapturing = false
    audioLevelSample = .none
    capturedSamples = []
    preparedCaptureIdentity = nil
    pendingPrepareOwnership = nil
    pendingStopMetadata = nil
    if let source = activeSource {
      activeSource = nil
      clearCaptureSessionSource(ifMatching: source)
      if let halSource = source as? HALDeviceInputSource {
        halSource.stopSynchronously()
      } else {
        source.rebuild()
      }
    }
  }

  /// #4934: Bounded synchronous drain for the dictation recovery spool queued by
  /// `stopForTermination()`, waiting up to `deadline` for `RecoverySpoolWriter`'s `F_FULLFSYNC` +
  /// `close()` completion. Returns `true` immediately when no spool was finalizing.
  @discardableResult
  public func waitForTerminationSpoolFlush(deadline: DispatchTime) -> Bool {
    guard let done = terminationSpoolFlushDone else { return true }
    terminationSpoolFlushDone = nil
    return done.wait(timeout: deadline) == .success
  }

  /// Tear down the warm engine. Clears activeSource synchronously, then hands the source's unit
  /// to the audio-unit lane through the source's own extraction (#4601 §3.4: no stop task and no
  /// main-actor wait; the lane keeps this release ahead of any later open, which is what the old
  /// stop-task cancellation guarded).
  private func performEngineTeardown() {
    idleSince = nil
    preparedCaptureIdentity = nil
    pendingPrepareOwnership = nil
    guard let source = activeSource else { return }
    preserveStopMetadataIfCurrentSession(source)
    source.abandonPendingStart()  // #4601 §5: see `rebuildActiveSource`
    activeSource = nil
    clearCaptureSessionSource(ifMatching: source)  // heartpath 5b: don't retain a torn-down source
    Self.btRouteLog("Warm engine teardown")
    source.rebuild()
  }

  /// Reconcile engine state when the policy changes while idle.
  /// Called automatically by the warmEnginePolicy setter.
  private func reconcileWarmEnginePolicy() {
    // If capturing, new policy applies on next stopCapture; a start still opening applies it when
    // it ends (`startsInFlight`).
    guard !isCapturing, startsInFlight == 0 else { return }
    // If engine is not warm, nothing to reconcile.
    guard activeSource != nil else { return }

    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil

    if let identity = preparedCaptureIdentity,
      identity.lifecycleGeneration != audioLifecycleGeneration
    {
      performEngineTeardown()
      return
    }

    let policy = effectiveWarmPolicy
    switch policy {
    case .off:
      performEngineTeardown()
    case .always:
      // Keep warm indefinitely, preserve idleSince.
      break
    case .seconds10, .seconds30, .seconds60:
      let timeout = policyTimeout(policy)
      let elapsed = idleSince.map { clock.now - $0 } ?? .zero
      if elapsed >= timeout {
        performEngineTeardown()
      } else {
        let remaining = timeout - elapsed
        warmEngineTeardownTask = Task { [weak self] in
          try? await Task.sleep(for: remaining)
          guard !Task.isCancelled, let self, !self.isCapturing, self.startsInFlight == 0 else {
            return
          }
          self.performEngineTeardown()
        }
      }
    }
  }

  /// Map a timed policy case to a Duration.
  private func policyTimeout(_ policy: WarmEnginePolicy) -> Duration {
    switch policy {
    case .seconds10: .seconds(10)
    case .seconds30: .seconds(30)
    case .seconds60: .seconds(60)
    default: .seconds(30)
    }
  }

  // MARK: - Source Management

  /// Resolve and create the appropriate capture source based on BT state and user preference.
  /// Re-evaluates on every call — BT state may change between recordings.
  /// The ONE place a capture source is constructed (#1714). Extracted so the
  /// DEBUG arming tests can exercise construction from a given decision without
  /// running `CaptureRouteResolver.resolve()`, which reads live output hardware.
  private func buildSource(for decision: CaptureRouteDecision, channelMap: [String: Int])
    -> any AudioInputSource
  {
    let source: any AudioInputSource
    #if DEBUG
      if let debugSourceFactory {
        source = debugSourceFactory(decision)  // #1844/#1714 seam; nil in production
      } else {
        source = Self.makeSource(for: decision)
      }
    #else
      source = Self.makeSource(for: decision)
    #endif
    // #2664: hand EVERY freshly built HAL source the channel map of the attempt
    // building it (#4601: the snapshot taken before the resolution's first wait, so
    // one attempt never mixes settings) — the production path and the DEBUG factories alike — here rather than
    // inside each constructor, so no construction route can build a source that
    // cold-prepares on a stale or empty map. A source that is not HAL-typed has
    // no channel to choose.
    if let halSource = source as? HALDeviceInputSource {
      halSource.inputChannelByDeviceUID = channelMap
      halSource.lane = lane  // #4601: one lane for every audio-unit call
      halSource.cachedDefaultInputDeviceUID = { [weak self] in
        self?.cachedSystemDefaultInputDeviceUID
      }
    }
    return source
  }

  /// #4601 §5: throws `CancellationError` when `request` is no longer the current resolution.
  private func requireCurrent(_ request: UInt64) throws {
    guard request == resolveRequestID, !Task.isCancelled else { throw CancellationError() }
  }

  /// Runs one lane read under a fresh abandonable token owned by this manager (§5).
  private func withReadAttempt<T>(_ read: (AudioUnitLane.Attempt) async -> T) async -> T {
    let attempt = AudioUnitLane.Attempt.make()
    pendingReadAttempt = attempt
    let result = await read(attempt)
    if pendingReadAttempt === attempt { pendingReadAttempt = nil }
    return result
  }

  /// Resolve and create the appropriate capture source based on cached BT snapshot and user
  /// preference (#4934: 0 HAL calls for route classification; warm-reuse probes still run on
  /// `AudioUnitLane` bounded by `deadline`). After each await both `request` and
  /// `lifecycleGen` are revalidated so a superseded or pre-sleep/pre-restart resolution never
  /// reuses, installs, adopts, or retires a live unit.
  private func resolveSource(deadline: ContinuousClock.Instant) async throws -> (
    source: any AudioInputSource, reusedWarm: Bool, request: UInt64, captureSessionID: UInt64,
    lifecycleGeneration: UInt64
  ) {
    resolveRequestID &+= 1
    let request = resolveRequestID
    let lifecycleGen = audioLifecycleGeneration
    #if DEBUG
      onResolveRequestMintedForTesting?(request)
    #endif
    // #4934: explicit spent-budget guard before claiming or constructing a source (route
    // classification no longer submits a lane read).
    guard ContinuousClock.now < deadline else {
      throw AudioError.microphoneNotResponding(source: "AudioCaptureManager.route.timed_out")
    }
    try requireCurrent(request)
    // Per-attempt snapshot of the inputs; later settings changes apply to the next attempt.
    let preferred = preferredInputDeviceIDOverride
    let channelMap = inputChannelByDeviceUID
    // Snapshot the prior decision for the changed-only `onRouteResolved` fire.
    let priorRouteDecision = lastRouteDecision
    let decisionSnapshotState = currentDeviceSnapshotState
    let decision = routeResolver.resolve(
      preferredInputDeviceUID: preferred,
      snapshotState: decisionSnapshotState)

    // #1854: finish any work an outgoing stop left before the new attempt claims the source.
    if isCapturing || activeSource?.isCapturing == true || !capturedSamples.isEmpty
      || recoverySpoolWriter != nil
    {
      retirePredecessorRecoverySpool()
      _ = stopCaptureNow(sessionID: captureSessionCounter)
    }
    captureSessionCounter &+= 1
    let sessionID = captureSessionCounter
    // An outgoing stop can schedule idle teardown during the handoff.
    warmEngineTeardownTask?.cancel()
    warmEngineTeardownTask = nil

    // If a source is already running (warm engine), check route compatibility
    if let existing = activeSource {
      // #4934: never warm-reuse a unit prepared under an earlier lifecycle generation (or without
      // a confirmed prepared identity); skip warm probes and retire it so the next press opens fresh.
      let running: Bool
      if preparedCaptureIdentity?.lifecycleGeneration == lifecycleGen {
        running = await withReadAttempt { attempt in
          await existing.isRunningOnLane(deadline: deadline, attempt: attempt)
        }
        try requireCurrent(request)
        if lifecycleGen != audioLifecycleGeneration {
          if activeSource === existing {
            existing.abandonPendingStart()
            preparedCaptureIdentity = nil
            pendingPrepareOwnership = nil
            if existing.hasCommittedUnit { existing.rebuild() }
            activeSource = nil
            clearCaptureSessionSource(ifMatching: existing)
          }
          throw CancellationError()
        }
      } else {
        running = false
      }
      if running, activeSource === existing {
        // Non-switch consumer of `CaptureSourceType` (#1377 §6 audit point) — a
        // new candidate must be added here explicitly; the compiler cannot force
        // this equality-style mapping the way it forces the `switch` below.
        let existingSourceType = Self.sourceType(of: existing)

        // Check full config signature, not just source type.
        // Device changes between recordings must trigger rebuild.
        var configMatch = existingSourceType == decision.sourceType
        // A warm HAL source must not be reused once the resolved target device
        // changes (or the bound device drifts from the resolved target), nor
        // (#2664) once the user's socket choice for the bound device no longer
        // matches the channel the warm unit takes — compared against the MANAGER's
        // live map, because the source's own copy is what it prepared on.
        if configMatch, let halSource = existing as? HALDeviceInputSource {
          let wantsTarget = decision.effectiveDeviceUID
          let normalize: (String?) -> String = { ($0?.isEmpty ?? true) ? "" : $0! }
          configMatch =
            normalize(halSource.targetDeviceUID) == normalize(wantsTarget)
            && halSource.boundInputChannelMatches(preference: channelMap)
          if configMatch {
            // #4601: the bind-vs-resolved-target check reads hardware, so it runs on the lane.
            configMatch = await withReadAttempt { attempt in
              await halSource.warmBindCompatibleOnLane(deadline: deadline, attempt: attempt)
            }
            try requireCurrent(request)
            if lifecycleGen != audioLifecycleGeneration {
              if activeSource === existing {
                existing.abandonPendingStart()
                preparedCaptureIdentity = nil
                pendingPrepareOwnership = nil
                if existing.hasCommittedUnit { existing.rebuild() }
                activeSource = nil
                clearCaptureSessionSource(ifMatching: existing)
              }
              throw CancellationError()
            }
            configMatch = configMatch && activeSource === existing
          }
        }

        if configMatch {
          // Route and config unchanged, reuse warm source. Stamp ownership with THIS request's
          // exact tuple so any older continuation observing the same `unitGeneration` yields
          // without retiring the adopted warm unit (#4934).
          pendingPrepareOwnership = nil
          preparedCaptureIdentity = PreparedCaptureIdentity(
            requestID: request,
            captureSessionID: sessionID,
            lifecycleGeneration: lifecycleGen,
            unitGeneration: (existing as? HALDeviceInputSource)?.liveGeneration)
          let actualBoundTransport = (existing as? HALDeviceInputSource)?.actualBoundTransport
          adoptRouteDecision(
            decision, preferred: preferred, snapshotState: decisionSnapshotState,
            prior: priorRouteDecision, actualBoundTransport: actualBoundTransport)
          (existing as? HALDeviceInputSource)?.startDeadline = deadline
          Self.btRouteLog("Reusing warm \(Self.backendLabel(for: decision.sourceType)) source")
          return (existing, true, request, sessionID, lifecycleGen)
        }
      }
      // Route changed, or the warm unit could not be asked in time: release it on `retireQueue`.
      if activeSource === existing {
        existing.abandonPendingStart()
        preparedCaptureIdentity = nil
        pendingPrepareOwnership = nil
        if existing.hasCommittedUnit {
          Self.btRouteLog("Route changed while warm — tearing down old source")
          existing.rebuild()
        }
        activeSource = nil
        clearCaptureSessionSource(ifMatching: existing)  // heartpath 5b
      }
    }

    // Re-check spent budget before cold source construction (in case warm probes exhausted it).
    guard ContinuousClock.now < deadline else {
      throw AudioError.microphoneNotResponding(source: "AudioCaptureManager.route.timed_out")
    }

    adoptRouteDecision(
      decision, preferred: preferred, snapshotState: decisionSnapshotState,
      prior: priorRouteDecision)

    // Structured telemetry log
    Self.btRouteLog(
      "Route decision: source=\(decision.sourceType), reason=\(decision.reason.rawValue) — \(decision.rationale)"
    )
    Task {
      await AppLogger.shared.log(
        "Capture route: \(decision.reason.rawValue) → \(Self.backendLabel(for: decision.sourceType))",
        level: .info, category: "Audio"
      )
    }

    let source = buildSource(for: decision, channelMap: channelMap)
    (source as? HALDeviceInputSource)?.startDeadline = deadline

    // heartpath 5b: a stopped prior source overwritten here must not stay retained
    // by the capture-session fence.
    if let prior = activeSource {
      clearCaptureSessionSource(ifMatching: prior)
    }
    #if DEBUG
      source.debugZeroFillController = debugZeroFillController
      debugSourceIncarnation += 1  // new source installed at the activeSource authority
    #endif
    // #4934: clear outgoing prepared identity and record explicit pending cold ownership in the
    // exact same `@MainActor` turn as `activeSource = source`.
    preparedCaptureIdentity = nil
    pendingPrepareOwnership = PendingPrepareOwnership(
      requestID: request,
      captureSessionID: sessionID,
      sourceID: ObjectIdentifier(source),
      lifecycleGeneration: lifecycleGen)
    activeSource = source
    return (source, false, request, sessionID, lifecycleGen)
  }

  /// Builds the concrete source a route decision selects. Extracted from
  /// `resolveSource()` so the #1844 DEBUG factory seam has exactly one production
  /// path to stand in for, rather than duplicating the construction switch.
  private static func makeSource(for decision: CaptureRouteDecision) -> any AudioInputSource {
    switch decision.sourceType {
    case .halDeviceInput:
      let halSource = HALDeviceInputSource()
      halSource.targetDeviceUID = decision.effectiveDeviceUID
      return halSource
    }
  }

  /// Maps a concrete `any AudioInputSource` instance to its `CaptureSourceType`
  /// tag. The non-switch consumer `resolveSource()` uses for warm-reuse
  /// compatibility (#1377 §6 audit point) — maps each concrete type explicitly
  /// so a future second backend cannot be silently read as a match.
  private static func sourceType(of source: any AudioInputSource) -> CaptureSourceType? {
    if source is HALDeviceInputSource { return .halDeviceInput }
    return nil
  }

  /// Human-readable backend label for logging. Single authority so a new
  /// candidate cannot be silently mislabeled by a stale two-way ternary
  /// (#1377 §6 audit point — non-switch consumers compile silently on a new
  /// enum case and must be audited, not trusted to the compiler).
  private static func backendLabel(for sourceType: CaptureSourceType) -> String {
    switch sourceType {
    case .halDeviceInput: return "HALDeviceInput"
    }
  }

  // MARK: - BT Route Logging (Step 6 instrumentation)

  /// Default sink path. Capture runs in-process since #1908; the file is still shared by every
  /// installed copy of the app (dev builds and the shipped app), hence the sink's `flock`.
  /// Phase R4: bounded by `RotatingFileSink` at 5 MB × 3 files = 15 MB ceiling.
  nonisolated private static let btRouteLogURL: URL = FileManager.default
    .homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/EnviousWispr/bt-route.log")

  /// Bounded sink for BT route diagnostics. The sink uses `OSAllocatedUnfairLock` + `flock` so
  /// several installed copies of the app can write the same file.
  nonisolated static let btRouteSink = RotatingFileSink(
    path: btRouteLogURL,
    maxSize: 5 * 1_024 * 1_024,
    maxFiles: 3)

  /// #4930: one serial queue for every route-log append. The sink takes a blocking cross-process
  /// `flock` and writes to disk, which froze the main thread at capture start (ENVIOUSWISPR-CB).
  /// Lines land in submission order; lines still queued at a crash or quit can be lost.
  nonisolated private static let btRouteQueue = DispatchQueue(
    label: "com.enviouswispr.bt-route-log", qos: .utility)

  /// File write for BT route diagnostics, off the caller. os_log info level is suppressed on
  /// macOS 26 beta. The time is taken at the call; formatting (`ISO8601DateFormatter` is not
  /// `Sendable`) and the append run on `btRouteQueue`.
  nonisolated static func btRouteLog(_ message: String) {
    enqueueRouteLine(message, now: Date(), into: btRouteSink)
  }

  nonisolated static func enqueueRouteLine(
    _ message: String, now: Date, into sink: RotatingFileSink
  ) {
    btRouteQueue.async {
      let timestamp = ISO8601DateFormatter().string(from: now)
      sink.append("[\(timestamp)] [BTRoute] \(message)\n")
    }
  }

  /// Tests: returns once every route-log line queued so far is written.
  nonisolated static func waitForBTRouteLogForTesting() {
    btRouteQueue.sync {}
  }

  /// Tests: runs `block` on the route-log queue, behind everything queued so far.
  nonisolated static func enqueueOnBTRouteQueueForTesting(_ block: @escaping @Sendable () -> Void) {
    btRouteQueue.async(execute: block)
  }

  // MARK: - VAD Interface (Step 5)

  /// No-op for in-process capture. The in-process path manages VAD entirely through
  /// pipeline-owned properties (vadAutoStop, vadSensitivity, etc.) and the pipeline's
  /// monitorVAD() loop. The capture manager never runs VAD itself.
  /// Exists solely for AudioCaptureInterface protocol conformance.
  public func configureVAD(
    autoStop: Bool, silenceTimeout: Double, sensitivity: Float, energyGate: Bool
  ) {
    // Intentional no-op — see comment above.
  }

  /// Returns a slice of capturedSamples starting at fromIndex plus the current total count.
  /// Both values are from the same snapshot moment for consistency.
  public func getSamplesSnapshot(fromIndex: Int) async -> (samples: [Float], totalCount: Int) {
    let totalCount = capturedSamples.count
    let clampedIndex = max(0, min(fromIndex, totalCount))
    if clampedIndex >= totalCount {
      return (samples: [], totalCount: totalCount)
    }
    let slice = Array(capturedSamples[clampedIndex..<totalCount])
    return (samples: slice, totalCount: totalCount)
  }

  /// Returns empty — in-process VAD segments are owned by the pipeline's SilenceDetector,
  /// not by the capture manager. Only meaningful for the XPC path.
  // periphery:ignore - XPC capture contract (invoked via NSXPC proxy)
  public func getVADSegments() async -> [SpeechSegment] {
    return []
  }

  // MARK: - Exact-zero observation (#1317; observation-only since #4841)

  /// Feed this batch's raw samples into the per-generation exact-zero counter.
  /// #4841: observation only — exact zeros never end a take on any microphone;
  /// the silent-mic notice reads `exactZeroRun` and STOP classifies the whole
  /// buffer. MainActor-isolated (called from `ingestSamples`), so the counter is
  /// never mutated off the consumer thread.
  private func feedDeadAirDetector(_ samples: [Float]) {
    guard !captureStallReported, !samples.isEmpty else { return }
    samples.withUnsafeBufferPointer { deadAirDetector.ingest($0) }
    #if DEBUG
      emitZeroPrefixDiagnosticIfNeeded()
    #endif
  }

  #if DEBUG
    /// Is the wake a clean measurement OF THE DELIVERED STREAM? True only when the
    /// stream lost nothing AND at least one sample was routed before the first
    /// non-zero one. Both failure modes under-report, never over-report, so the
    /// fallback label is `floor`.
    ///
    /// The label deliberately says `stream_measured`, NOT `exact`. r7 pointed out
    /// that a callback-free startup followed by a few zeros still satisfies
    /// `wakeSamples > 0` while covering only the zeros AFTER callbacks began, so a
    /// true press-to-audio figure would need a second timebase. That was tried in
    /// r2 and deleted for being late by the whole pre-roll batch, and two numbers
    /// that disagree is how a future session trusts the wrong one. So the honest fix
    /// is naming: NO sample-derived wake can be exact with respect to press-to-audio,
    /// and a word that claimed otherwise was the actual defect. Every value here is
    /// a lower bound; `stream_measured` says only that the delivered stream was
    /// gap-free and carried an observed silent prefix.
    ///
    /// The second condition is the whole of r5 and r6, and it reduces to
    /// `wakeSamples > 0`. A sample clock cannot measure an interval containing no
    /// samples: a wake of zero means the first sample that ever existed was already
    /// non-zero, so a link that woke during a callback-free startup is
    /// indistinguishable from one that was awake all along. A measured zero prefix
    /// is the only evidence that the stream was running while the link was still
    /// silent.
    ///
    /// r6 killed the previous formulation, which asked `routedCountAtActivation > 0`
    /// — that field is the rebase offset for pre-roll the ring OVERWROTE, not a
    /// count of samples that preceded activation, so it is legitimately 0 whenever
    /// nothing was dropped. It also treated a pre-roll latch at index 0 as proof,
    /// when index 0 is exactly the ambiguous case. Both errors are gone rather than
    /// special-cased, because the quantity actually being asked about is the wake
    /// itself. An unknown gap count or an unavailable wake fails CLOSED.
    nonisolated static func wakeIsStreamMeasured(gapCount: Int?, wakeSamples: Int?) -> Bool {
      guard let gapCount, let wakeSamples else { return false }
      return gapCount == 0 && wakeSamples > 0
    }

    /// Report the exact-zero prefix once per capture generation (#1788).
    ///
    /// On Bluetooth this is the A2DP->SCO/HFP link wake time. Since #4841 a slow
    /// wake no longer ends the take, so the whole tail is observable. It is a DEBUG
    /// diagnostic on purpose and permanently: production telemetry carries no
    /// such field, and without this line a future Bluetooth investigation has to
    /// re-derive wake timing by hand, which is how #1788 started. Writes to
    /// `app.log` only (requires in-app Debug Mode) — never PostHog, never Sentry,
    /// never the network. Emits a duration, a sample count and a transport label,
    /// so it is inside the privacy boundary by construction.
    private func emitZeroPrefixDiagnosticIfNeeded() {
      guard !didLogZeroPrefixThisSession,
        let zeroPrefixSamples = deadAirDetector.zeroPrefixSampleCount
      else { return }
      didLogZeroPrefixThisSession = true
      let zeroPrefixMs = Double(zeroPrefixSamples) / AudioConstants.sampleRate * 1000
      // #1788, after THREE review rounds on the same class: every earlier version
      // of this line measured when the diagnostic OBSERVED the wake, not when the
      // wake happened. A sample count taken from the detector misses pre-roll the
      // ring overwrote; a wall clock read here is late by the whole pre-roll batch,
      // because pre-roll arrives all at once AT activation. The only quantity that
      // corresponds to occurrence is the sample's own position in the stream,
      // latched by `PreRollForwarder` the moment it arrived — and that holds only
      // while the stream is gap-free, which the `gaps` field below reports.
      let wake =
        activeSource?.wakeDiagnostic
        ?? (firstNonZeroRoutedIndex: nil, routedCountAtActivation: nil)
      let wakeSamples: Int? = {
        // Latched during pre-roll: already stream-absolute and immune to the ring.
        if let preRoll = wake.firstNonZeroRoutedIndex { return preRoll }
        // Otherwise the wake was live; rebase the detector's exact live index onto
        // the stream. Nothing is dropped in the live phase.
        guard let base = wake.routedCountAtActivation else { return nil }
        return base + zeroPrefixSamples
      }()
      let wakeMs = wakeSamples.map { Double($0) / AudioConstants.sampleRate * 1000 }
      let wakeField =
        wakeMs.map { String(format: "%.0f", $0) } ?? "unavailable"
      let transport = currentResolvedRoute?.effective ?? "unknown"
      // EVERY value on this line is a LOWER BOUND on press-to-audio latency: a
      // sample clock cannot see an interval in which no samples exist, and no
      // second clock is carried (see `wakeIsStreamMeasured`). `wake_is` reports
      // only whether the DELIVERED stream was a clean measurement, which needs two
      // things — cloud review found one per round until both were stated here
      // rather than assumed:
      //  1. the stream lost nothing — `CaptureStopMetadata.inputTimelineGapCount`
      //     owns that enumeration and its window (r3, r4, r5), so a new lossy
      //     edge needs no new field here;
      //  2. at least one sample was routed BEFORE the first non-zero one, i.e.
      //     `wakeSamples > 0` (r5, corrected in r6 — see
      //     `wakeIsStreamMeasured`). A sample
      //     clock cannot measure an interval containing no samples, so a zero wake
      //     cannot distinguish a link that was already awake from one that woke
      //     during a callback-free startup. No second clock: that was tried in r2
      //     and deleted for being late by the whole pre-roll batch.
      // Both failures under-report, never over-report, so the honest label is
      // `floor` and `exact` is claimed only when both hold. Of 13 Bluetooth
      // readings taken before this, 8 read 0 and the log alone could NOT tell a
      // genuinely warm link from a delayed first buffer — that ambiguity is what
      // this closes.
      let gaps = activeSource?.captureStopMetadata?.inputTimelineGapCount
      let gapField = gaps.map(String.init) ?? "unknown"
      let basis =
        Self.wakeIsStreamMeasured(gapCount: gaps, wakeSamples: wakeSamples)
        ? "stream_measured" : "floor"
      Task {
        await AppLogger.shared.log(
          "ZERO_PREFIX_MEASURE transport=\(transport) "
            + "wake_ms=\(wakeField) wake_is=\(basis) timeline_gaps=\(gapField) "
            + "detector_zero_prefix_ms=\(String(format: "%.0f", zeroPrefixMs)) "
            + "detector_zero_prefix_samples=\(zeroPrefixSamples)",
          level: .info, category: "Audio")
      }
    }
  #endif

  /// Overlay the manager's app-lifetime session id + frozen route decision onto
  /// a HAL-built stall context before forwarding (#1543 Codex review P2). The
  /// HAL source cannot see either; source-stamped health fields are preserved.
  private func enrichStallContext(_ ctx: CaptureStallContext) -> CaptureStallContext {
    ctx.enrichedWithManagerRoute(
      sessionID: currentCaptureSessionID,
      route: currentAudioRoute,
      selectedTransport: currentResolvedRoute?.selected,
      effectiveTransport: currentResolvedRoute?.effective,
      routeReason: currentResolvedRoute?.routeReason,
      routeFallbackReason: currentResolvedRoute?.routeFallbackReason,
      inputSelectionMode: currentResolvedRoute?.inputSelectionMode,
      outputTransport: currentResolvedRoute?.outputTransport,
      routeResolutionSource: currentResolvedRoute?.routeResolutionSource)
  }

  // MARK: - Crash-recovery spool (#1063; ported in-process at C1 #1543)

  /// Decode the directive and arm the spool writer + feed loop. Fail-open: any
  /// decode/preflight failure leaves recovery off and capture byte-identical.
  /// Retire any live predecessor spool: write its terminal marker and cancel its
  /// feed. Single owner (#1579 §3c), called from BOTH the start of
  /// `beginCapturePhase` (so nothing of the new take can reach an old writer) and
  /// the top of `startRecoverySpooling` (so a direct arm is safe on its own).
  /// Idempotent — `finalizeRecovery` no-ops once the writer is gone.
  private func retirePredecessorRecoverySpool(trackFlushForTermination: Bool = false) {
    // Feed the tail the poll loop had not reached yet, so a superseded spool is
    // still complete up to the moment it was superseded. `finalizeRecovery` marks
    // it `.interrupted` rather than `.cleanFinalized`: this session did not end
    // cleanly, and the marker must not claim it did.
    if let writer = recoverySpoolWriter, !recoveryFinalized,
      capturedSamples.count > recoveryFedSampleCount
    {
      writer.append(Array(capturedSamples[recoveryFedSampleCount...]))
      recoveryFedSampleCount = capturedSamples.count
    }
    if recoverySpoolWriter != nil, !recoveryFinalized {
      if trackFlushForTermination {
        let done = DispatchSemaphore(value: 0)
        terminationSpoolFlushDone = done
        finalizeRecovery(.interrupted, onFlushed: { done.signal() })
      } else {
        finalizeRecovery(.interrupted)
      }
    }
    // A task can outlive its writer (the writer is cleared on every finalize
    // path); cancel unconditionally so no stale feed survives.
    recoveryFeedTask?.cancel()
    recoveryFeedTask = nil
  }

  /// #1807 round 2 — `AudioCaptureInterface` conformance. The kernel (or this
  /// manager's own `beginCapturePhase`) calls this when it decides an armed
  /// `recoverySessionID` will never reach a real writer at all. Same ack as a
  /// real writer's finalize — "will never write again," never "wrote
  /// successfully" — just fired without a writer ever having existed.
  public func recoveryCaptureDidNotStart(recoverySessionID: String) {
    onRecoveryWriterQuiescent?(recoverySessionID)
  }

  private func startRecoverySpooling(recoverySessionID: String?, payload: Data?) {
    // #1579 (defect 1b): RETIRE any predecessor before resetting, never drop it.
    // The old code nil'd `recoverySpoolWriter` and left `recoveryFeedTask` alive.
    // That task holds its writer strongly and guards only on `isCapturing` +
    // `writer.isHealthy` — both true again once this new session arms — so it
    // would wake and append THIS session's samples into the PREVIOUS session's
    // encrypted spool. Worse, it advances the shared `recoveryFedSampleCount`,
    // so the new writer then skips the range the stale task consumed:
    // contamination in both directions. Routed through `finalizeRecovery` rather
    // than repeated inline — that is the single owner of "cancel the feed, write
    // the terminal marker, clear the writer" (#1579 §3c).
    retirePredecessorRecoverySpool()

    recoveryFinalized = false
    recoveryFedSampleCount = 0
    recoveryMinDiskGeneration = nil
    recoverySpoolWriter = nil
    recoverySpoolWriterSessionID = nil
    // #1807: `recoverySessionID` must NEVER gate whether decoding/writer
    // creation is attempted — only `payload` decides that, exactly as before
    // this chunk. `recoverySessionID` is a SEPARATE channel used only to name
    // the session for a no-writer ack when the payload itself can't (decode
    // failure) — it is nil for every non-kernel caller (the no-arg
    // convenience passes nil for both) and for every existing test that arms
    // a payload directly without also naming a session id.
    guard let payload,
      let directive = try? JSONDecoder().decode(RecoverySpoolDirective.self, from: payload),
      directive.enabled
    else {
      // #1807: decode failed, payload was nil, or recovery was explicitly
      // disabled for this take — no writer will ever be created. Ack using
      // the plain id supplied independently of this payload, when one was
      // supplied; nil means the coordinator never protected anything here.
      if let recoverySessionID {
        onRecoveryWriterQuiescent?(recoverySessionID)
      }
      return
    }
    // #4893: never stall or refuse capture start on CacheDelete. Check cheap plain bytes first;
    // when low/unknown, request background importantUsage refresh and still arm spooling immediately.
    let spoolDir = (directive.spoolPath as NSString).deletingLastPathComponent
    if (volumeSpaceCache.plainBytes(at: spoolDir) ?? -1) < RecoveryConstants.lowDiskWatermarkBytes {
      recoveryMinDiskGeneration = volumeSpaceCache.requestRefresh(at: spoolDir)
    }

    let writer = RecoverySpoolWriter(
      recoverySessionID: directive.recoverySessionID,
      spoolURL: URL(filePath: directive.spoolPath, directoryHint: .notDirectory),
      cipher: RecoverySpoolCipher(directive: directive),
      settings: directive.settingsSnapshot)
    writer.start()
    recoverySpoolWriter = writer
    recoverySpoolWriterSessionID = directive.recoverySessionID
    startRecoveryFeed(writer: writer, spoolPath: directive.spoolPath)
  }

  /// Poll the authoritative `capturedSamples` and append new ranges to the
  /// writer — mirrors the crash-recovery feed the helper ran. Lossless (the
  /// same buffer `stopCapture` returns), off the RT thread, batched at
  /// ~`chunkIntervalSeconds`, durable-flushed ~every `flushIntervalSeconds`.
  private func startRecoveryFeed(writer: RecoverySpoolWriter, spoolPath: String) {
    recoveryFeedTask = Task { @MainActor [weak self] in
      var pollCount = 0
      let flushEvery = max(
        1,
        Int(
          (RecoveryConstants.flushIntervalSeconds / RecoveryConstants.chunkIntervalSeconds)
            .rounded()))
      while !Task.isCancelled {
        guard let self else { return }
        guard self.isCapturing, writer.isHealthy else { return }

        let currentCount = self.capturedSamples.count
        if currentCount > self.recoveryFedSampleCount {
          let chunk = Array(self.capturedSamples[self.recoveryFedSampleCount..<currentCount])
          writer.append(chunk)
          self.recoveryFedSampleCount = currentCount
        }

        pollCount += 1
        if pollCount % flushEvery == 0 {
          self.flushRecoveryFeedAndCheckDisk(writer: writer, spoolPath: spoolPath)
          if self.recoveryFinalized { return }
        }

        try? await Task.sleep(for: .seconds(RecoveryConstants.chunkIntervalSeconds))
      }
    }
  }

  private func flushRecoveryFeedAndCheckDisk(writer: RecoverySpoolWriter, spoolPath: String) {
    writer.flush()
    if !hasSufficientDiskSpace(forSpoolAt: spoolPath) { finalizeRecovery(.lowDiskWatermark) }
  }

  /// Clean stop: feed the final tail beyond what the poll loop wrote, then
  /// finalize with the clean marker. Runs once (guarded).
  private func stopRecoverySpooling(tail: [Float]) {
    guard !recoveryFinalized, let writer = recoverySpoolWriter else { return }
    recoveryFinalized = true
    recoveryMinDiskGeneration = nil
    recoveryFeedTask?.cancel()
    recoveryFeedTask = nil
    if tail.count > recoveryFedSampleCount {
      writer.append(Array(tail[recoveryFedSampleCount...]))
    }
    writer.flush()
    finalizeWriterAndAck(writer, reason: .cleanFinalized)
  }

  /// Finalize the spool for a non-clean reason (low disk or termination). Guarded so clean-stop
  /// and this cannot both write a terminal marker.
  private func finalizeRecovery(
    _ reason: RecoverySpoolTerminationReason,
    onFlushed: (@Sendable () -> Void)? = nil
  ) {
    guard !recoveryFinalized, let writer = recoverySpoolWriter else {
      onFlushed?()
      return
    }
    recoveryFinalized = true
    recoveryMinDiskGeneration = nil
    recoveryFeedTask?.cancel()
    recoveryFeedTask = nil
    finalizeWriterAndAck(writer, reason: reason, onFlushed: onFlushed)
  }

  /// #1807 — shared by `stopRecoverySpooling` and `finalizeRecovery`: finalize
  /// the writer, then fire `onRecoveryWriterQuiescent` for the SAME session id
  /// captured at writer-creation time (`recoverySpoolWriterSessionID`), never
  /// re-read against "whatever session is current" — the exact stale-completion
  /// hazard a late/superseded ack must not fall into. Fires on both healthy and
  /// error paths, matching `finalize`'s own contract: "will never write again,"
  /// not "wrote successfully."
  private func finalizeWriterAndAck(
    _ writer: RecoverySpoolWriter,
    reason: RecoverySpoolTerminationReason,
    onFlushed: (@Sendable () -> Void)? = nil
  ) {
    let sessionID = recoverySpoolWriterSessionID
    let ack = onRecoveryWriterQuiescent
    recoverySpoolWriter = nil
    recoverySpoolWriterSessionID = nil
    guard sessionID != nil && ack != nil || onFlushed != nil else {
      writer.finalize(reason: reason)
      return
    }
    writer.finalize(reason: reason) {
      onFlushed?()
      if let sessionID, let ack {
        Task { @MainActor in ack(sessionID) }
      }
    }
  }

  /// True unless fresh plain fails and this recording's cached importantUsage reads below watermark.
  private func hasSufficientDiskSpace(forSpoolAt path: String) -> Bool {
    #if DEBUG
      if let debugDiskSpaceOverride { return debugDiskSpaceOverride(path) }
    #endif
    let dir = (path as NSString).deletingLastPathComponent
    if (volumeSpaceCache.plainBytes(at: dir) ?? -1) >= RecoveryConstants.lowDiskWatermarkBytes {
      recoveryMinDiskGeneration = nil
      return true
    }
    guard let minGen = recoveryMinDiskGeneration else {
      recoveryMinDiskGeneration = volumeSpaceCache.requestRefresh(at: dir)
      return true
    }
    guard let cached = volumeSpaceCache.importantBytes(at: dir, minGeneration: minGen) else {
      _ = volumeSpaceCache.requestRefresh(at: dir)
      return true
    }
    if cached < RecoveryConstants.lowDiskWatermarkBytes { return false }
    _ = volumeSpaceCache.requestRefresh(at: dir)
    return true
  }
}
