import EnviousWisprCore
import Foundation

@testable import EnviousWisprPipeline

// MARK: - FakeEngine (epic #827, PR-2 plan §3.3, §3.8; PR-1 §B.2.3)
//
// The PR-2 conformer of `ASREngineAdapter`. It is both the test infrastructure
// and the hot-swap existence proof (epic §3.6): a new engine = one
// `ASREngineAdapter` conformer + one factory line. It uses no real ASR.
//
// Every MUST / MUST NOT clause in PR-1 §B.2.2 is honored and `FakeEngineTests`
// asserts each. Wedge semantics (PR-2 plan §3.3): the `wedge*` modes ship a
// NON-nil progress stream that simply goes silent — they do NOT use a nil
// stream. A nil stream (the `*ProgressAbsent` knobs) means the engine exposes
// no wedge signal at all. The two are distinct on purpose.

/// Ordered lifecycle events recorded by `FakeEngine` (PR-5 Rung 2B #827). The
/// kernel call-site behavioral tests assert ordering AND counts; counts alone
/// would silently accept a misplaced call.
enum FakeEngineEvent: Equatable, Sendable {
  case warmUp
  case warmUpFromCache
  case cancelPendingUnload
  case beginSession
  case acceptAudio
  case observeSpeechSegments(count: Int)
  case finalize
  case cancel
  case recoverFromWedge
  case retryDecode
  case bumpRetryGeneration
}

/// Synthetic error type for the cache-preload failure-bypass test
/// (`warmUpFromCacheThrowsDoesNotBlockWarmUpOrRecording`).
enum FakeEngineCacheError: Error, Equatable, Sendable {
  case simulated
}

/// The nine `FakeEngine` behaviors (PR-1 §B.2.3).
enum FakeEngineBehavior: Sendable {
  /// Batch engine: `finalize()` returns one transcript.
  case batchSuccess(text: String)
  /// Streaming engine: emits partials, then a final transcript.
  case streamingSuccess(partials: [String], final: String)
  /// Decoder produced nothing.
  case empty(hadSpeechEvidence: Bool)
  /// `warmUp()` completes after `ticksToReady` logical clock ticks.
  case slowLoad(ticksToReady: Int)
  /// `finalize()` completes after `ticksToFinal` logical clock ticks, then
  /// returns one transcript. Models a transcribe that genuinely dwells —
  /// lets a scenario place a `cancel` deterministically inside `transcribing`
  /// (A8) without wedging (PR-3 plan §14a).
  case slowFinalize(ticksToFinal: Int, text: String)
  /// `warmUp()` emits a few load-progress ticks then goes silent — a genuine
  /// cadence stall the kernel's wedge watcher can detect (PR-3 plan §3.7).
  /// Resolved only by `cancel()` (best-effort load cancellation, D6).
  case wedgeOnLoad
  /// `finalize()` emits a few finalize-progress ticks then goes silent — a
  /// genuine finalize cadence stall (PR-3 plan §3.7). Resolved only by
  /// `cancel()`.
  case wedgeOnFinalize
  /// #1755 chunk 3: `finalize()` SUSPENDS on a continuation (a genuine
  /// in-flight decode) until the test resolves it via
  /// `resolveHeldFinalizeAsHelperDeath()`, then returns `.failed(.engineCrashed)`
  /// — the deterministic stand-in for a helper death failing a suspended
  /// decode (Chunk 1's drained continuation). `heldFinalizePending` /
  /// `onHeldFinalizePending` are the registration signals; `cancel()` releases
  /// the continuation so a test cannot leak it. No routing or retry policy
  /// lives here.
  case heldFinalize
  /// `finalize()` surfaces an engine crash as `.failed(.engineCrashed)` —
  /// never a throw, never a hang.
  case crashOnFinalize
  /// `finalize()` always returns `.cancelled`.
  case cancelled
  /// #1388: `warmUp()` throws the given error immediately — drives the
  /// driver's terminal-classification tests (cancel vs failure) with an
  /// exact error type instead of the wedge behaviors' `ASREngineError`.
  case failLoad(any Error & Sendable)
  /// #1434 salvage-ladder scripting: `finalize()` returns
  /// `.empty(hadSpeechEvidence: true)` for the first `emptyCalls` calls, then
  /// `.transcript(text)` — models a primary decode that collapses on a
  /// degraded lead while a trimmed retry succeeds. `thenFailure` swaps the
  /// success for `.failed(.engineCrashed)` to exercise the ladder's
  /// abort-on-retry-failure path.
  case emptyThenScripted(text: String, emptyCalls: Int, thenFailure: Bool = false)
}

@MainActor
final class FakeEngine: ASREngineAdapter, @unchecked Sendable {
  /// `var` so a scenario's `EngineDirective.setBehavior` can reconfigure the
  /// fake before a session begins (e.g. the engine-switch scenarios).
  var behavior: FakeEngineBehavior

  /// Self-declared identity (PR-5 Rung 1). Settable so the engine-identity
  /// propagation sentinel test can construct a `FakeEngine` with `.whisper`
  /// and assert the kernel reads it back; defaults to `.parakeet` so existing
  /// scenarios assert byte-identical strings.
  var engineIdentity: ASREngineIdentity = ASREngineIdentity(backendType: .parakeet)

  /// #1707 Phase 2: settable so a test can drive `withMainActorOrderedDeadline`'s real
  /// deadline race deliberately; the fake-clock-driven scenarios in this
  /// simulator never wait anywhere near this long in real wall time, so the
  /// exact default is inert for them. Codex r8/r9: production made this
  /// length-aware, but the fake stays a fixed, directly-settable value —
  /// no test in this simulator needs the formula itself, only control over
  /// the deadline race.
  var retryDecodeTimeoutSeconds: Double = 20.0
  func retryDecodeTimeoutSeconds(forSampleCount sampleCount: Int) -> Double {
    retryDecodeTimeoutSeconds
  }

  /// Capabilities follow `behavior` — a `streamingSuccess` fake advertises
  /// `supportsStreaming`, so a kernel that branches on `capabilities` runs the
  /// A2 / A9 / A10 streaming scenarios through a genuinely streaming adapter.
  var capabilities: ASREngineCapabilities {
    switch behavior {
    case .streamingSuccess:
      return ASREngineCapabilities(
        supportsStreaming: true, supportsLanguageDetection: detectsLanguage)
    default:
      return ASREngineCapabilities(
        supportsStreaming: false, supportsLanguageDetection: detectsLanguage)
    }
  }

  /// #2614: a Whisper-shaped fake advertises language detection, so the
  /// finalization wiring's `LanguageEvidence` takes the engine rung. Off by
  /// default: every existing scenario keeps its Parakeet-class capabilities.
  var detectsLanguage = false

  /// #3147: opt-in engine word timings for the transcripts `finalize` returns, keyed by the
  /// transcript text, so a test can give a batch, rescue or salvage decode the timings a real
  /// Parakeet batch decode returns. They pass through the production `WordTimingRangeMapper`
  /// against that decode's own length, exactly as `ParakeetBackend.mapWordTimings` does, so
  /// coverage and dropped invalid times match production. Nil (the default), or no entry for a
  /// text, keeps the result untimed exactly as before; `retryDecodeResult` is scripted
  /// separately.
  var finalizeWordTimings: [String: [ASRWordTiming]]?

  private(set) var readiness: ASREngineReadiness = .notReady

  /// #5622: the app freed this model, so a press records while it loads.
  var canRecordWhileReloading = false
  /// #5622: `.slowLoad` loads that fail before one succeeds, and whether that needs the person.
  var failingLoads = 0
  var loadFailureNeedsPerson = false
  func loadFailureNeedsUserAction(_ error: any Error) -> Bool { loadFailureNeedsPerson }
  private(set) var abandonCount = 0
  var holdAbandon = false
  private var heldAbandon: CheckedContinuation<Void, Never>?
  func abandonStuckLoad() async {
    abandonCount += 1
    if holdAbandon { await withCheckedContinuation { heldAbandon = $0 } }
  }
  func releaseAbandon() { heldAbandon?.resume() }

  // MARK: #3546 §3.7 T1 — scriptable model attribution

  /// The identity this fake reports as loaded; nil (the default) means none, so
  /// every existing scenario reports an unknown model.
  var servingModelIdentity: ASRModelIdentity?
  /// The identity a load would use; nil (the default) means still undecided.
  var requestedModel: ASRModelIdentity?
  func requestedModelIdentity() -> ASRModelIdentity? { requestedModel }
  /// Set at the top of each non-cancelled `finalize` / `retryDecode`, the fake's
  /// stand-in for a vendor-inference entry, freezing `servingModelIdentity` then.
  private(set) var inferenceEntryRecord: ASRInferenceEntry?
  func inferenceEntry(for session: SessionID) -> ASRInferenceEntry? {
    inferenceEntryRecord?.session == session ? inferenceEntryRecord : nil
  }
  var onInferenceEntryRecorded: (@MainActor (SessionID) -> Void)?
  private func noteInferenceEntry() {
    guard let lastSessionID, inferenceEntryRecord?.session != lastSessionID else { return }
    inferenceEntryRecord = ASRInferenceEntry(session: lastSessionID, identity: servingModelIdentity)
    onInferenceEntryRecorded?(lastSessionID)
  }

  /// Mid-recording engine-crash callback (PR-4 §3.2). The kernel sets this
  /// during session setup; `fireEngineInterrupted()` lets a scenario simulate
  /// an ASR-service crash while recording.
  var onEngineInterrupted: (@MainActor () -> Void)?

  /// #1707: controllable result for `recoverFromASRInterruption()`. Defaults
  /// to `.readyForBatchDecode` so scenarios that don't exercise the
  /// ASR-interruption salvage path are unaffected. `asrInterruptionRecoveryDelayTicks`
  /// places the kernel's await deterministically on the fake clock (e.g. to
  /// race a cancel or a second interruption mid-recovery) — this is NOT a
  /// simulation of `ParakeetEngineAdapter`'s own wall-clock deadline (that
  /// mechanism has its own dedicated, real-timing tests); it only controls
  /// when THIS fake's call resolves relative to other scripted events.
  var asrInterruptionRecoveryResult: ASRInterruptionRecoveryOutcome = .readyForBatchDecode
  var asrInterruptionRecoveryDelayTicks = 0
  private(set) var recoverFromASRInterruptionCallCount = 0

  /// #1755 chunk 3 — held-finalize signals (see `.heldFinalize`).
  private(set) var heldFinalizePending = false
  var onHeldFinalizePending: (@MainActor () -> Void)?
  private var heldFinalizeContinuation: CheckedContinuation<Void, Never>?

  /// Resolve the suspended `.heldFinalize` decode as a helper death. Safe to
  /// call when nothing is pending (no-op).
  func resolveHeldFinalizeAsHelperDeath() {
    heldFinalizeContinuation?.resume()
    heldFinalizeContinuation = nil
  }

  func cancelSession(_ id: SessionID) async {
    guard lastSessionID == id else { return }
    await cancel()
  }

  func recoverFromASRInterruption() async -> ASRInterruptionRecoveryOutcome {
    recoverFromASRInterruptionCallCount += 1
    if asrInterruptionRecoveryDelayTicks > 0 {
      await clock.sleep(ticks: asrInterruptionRecoveryDelayTicks)
    }
    return asrInterruptionRecoveryResult
  }

  // MARK: #1707 Phase 2 — retry scripting

  /// Scriptable result for `retryDecode(inputSamples:)`. Defaults to a
  /// deterministic success so a scenario that never explicitly configures a
  /// retry still resolves without hanging. `retryDecodeDelayTicks` mirrors
  /// `asrInterruptionRecoveryDelayTicks`'s place-on-the-fake-clock pattern,
  /// so a scenario can deterministically race a retry against the kernel's
  /// own `withMainActorOrderedDeadline` timeout or a superseding session/cancel.
  var retryDecodeResult: ASREngineOutcome = .transcript(
    ASRResult(
      text: "retried transcript", language: nil, duration: 0, processingTime: 0,
      backendType: .parakeet))
  var retryDecodeDelayTicks = 0
  /// #1946 chunk 2. A REAL blocking wall-clock cost inside `retryDecode`.
  ///
  /// Fires on the main actor as `retryDecode` returns, before the value leaves
  /// the call. A case that blocks here delays the DECODE's return; a case that
  /// enqueues main-actor work instead delays only the CALLER's resume. Both
  /// schedules are needed, because reporting those two clocks apart is the
  /// whole point of the retry measurement.
  ///
  /// The wall-clock cost itself lives in the CASE, never here: this directory
  /// is scanned by `SimulatorWallClockBanTests`, and simulator time comes from
  /// `FakeClock`.
  var onRetryDecodeReturning: (@MainActor () -> Void)?
  private(set) var retryDecodeCallCount = 0
  private(set) var lastRetryDecodeInputSamples: [Float]?
  private(set) var bumpRetryGenerationCallCount = 0

  func retryDecode(inputSamples: [Float]) async -> ASREngineOutcome {
    retryDecodeCallCount += 1
    lastRetryDecodeInputSamples = inputSamples
    eventLog.append(.retryDecode)
    noteInferenceEntry()
    if retryDecodeDelayTicks > 0 {
      await clock.sleep(ticks: retryDecodeDelayTicks)
    }
    if case .transcript(let result) = retryDecodeResult {
      lastResult = result
    }
    onRetryDecodeReturning?()
    return retryDecodeResult
  }

  func bumpRetryGeneration() {
    bumpRetryGenerationCallCount += 1
    eventLog.append(.bumpRetryGeneration)
  }

  // MARK: Observed counters (for FakeEngineTests)

  private(set) var warmUpCallCount = 0
  private(set) var beginSessionCallCount = 0
  private(set) var acceptedBufferCount = 0
  private(set) var acceptAudioAfterTerminalCount = 0
  private(set) var finalizeCallCount = 0
  /// The `batchSamples:` value the most recent `finalize` call received
  /// (PR-4.5 #5) — lets seam tests assert the kernel passes conditioned
  /// audio through instead of `nil`.
  private(set) var lastFinalizeBatchSamples: [Float]? = nil
  private(set) var cancelCallCount = 0
  /// #959: counts `recoverFromWedge()` calls so seam tests can assert ordinary
  /// terminals route through cheap `cancel()` while only the wedge detectors
  /// route through heavy `recoverFromWedge()`.
  private(set) var recoverFromWedgeCallCount = 0
  private(set) var lastUnloadPolicy: ModelUnloadPolicy?
  private(set) var lastSessionID: SessionID?
  /// The `streaming` flag the kernel passed on the last `beginSession()` —
  /// lets a scenario assert the kernel's streaming-policy decision (PR-4 §3.4).
  private(set) var lastStreamingRequested: Bool?
  /// Count of mid-session engine-switch requests (A18). The request models a
  /// factory-preference change (PR-6 owns the factory); it does NOT mutate
  /// this engine's `behavior`, so the active session keeps its transcript.
  private(set) var midSessionSwitchRequestCount = 0

  // MARK: PR-5 Rung 2B (#827) — kernel call-site observation
  //
  // Counters + event log for the kernel's calls to the three optional adapter
  // hooks (`warmUpFromCache`, `cancelPendingUnload`, `observeSpeechSegments`).
  // The event log records ordered lifecycle events so the behavioral tests
  // assert position, not just count.

  private(set) var cancelPendingUnloadCallCount = 0
  private(set) var warmUpFromCacheCallCount = 0
  // Signal-based waiter for `warmUpFromCacheCallCount` — `preWarm` parks inside
  // `warmUpFromCache` (blocked on `warmUpFromCacheBlocker`), so the test can't
  // await the parked `preWarm` task. It awaits `waitForWarmUpFromCacheCount(1)`
  // instead of yield-polling the counter (#875).
  private var warmUpFromCacheWaiters = CountWaiters("warmUpFromCacheCallCount")
  private(set) var observeSpeechSegmentsCallCount = 0
  /// The segments argument from the most recent `observeSpeechSegments(_:)`
  /// call — lets VAD-source-precedence tests assert the kernel passes its own
  /// computed `vadSegments` array verbatim.
  private(set) var lastObservedSpeechSegments: [SpeechSegment]?

  /// Ordered log of lifecycle events the kernel triggers on this adapter. Used
  /// by the Rung 2B lifecycle-order tests; append from every adapter method.
  private(set) var eventLog: [FakeEngineEvent] = []

  /// When `true`, `warmUpFromCache()` throws `FakeEngineCacheError.simulated`
  /// AFTER incrementing its counter and appending its event. The
  /// failure-bypass test sets this to assert the kernel's `try?` swallow
  /// holds.
  var warmUpFromCacheThrows: Bool = false

  /// When set, `warmUpFromCache()` parks on this continuation until the test
  /// resumes it via `releaseWarmUpFromCacheBlocker()`. The post-await
  /// reentrancy guard test uses this to hold the preWarm continuation while
  /// a second session is minted.
  private var warmUpFromCacheBlocker: CheckedContinuation<Void, Never>?
  /// When `true`, the next `warmUpFromCache()` call parks on
  /// `warmUpFromCacheBlocker`. Test-only.
  var blockWarmUpFromCache: Bool = false

  /// Resume any pending `warmUpFromCacheBlocker` continuation (test-only).
  func releaseWarmUpFromCacheBlocker() {
    if let continuation = warmUpFromCacheBlocker {
      warmUpFromCacheBlocker = nil
      continuation.resume()
    }
  }

  /// Last successful finalize() result (PR-5 Rung 2A). `var` (not
  /// `private(set)`) so the metadata-propagation sentinel test can seed it
  /// from another file; the simulator already exposes `var behavior` the
  /// same way. Cleared in `beginSession()` and `cancel()`; assigned in
  /// `finalize(...)` only on `.transcript(...)`.
  var lastResult: ASRResult?

  /// Record a mid-session engine-switch request (A18, PR-3 plan §3.6). A
  /// no-op against the running adapter — proves the request was inert.
  func noteMidSessionSwitchRequest() {
    midSessionSwitchRequestCount += 1
  }

  // MARK: Terminal latch

  /// `true` once `cancel()` or `finalize()` has completed — `acceptAudio(_:)`
  /// after this is a no-op (PR-1 §B.2.2).
  private var isTerminal = false
  private var isCancelled = false

  // MARK: Progress streams

  private let clock: FakeClock
  /// `var` so a scenario's `EngineDirective.setLoadProgressAbsent` can model
  /// the nil-stream case (A19) without reconstructing the engine.
  var loadProgressAbsent: Bool
  var finalizeProgressAbsent: Bool

  private let loadStream: AsyncStream<ASRLoadProgressTick>
  private let loadContinuation: AsyncStream<ASRLoadProgressTick>.Continuation
  /// #2787: a FRESH stream per read, mirroring `ParakeetEngineAdapter` — the
  /// kernel reads once per decode attempt, and a tick yielded on an older
  /// stream must not be counted against a later attempt. `emitFinalizeTick` /
  /// `emitObservationTick` yield on the LATEST; `emitObservationTickOnPreviousStream`
  /// deliberately targets the one before it.
  private var finalizeContinuation: AsyncStream<ASRFinalizeProgressTick>.Continuation
  private var previousFinalizeContinuation: AsyncStream<ASRFinalizeProgressTick>.Continuation?
  private var loadMarker: UInt64 = 0
  private var finalizeMarker: UInt64 = 0

  /// `nil` when the engine exposes no load-progress stream — the kernel then
  /// does signal-free `warmingUp` (PR-1 §B.2.2).
  var loadProgress: AsyncStream<ASRLoadProgressTick>? {
    loadProgressAbsent ? nil : loadStream
  }

  /// #1339: the simulator opts in whenever it exposes a load stream so the
  /// driver topology tests can exercise guard arm/disarm without a real
  /// progress file (the guard never FIRES in tests — firing is watcher-level
  /// tested with a ManualClock).
  var warmupStallGuardEligible: Bool { !loadProgressAbsent }

  /// `nil` when the engine exposes no finalize-progress stream.
  var finalizeProgress: AsyncStream<ASRFinalizeProgressTick>? {
    guard !finalizeProgressAbsent else { return nil }
    let (stream, continuation) = AsyncStream.makeStream(of: ASRFinalizeProgressTick.self)
    previousFinalizeContinuation = finalizeContinuation
    finalizeContinuation = continuation
    return stream
  }

  /// #2787: settable so a scenario can end a session with the fake's decode
  /// "still running" and assert the driver projects `.stoppedWaitingForDecode`.
  var isVendorDecodeInFlight: Bool = false

  // MARK: Wedge continuations

  private var loadWedgeContinuation: CheckedContinuation<Void, Never>?
  private var finalizeWedgeContinuation: CheckedContinuation<Void, Never>?

  init(
    behavior: FakeEngineBehavior,
    clock: FakeClock,
    loadProgressAbsent: Bool = false,
    finalizeProgressAbsent: Bool = false
  ) {
    self.behavior = behavior
    self.clock = clock
    self.loadProgressAbsent = loadProgressAbsent
    self.finalizeProgressAbsent = finalizeProgressAbsent
    (loadStream, loadContinuation) = AsyncStream.makeStream(of: ASRLoadProgressTick.self)
    (_, finalizeContinuation) = AsyncStream.makeStream(of: ASRFinalizeProgressTick.self)
  }

  // MARK: Warm-up

  /// Writes the call's receipt like the production adapters: `servingModelIdentity` loaded
  /// on success, `requestedModel` not loaded on a thrown load.
  func warmUp(modelReceipt: WarmUpModelReceipt?) async throws {
    do {
      try await performWarmUp()
      modelReceipt?.attribution = servingModelIdentity.map {
        ASRModelAttribution(identity: $0, loaded: true, inferenceReached: false)
      }
    } catch {
      modelReceipt?.attribution = requestedModel.map {
        ASRModelAttribution(identity: $0, loaded: false, inferenceReached: false)
      }
      throw error
    }
  }

  private func performWarmUp() async throws {
    warmUpCallCount += 1
    eventLog.append(.warmUp)
    // Idempotent: safe to call when already ready (PR-1 §B.2.2).
    if readiness == .ready { return }
    readiness = .warming
    switch behavior {
    case .slowLoad(let ticksToReady):
      await clock.sleep(ticks: ticksToReady)
      if failingLoads > 0 {
        failingLoads -= 1
        readiness = .notReady
        throw FakeEngineCacheError.simulated
      }
      readiness = .ready
    case .wedgeOnLoad:
      // The load emits a few progress ticks (arming the kernel's wedge
      // watcher) then goes silent — a genuine cadence stall (PR-3 plan §3.7).
      // It suspends until `recoverFromWedge()` resumes us (#959: the kernel's
      // load-wedge detector calls that, not cheap `cancel()`); best-effort load
      // cancellation (D6): `warmUp()` throws once released.
      // If a discard ALREADY ran (cancel-before-warmUp ordering set `isCancelled`),
      // there is no future release to resume the continuation — parking would
      // hang. Throw immediately instead.
      if isCancelled { throw ASREngineError.wedged }
      emitLoadTick()
      emitLoadTick()
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        loadWedgeContinuation = continuation
      }
      throw ASREngineError.wedged
    case .failLoad(let error):
      readiness = .notReady
      throw error
    default:
      readiness = .ready
    }
  }

  /// Emit one load-progress tick (driven by a scenario's `emitLoadTick`).
  func emitLoadTick() {
    loadMarker += 1
    loadContinuation.yield(ASRLoadProgressTick(marker: loadMarker))
  }

  // MARK: Session lifecycle

  func beginSession(
    _ id: SessionID, options: TranscriptionOptions, streaming: Bool
  ) async throws {
    beginSessionCallCount += 1
    eventLog.append(.beginSession)
    lastSessionID = id
    lastStreamingRequested = streaming
    isTerminal = false
    isCancelled = false
    // Mirror the real Parakeet adapter's per-session reset
    // (`ParakeetEngineAdapter.swift:163`) — a fresh session should not inherit
    // a prior finalize's batchSamples snapshot in tests.
    lastFinalizeBatchSamples = nil
    // PR-5 Rung 2A: clear last finalize result so the new session starts
    // with no stale metadata, matching the Parakeet conformer.
    lastResult = nil
  }

  func acceptAudio(_ buffer: AudioBufferHandoff) {
    // A call after a terminal session MUST be a no-op (PR-1 §B.2.2).
    if isTerminal {
      acceptAudioAfterTerminalCount += 1
      return
    }
    acceptedBufferCount += 1
    eventLog.append(.acceptAudio)
  }

  /// Fired at the TOP of each `finalize`, with this call's 1-based index. Lets a
  /// scenario act BETWEEN salvage-ladder candidates — the only window in which
  /// a session can be superseded mid-ladder rather than before or after it.
  var onFinalizeCall: (@MainActor (Int) -> Void)?

  func finalize(batchSamples: [Float]) async -> ASREngineOutcome {
    finalizeCallCount += 1
    onFinalizeCall?(finalizeCallCount)
    eventLog.append(.finalize)
    // `beginSession` resets this to nil so a fresh session sees nil if its
    // finalize is never reached — only the LAST finalize's value survives.
    lastFinalizeBatchSamples = batchSamples
    // After `cancel()`, `finalize()` MUST return `.cancelled` (PR-1 §B.2.2).
    if isCancelled {
      isTerminal = true
      return .cancelled
    }
    noteInferenceEntry()
    let outcome: ASREngineOutcome
    switch behavior {
    case .batchSuccess(let text):
      outcome = .transcript(makeResult(text: text))
    case .streamingSuccess(_, let final):
      outcome = .transcript(makeResult(text: final))
    case .empty(let hadSpeechEvidence):
      outcome = .empty(hadSpeechEvidence: hadSpeechEvidence)
    case .crashOnFinalize:
      // An engine crash surfaces as a VALUE, never a throw, never a hang.
      outcome = .failed(.engineCrashed)
    case .heldFinalize:
      // #1755 chunk 3: a genuine suspended decode. Signal registration, park
      // on the continuation, and — once the test resolves it — surface the
      // helper death exactly as Chunk 1's drained continuation does.
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        // Store FIRST, then signal — the signal structurally proves the
        // continuation is registered and resolvable.
        heldFinalizeContinuation = continuation
        heldFinalizePending = true
        onHeldFinalizePending?()
      }
      heldFinalizePending = false
      if isCancelled {
        isTerminal = true
        return .cancelled
      }
      outcome = .failed(.engineCrashed)
    case .wedgeOnFinalize:
      // The finalize emits a few finalize-progress ticks (arming the kernel's
      // wedge watcher) then goes silent — a genuine cadence stall (PR-3 plan
      // §3.7). It suspends until `cancel()` resumes us; once released, returns
      // `.cancelled` per the post-cancel MUST clause.
      emitFinalizeTick()
      emitFinalizeTick()
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        finalizeWedgeContinuation = continuation
      }
      isTerminal = true
      return .cancelled
    case .slowFinalize(let ticksToFinal, let text):
      // `finalize()` dwells `ticksToFinal` logical ticks then returns — a
      // genuine in-flight `transcribing` window, no wedge (no progress
      // ticks are emitted, so no watcher arms).
      await clock.sleep(ticks: ticksToFinal)
      if isCancelled {
        isTerminal = true
        return .cancelled
      }
      outcome = .transcript(makeResult(text: text))
    case .cancelled:
      outcome = .cancelled
    case .slowLoad:
      // A slow load is a load-phase delay; once warm-up completes the engine
      // transcribes normally. Scenarios A3 / A19 model slow-warm-up-then-success
      // and must be able to finalize to a transcript.
      outcome = .transcript(makeResult(text: "transcribed after slow load"))
    case .wedgeOnLoad:
      // The load wedged; A4 cancels before finalize (handled by the
      // post-cancel branch above). A defensive finalize surfaces a load failure.
      outcome = .failed(.loadFailed)
    case .failLoad:
      // #1388: the load threw before any session could begin; a defensive
      // finalize surfaces a load failure (same stance as .wedgeOnLoad).
      outcome = .failed(.loadFailed)
    case .emptyThenScripted(let text, let emptyCalls, let thenFailure):
      // #1434: `finalizeCallCount` was already incremented above, so call N
      // (1-based) sees finalizeCallCount == N.
      if finalizeCallCount <= emptyCalls {
        outcome = .empty(hadSpeechEvidence: true)
      } else if thenFailure {
        outcome = .failed(.engineCrashed)
      } else {
        outcome = .transcript(makeResult(text: text))
      }
    }
    isTerminal = true
    // PR-5 Rung 2A: honor the §4 contract, assigning only on .transcript(...).
    if case .transcript(let result) = outcome {
      lastResult = result
    }
    return outcome
  }

  /// Emit one finalize-progress tick (driven by a scenario's `emitFinalizeTick`).
  func emitFinalizeTick() {
    finalizeMarker += 1
    finalizeContinuation.yield(ASRFinalizeProgressTick(marker: finalizeMarker))
  }

  /// #2787: emit one OBSERVATION tick — the shape Parakeet's adapter produces
  /// from a vendor "chunk scheduled" report. Must reach the checkpoint and
  /// must NOT arm the finalize-wedge detector.
  func emitObservationTick() {
    finalizeMarker += 1
    finalizeContinuation.yield(
      ASRFinalizeProgressTick(marker: finalizeMarker, kind: .observation))
  }

  /// #2787: a LATE report from a previous decode attempt (the stream the kernel
  /// read before the current one). Must never reach the current attempt's count.
  func emitObservationTickOnPreviousStream() {
    finalizeMarker += 1
    previousFinalizeContinuation?.yield(
      ASRFinalizeProgressTick(marker: finalizeMarker, kind: .observation))
  }

  func cancel() async {
    cancelCallCount += 1
    eventLog.append(.cancel)
    // Idempotent — 2+ calls have the same effect as one (PR-1 §B.2.2).
    isCancelled = true
    isTerminal = true
    // PR-5 Rung 2A: cancellation invalidates any prior session's result.
    lastResult = nil
    // #959: cheap discard — it does NOT release a wedged `warmUp()`/`finalize()`.
    // The kernel only routes ordinary terminals here; releasing a wedge is the
    // job of `recoverFromWedge()` below.
    // #1755 chunk 3: the HELD finalize is the exception — release it on cancel
    // so a cancelling test cannot leak the continuation (it then returns
    // `.cancelled` per the post-cancel MUST clause above).
    heldFinalizeContinuation?.resume()
    heldFinalizeContinuation = nil
  }

  /// #959 HEAVY wedge recovery. Does the same teardown as `cancel()` PLUS
  /// releasing any wedged `warmUp()` / `finalize()` continuation (best-effort,
  /// D6) — the behavior that used to live in `cancel()`. Tracked under its OWN
  /// counter (not `cancelCallCount`) so seam tests can assert routing: the
  /// kernel's load-wedge / finalize-wedge detectors call this; ordinary
  /// terminals call cheap `cancel()`.
  func recoverFromWedge() async {
    recoverFromWedgeCallCount += 1
    eventLog.append(.recoverFromWedge)
    isCancelled = true
    isTerminal = true
    lastResult = nil
    if let continuation = loadWedgeContinuation {
      loadWedgeContinuation = nil
      continuation.resume()
    }
    if let continuation = finalizeWedgeContinuation {
      finalizeWedgeContinuation = nil
      continuation.resume()
    }
  }

  func applyUnloadPolicy(_ policy: ModelUnloadPolicy) {
    lastUnloadPolicy = policy
  }

  // MARK: PR-5 Rung 2B (#827) — optional adapter hook overrides
  //
  // Override the three protocol-extension defaults so the behavioral tests
  // can assert the kernel call counts AND lifecycle ordering.

  func cancelPendingUnload() {
    cancelPendingUnloadCallCount += 1
    eventLog.append(.cancelPendingUnload)
  }

  func warmUpFromCache() async throws {
    warmUpFromCacheCallCount += 1
    warmUpFromCacheWaiters.notify(reached: warmUpFromCacheCallCount)
    eventLog.append(.warmUpFromCache)
    if blockWarmUpFromCache {
      await withCheckedContinuation {
        (continuation: CheckedContinuation<Void, Never>) in
        warmUpFromCacheBlocker = continuation
      }
    }
    if warmUpFromCacheThrows {
      throw FakeEngineCacheError.simulated
    }
  }

  /// Await until `warmUpFromCacheCallCount >= target`. Resolves immediately if
  /// already reached, else parks until `warmUpFromCache` is entered.
  ///
  /// PURE signal wait — NO wall-clock timeout net, because this file lives
  /// under `Simulator/` where `SimulatorWallClockBanTests` forbids any
  /// wall-clock sleep API (determinism rests on `FakeClock`). The signal is
  /// deterministic (`preWarm` always calls `warmUpFromCache`); were it ever to
  /// not arrive, the test hangs and surfaces as a loud CI job timeout — a
  /// visible failure, not the silent false-pass the timeout net guards against
  /// elsewhere.
  func waitForWarmUpFromCacheCount(_ target: Int) async {
    if warmUpFromCacheCallCount >= target { return }
    let id = UUID()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      warmUpFromCacheWaiters.install(id: id, target: target, continuation)
    }
  }

  /// Most-recent `rawCaptureSamples` argument from `observeSpeechSegments`
  /// — exposed for kernel-seam tests asserting the adapter receives the
  /// authoritative `captureResult.samples` (#827).
  private(set) var lastObservedRawCaptureSamples: [Float] = []

  func observeSpeechSegments(_ segments: [SpeechSegment], rawCaptureSamples: [Float]) {
    observeSpeechSegmentsCallCount += 1
    lastObservedSpeechSegments = segments
    lastObservedRawCaptureSamples = rawCaptureSamples
    eventLog.append(.observeSpeechSegments(count: segments.count))
  }

  /// Simulate a mid-recording engine crash — drives the kernel's
  /// `asrInterrupted` terminal (PR-4 §3.2).
  func fireEngineInterrupted() {
    onEngineInterrupted?()
  }

  // MARK: Helpers

  private func makeResult(text: String) -> ASRResult {
    // `"en"`, not nil, because this simulator claims `.parakeet` and the real
    // Parakeet backend hard-codes English on every result it produces
    // (`ParakeetBackend.swift:166,235`) — it transcribes no other language.
    // A nil here made the simulator report a state the engine it stands in for
    // cannot reach, which then read as "language unknown" to every consumer
    // that asks (#1785).
    guard let engineWords = finalizeWordTimings?[text] else {
      return ASRResult(
        text: text, language: "en", duration: 0, processingTime: 0, backendType: .parakeet)
    }
    // The decode's own length: the batch samples this `finalize` call received.
    let durationMs = (lastFinalizeBatchSamples?.count ?? 0) * 1000 / 16_000
    let mapped = WordTimingRangeMapper.map(
      text: text, audioDurationMs: durationMs,
      words: engineWords.map { (word: $0.word, startMs: $0.startMs, endMs: $0.endMs) })
    return ASRResult(
      text: text, language: "en", duration: 0, processingTime: 0, backendType: .parakeet,
      wordTimings: mapped.words, wordTimingCoverage: mapped.coverage)
  }
}
