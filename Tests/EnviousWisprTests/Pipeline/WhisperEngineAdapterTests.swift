@preconcurrency import AVFoundation
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline

// MARK: - WhisperEngineAdapterTests (epic #827, PR-5 Rung 3 §11.2)
//
// Unit coverage for `WhisperEngineAdapter` — the production
// `ASREngineAdapter` Whisper conformer. Drives a configurable
// `StubWhisperBackend` (actor stub conforming to the local
// `WhisperBackendDriving` seam) so no real Whisper model loads. The
// PR-1 §B.2.2 MUST / MUST NOT clauses get adversarial coverage, and the
// coordinate-space lesson (epic §0.5) is locked by `batchSamplesIgnored`.

@MainActor
@Suite(.tags(.productOutcome)) struct WhisperEngineAdapterTests {

  // MARK: Identity (PR-5 Rung 1)

  @Test("engineIdentity: Whisper declares .whisper backend")
  func engineIdentityBackend() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.engineIdentity.backendType == .whisper)
    #expect(adapter.engineIdentity.rawValue == "whisper")
  }

  @Test("engineIdentity: Whisper displayName == Whisper")
  func engineIdentityDisplayName() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.engineIdentity.displayName == "Whisper")
  }

  // MARK: Capabilities + readiness

  @Test("capabilities: Whisper streams (PR-2), detects language, ignores conditioned batch")
  func capabilities() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    // #1308 (Step 2, PR-2): Whisper now advertises streaming so the kernel's
    // `useStreamingASR && supportsStreaming` gate can route the Live-transcription
    // toggle through it (the adapter still degrades to batch for auto language).
    #expect(adapter.capabilities.supportsStreaming == true)
    #expect(adapter.capabilities.supportsLanguageDetection == true)
    // #950 — Whisper ignores `batchSamples` and decodes the raw capture, so
    // the VAD trim does not touch its ASR input; tail-trim diagnostic excluded.
    #expect(adapter.capabilities.decodesConditionedBatchSamples == false)
  }

  @Test("readiness transitions: init → notReady; warmUp → ready; cancel keeps notReady")
  func cachedReadinessTransitions() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.readiness == .notReady)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    await adapter.cancel()
    // Backend was set ready by `prepare()`; cancel only refreshes the cached
    // value from the live backend, so `.ready` is retained when the backend
    // says so. Adversarial path is `applyUnloadPolicy(.immediately)` below.
    #expect(adapter.readiness == .ready)
  }

  // MARK: #3849 — Remove unload and engine-switch park

  @Test("Remove's unloadModel cancels pending model work, unloads, and leaves loading open")
  func unloadModelPreservesRemoveCleanup() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    await adapter.unloadModel()
    #expect(adapter.readiness == .notReady)
    #expect(await backend.unloadCount == 1)
    #expect(await backend.parkCount == 0, "Remove does not park the engine")
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready, "a Remove leaves the next download free to load")
  }

  @Test("parkEngine returns the backend's receipt, marks the engine not ready, and refuses warms")
  func parkEngineForwardsReceiptAndInvalidatesReadiness() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    #expect(await adapter.parkEngine() == UnloadReceipt(freed: 1, remaining: 0))
    #expect(adapter.readiness == .notReady)
    #expect(await backend.parkCount == 1)
    #expect(await backend.unloadCount == 0, "the park is the one teardown")
    await #expect(throws: (any Error).self) { try await adapter.warmUp(modelReceipt: nil) }
    #expect(adapter.readiness != .ready, "a parked engine never becomes ready")
  }

  @Test("unparkEngine reopens loading without claiming the model is ready")
  func unparkEngineForwards() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    _ = await adapter.parkEngine()
    await adapter.unparkEngine()
    #expect(await backend.unparkCount == 1)
    #expect(adapter.readiness == .notReady, "nothing is loaded until the next warm")
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
  }

  // MARK: #959 — heavy recoverFromWedge() (best-effort, deadline-bounded)

  @Test("#959 recoverFromWedge() tears the engine down to .notReady for a fresh reload")
  func recoverFromWedgeForcesNotReady() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    await adapter.recoverFromWedge()
    #expect(adapter.readiness == .notReady, "wedge recovery unloads the in-process backend")
    #expect(await backend.unloadCount == 1)
  }

  @Test("#959 recoverFromWedge() returns within its deadline even if unload() hangs")
  func recoverFromWedgeIsDeadlineBounded() async throws {
    let backend = StubWhisperBackend()
    await backend.setHangUnload(true)
    // Inject a fast fail-open deadline; a wedged in-process unload must NOT hang
    // the kernel's recovery path.
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting,
      wedgeRecoveryUnloadDeadlineSec: 0.05)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    await adapter.recoverFromWedge()  // must return despite the hung unload
    #expect(adapter.readiness == .notReady)
  }

  @Test("readiness goes notReady after applyUnloadPolicy(.immediately) executes")
  func cachedReadinessAfterImmediateUnload() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    adapter.applyUnloadPolicy(.immediately)
    // Await the armed unload task to completion (deterministic, bounded) —
    // a fixed `Task.yield()` budget is not enough under release-config CI.
    await adapter.modelUnloadTaskForUnitTests?.value
    #expect(adapter.readiness == .notReady)
    let unloadCount = await backend.unloadCount
    #expect(unloadCount == 1)
  }

  @Test("#5622: the unload timer lets the next press record while loading; Remove does not")
  func onlyAnAppUnloadAllowsRecordingWhileReloading() async throws {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.immediately)
    await adapter.modelUnloadTaskForUnitTests?.value
    #expect(adapter.canRecordWhileReloading)
    await adapter.unloadModel()
    #expect(adapter.canRecordWhileReloading == false)
  }

  @Test(
    "applyUnloadPolicy(.immediately): a cancellation landing exactly during the mutation-claim hop must NOT let the unload proceed (GitHub cloud review, PR #1732 round 10)"
  )
  func unloadCancelledDuringClaimHopNeverUnloads() async throws {
    // The mutation-claim acquisition is ITSELF a suspension point between the
    // pre-existing final-cancellation check and `backend.unload()` — a
    // `beginSession(B)` landing exactly there cancels this task the same way
    // that earlier check exists to catch, but nothing re-checked it before
    // the unload call. Modeled by having the scope's `tryBegin` itself cancel
    // the running unload task (standing in for `beginSession` cancelling it),
    // then asserting the unload never executes and the just-acquired claim is
    // still released exactly once, not leaked. #1741 Chunk 9: the gate is now
    // fixed at construction (no post-init property assignment), so the
    // cancelling `tryBegin` is built into a custom `.live(...)` scope handed
    // to the adapter's initializer; `Box` breaks the construction-order
    // chicken-and-egg (the scope must exist before the adapter does) with a
    // weak back-reference, mirroring the original test's own `[weak adapter]`.
    final class Box: @unchecked Sendable {
      weak var adapter: WhisperEngineAdapter?
      var mutationEndedCount = 0
    }
    let box = Box()
    let scope = EngineMutationScope.live(
      tryBegin: {
        box.adapter?.modelUnloadTaskForUnitTests?.cancel()
        return true
      },
      end: {
        box.mutationEndedCount += 1
        return false
      },
      wake: {},
      onRefused: { _ in })
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(backend: backend, engineMutationScope: scope)
    box.adapter = adapter
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    adapter.applyUnloadPolicy(.immediately)
    await adapter.modelUnloadTaskForUnitTests?.value
    let unloadCount = await backend.unloadCount
    #expect(
      unloadCount == 0, "a cancellation during the claim hop must prevent the unload from executing"
    )
    #expect(
      box.mutationEndedCount == 1, "the just-acquired claim must still be released, not leaked")
  }

  @Test("readiness goes notReady when warmUp throws (failed prepare)")
  func cachedReadinessAfterFailedPrepare() async {
    let backend = StubWhisperBackend()
    await backend.setPrepareThrows(StubBackendError.prepareFailed)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    do {
      try await adapter.warmUp(modelReceipt: nil)
      Issue.record("expected throw")
    } catch {
      // expected
    }
    #expect(adapter.readiness == .notReady)
  }

  // MARK: warmUp

  @Test("warmUp() loads when the backend is not ready")
  func warmUpLoads() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    let count = await backend.prepareCount
    #expect(count == 1)
  }

  @Test("warmUp() is a no-op when the backend is already ready")
  func warmUpIdempotent() async throws {
    let backend = StubWhisperBackend()
    await backend.setIsReady(true)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    let count = await backend.prepareCount
    #expect(count == 0)
  }

  // MARK: #1707 — recoverFromASRInterruption

  @Test("recoverFromASRInterruption(): confirms readiness via the real backend.isReady authority")
  func recoverFromASRInterruptionConfirmsReadiness() async {
    // #1707 — this is the router-misrouting fix's actual mechanism: Whisper
    // never crashes from this signal, so its engine is already ready; the
    // adapter must confirm that via the awaited actor-isolated authority, not
    // an unconditional stub.
    let backend = StubWhisperBackend()
    await backend.setIsReady(true)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(outcome == .readyForBatchDecode)
  }

  @Test("recoverFromASRInterruption(): returns .failed when the backend genuinely is not ready")
  func recoverFromASRInterruptionFailsWhenNotReady() async {
    let backend = StubWhisperBackend()
    await backend.setIsReady(false)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(outcome == .failed)
  }

  @Test("recoverFromASRInterruption(): does NOT trust a stale cachedReadiness mirror")
  func recoverFromASRInterruptionDoesNotTrustStaleCachedReadiness() async throws {
    // The mirror can go stale (e.g. after an unload elsewhere); recovery must
    // re-await the real backend, not read the cache alone.
    let backend = StubWhisperBackend()
    await backend.setIsReady(true)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)  // populates cachedReadiness == .ready
    await backend.setIsReady(false)  // the backend itself became not-ready
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(
      outcome == .failed, "a stale cached .ready must not be trusted over the real backend state")
  }

  @Test("warmUpFromCache() reads readiness and never triggers a load")
  func warmUpFromCacheDoesNotTriggerLoad() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUpFromCache()
    // warmUpFromCache awaits its own work and spawns no background load task, so
    // the count is final the instant it returns — assert synchronously instead
    // of yield-polling for a task that never exists (#875). The cache-only load
    // door it used to guard against is gone entirely: `prepare()` is now the one
    // way this backend maps a model, and it goes through the relocation gate.
    let prepareCount = await backend.prepareCount
    #expect(prepareCount == 0, "warmUpFromCache must NOT call prepare")
  }

  @Test("warmUpFromCache() refreshes cachedReadiness from the backend state")
  func warmUpFromCacheRefreshesCachedReadiness() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    // Backend is not ready → cachedReadiness stays .notReady.
    try await adapter.warmUpFromCache()
    #expect(adapter.readiness == .notReady)
    // Backend flips ready (simulating a prior `warmUp()` that completed) →
    // the next warmUpFromCache call observes and reports .ready.
    await backend.setIsReady(true)
    try await adapter.warmUpFromCache()
    #expect(adapter.readiness == .ready)
  }

  @Test("warmUpFromCache() never throws (limb-style)")
  func warmUpFromCacheNeverThrows() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUpFromCache()  // must not throw
  }

  @Test("loadProgress returns nil (Whisper has no model-load signal)")
  func loadProgressIsNil() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.loadProgress == nil)
  }

  @Test("lastObservedPhase falls back to protocol default \"warmup\"")
  func lastObservedPhaseDefault() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.lastObservedPhase == "warmup")
  }

  // MARK: Session lifecycle

  // #1315: the incremental worker and its vend are deleted outright; the
  // WhisperStitchFreezeTests suite blocks their return by symbol name.

  @Test(
    "beginSession clears lastResult, lastASRDiagnostics, lastFailureError, lastLanguageDetection, PCM, segments"
  )
  func beginSessionClearsState() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: [0.1, 0.2], session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 1600)], captureSamples: [0.1, 0.2])
    // Begin a fresh session — must clear everything.
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    #expect(adapter.lastResult == nil)
    #expect(adapter.lastASRDiagnostics == nil)
    #expect(adapter.lastFailureError == nil)
    #expect(adapter.lastLanguageDetection == nil)
  }

  // MARK: acceptAudio

  @Test("acceptAudio after a terminal session is a no-op")
  func acceptAudioAfterTerminalIsNoOp() async throws {
    let backend = StubWhisperBackend()
    await backend.setStreamingSessionFactory({
      StubIncrementalSession(result: .accepted(text: "ok"))
    })
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: [0.1], session: sid)
    _ = await adapter.finalize(batchSamples: [])
    let tasksBeforeLateFeed = adapter.streamingFeedTasksForUnitTests.count
    feed(adapter, samples: [0.9, 0.9, 0.9], session: sid)
    await drainStreamingFeeds(adapter)
    #expect(
      adapter.streamingFeedTasksForUnitTests.count == tasksBeforeLateFeed,
      "a post-terminal buffer must not be dispatched")
    #expect(adapter.streamingPCMForUnitTests.isEmpty, "a post-terminal buffer must not be kept")
  }

  @Test(
    "acceptAudio drops late buffers stamped with a prior session (Codex code-diff r3 defect 3, PR-1 §B.3 invariant 7)"
  )
  func acceptAudioDropsStaleSessionBuffers() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    await backend.setStreamingSessionFactory({
      StubIncrementalSession(result: .accepted(text: "ok"))
    })
    let sidA = SessionID()
    try await adapter.beginSession(
      sidA, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: [0.1, 0.1], session: sidA)
    let sessionAFeeds = adapter.streamingFeedTasksForUnitTests
    let sidB = SessionID()
    try await adapter.beginSession(
      sidB, options: TranscriptionOptions(language: "en"), streaming: true)
    // Buffer stamped with the old (sidA) session arrives after the new
    // beginSession — must be dropped, NOT appended to B's streaming audio.
    feed(adapter, samples: [0.9, 0.9, 0.9], session: sidA)
    feed(adapter, samples: [0.5, 0.5], session: sidB)
    for task in sessionAFeeds { await task.value }
    await drainStreamingFeeds(adapter)
    #expect(
      adapter.streamingPCMForUnitTests == [Float(0.5), Float(0.5)],
      "session B keeps only its own audio; the stale buffer was dropped")
  }

  // #1307 removed the orphan-worker-cancel path (no worker is ever installed),
  // so the former `beginSessionCancelsOrphanWorker` test no longer applies.

  @Test("streaming audio is bounded by the recording cap")
  func acceptAudioCappedAtMaxRecording() async throws {
    let backend = StubWhisperBackend()
    await backend.setStreamingSessionFactory({
      StubIncrementalSession(result: .accepted(text: "ok"))
    })
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    let cap = Int(TimingConstants.maxRecordingDuration * AudioConstants.sampleRate)
    // Two oversize buffers — the second must be truncated to the cap.
    let big = [Float](repeating: 0.1, count: cap - 100)
    feed(adapter, samples: big, session: sid)
    feed(adapter, samples: [Float](repeating: 0.2, count: 1_000), session: sid)
    await drainStreamingFeeds(adapter)
    let pcm = adapter.streamingPCMForUnitTests
    #expect(pcm.count == cap)
    #expect(pcm.suffix(100).allSatisfy { $0 == Float(0.2) }, "the second buffer fills the cap")
  }

  // MARK: observeSpeechSegments

  @Test("observeSpeechSegments stores segments; cleared on beginSession and cancel")
  func observeSpeechSegmentsLifecycle() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    let segments = [SpeechSegment(startSample: 0, endSample: 16_000)]
    adapter.observeSpeechSegments(segments, captureSamples: [])
    #expect(adapter.observedSpeechSegmentsForTests.count == 1)
    await adapter.cancel()
    #expect(adapter.observedSpeechSegmentsForTests.isEmpty)
  }

  // MARK: Finalize — core paths

  @Test(
    "finalize with empty observeSpeechSegments runs ASR — adapter trusts kernel-side no-speech gate (Codex r2 defect 1)"
  )
  func finalizeEmptySegmentsRunsASRTrustingKernelGate() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "recovered", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    // Kernel calls `observeSpeechSegments([])` in both
    // VAD-confirmed-no-speech AND VAD-unavailable cases — adapter cannot
    // disambiguate, so it trusts the kernel's own `.confirmedNoSpeech` gate
    // (which would have early-returned before reaching `finalize`) and
    // ALWAYS runs ASR. Empty segments simply means "no clipTimestamps".
    adapter.observeSpeechSegments([], captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript (no adapter-side no-speech gate), got \(outcome)")
      return
    }
    #expect(result.text == "recovered")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1, "ASR runs even with empty segments — kernel owns the gate")
  }

  @Test(
    "finalize WITHOUT observeSpeechSegments runs ASR — adapter trusts kernel-side no-speech gate"
  )
  func finalizeNoSegmentSignalRunsASR() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "recovered", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    // Deliberately skip observeSpeechSegments — same semantic as empty
    // segments in the kernel-driven model.
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "recovered")
  }

  @Test("finalize with segments + non-empty decode returns .transcript and sets lastResult")
  func finalizeSuccessSetsLastResult() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "hello world", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "hello world")
    #expect(adapter.lastResult?.text == "hello world")
  }

  @Test("finalize with segments + empty decode returns .empty(hadSpeechEvidence: true)")
  func finalizeEmptyDecodeReturnsEmptyTrue() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "  ", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .empty(let hadSpeechEvidence) = outcome else {
      Issue.record("expected .empty, got \(outcome)")
      return
    }
    #expect(hadSpeechEvidence == true)
  }

  @Test(
    "asrEmptyWithSpeechEvidenceExposesDiagnostics: lastASRDiagnostics survives finalize (council F4 / OQ-6)"
  )
  func asrEmptyWithSpeechEvidenceExposesDiagnostics() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    let samples = speechSamples(count: 16_000)
    feed(adapter, samples: samples, session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)], captureSamples: samples)
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .empty(let hadSpeechEvidence) = outcome, hadSpeechEvidence else {
      Issue.record("expected .empty(hadSpeechEvidence: true), got \(outcome)")
      return
    }
    let diagnostics = try #require(adapter.lastASRDiagnostics)
    #expect(diagnostics.rawSampleCount == samples.count)
  }

  @Test("finalize after cancel() returns .cancelled (never partial text)")
  func finalizeAfterCancelReturnsCancelled() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    await adapter.cancel()
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(outcome)")
      return
    }
  }

  @Test("finalize: backend throws CancellationError returns .cancelled")
  func finalizeBackendCancellationReturnsCancelled() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeThrows(CancellationError())
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(outcome)")
      return
    }
  }

  @Test(
    "finalize: backend throws non-cancel error returns .failed(.decodeFailed) and sets lastFailureError"
  )
  func finalizeBackendErrorReturnsFailed() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeThrows(StubBackendError.decodeFailed)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .failed(let kind) = outcome, case .decodeFailed = kind else {
      Issue.record("expected .failed(.decodeFailed), got \(outcome)")
      return
    }
    #expect((adapter.lastFailureError as? StubBackendError) == .decodeFailed)
  }

  // MARK: Finalize — LID

  @Test("lidDetectedSetsLanguage: LID non-abstain sets decodeOptions.language before transcribe")
  func lidDetectedSetsLanguage() async throws {
    let backend = StubWhisperBackend()
    await backend.setObserveLIDResult(
      .observations([
        RawLIDObservation(argmaxLang: "es", logProb: -0.05),
        RawLIDObservation(argmaxLang: "es", logProb: -0.05),
      ]))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000 * 3), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000 * 3)],
      captureSamples: speechSamples(count: 16_000 * 3))
    _ = await adapter.finalize(batchSamples: [])
    let opts = await backend.lastTranscribeOptions
    // LID confidence might still abstain depending on classifier thresholds;
    // assert the lastLanguageDetection is set regardless and the language
    // pinned to decodeOptions is non-nil iff LID accepted.
    let lid = try #require(adapter.lastLanguageDetection)
    if !lid.abstained, let lang = lid.lang {
      #expect(opts.language == lang)
    } else {
      #expect(opts.language == nil)
    }
  }

  @Test("lidAbstainedKeepsNilLanguage: abstaining LID nulls decodeOptions.language")
  func lidAbstainedKeepsNilLanguage() async throws {
    let backend = StubWhisperBackend()
    await backend.setObserveLIDResult(.error(reason: "all_windows_failed"))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    let opts = await backend.lastTranscribeOptions
    #expect(opts.language == nil)
  }

  @Test(
    "lastLanguageDetectionLifecycle: nil at init / beginSession; set after finalize; nil after cancel"
  )
  func lastLanguageDetectionLifecycle() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    #expect(adapter.lastLanguageDetection == nil)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    #expect(adapter.lastLanguageDetection == nil)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    #expect(adapter.lastLanguageDetection != nil)
    await adapter.cancel()
    #expect(adapter.lastLanguageDetection == nil)
  }

  // MARK: Finalize — single clean batch (#1307: no incremental worker)

  @Test("lockedModeGoesStraightToBatch: .locked finalize runs one clean batch decode")
  func lockedModeGoesStraightToBatch() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "batch-text", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    let options = TranscriptionOptions(language: "en")
    try await adapter.beginSession(sid, options: options, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "batch-text")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1, "exactly one batch decode, no worker")
  }

  @Test("autoModeGoesStraightToBatch: .auto finalize runs one clean batch decode")
  func autoModeGoesStraightToBatch() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "auto-batch", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    let txCount = await backend.transcribeCount
    #expect(txCount == 1)
  }

  // MARK: Streaming routing matrix (#1308, PR-2)

  @Test("streaming ON + locked language: starts the streaming session; its flush is authoritative")
  func streamingLockedUsesSession() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(result: .accepted(text: "streamed-text"))
    await backend.setStreamingSessionFactory({ stubSession })
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    let started = await stubSession.startCount
    #expect(started == 1, "streaming session started for streaming ON + locked")
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "streamed-text", "streaming flush text is authoritative")
    #expect(result.language == "en")
    let mss = await backend.makeStreamingSessionCount
    #expect(mss == 1)
    let txCount = await backend.transcribeCount
    #expect(txCount == 0, "no batch decode when streaming flush succeeds")
    // Codex r4 P2: streaming success must still set the locked language-detection
    // state so downstream polish keeps per-language custom vocabulary.
    #expect(adapter.lastLanguageDetection?.lang == "en")
    #expect(adapter.lastLanguageDetection?.tier == .locked)
    #expect(adapter.lastLanguageDetection?.abstained == false)
    // #1309 effective-path telemetry: streaming delivered the transcript.
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == true)
    #expect(diag?.streamingDegradeReason == "none")
    #expect(diag?.streamingFinalPath == "streaming_flush")
    #expect(diag?.incrementalDecodeCount == 1)
    #expect(diag?.stopWhileDecodeInFlight == false)
    #expect(diag?.streamingMaxUnconfirmedWindowSec == 25.0)
  }

  @Test("streaming ON + auto language: degrades to clean batch, no streaming session")
  func streamingAutoDegradesToBatch() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(result: .accepted(text: "should-not-run"))
    await backend.setStreamingSessionFactory({ stubSession })
    await backend.setTranscribeResult(
      ASRResult(
        text: "auto-batch", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    let mss = await backend.makeStreamingSessionCount
    #expect(mss == 0, "auto language never vends a streaming session")
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "auto-batch")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1, "auto + streaming ON runs clean batch")
    // #1309: requested-but-degraded — the auto-language case (the issue's
    // named test scenario: requested=true, effective=false, reason=auto_language).
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == false)
    #expect(diag?.streamingDegradeReason == "auto_language")
    #expect(diag?.streamingFinalPath == "clean_batch")
  }

  @Test("streaming ON + locked but model not ready (nil vend): fail-open to clean batch")
  func streamingModelNotReadyFailsOpen() async throws {
    let backend = StubWhisperBackend()
    // No streamingSessionFactory set → makeStreamingSession returns nil.
    await backend.setTranscribeResult(
      ASRResult(
        text: "fallback-batch", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "fallback-batch", "nil streaming vend → clean batch fallback")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1)
    // #1309: model-not-ready degrade.
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == false)
    #expect(diag?.streamingDegradeReason == "model_not_ready")
    #expect(diag?.streamingFinalPath == "clean_batch")
  }

  @Test("streaming ON + locked but flush returns empty: fail-open to clean batch")
  func streamingEmptyFlushFailsOpen() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(
      result: .rejected(stopWhileDecodeInFlight: true))
    await backend.setStreamingSessionFactory({ stubSession })
    await backend.setTranscribeResult(
      ASRResult(
        text: "rescue-batch", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "rescue-batch", "empty streaming flush → clean batch fallback")
    let mss = await backend.makeStreamingSessionCount
    #expect(mss == 1, "streaming session was started")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1, "batch fallback ran after empty flush")
    // #1309: flush produced nothing → fallback_batch with flush_empty, and the
    // stop-mid-decode signal survives into the fallback's diagnostics
    // (Codex r1 P2 — it matters most exactly when the flush broke).
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == false)
    #expect(diag?.streamingDegradeReason == "flush_empty")
    #expect(diag?.streamingFinalPath == "fallback_batch")
    #expect(diag?.stopWhileDecodeInFlight == true)
    // Codex r2: the flush's counters survive the fallback too.
    #expect(diag?.incrementalDecodeCount == 0)
    #expect(diag?.incrementalTailDecodeMs == 0)
    #expect(diag?.streamingMaxUnconfirmedWindowSec == 25.0)
  }

  /// #3735: the rolling session's overflow (and failed-flush) results carry the committed
  /// prefix as a diagnostic with `accepted: false`. The user must get the clean batch decode of
  /// the WHOLE recording, never that prefix, and never prefix plus batch.
  @Test("a rejected flush that still carries text: the prefix is discarded for one clean batch")
  func rejectedFlushWithDiagnosticPrefixFallsBack() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(
      result: IncrementalResult(
        text: "diagnostic prefix", samplesCovered: 0, decodeCount: 7, totalDecodeTimeMs: 900,
        accepted: false, strategy: "streaming_window_overflow_fallback", tailDecodeMs: 0))
    await backend.setStreamingSessionFactory({ stubSession })
    await backend.setTranscribeResult(
      ASRResult(
        text: "the whole recording", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    let recording = speechSamples(count: 16_000)
    feed(adapter, samples: recording, session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)], captureSamples: recording)
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "the whole recording")
    #expect(result.text.contains("diagnostic prefix") == false)
    #expect(await backend.transcribeCount == 1, "exactly one batch decode")
    #expect(await backend.lastTranscribeSamples.count == recording.count, "over the recording")
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == false)
    #expect(diag?.streamingDegradeReason == "flush_empty")
    #expect(diag?.streamingFinalPath == "fallback_batch")
    #expect(diag?.incrementalDecodeCount == 7, "the flush's counters survive the fallback")
  }

  @Test("streaming OFF + locked: no streaming session, clean batch")
  func streamingOffUsesBatch() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(result: .accepted(text: "should-not-run"))
    await backend.setStreamingSessionFactory({ stubSession })
    await backend.setTranscribeResult(
      ASRResult(
        text: "off-batch", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: false)
    let mss = await backend.makeStreamingSessionCount
    #expect(mss == 0, "toggle off never vends a streaming session")
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "off-batch")
    // #1309: not requested → disabled / clean_batch.
    let diag = adapter.lastASRDiagnostics
    #expect(diag?.streamingEffective == false)
    #expect(diag?.streamingDegradeReason == "disabled")
    #expect(diag?.streamingFinalPath == "clean_batch")
  }

  // MARK: Finalize — coordinate space (council F1 / OQ-1)

  @Test(
    "batchSamplesIgnored: adapter decodes explicitly supplied raw capture samples, ignoring batchSamples (council F1 / OQ-1)"
  )
  func batchSamplesIgnored() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "decoded", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    let retained: [Float] = (0..<16_000).map { _ in 0.1 }
    feed(adapter, samples: retained, session: sid)
    // Supply the authoritative capture buffer explicitly (all 0.1).
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)], captureSamples: retained)
    // Pass a distinct, easily-identifiable batchSamples — the Whisper
    // adapter MUST ignore `finalize`'s batchSamples and decode the
    // observe-provided capture buffer instead (#827).
    let distinct: [Float] = [Float](repeating: 0.99, count: 16_000)
    _ = await adapter.finalize(batchSamples: distinct)
    let lastSamples = await backend.lastTranscribeSamples
    // The adapter pads via `paddedASRSamples(rawSamples:)`; samples shorter
    // than `minimumTranscriptionSamples` get zero-padded. 16_000 == minimum,
    // so the passed-in payload is the capture buffer (all 0.1), not the 0.99
    // distinct `batchSamples`.
    #expect(lastSamples.first == Float(0.1))
    #expect(lastSamples.contains(where: { $0 == Float(0.99) }) == false)
  }

  @Test(
    "clipTimestampsDerivedFromObservedSegments: decodeOptions.speechSegments threaded from observe")
  func clipTimestampsDerivedFromObservedSegments() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "ok", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    let segments = [
      SpeechSegment(startSample: 0, endSample: 8_000),
      SpeechSegment(startSample: 12_000, endSample: 16_000),
    ]
    adapter.observeSpeechSegments(segments, captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    let opts = await backend.lastTranscribeOptions
    #expect(opts.speechSegments.count == 2)
    #expect(opts.speechSegments[0].startSample == 0)
    #expect(opts.speechSegments[0].endSample == 8_000)
    #expect(opts.speechSegments[1].startSample == 12_000)
    #expect(opts.speechSegments[1].endSample == 16_000)
  }

  // MARK: Adversarial / stale guards

  @Test(
    "cancelPendingUnload is idempotent — repeated calls after arming still clear the task and no unload fires (#1595)"
  )
  func cancelPendingUnloadIdempotent() async throws {
    // #1595: the prior version called cancelPendingUnload() on an adapter with
    // NO unload armed and asserted nothing — it passed whether or not
    // cancellation worked, was inverted, or was deleted. Arms a real unload
    // first (mirroring cancelPendingUnloadCancelsArmed below) so repeated
    // cancellation has something real to cancel.
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.twoMinutes)
    // Codex review (#1595): an optional `armed?.value` lets this test pass
    // vacuously if applyUnloadPolicy never arms anything at all — require it.
    let armed = try #require(
      adapter.modelUnloadTaskForUnitTests, "applyUnloadPolicy(.twoMinutes) must arm an unload task"
    )
    adapter.cancelPendingUnload()
    adapter.cancelPendingUnload()
    adapter.cancelPendingUnload()
    await armed.value
    #expect(
      adapter.modelUnloadTaskForUnitTests == nil,
      "repeated cancelPendingUnload calls must still leave no armed task")
    let count = await backend.unloadCount
    #expect(count == 0, "repeated cancels must not let an unload slip through")
  }

  @Test(
    "staleFeedDropped: a buffer fed after cancel + new beginSession does not appear in the fresh session's PCM"
  )
  func staleFeedDropped() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    await backend.setStreamingSessionFactory({
      StubIncrementalSession(result: .accepted(text: "ok"))
    })
    let sidA = SessionID()
    try await adapter.beginSession(
      sidA, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: [0.1, 0.1], session: sidA)
    let sessionAFeeds = adapter.streamingFeedTasksForUnitTests
    await adapter.cancel()
    let sidB = SessionID()
    try await adapter.beginSession(
      sidB, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: [0.2, 0.2], session: sidB)
    for task in sessionAFeeds { await task.value }
    await drainStreamingFeeds(adapter)
    #expect(adapter.streamingPCMForUnitTests == [Float(0.2), Float(0.2)])
  }

  @Test("staleFinalize: a stale finalize during a fresh session does not clobber lastResult")
  func staleFinalizeGuard() async throws {
    let backend = StubWhisperBackend()
    await backend.setSlowTranscribe(true)
    await backend.setTranscribeResult(
      ASRResult(
        text: "stale-text", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sidA)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    async let outcomeA = adapter.finalize(batchSamples: [])
    // Signal-wait until finalize actually entered the slow transcribe path,
    // rather than racing a fixed yield budget — `async let` schedules finalize
    // but doesn't guarantee it reached the suspend point (#875;
    // no-arbitrary-timeouts.md `prefer-signal-based-detection`).
    await backend.waitForTranscribeCount(1)
    // Session B begins while A's finalize is still suspended in transcribe.
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    _ = await outcomeA
    #expect(
      adapter.lastResult == nil,
      "stale finalize must skip post-await mutations; session B's lastResult stays clean")
  }

  @Test(
    "staleFinalize must NOT clear session B's PCM/segments (Codex code-diff defect 3)"
  )
  func staleFinalizeMustNotClearFreshSessionState() async throws {
    let backend = StubWhisperBackend()
    await backend.setSlowTranscribe(true)
    await backend.setTranscribeResult(
      ASRResult(
        text: "stale-text", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sidA)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    async let outcomeA = adapter.finalize(batchSamples: [])
    // Signal-wait until finalize entered transcribe (#875).
    await backend.waitForTranscribeCount(1)
    // Session B begins, feeds fresh audio + segments.
    let sidB = SessionID()
    try await adapter.beginSession(sidB, options: .default, streaming: false)
    let freshSamples: [Float] = [Float](repeating: 0.42, count: 16_000)
    feed(adapter, samples: freshSamples, session: sidB)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 8_000)], captureSamples: freshSamples)
    // The stale finalize resolves while session B is mid-flight.
    _ = await outcomeA
    // Session B's PCM and segments must remain intact — the stale guard must
    // only return, not mutate fresh state.
    #expect(
      adapter.batchCaptureSamplesForUnitTests == freshSamples,
      "session B's capture audio was cleared by stale finalize")
    #expect(
      adapter.observedSpeechSegmentsForTests.count == 1,
      "session B's observed segments were cleared by stale finalize")
    #expect(
      adapter.observedSpeechSegmentsForTests.first?.endSample == 8_000,
      "session B's segment payload was mutated by stale finalize")
  }

  // MARK: Cleanup

  @Test("applyUnloadPolicy(.never) schedules no unload task")
  func applyUnloadPolicyNever() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.never)
    // `.never` arms no task — the inspector is nil synchronously after the
    // call, so no unload can fire. Assert directly instead of yield-polling
    // for an absence (#875).
    #expect(adapter.modelUnloadTaskForUnitTests == nil, ".never schedules no unload task")
    let count = await backend.unloadCount
    #expect(count == 0)
  }

  @Test("applyUnloadPolicy(.immediately) calls backend.unload()")
  func applyUnloadPolicyImmediately() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.immediately)
    // Await the armed unload task deterministically (release-config CI does
    // not complete it within a fixed `Task.yield()` budget — #874 red main).
    await adapter.modelUnloadTaskForUnitTests?.value
    let count = await backend.unloadCount
    #expect(count == 1)
  }

  @Test("cancelPendingUnload cancels the in-flight modelUnloadTask")
  func cancelPendingUnloadCancelsArmed() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.twoMinutes)
    // Capture the armed task, cancel it, then await the captured handle: its
    // sleep throws on cancellation and the task returns without unloading, so
    // the await is bounded (no fixed yield). Assert the inspector cleared and
    // no unload fired (#875).
    // #1595 (Codex review on a sibling test): require non-nil so this can't
    // pass vacuously if applyUnloadPolicy never arms anything.
    let armed = try #require(
      adapter.modelUnloadTaskForUnitTests, "applyUnloadPolicy(.twoMinutes) must arm an unload task"
    )
    adapter.cancelPendingUnload()
    await armed.value
    #expect(
      adapter.modelUnloadTaskForUnitTests == nil, "cancelPendingUnload clears the armed task")
    let count = await backend.unloadCount
    #expect(count == 0, "armed timer was cancelled before its deadline; no unload fired")
  }

  // MARK: Engine interruption hook

  @Test("Whisper leaves onEngineInterrupted to the App router (settable but not auto-fired)")
  func engineInterruptedCallbackOwnership() async throws {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    var fired = false
    adapter.onEngineInterrupted = { fired = true }
    #expect(fired == false)
    // No mid-recording crash signal exists for Whisper today; the App
    // layer's `handleASRServiceInterruption` (Rung 5) wires the callback.
  }

  // MARK: Codex r7 matrix gap closure

  @Test(
    "finalize without an active session returns .empty(false) and never decodes (Codex r7 S0)"
  )
  func finalizeWithoutSessionShortCircuits() async {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .empty(let hadSpeechEvidence) = outcome, hadSpeechEvidence == false else {
      Issue.record("expected .empty(false), got \(outcome)")
      return
    }
    let txCount = await backend.transcribeCount
    let observeCount = await backend.observeLIDCount
    #expect(txCount == 0, "no transcribe runs without an active session")
    #expect(observeCount == 0, "no LID runs without an active session")
  }

  @Test(
    "finalize after a successful terminal finalize returns .empty(false) — no re-decode (Codex r7 S4)"
  )
  func finalizeAfterTerminalShortCircuits() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "first", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    let txCountAfterFirst = await backend.transcribeCount
    // Second finalize on the same terminal session must short-circuit.
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .empty(let hadSpeechEvidence) = outcome, hadSpeechEvidence == false else {
      Issue.record("expected .empty(false) on re-finalize, got \(outcome)")
      return
    }
    let txCountAfterSecond = await backend.transcribeCount
    #expect(
      txCountAfterFirst == txCountAfterSecond,
      "second finalize must NOT call transcribe again")
  }

  @Test(
    "observeSpeechSegments is dropped after cancel and after a terminal finalize (Codex r7 S3/S4)"
  )
  func observeSpeechSegmentsDroppedAfterTerminal() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "done", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    // After terminal finalize, late observe must NOT repopulate.
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 99_999)], captureSamples: [])
    #expect(
      adapter.observedSpeechSegmentsForTests.isEmpty,
      "post-terminal observeSpeechSegments must be a no-op")
  }

  @Test(
    "observeSpeechSegments is dropped after cancel (Codex r7 S3)"
  )
  func observeSpeechSegmentsDroppedAfterCancel() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    await adapter.cancel()
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 99_999)], captureSamples: [])
    #expect(
      adapter.observedSpeechSegmentsForTests.isEmpty,
      "post-cancel observeSpeechSegments must be a no-op")
  }

  @Test(
    "observeSpeechSegments without a live session is dropped (Codex r7 S0)"
  )
  func observeSpeechSegmentsWithoutSessionIsDropped() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)], captureSamples: [])
    #expect(
      adapter.observedSpeechSegmentsForTests.isEmpty,
      "observeSpeechSegments without a live session must be a no-op")
  }

  // MARK: PR-5 Rung 5 UAT #827 — batch decode uses the authoritative capture buffer

  @Test(
    "observeSpeechSegments stores segments unshifted in the capture coordinate"
  )
  func observeSpeechSegmentsStoresUnshifted() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    // Segments index into `rawCaptureSamples` (the kernel's captureResult.samples),
    // NOT the buffers fed through `acceptAudio` — so they are stored verbatim,
    // no pre-roll shift (#827 reverses the prior shift).
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 100, endSample: 15_000)],
      rawCaptureSamples: [Float](repeating: 0.1, count: 16_000)
    )
    let stored = adapter.observedSpeechSegmentsForTests
    #expect(stored.first?.startSample == 100, "segments stored unshifted")
    #expect(stored.first?.endSample == 15_000)
  }

  @Test(
    "batch decode uses rawCaptureSamples even when it is LONGER than the fed audio (#827 nil-samples regression)"
  )
  func batchDecodeUsesCaptureBufferNotShadowPCM() async throws {
    // Reproduces the alternating "Audio samples are nil" shape: the adapter's
    // async-fed buffers are SHORTER than the kernel's authoritative
    // `captureResult.samples`, and a VAD segment runs to the full capture
    // length. The fix decodes the capture buffer (segment in range), not the
    // shorter fed audio (which would overrun → nil).
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "decoded", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    // Fed audio: 16_000 samples of 0.1, through `acceptAudio`.
    feed(adapter, samples: [Float](repeating: 0.1, count: 16_000), session: sid)
    // Authoritative capture buffer: LONGER (24_000) and a distinct value, with
    // a segment running to its full length.
    let capture = [Float](repeating: 0.5, count: 24_000)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 24_000)], rawCaptureSamples: capture)
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript = outcome else {
      Issue.record("expected .transcript (no nil-samples failure), got \(outcome)")
      return
    }
    let lastSamples = await backend.lastTranscribeSamples
    #expect(
      lastSamples.count == 24_000,
      "decode must use the 24_000-sample capture buffer, not the 16_000 fed samples")
    #expect(
      lastSamples.first == Float(0.5), "decoded the capture buffer (0.5), not the fed audio (0.1)")
  }

  @Test(
    "applyUnloadPolicy refuses to arm during an active session (Codex r7 S1)"
  )
  func applyUnloadPolicyRefusedDuringActiveSession() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    adapter.applyUnloadPolicy(.immediately)
    // applyUnloadPolicy refuses to arm during an active session — the
    // inspector is nil synchronously after the call, so no unload task exists
    // to fire. Assert directly instead of yield-polling for an absence (#875).
    #expect(
      adapter.modelUnloadTaskForUnitTests == nil,
      "no unload task may be armed during an active session")
    let count = await backend.unloadCount
    #expect(count == 0, "unload must NOT fire while a session is active")
  }

  @Test(
    "applyUnloadPolicy armed under session A does NOT unload after beginSession(B) (Codex r7 S5)"
  )
  func applyUnloadPolicyArmedUnderADoesNotFireUnderB() async throws {
    let backend = StubWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    // Drive A through to terminal (so applyUnloadPolicy may arm).
    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: false)
    await backend.setTranscribeResult(
      ASRResult(
        text: "done", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    feed(adapter, samples: speechSamples(count: 16_000), session: sidA)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])
    // Now apply policy in the terminal A state — armed unload task starts.
    adapter.applyUnloadPolicy(.immediately)
    // Capture A's armed task with a synchronous read (no MainActor yield), so
    // beginSession(B)'s synchronous prefix still cancels + clears it before it
    // can run. Begin B, then await the captured handle: cancellation + the
    // session-keying re-check make it return without unloading — bounded (#875).
    let armedUnderA = adapter.modelUnloadTaskForUnitTests
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    await armedUnderA?.value
    #expect(
      adapter.modelUnloadTaskForUnitTests == nil,
      "beginSession(B) cancels and clears A's armed unload task")
    let count = await backend.unloadCount
    #expect(count == 0, "unload from A's armed task must NOT fire under B")
  }

  // MARK: #1707 Phase 2 — post-capture decode retry

  @Test("retryDecode() decodes the given samples and commits lastResult on success")
  func retryDecodeSucceeds() async throws {
    let backend = StubWhisperBackend()
    await backend.setTranscribeResult(
      ASRResult(
        text: "retried text", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: false)

    let outcome = await adapter.retryDecode(inputSamples: speechSamples(count: 16_000))
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "retried text")
    #expect(adapter.lastResult?.text == "retried text")
    let txCount = await backend.transcribeCount
    #expect(txCount == 1)
  }

  @Test(
    "GitHub cloud review: a retry-rescued result whose backend duration is short (trailing silence) or zero (no segment timestamps) still commits the FULL capture duration to lastResult, since KernelFinalizationWiring saves History metadata straight from it"
  )
  func retryDecodeCorrectsBackendDurationBeforeCommitting() async throws {
    let backend = StubWhisperBackend()
    // Simulates Whisper backend.mapResults deriving duration from the last
    // decoded segment's end time — 0 here models "text exists without
    // segment timestamps," the case that would otherwise silently skip
    // telemetry AND persist a zero-duration History entry.
    await backend.setTranscribeResult(
      ASRResult(
        text: "retried text", language: "en", duration: 0, processingTime: 0.1,
        backendType: .whisper))
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: false)

    // 4 seconds of real captured audio at 16kHz.
    let outcome = await adapter.retryDecode(inputSamples: speechSamples(count: 16_000 * 4))
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(
      abs(result.duration - 4.0) < 0.001,
      "the returned result must carry the real capture duration, not the backend's own (short/zero) value"
    )
    #expect(
      abs((adapter.lastResult?.duration ?? -1) - 4.0) < 0.001,
      "lastResult is what KernelFinalizationWiring saves to History — it must never persist the backend's raw duration"
    )
  }

  @Test(
    "an adapter's own internal streaming-then-clean-batch-fallback and an explicit Phase-2 retryDecode are two distinct decode calls, never one shared budget"
  )
  func internalFallbackAndPhase2RetryAreDistinctDecodeCalls() async throws {
    let backend = StubWhisperBackend()
    let stubSession = StubIncrementalSession(result: .rejected(stopWhileDecodeInFlight: true))
    await backend.setStreamingSessionFactory({ stubSession })
    // The internal clean-batch fallback (triggered by the empty flush) also
    // fails for real — exactly the condition that makes the KERNEL spend its
    // one Phase-2 retry.
    await backend.setTranscribeThrows(StubBackendError.decodeFailed)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: true)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))

    let outcome = await adapter.finalize(batchSamples: [])
    guard case .failed = outcome else {
      Issue.record("expected the internal clean-batch fallback to also fail, got \(outcome)")
      return
    }
    let firstCount = await backend.transcribeCount
    #expect(firstCount == 1, "the internal streaming-then-clean-batch fallback is ONE decode call")

    // The kernel now spends its one Phase-2 retry — a second, independent
    // decode call, not a continuation of the internal fallback's own budget.
    await backend.setTranscribeThrows(nil)
    await backend.setTranscribeResult(
      ASRResult(
        text: "phase 2 retry text", language: "en", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let retryOutcome = await adapter.retryDecode(inputSamples: speechSamples(count: 16_000))
    guard case .transcript(let retryResult) = retryOutcome else {
      Issue.record("expected the Phase-2 retry to recover a transcript, got \(retryOutcome)")
      return
    }
    #expect(retryResult.text == "phase 2 retry text")
    let secondCount = await backend.transcribeCount
    #expect(
      secondCount == 2,
      "the internal fallback and the explicit Phase-2 retry are two distinct decode calls")
  }

  @Test(
    "retryDecode reuses the first attempt's finalized decode options exactly and never re-runs LID"
  )
  func retryDecodePreservesDecodeOptionsAndSkipsLID() async throws {
    let backend = StubWhisperBackend()
    // Three unanimous, high-confidence votes for "es" — a clean, unambiguous
    // LID resolution on the first (auto-language) attempt.
    await backend.setObserveLIDResult(
      .observations([
        RawLIDObservation(argmaxLang: "es", logProb: -0.05),
        RawLIDObservation(argmaxLang: "es", logProb: -0.05),
        RawLIDObservation(argmaxLang: "es", logProb: -0.05),
      ]))
    // The first attempt's own batch decode fails for real, triggering the
    // kernel's Phase-2 retry.
    await backend.setTranscribeThrows(StubBackendError.decodeFailed)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    let sid = SessionID()
    // Auto-language (nil) — LID must run on this first attempt.
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: nil), streaming: false)
    feed(adapter, samples: speechSamples(count: 16_000), session: sid)
    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      captureSamples: speechSamples(count: 16_000))
    _ = await adapter.finalize(batchSamples: [])

    let lidCountAfterFirstAttempt = await backend.observeLIDCount
    #expect(lidCountAfterFirstAttempt > 0, "precondition: the auto-language first attempt ran LID")
    let resolvedLanguage = await backend.lastTranscribeOptions.language
    #expect(resolvedLanguage == "es", "precondition: the first attempt resolved to es")

    // The Phase-2 retry must reuse that resolved language exactly, never
    // re-running LID.
    await backend.setTranscribeThrows(nil)
    await backend.setTranscribeResult(
      ASRResult(
        text: "retried spanish text", language: "es", duration: 1, processingTime: 0.1,
        backendType: .whisper))
    let retryOutcome = await adapter.retryDecode(inputSamples: speechSamples(count: 16_000))
    guard case .transcript = retryOutcome else {
      Issue.record("expected the retry to recover a transcript, got \(retryOutcome)")
      return
    }
    let lidCountAfterRetry = await backend.observeLIDCount
    #expect(
      lidCountAfterRetry == lidCountAfterFirstAttempt,
      "the retry must never re-run LID")
    let retryLanguage = await backend.lastTranscribeOptions.language
    #expect(retryLanguage == "es", "the retry must reuse the first attempt's resolved language")
  }

  // MARK: Production-unwired sanity

  @Test(
    "#1707 Codex r8/r9: retryDecodeTimeoutSeconds(forSampleCount:) scales with audio length, not a flat constant"
  )
  func retryDecodeTimeoutScalesWithSampleCount() {
    let adapter = WhisperEngineAdapter(
      backend: StubWhisperBackend(), engineMutationScope: .alwaysAllowedForTesting)
    let zero = adapter.retryDecodeTimeoutSeconds(forSampleCount: 0)
    let oneMinute = adapter.retryDecodeTimeoutSeconds(forSampleCount: 16_000 * 60)
    let oneHour = adapter.retryDecodeTimeoutSeconds(forSampleCount: 16_000 * 3600)
    #expect(zero == 5.0, "the fixed floor with zero audio")
    #expect(oneMinute > zero, "a longer recording must get a longer budget")
    #expect(oneHour > oneMinute, "budget keeps scaling for the longest supported recording")
    #expect(abs(oneMinute - 23.0) < 0.01)
    #expect(abs(oneHour - 1085.0) < 0.01)
  }

  // MARK: H2 & H3 — abandonStuckLoad, unusedReload, and session-scoped cancel

  @Test(
    "abandonStuckLoad unloads a stuck Whisper load, clears warming, and lets the next take load")
  func abandonStuckLoadUnloadsAndRecovers() async throws {
    let backend = HeldPrepareWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    await backend.setHoldPrepare(true)
    let warmTask = Task { try await adapter.warmUp(modelReceipt: nil) }
    await backend.waitForPrepareEntered(1)
    #expect(adapter.readiness == .warming)

    await adapter.abandonStuckLoad()
    await backend.releasePrepare()
    await #expect(throws: (any Error).self) { try await warmTask.value }
    #expect(await backend.unloadCount == 1)
    #expect(adapter.readiness == .notReady)

    await backend.setHoldPrepare(false)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(await backend.prepareCount == 2)
    #expect(adapter.readiness == .ready)
  }

  @Test("cancelSession preserves an in-flight Whisper reload when the app freed the model")
  func cancelSessionPreservesFreedModelReload() async throws {
    let backend = HeldPrepareWhisperBackend()
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.immediately)
    await adapter.modelUnloadTaskForUnitTests?.value
    #expect(adapter.canRecordWhileReloading)

    await backend.setHoldPrepare(true)
    let sid = SessionID()
    try await adapter.beginSession(
      sid, options: TranscriptionOptions(language: "en"), streaming: false)
    let warmTask = Task { try await adapter.warmUp(modelReceipt: nil) }
    await backend.waitForPrepareEntered(2)

    await adapter.cancelSession(sid)
    await backend.releasePrepare()
    try await warmTask.value
    #expect(adapter.readiness == .ready)
    #expect(await backend.unloadCount == 1)
  }

  @Test(
    "late cancelSession(A) never cancels session B; cancelSession(B) aborts suspended beginSession(B)"
  )
  func sessionScopedCancelProtectsNewerAndAbortsMatching() async throws {
    let backend = HeldPrepareWhisperBackend()
    await backend.setIsReady(true)
    let gatedCancelSession = GatedCancelIncrementalSession()
    await backend.setStreamingSession(gatedCancelSession)
    let adapter = WhisperEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting)

    let sidA = SessionID()
    try await adapter.beginSession(
      sidA, options: TranscriptionOptions(language: "en"), streaming: true)
    let cancelA = Task { await adapter.cancelSession(sidA) }
    await gatedCancelSession.waitForCancelEntered()

    let sidB = SessionID()
    // Must complete BEFORE Take A's cancel gate releases, degrading to batch without stalling.
    try await adapter.beginSession(
      sidB, options: TranscriptionOptions(language: "en"), streaming: true)
    await gatedCancelSession.releaseCancel()
    await cancelA.value
    await adapter.cancelSession(sidA)  // stale cancel after B is active

    adapter.observeSpeechSegments(
      [SpeechSegment(startSample: 0, endSample: 16_000)],
      rawCaptureSamples: speechSamples(count: 16_000))
    let outcomeB = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcomeB else {
      Issue.record("expected transcript for session B, got \(outcomeB)")
      return
    }
    #expect(result.text == "ok")

    let sidC = SessionID()
    let gatedStartC = GatedCancelIncrementalSession(holdStart: true)
    await backend.setStreamingSession(gatedStartC)
    let beginC = Task {
      try await adapter.beginSession(
        sidC, options: TranscriptionOptions(language: "en"), streaming: true)
    }
    await gatedStartC.waitForStartEntered()
    await adapter.cancelSession(sidC)
    await gatedStartC.releaseStart()
    try await beginC.value
    let outcomeC = await adapter.finalize(batchSamples: [])
    if case .cancelled = outcomeC {
    } else {
      Issue.record("expected .cancelled for session C, got \(outcomeC)")
    }
  }

  // MARK: Helpers

  /// Feed one synthetic buffer stamped with `session` — the kernel always
  /// hands the adapter buffers stamped with the begun session.
  private func feed(_ adapter: WhisperEngineAdapter, samples: [Float], session: SessionID) {
    guard let buffer = FakeAudioCapture.makeBuffer(samples: samples) else {
      Issue.record("failed to synthesize a test buffer")
      return
    }
    adapter.acceptAudio(
      AudioBufferHandoff(
        buffer: buffer, frameCount: samples.count, sequence: 1, sessionID: session))
  }

  /// Await every streaming-feed task the adapter has dispatched, so assertions
  /// read `streamingPCM` after the subject finished appending.
  private func drainStreamingFeeds(_ adapter: WhisperEngineAdapter) async {
    for task in adapter.streamingFeedTasksForUnitTests { await task.value }
  }

  /// 16 kHz mono Float32 samples with small non-zero amplitude (so VAD-derived
  /// LID padded samples never collapse to silence padding).
  private func speechSamples(count: Int) -> [Float] {
    (0..<count).map { _ in 0.1 }
  }

}

private actor HeldPrepareWhisperBackend: WhisperBackendDriving {
  var isReady = false
  var modelVariantName = "held-whisper-test"
  var lastWarmupInferenceMs: Int?
  private(set) var prepareCount = 0
  private(set) var unloadCount = 0
  private var holdPrepare = false
  private var prepareWaiters = CountWaiters("prepareCount")
  private var prepareGate: CheckedContinuation<Void, Never>?
  private var streamingSession: (any WhisperIncrementalSession)?

  func setIsReady(_ value: Bool) { isReady = value }
  func setHoldPrepare(_ value: Bool) { holdPrepare = value }
  func setStreamingSession(_ session: (any WhisperIncrementalSession)?) {
    streamingSession = session
  }

  func waitForPrepareEntered(_ target: Int, timeout: Duration = .seconds(5)) async {
    if prepareCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)  // deadline-fallback: net around the count signal
      await self?.resumePrepareWaiter(id)
    }
    await withCheckedContinuation { prepareWaiters.install(id: id, target: target, $0) }
    timeoutTask.cancel()
  }

  private func resumePrepareWaiter(_ id: UUID) { prepareWaiters.resume(id: id) }

  func releasePrepare() {
    prepareGate?.resume()
    prepareGate = nil
  }

  func prepare() async throws {
    prepareCount += 1
    prepareWaiters.notify(reached: prepareCount)
    if holdPrepare {
      await withCheckedContinuation { prepareGate = $0 }
    }
    try Task.checkCancellation()
    isReady = true
  }

  func transcribe(
    audioSamples: [Float], options: TranscriptionOptions,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    onInferenceEntered?()
    return ASRResult(
      text: "ok", language: "en", duration: 1, processingTime: 0.01, backendType: .whisper)
  }

  func observeLID(samples: [Float], maxWindows: Int) async -> LIDObservationBatch {
    .observations([])
  }

  func makeStreamingSession(
    options: TranscriptionOptions, vendorDecodeOccupancy: VendorDecodeOccupancy,
    onDecode: ASRInferenceEntryObserver?
  ) async -> (any WhisperIncrementalSession)? {
    streamingSession
  }

  func unload() async {
    unloadCount += 1
    isReady = false
  }

  func park() async -> UnloadReceipt {
    isReady = false
    return UnloadReceipt(freed: 1, remaining: 0)
  }

  func unpark() async {}
}

private actor GatedCancelIncrementalSession: WhisperIncrementalSession {
  private let holdStart: Bool
  private var startGate: CheckedContinuation<Void, Never>?
  private var cancelGate: CheckedContinuation<Void, Never>?
  private var startEntered = 0
  private var cancelEntered = 0
  private var startWaiters = CountWaiters("startEntered")
  private var cancelWaiters = CountWaiters("cancelEntered")

  init(holdStart: Bool = false) {
    self.holdStart = holdStart
  }

  func start(
    audioSamplesProvider: @Sendable @escaping () async -> (samples: [Float], count: Int)
  ) async {
    startEntered += 1
    startWaiters.notify(reached: startEntered)
    if holdStart {
      await withCheckedContinuation { startGate = $0 }
    }
  }

  func waitForStartEntered() async {
    if startEntered >= 1 { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))  // deadline-fallback: net around the count signal
      await self?.resumeStartWaiter(id)
    }
    await withCheckedContinuation { startWaiters.install(id: id, target: 1, $0) }
    timeoutTask.cancel()
  }

  private func resumeStartWaiter(_ id: UUID) { startWaiters.resume(id: id) }

  func releaseStart() {
    startGate?.resume()
    startGate = nil
  }

  func finalize(finalSamples: [Float], speechSegments: [SpeechSegment]) async -> IncrementalResult {
    .rejected()
  }

  func cancel() async {
    cancelEntered += 1
    cancelWaiters.notify(reached: cancelEntered)
    if !holdStart {
      await withCheckedContinuation { cancelGate = $0 }
    }
  }

  func waitForCancelEntered() async {
    if cancelEntered >= 1 { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))  // deadline-fallback: net around the count signal
      await self?.resumeCancelWaiter(id)
    }
    await withCheckedContinuation { cancelWaiters.install(id: id, target: 1, $0) }
    timeoutTask.cancel()
  }

  private func resumeCancelWaiter(_ id: UUID) { cancelWaiters.resume(id: id) }

  func releaseCancel() {
    cancelGate?.resume()
    cancelGate = nil
  }

  func noteStopRequested() async {}
}
