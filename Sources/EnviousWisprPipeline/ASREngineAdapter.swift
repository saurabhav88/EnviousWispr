@preconcurrency import AVFoundation
import EnviousWisprCore
import Foundation

// MARK: - Engine-adapter contract (epic #827, PR-1 §B.2 → PR-2)
//
// `ASREngineAdapter` is the uniform, kernel-facing orchestration contract that
// both ASR engines plug into. PR-1's kernel-contract spec
// (`docs/feature-requests/issue-PR1-2026-05-21-behavior-inventory-kernel-contract.md`
// §B.2) defines the surface; PR-2 makes it compilable Swift. It is INERT in
// PR-2: no production type conforms to or calls it yet. `FakeEngine` (test
// target) is the PR-2 conformer and the proof the surface is implementable;
// the `RecordingSessionKernel` (PR-3) becomes the caller; the real Parakeet
// and Whisper adapters (PR-4 / PR-5) become the production conformers.
//
// Placement: `EnviousWisprPipeline`, not `EnviousWisprASR` — this is a
// kernel-facing orchestration contract, not the engine-internal `ASRBackend`
// actor protocol (PR-1 §B.2).

/// A `UUID`-backed recording-session identity, minted by the kernel at every
/// `idle → preparing` / `terminal → preparing` transition (PR-1 §B.1.5).
///
/// Distinct from the capture layer's `AudioCaptureInterface.currentCaptureSessionID`
/// (`UInt64`), which is an unrelated per-source capture counter. A `SessionID`
/// is never reused.
package struct SessionID: Hashable, Sendable {
  let raw: UUID

  init(_ raw: UUID = UUID()) {
    self.raw = raw
  }
}

/// Self-declared engine identity (epic #827, PR-5 Rung 1). Replaces the
/// kernel- and factory-side hard-coded `.parakeet` literals: each
/// `ASREngineAdapter` conformer declares its identity, and the kernel /
/// factory read identity from `adapter.engineIdentity` rather than
/// branching on engine type (epic §3.4).
package struct ASREngineIdentity: Sendable {
  package let backendType: ASRBackendType
  package var rawValue: String { backendType.rawValue }
  package var displayName: String { backendType.displayName }

  package init(backendType: ASRBackendType) {
    self.backendType = backendType
  }
}

/// The first vendor-inference entry of one session (#3546 plan §3.7 T1).
package struct ASRInferenceEntry: Sendable, Equatable {
  package let session: SessionID
  package let identity: ASRModelIdentity?

  package init(session: SessionID, identity: ASRModelIdentity?) {
    self.session = session
    self.identity = identity
  }
}

/// One warm-up call's model outcome (#3546 plan §3.7 T1), owned by the caller that passed it
/// to `warmUp(modelReceipt:)`. Each call writes only its own receipt, so a warm-up that
/// finishes late can never hand its outcome to another caller.
@MainActor
package final class WarmUpModelReceipt {
  /// The model this warm-up published (`loaded: true`), or the request its last physical
  /// load attempted (`loaded: false`); `nil` when it failed before any load or the engine
  /// names no model.
  package var attribution: ASRModelAttribution?

  package init() {}
}

/// Static capability flags an engine adapter advertises so the kernel can
/// branch on `capabilities` rather than on engine identity (PR-1 §B.2.1,
/// D15). An optional capability the adapter does not support MUST degrade
/// cleanly.
package struct ASREngineCapabilities: Sendable {
  /// The engine decodes incrementally and accepts `acceptAudio(_:)` during
  /// recording (Parakeet). `false` for batch-after-stop engines (Whisper).
  package let supportsStreaming: Bool

  /// The engine can detect the spoken language (Whisper). `false` for
  /// Parakeet.
  ///
  /// TODO(PR-5 telemetry): the Whisper adapter must surface its
  /// engine-internal telemetry at this seam: `language.detected`,
  /// `language.lid_abstained`, `language.transcription_latency`,
  /// LID perf signpost logs (`lid_perf_signpost`), and incremental-finalize
  /// AppLogger lines. The lifecycle sink only owns kernel-level events.
  package let supportsLanguageDetection: Bool

  /// The engine's ASR decodes the kernel-conditioned (VAD-trimmed) batch buffer
  /// passed to `finalize(batchSamples:)` (Parakeet). `false` for engines that
  /// ignore `batchSamples` and decode the raw capture instead (Whisper, which
  /// derives `clipTimestamps` from VAD segments over the raw audio). Gates the
  /// #950 tail-trim diagnostic: "audio dropped before ASR by the VAD trim" is
  /// only meaningful when the engine actually consumes the trimmed buffer.
  /// Defaulted `true` so existing constructions stay source-compatible; the only
  /// `false` is Whisper.
  package let decodesConditionedBatchSamples: Bool

  package init(
    supportsStreaming: Bool,
    supportsLanguageDetection: Bool,
    decodesConditionedBatchSamples: Bool = true
  ) {
    self.supportsStreaming = supportsStreaming
    self.supportsLanguageDetection = supportsLanguageDetection
    self.decodesConditionedBatchSamples = decodesConditionedBatchSamples
  }
}

/// Adapter warm-up / model-load readiness (PR-1 §B.2.1). Warm-but-idle is the
/// kernel's `idle` state with `readiness == .ready` — there is no separate
/// `ready` FSM state (PR-1 §B.1, D1).
public enum ASREngineReadiness: Sendable {
  case notReady
  case warming
  case ready
}

/// A closed, normalized engine-failure enum. The kernel never branches on
/// engine-specific error types (PR-1 §B.2.1, epic §3.4) — each adapter maps
/// its internal errors into one of these cases.
package enum ASREngineError: Error, Sendable {
  /// Model warm-up / load failed.
  case loadFailed
  /// The decoder failed to produce a result.
  case decodeFailed
  /// The engine process crashed during `finalize()` — surfaced as a value,
  /// never as a thrown error the kernel must catch, never as a hang
  /// (PR-1 §B.2.2).
  case engineCrashed
  /// The engine wedged — no progress signal advanced (PR-1 §B.1.7).
  case wedged
}

/// #1525 PR G. Pins each case's exact measured current wire identity
/// (`docs/audits/2026-07-14-1525-pr-g-preflight.md` §1) — plain declaration
/// order, no payload-shape anomaly (all 4 cases carry no associated value).
/// `.wedged` has a kernel capture route (`RecordingSessionKernel`'s
/// finalize cadence-stall detector) but it cannot arm against either real
/// production adapter today — both `ParakeetEngineAdapter` and
/// `WhisperEngineAdapter` return `nil` for `finalizeProgress`, the signal
/// the detector requires (only the test-only `FakeEngine` exposes it). All
/// 4 cases are pinned defensively. The members say `public` to satisfy the
/// public protocol; the type's `package` visibility caps them. NEVER change any
/// of these strings once shipped.
extension ASREngineError: StableSentryErrorIdentity {
  public var sentryFingerprintDescriptor: String {
    switch self {
    case .loadFailed: return "EnviousWisprPipeline.ASREngineError#0"
    case .decodeFailed: return "EnviousWisprPipeline.ASREngineError#1"
    case .engineCrashed: return "EnviousWisprPipeline.ASREngineError#2"
    case .wedged: return "EnviousWisprPipeline.ASREngineError#3"
    }
  }

  public var sentrySemanticID: String {
    switch self {
    case .loadFailed: return "asrengine.load_failed"
    case .decodeFailed: return "asrengine.decode_failed"
    case .engineCrashed: return "asrengine.engine_crashed"
    case .wedged: return "asrengine.wedged"
    }
  }
}

/// The normalized outcome of one `finalize()` call (PR-1 §B.2.1). The kernel
/// consumes exactly one of these per session and never sees an engine-specific
/// result type.
package enum ASREngineOutcome: Sendable {
  /// A non-empty raw transcript.
  case transcript(ASRResult)
  /// The decoder produced nothing. `hadSpeechEvidence` routes the kernel to
  /// `failed(asrEmpty)` vs `noSpeech` (PR-1 §B.1.2).
  case empty(hadSpeechEvidence: Bool)
  /// `finalize()` was called after `cancel()` — never partial text
  /// (PR-1 §B.2.2).
  case cancelled
  /// A typed, normalized engine failure.
  case failed(ASREngineError)
}

/// #1707: the outcome of `ASREngineAdapter.recoverFromASRInterruption()` —
/// confirming (rebuilding if necessary) that THIS adapter's engine can decode
/// right now, after an ASR-interruption signal arrived mid-recording. Not a
/// `Failure` in the `ASREngineOutcome` sense — it precedes any decode
/// attempt, so there is nothing to retry, only a readiness confirmation to
/// make before the FIRST (and only) decode attempt over the salvaged audio.
package enum ASRInterruptionRecoveryOutcome: Equatable, Sendable {
  /// The engine is confirmed ready; the kernel may proceed to `finalize`.
  case readyForBatchDecode
  /// Recovery could not confirm readiness (reconnect/reload failed, or the
  /// engine reports not-ready after the attempt completes).
  case failed
  /// The attempt was superseded — a newer session/load, an explicit
  /// cancellation, or a bounded deadline expired before readiness could be
  /// confirmed.
  case cancelled
}

/// A wedge-detection progress tick emitted during model warm-up (PR-1 §B.1.7,
/// §B.2.1). The kernel watches *cadence* — absence of ticks, not absence of
/// completion-within-a-deadline — so there is no wall-clock timeout.
package struct ASRLoadProgressTick: Sendable {
  /// Monotonic progress marker. The kernel treats a stalled marker as a wedge.
  package let marker: UInt64

  package init(marker: UInt64) {
    self.marker = marker
  }
}

/// A wedge-detection progress tick emitted during `finalize()` (PR-1 §B.1.7,
/// §B.2.1). Same cadence-watching semantics as `ASRLoadProgressTick`.
package struct ASRFinalizeProgressTick: Sendable {
  /// #2787: what a tick is allowed to DO in the kernel.
  package enum Kind: Sendable, Equatable {
    /// A liveness signal: the first arms `detectFinalizeWedge`, and a long
    /// silence after it is a wedge the kernel tears down (PR-1 §B.1.7).
    case progress
    /// An observation only: recorded on the take's checkpoint
    /// (`decode_chunk_scheduled`) and nothing else. Never arms the detector —
    /// the vendor reports a chunk when it is SCHEDULED, not finished, so
    /// silence between these is not evidence of anything.
    case observation
  }

  /// Monotonic progress marker.
  package let marker: UInt64
  package let kind: Kind

  package init(marker: UInt64, kind: Kind = .progress) {
    self.marker = marker
    self.kind = kind
  }
}

/// A carrier wrapping one captured audio buffer for the kernel → adapter
/// handoff (PR-1 §B.3). The kernel calls `acceptAudio(_:)` for every captured
/// buffer; a streaming adapter forwards it, a batch adapter buffers or no-ops.
///
/// 2026-05-22 erratum (PR-4, plan §3.4). PR-1 §B.3 and the PR-3 plan deferred
/// the production PCM-representation decision to PR-4 — the first PR with a
/// real audio thread feeding the kernel. PR-4 resolves it: the carrier holds
/// the `AVAudioPCMBuffer` directly (PR-1 §B.3 option b), not an owned `[Float]`
/// copy. The production Parakeet adapter feeds streaming ASR through
/// `ASRManagerInterface.feedAudio(_:)`, which takes an `AVAudioPCMBuffer`; an
/// owned-`[Float]` carrier would force a buffer reconstruction the shipped
/// streaming path (old Parakeet pipeline) never does.
///
/// `@unchecked Sendable`: `AVAudioPCMBuffer` is not `Sendable`, but the buffer
/// is created on the audio thread, wrapped here exactly once, and handed to
/// `@MainActor` exactly once — never touched from two threads. This is the
/// shipped `nonisolated(unsafe)` cross-actor-buffer transfer discipline
/// (`swift-patterns.md`).
package struct AudioBufferHandoff: @unchecked Sendable {
  /// 16 kHz mono Float32 capture buffer.
  package let buffer: AVAudioPCMBuffer
  /// Frame count in `buffer` (`buffer.frameLength`).
  package let frameCount: Int
  /// Monotonic sequence number stamped on the audio thread. A streaming
  /// adapter that needs strict order reorders by `sequence`; a batch adapter
  /// ignores it (PR-1 §B.3).
  package let sequence: UInt64
  /// The session this buffer belongs to. A buffer whose `sessionID` is not the
  /// kernel's current session is dropped (PR-1 §B.3, FSM invariant 7).
  package let sessionID: SessionID

  package init(
    buffer: AVAudioPCMBuffer, frameCount: Int, sequence: UInt64, sessionID: SessionID
  ) {
    self.buffer = buffer
    self.frameCount = frameCount
    self.sequence = sequence
    self.sessionID = sessionID
  }
}

/// The uniform, kernel-facing engine-adapter contract (PR-1 §B.2.1).
///
/// An adapter owns its own ASR and rescue. Invariant (epic §4): an adapter
/// never touches capture, finalization, paste, UI, or kernel state. The
/// MUST / MUST NOT clauses in PR-1 §B.2.2 define the behavior every conformer
/// (`FakeEngine`, and the PR-4 / PR-5 real adapters) must implement.
// #1707 Phase 2: `Sendable` added so `retryDecode(inputSamples:)` can be
// captured by name (`[adapter]`) inside `withMainActorOrderedDeadline`'s `@Sendable`
// `operation` closure — capturing the EXISTENTIAL `any ASREngineAdapter`
// directly (unlike a concrete `@MainActor` class, e.g. Phase 1's own
// `recoverFromASRInterruption()` capturing `[weak self]`) does not get the
// same automatic Sendable-safety inference the compiler grants concrete
// MainActor-isolated types. Every conformer is `@MainActor`-isolated, so
// `@unchecked Sendable` on each concrete conformer is the correct, safe
// annotation — MainActor isolation (not value semantics) is what actually
// prevents the data race the compiler cannot otherwise verify through this
// existential boundary.
@MainActor
package protocol ASREngineAdapter: AnyObject, Sendable {
  // MARK: Identity & capability

  /// Self-declared engine identity. The kernel and factory read identity from
  /// here rather than branching on engine type (epic §3.4: kernel never
  /// branches on engine identity).
  var engineIdentity: ASREngineIdentity { get }

  /// Static capability flags (PR-1 §B.2.1).
  var capabilities: ASREngineCapabilities { get }

  /// Current warm-up / load readiness.
  var readiness: ASREngineReadiness { get }

  /// #5622: true only when the app itself freed a loaded model (a macOS memory event, or the
  /// "Unload model after" timer). A press then records and the model loads beside the take.
  var canRecordWhileReloading: Bool { get }

  /// #5622: true when a load error needs the person (a missing or bad model file), so the same
  /// take does not try the load again.
  func loadFailureNeedsUserAction(_ error: any Error) -> Bool

  // MARK: Model attribution (#3546 plan §3.7 T1)
  //
  // Observation only: nothing branches on these. No protocol defaults on
  // purpose, so a new engine has to say which model it serves rather than
  // inherit a silent "unknown".

  /// The model published READY right now, or `nil` while nothing is loaded.
  var servingModelIdentity: ASRModelIdentity? { get }

  /// The model the next or current load will use, as already decided, or
  /// `nil` while that decision is still pending. Never a guess.
  func requestedModelIdentity() -> ASRModelIdentity?

  /// For one session: whether audio entered vendor inference, and the
  /// serving model frozen at that first entry. `nil` when it never did, or
  /// for any other session. `reached` with a `nil` identity means inference
  /// ran on a model that published no identity (a test double).
  func inferenceEntry(for session: SessionID) -> ASRInferenceEntry?

  /// Told the session whose first vendor-inference entry was just recorded, so the
  /// kernel can refresh that take's crash checkpoint. Observation only.
  var onInferenceEntryRecorded: (@MainActor (SessionID) -> Void)? { get set }

  /// #1275: duration of the most recent silent warm-up inference, in
  /// milliseconds. `nil` for adapters without this concept (default, e.g.
  /// Parakeet) or before the first load's warm-up completes. Read only for
  /// an optional telemetry property — no consumer branches on it.
  var lastWarmupInferenceMs: Int? { get }

  // MARK: Warm-up

  /// Idempotent, sessionless warm-up — drives `readiness` toward `.ready`.
  /// Takes no `SessionID`: it can be driven by a sessionless pre-warm or by a
  /// session's `warmingUp` state. A late completion never drives an FSM
  /// transition by itself — it only updates `readiness` (PR-1 §B.2.2, CN-7).
  /// #3546 §3.7 T1: `modelReceipt`, when given, receives THIS call's model outcome
  /// (`WarmUpModelReceipt`), written inside the call at its own load boundary on success
  /// and on a throw. Observation only.
  func warmUp(modelReceipt: WarmUpModelReceipt?) async throws

  /// OPTIONAL load-wedge signal (PR-1 §B.1.7). `nil` when the engine exposes
  /// no load-progress stream — the kernel then does signal-free `warmingUp`
  /// (no wedge detection, no timeout); it never falls back to a wall-clock
  /// deadline (PR-1 §B.2.2).
  var loadProgress: AsyncStream<ASRLoadProgressTick>? { get }

  /// Latest model-load phase string surfaced by the underlying loader, or
  /// `"warmup"` when the loader doesn't expose phases. Used by the kernel's
  /// model-load-wedge Sentry payload — Div 5 of seam audit (TP:407 read
  /// `snap.lastObservedPhase` from `ModelLoadWatchdog.snapshot`). Default
  /// returns `"warmup"`; adapters that observe phase strings (e.g.
  /// `ParakeetEngineAdapter` via the XPC `loadProgressTickReporter`) override.
  var lastObservedPhase: String { get }

  /// #1339: whether the sessionless warm-up wedge guard may arm over this
  /// adapter's loads. True ONLY when the underlying load's progress lands in
  /// the shared progress file the guard polls. Defaults to `false` (see the
  /// protocol extension) — an adapter must opt in, because arming without a
  /// live signal source turns the listing deadline into a false-positive
  /// cancel of healthy long loads (Codex PR-1 r1 P2).
  var warmupStallGuardEligible: Bool { get }

  // MARK: Session lifecycle

  /// Begin a recording session under `id`. `streaming` carries the kernel's
  /// per-session orchestration decision — `config.useStreamingASR` ANDed with
  /// this adapter's static `capabilities.supportsStreaming` (PR-4 plan §3.4).
  /// The kernel owns the policy; the adapter obeys. `false` means batch-decode
  /// after stop: the adapter MUST NOT open a live stream. An adapter MAY still
  /// fall back to batch from `true` if its own runtime backend check fails.
  func beginSession(_ id: SessionID, options: TranscriptionOptions, streaming: Bool) async throws

  /// Accept one captured buffer. The kernel ALWAYS calls this; the adapter
  /// decides forward-vs-buffer. A call after a terminal session (post-`cancel()`
  /// or post-`finalize()`) MUST be a no-op (PR-1 §B.2.2).
  func acceptAudio(_ buffer: AudioBufferHandoff)

  /// Finalize and produce exactly one outcome. Engine-specific rescue lives
  /// here. After `cancel()`, MUST return `.cancelled` (PR-1 §B.2.2).
  ///
  /// `batchSamples` is the kernel-conditioned ASR-ready audio (PR-4.5 #5 —
  /// VAD-segment filtering, raw fallback, short-utterance padding are
  /// kernel-side, not adapter-side). An empty array means the kernel supplied
  /// no conditioned samples; there is no adapter-owned audio fallback (#3791
  /// removed the per-adapter retained copies, which no production path read).
  /// Per-engine semantics:
  ///
  /// - The Parakeet adapter MUST use `batchSamples` for batch decode and for
  ///   the streaming batch rescue. The kernel-side conditioning is the
  ///   canonical audio for Parakeet's decoder.
  /// - The Whisper adapter MUST NOT use `batchSamples`. Whisper decodes
  ///   with `clipTimestamps` derived from kernel-supplied voiced segments
  ///   (the #452/#560 hallucination-suppression mechanism); the kernel's
  ///   silence-stripping conditioning shifts the time origin and would
  ///   invalidate the segment-derived timestamps. The Whisper adapter
  ///   decodes the raw capture handed in by
  ///   `observeSpeechSegments(_:rawCaptureSamples:)` so the coordinate space
  ///   matches.
  ///
  /// PR-5 Rung 3 (#827) carved out this engine-specific divergence; before
  /// Rung 3 the contract said all adapters MUST use `batchSamples`. Adapters
  /// whose decode requires raw-coordinate audio (engine-internal VAD chunking,
  /// `clipTimestamps` derivation, etc.) MUST document the deviation at the
  /// adapter call site. The streaming path is unaffected: per-buffer feeds
  /// are raw and the kernel's `acceptAudio` contract has not changed.
  func finalize(batchSamples: [Float]) async -> ASREngineOutcome

  /// OPTIONAL `finalize()`-wedge signal (PR-1 §B.1.7). Same `nil` semantics as
  /// `loadProgress`.
  var finalizeProgress: AsyncStream<ASRFinalizeProgressTick>? { get }

  /// #2787: whether a vendor decode this adapter issued is still running,
  /// whoever is waiting for it. Read by the driver at a `.cancelled` terminal
  /// to decide whether the take's audio must survive for a launch replay
  /// (`RecordingRecoveryEnding.stoppedWaitingForDecode`). Backed by the one
  /// `VendorDecodeOccupancy` the composition root owns, never by session state.
  var isVendorDecodeInFlight: Bool { get }

  /// #1707 Phase 2 — a second, bounded decode attempt over audio a PRIOR
  /// `finalize()` call already failed to decode. Distinct from calling
  /// `finalize()` again: both `ParakeetEngineAdapter` and
  /// `WhisperEngineAdapter` self-latch a terminal flag on every exit from
  /// `finalize()` (each adapter's own `isTerminal`), so a second literal
  /// `finalize()` call does not crash — it silently misbehaves. `inputSamples`
  /// is REQUIRED (non-optional) — never falls back to adapter-held state,
  /// because that state is already gone. Named `inputSamples`, NOT
  /// `batchSamples`: for Whisper this is raw capture, not a "batch" buffer
  /// in the sense `finalize(batchSamples:)`'s own parameter name implies.
  func retryDecode(inputSamples: [Float]) async -> ASREngineOutcome

  /// #1707 Phase 2: this adapter's own budget for its one live retry decode,
  /// given the sample count of the audio being retried. Length-aware
  /// because decode time scales with recording length (Codex r8 P1: a
  /// single fixed constant either rejects a healthy long decode too early
  /// or wastes time waiting on a short one) — a flat placeholder was
  /// measured 2026-07-20 against the live dev app across {Parakeet,
  /// Whisper} x {~5s, ~20s, ~59s} real audio
  /// (`docs/audits/2026-07-20-recovery-v2-phase2-retry-decode-latency.md`)
  /// and replaced with a fixed-floor-plus-per-second-budget formula, each
  /// conformer tuned from its own measured real-time factor. Pipeline-owned
  /// retry POLICY, not a Core model fact — each conformer computes its own
  /// value directly (no per-backend switch anywhere; `EngineIdentityFreezeTests`
  /// bans an identity-case literal only at KERNEL reader sites, and this
  /// removes the need for one there entirely).
  func retryDecodeTimeoutSeconds(forSampleCount sampleCount: Int) -> Double

  /// Best-effort, honest "stop waiting" signal for a retry that has timed out
  /// — NOT a claim of active cancellation. Neither adapter's decode call is
  /// genuinely interruptible mid-flight. Synchronous, so it can run directly
  /// inside `withMainActorOrderedDeadline`'s `onTimeout` closure. Bumps an
  /// adapter-local generation token; combined with the attempt/commit split,
  /// this is what actually prevents a late-arriving abandoned result from
  /// mutating state belonging to a session that has since moved on.
  func bumpRetryGeneration()

  /// Idempotent discard. Calling it 2+ times has the same effect as once
  /// (PR-1 §B.2.2).
  ///
  /// #959: `cancel()` is the CHEAP, model-preserving session discard — the only
  /// thing ordinary terminals (`noSpeech`/`discarded`/`cancelled`) call. It stops
  /// streaming and clears per-session state, but MUST NOT tear down a healthy
  /// resident model or invalidate the engine's load. A model that was `.ready`
  /// before `cancel()` (no load in flight) stays `.ready`. For a genuinely
  /// wedged load/decode, the kernel's wedge detectors call `recoverFromWedge()`
  /// instead — never `cancel()`.
  func cancel() async

  /// Session-scoped variant of `cancel()`. No-op when `id` is not this adapter's current session,
  /// so a late detached cancel from an earlier take cannot abort a newer one.
  func cancelSession(_ id: SessionID) async

  /// #959: HEAVY wedge recovery — tear the engine down hard so the next press
  /// reloads fresh. Called ONLY by the kernel's load-wedge / finalize-wedge
  /// detectors, never for an ordinary session discard. Does everything `cancel()`
  /// does PLUS the engine-specific kill (Parakeet: XPC service teardown via
  /// `cancelInFlightLoad()`; Whisper: in-process backend unload). MUST be
  /// best-effort and deadline-bounded so a wedged in-process decode cannot hang
  /// the kernel's recovery path. After it returns, `readiness` is expected
  /// `.notReady` and the next press warms the engine.
  func recoverFromWedge() async

  /// #5626: a reload beside the take was still running at the take's limit. Drop it, so the
  /// next press loads afresh instead of joining it. Default: nothing (Cohere and Whisper
  /// cannot start a load until the old one ends).
  func abandonStuckLoad() async

  // MARK: Engine interruption

  /// Fires when the engine's own backend dies mid-recording — distinct from a
  /// crash surfaced through `finalize()` as `.failed(.engineCrashed)`
  /// (PR-1 §B.2.2 covered only the `finalize()`-time crash; a mid-recording
  /// crash was a gap, PR-4 plan §3.2). The kernel sets this during session
  /// setup and routes it to the `asrInterrupted` terminal. An adapter whose
  /// engine has no mid-recording crash signal leaves it nil.
  var onEngineInterrupted: (@MainActor () -> Void)? { get set }

  /// #1707: confirm (rebuilding if necessary) that THIS adapter's engine can
  /// decode right now, after an ASR-interruption signal arrived while a
  /// recording was still `.live`. Called by the kernel exactly once per
  /// salvage attempt, before the one decode attempt over the already-captured
  /// audio — never as a retry of a prior decode.
  ///
  /// Deliberately NO protocol-extension default: an adapter whose engine
  /// cannot have been this signal's source (any adapter but the one with a
  /// real out-of-process connection to lose) must still decide its own
  /// answer explicitly, so a future adapter cannot silently inherit
  /// behavior that is wrong for it. An adapter that was never actually
  /// touched by the signal returns `.readyForBatchDecode` after a real (if
  /// cheap) confirmation that its own engine is genuinely ready — never an
  /// unconditional stub.
  func recoverFromASRInterruption() async -> ASRInterruptionRecoveryOutcome

  // MARK: Cleanup

  /// Apply the model-unload policy (PR-1 §B.2.1, D16).
  func applyUnloadPolicy(_ policy: ModelUnloadPolicy)

  // MARK: Finalization metadata (PR-5 Rung 2A)

  /// The last successful `finalize()` result, or `nil` between sessions.
  /// The kernel's finalization wiring reads `result.{language, duration,
  /// processingTime}` to build `Transcript`; without this on the protocol,
  /// the wiring would have to know the concrete adapter type.
  ///
  /// MUST be `nil` between sessions: cleared at `beginSession()` and
  /// `cancel()`, assigned only by a successful `finalize()` returning
  /// `.transcript(...)`. Read-only on the protocol; each conformer owns the
  /// storage.
  var lastResult: ASRResult? { get }

  // MARK: Optional engine hooks (PR-5 Rung 2A, passive surface)
  //
  // Each has a no-op default in the protocol extension below. Adapters whose
  // engine has a meaningful implementation override; adapters without leave
  // the default. The kernel does NOT call any of these in Rung 2A: that
  // wiring lands in Rung 2B. They are declared now so the contract surface
  // is closed before Rung 3 writes the second adapter.

  /// Best-effort load from on-disk model cache only: no network, no full
  /// in-memory model resolve. Default no-op. Adapters whose engine has a
  /// meaningful cache-only preload path override.
  func warmUpFromCache() async throws

  /// Cancel any pending model-unload timer the engine had armed. Called by
  /// the kernel (in Rung 2B+) when the user signals intent to record soon,
  /// before `beginSession()`. Default no-op. Idempotent.
  func cancelPendingUnload()

  /// Receive the voiced-speech segments computed by the kernel's VAD at the
  /// stop boundary, together with the authoritative raw capture audio those
  /// segments are indexed against. The adapter MAY use them to derive
  /// engine-specific decode parameters (the second engine derives
  /// `clipTimestamps`). Default no-op. The kernel calls this (in Rung 2B+)
  /// once per session, after VAD finalize, before `finalize(batchSamples:)`.
  ///
  /// `rawCaptureSamples` is the kernel's `captureResult.samples` — the SAME
  /// buffer the segment offsets index into. An adapter that decodes with
  /// speech ranges (Whisper) MUST batch-decode THIS buffer (padded), never a
  /// copy rebuilt from the `onBufferCaptured` stream: the adapter's former
  /// shadow copy was rebuilt from that separate, lossy async stream and
  /// diverged in length from `captureResult.samples`, so segment offsets
  /// indexed against the latter overran the former and WhisperKit's clip seek
  /// returned "Audio samples are nil" (PR-5 Rung 5 UAT #827 — restores OLD
  /// `WhisperKitPipeline.swift:614-615` single-coordinate parity). Adapters
  /// that do not consume segments ignore the parameter.
  func observeSpeechSegments(_ segments: [SpeechSegment], rawCaptureSamples: [Float])

  /// `true` when this take ended with a backend failure requiring forced `.immediately` unload.
  var shouldForceUnloadAfterFailure: Bool { get }
}

extension ASREngineAdapter {
  /// Default phase: adapters without a loader-phase surface return the
  /// generic warmup label. Concrete adapters override when they observe
  /// real phase strings.
  public var lastObservedPhase: String { "warmup" }

  /// Default: no warm-up-inference concept (Parakeet). Whisper overrides.
  public var lastWarmupInferenceMs: Int? { nil }

  // PR-5 Rung 2A: no-op defaults for the three optional hooks. Adapters
  // with meaningful semantics override; the others inherit these.
  public func warmUpFromCache() async throws {}
  public func cancelPendingUnload() {}
  public func observeSpeechSegments(
    _ segments: [SpeechSegment], rawCaptureSamples: [Float]
  ) {}
}

extension ASREngineAdapter {
  /// #1339 safe default: not eligible. `ParakeetEngineAdapter` opts in when
  /// its manager feeds the shared progress file; signal-free adapters
  /// (Whisper) and in-process managers stay uncovered.
  public var warmupStallGuardEligible: Bool { false }
  public var shouldForceUnloadAfterFailure: Bool { false }
  public var canRecordWhileReloading: Bool { false }
  public func loadFailureNeedsUserAction(_ error: any Error) -> Bool { false }
  public func abandonStuckLoad() async {}
}
