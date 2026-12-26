@preconcurrency import AVFoundation
import EnviousWisprASR
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPipeline

// MARK: - ParakeetEngineAdapterTests (epic #827, PR-4 §11.4)
//
// Unit coverage for `ParakeetEngineAdapter` — the production `ASREngineAdapter`
// Parakeet conformer. Drives a configurable `StubParakeetASRManager`; the PR-1 §B.2.2
// MUST / MUST NOT clauses get adversarial coverage.

@MainActor
@Suite struct ParakeetEngineAdapterTests {

  /// #2787 chunk 4: the manager's "vendor chunk scheduled" callback becomes an
  /// `.observation` tick on the adapter's finalize stream — the non-destructive
  /// mode the kernel records without arming its wedge detector. Each read of
  /// `finalizeProgress` is a fresh stream, so a tick lands only on the current one.
  @Test("a vendor chunk report becomes an observation tick on the current finalize stream")
  func vendorChunkReportBecomesObservationTick() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let stream = try #require(adapter.finalizeProgress)
    var iterator = stream.makeAsyncIterator()
    manager.onVendorDecodeChunkScheduled?()
    manager.onVendorDecodeChunkScheduled?()
    let first = try #require(await iterator.next())
    let second = try #require(await iterator.next())
    #expect(first.kind == .observation)
    #expect(second.kind == .observation)
    #expect(second.marker > first.marker, "markers are monotonic")
  }

  // MARK: #3546 §3.7 T1 inference entry

  /// The observer is bound to the session that made the call, so an entry that fires late
  /// can never credit a newer take. When this fails, a dictation is reported as transcribed
  /// by a decode that belonged to the one before it.
  @Test("an inference entry belongs to the session that made the call, even when it fires late")
  func inferenceEntryIsKeyedByTheOriginatingSession() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let first = SessionID()
    try await adapter.beginSession(first, options: .default, streaming: false)
    _ = await adapter.finalize(batchSamples: [0.1, 0.2])
    let held = try #require(manager.heldInferenceObserver, "the decode armed an observer")
    #expect(adapter.inferenceEntry(for: first) == nil, "nothing is recorded until it fires")

    let second = SessionID()
    try await adapter.beginSession(second, options: .default, streaming: false)
    held()
    #expect(adapter.inferenceEntry(for: first)?.session == first)
    #expect(adapter.inferenceEntry(for: second) == nil)
  }

  /// Live mode (§2.3 of the amendment): entry is the vendor's own window call, reported
  /// through the hook the stream was started with. Finishing a stream is not entry. When
  /// this fails, a live take is reported as transcribed by a stream that never decoded, or
  /// as not transcribed after windows really ran.
  @Test(
    "a live take's entry is a window call, never the finish",
    arguments: [
      (windowEntered: true, cancel: false, rescue: false, expected: true),  // decoded
      (windowEntered: true, cancel: true, rescue: false, expected: true),  // cancelled after a window
      (windowEntered: false, cancel: true, rescue: false, expected: false),  // cancelled before any
      (windowEntered: false, cancel: false, rescue: false, expected: false),  // finished, no window
      (windowEntered: false, cancel: false, rescue: true, expected: true),  // rescue entered
    ])
  func liveEntryIsTheWindowCall(
    windowEntered: Bool, cancel: Bool, rescue: Bool, expected: Bool
  ) async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    // A streaming result with text when no rescue is wanted; empty forces the batch rescue.
    manager.finalizeStreamingResult = makeResult(rescue ? "" : "streamed text")
    manager.transcribeResult = makeResult("rescued")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    let window = try #require(manager.startedWindowObservers.last ?? nil, "the stream got a hook")
    if windowEntered { window() }
    if cancel {
      await adapter.cancel()
    } else {
      _ = await adapter.finalize(batchSamples: rescue ? [0.1, 0.2] : [])
      if rescue { manager.heldInferenceObserver?() }  // the rescue's vendor call entered
    }
    #expect((adapter.inferenceEntry(for: sid) != nil) == expected)
  }

  /// The stream's hook is bound to the session that started it, before the start deadline
  /// is scheduled, so a late window from an abandoned or replaced stream lands on that
  /// session only. When this fails, a new take is credited with an old stream's decode.
  @Test("a late window from an earlier session's stream marks only that session")
  func lateWindowFromAnEarlierStreamMarksOnlyItsSession() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let first = SessionID()
    try await adapter.beginSession(first, options: .default, streaming: true)
    let firstWindow = try #require(manager.startedWindowObservers.last ?? nil)
    await adapter.cancel()

    let second = SessionID()
    try await adapter.beginSession(second, options: .default, streaming: true)
    firstWindow()  // the old stream's vendor entered a window late
    #expect(adapter.inferenceEntry(for: first) != nil)
    #expect(adapter.inferenceEntry(for: second) == nil)
  }

  /// Only the first entry notifies the kernel, once, with its own session; later windows
  /// notify nothing. When this fails, every window schedules a checkpoint rewrite.
  @Test("only the first entry of a session notifies, once, with that session")
  func onlyTheFirstEntryNotifies() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    var notified: [SessionID] = []
    adapter.onInferenceEntryRecorded = { notified.append($0) }
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    let window = try #require(manager.startedWindowObservers.last ?? nil)
    window()
    window()
    window()
    try await waitForInferenceNotification { notified.isEmpty == false }
    #expect(notified == [sid])
  }

  /// The #1908 deadline path: a start abandoned at the deadline keeps the hook it was given,
  /// bound to ITS session before the deadline was scheduled. Its late window, after a
  /// replacement session started its own stream, marks only the abandoned session. When
  /// this fails, a take is credited with an abandoned stream's decode.
  @Test("an abandoned start's late window marks only its own session")
  func abandonedStartsLateWindowMarksOnlyItsSession() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    manager.startStreamingDelay = .milliseconds(300)
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 0.05)
    let abandoned = SessionID()
    try await adapter.beginSession(abandoned, options: .default, streaming: true)
    #expect(
      manager.cancelInFlightStreamingStartCount == 1, "the start was abandoned at the deadline")
    let abandonedWindow = try #require(manager.startedWindowObservers.first ?? nil)
    await adapter.cancel()

    manager.startStreamingDelay = nil
    let replacement = SessionID()
    try await adapter.beginSession(replacement, options: .default, streaming: true)
    #expect(manager.startStreamingCount == 2)
    let replacementWindow = try #require(manager.startedWindowObservers.last ?? nil)

    abandonedWindow()  // the abandoned stream's vendor entered a window late
    #expect(adapter.inferenceEntry(for: abandoned) != nil)
    #expect(
      adapter.inferenceEntry(for: replacement) == nil, "the replacement's receipt is untouched")
    replacementWindow()
    #expect(adapter.inferenceEntry(for: replacement)?.session == replacement)
  }

  /// Every window failed and the batch rescue failed too: windows were still entered, so the
  /// take reached inference. When this fails, a take whose model ran but produced nothing
  /// is reported as never having reached the model.
  @Test("a live take whose windows all failed still reached inference")
  func allWindowsFailedStillReachedInference() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    manager.finalizeStreamingThrows = true
    manager.transcribeThrows = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    let window = try #require(manager.startedWindowObservers.last ?? nil)
    window()  // the vendor entered a window, which then failed
    _ = await adapter.finalize(batchSamples: [0.1, 0.2])
    #expect(adapter.inferenceEntry(for: sid) != nil)
  }

  /// Each warm-up call writes only the receipt its caller passed. When this fails, an older
  /// warm-up that finishes late hands its model to the take that started a newer one.
  @Test("overlapping warm-ups each write only their own receipt")
  func overlappingWarmUpsKeepTheirOwnReceipts() async throws {
    let v3 = ASRModelIdentity(
      name: "parakeet-tdt-0.6b-v3-coreml", revision: "aed02740", variant: "int8")
    let ultra = ASRModelIdentity(
      name: "parakeet-ultra-coreml", revision: "95eaa59a", variant: "int8")
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let receiptA = WarmUpModelReceipt()
    let receiptB = WarmUpModelReceipt()
    let older = Task<Void, Never> { _ = try? await adapter.warmUp(modelReceipt: receiptA) }
    var newer: Task<Void, Never>?
    defer {
      older.cancel()
      newer?.cancel()
      manager.gateLoadModel = false
      manager.releaseLoadGate()
      manager.releaseLoadGate()
    }
    try await waitForLoadCount(1, manager: manager)
    newer = Task<Void, Never> { _ = try? await adapter.warmUp(modelReceipt: receiptB) }
    try await waitForLoadCount(2, manager: manager)

    manager.publishedModelIdentity = v3
    manager.releaseLoadGate()  // the older warm-up's load finishes first
    _ = await older.value
    #expect(receiptA.attribution?.identity == v3)
    #expect(receiptB.attribution == nil, "the newer warm-up has not finished")

    manager.publishedModelIdentity = ultra
    manager.releaseLoadGate()
    await newer?.value
    #expect(
      receiptB.attribution
        == ASRModelAttribution(identity: ultra, loaded: true, inferenceReached: false))
    #expect(receiptA.attribution?.identity == v3, "the older receipt is never rewritten")
  }

  private enum LoadWaitFailure: Error { case timedOut }

  /// Waits for the stub's `loadModel()` count to reach `expected`. The five seconds is only a
  /// fail-and-release deadline: a regression that never starts a load fails here instead of
  /// hanging the suite.
  private func waitForLoadCount(
    _ expected: Int, manager: StubParakeetASRManager,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))  // deadline-fallback: bounds the signal wait
    while manager.loadModelCount < expected {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else {
        Issue.record("loadModel did not reach count \(expected)", sourceLocation: sourceLocation)
        throw LoadWaitFailure.timedOut
      }
      await Task.yield()
    }
  }

  // MARK: Identity (PR-5 Rung 1)

  @Test("engineIdentity: Parakeet declares .parakeet backend")
  func engineIdentityBackend() {
    let adapter = ParakeetEngineAdapter(
      asrManager: StubParakeetASRManager(), parakeetUpgrade: .legacyForTesting())
    #expect(adapter.engineIdentity.backendType == .parakeet)
    #expect(adapter.engineIdentity.rawValue == "parakeet")
  }

  @Test("engineIdentity: Parakeet displayName == Parakeet")
  func engineIdentityDisplayName() {
    let adapter = ParakeetEngineAdapter(
      asrManager: StubParakeetASRManager(), parakeetUpgrade: .legacyForTesting())
    // #3546: the backend label, not a model version (v3 or Ultra may serve).
    #expect(adapter.engineIdentity.displayName == "Parakeet")
  }

  // MARK: Capabilities + readiness

  @Test("capabilities: Parakeet streams, detects no language, decodes conditioned batch")
  func capabilities() {
    let adapter = ParakeetEngineAdapter(
      asrManager: StubParakeetASRManager(), parakeetUpgrade: .legacyForTesting())
    #expect(adapter.capabilities.supportsStreaming)
    #expect(!adapter.capabilities.supportsLanguageDetection)
    // #950 — Parakeet decodes the kernel-conditioned (VAD-trimmed) batch buffer,
    // so the tail-trim diagnostic applies to it.
    #expect(adapter.capabilities.decodesConditionedBatchSamples)
  }

  @Test("readiness reflects the ASR manager's load state")
  func readiness() {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    #expect(adapter.readiness == .notReady)
    manager.isModelLoaded = true
    #expect(adapter.readiness == .ready)
  }

  // MARK: warmUp

  @Test("warmUp() loads the model when not loaded")
  func warmUpLoads() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.warmUp(modelReceipt: nil)
    #expect(manager.loadModelCount == 1)
  }

  /// #3546: with no delivery handle (the bundled manifest failed to load), the
  /// warm-up writes ONE legacy request: our own directory resolved from the
  /// system lookup, not cache-only, not repairable, no revision, and the shipped
  /// v3 byte total. When that lookup has no directory, the request stays empty
  /// and the manager's load refuses, as before.
  @Test("warmUp() without a handle writes one legacy v3 request")
  func warmUpWithoutHandleWritesLegacyRequest() async throws {
    let manager = StubParakeetASRManager()
    let selection = ParakeetSelectionProvider()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(selection: selection))
    try await adapter.warmUp(modelReceipt: nil)
    guard let expected = ParakeetInstallLocation.directoryFromSystemApplicationSupport() else {
      #expect(selection.current == nil)
      return
    }
    let request = try #require(selection.current)
    #expect(request.model == .v3)
    #expect(request.directory == expected)
    #expect(request.directory.lastPathComponent == "parakeet-tdt-0.6b-v3")
    #expect(request.cacheOnly == false)
    #expect(request.repairable == false)
    #expect(request.revision == nil)
    #expect(request.displayBytes == 483_256_769)
  }

  /// #3546: each warm-up publishes a fresh request; nothing reuses an old one.
  @Test("a second warm-up publishes a newer request")
  func secondWarmUpPublishesNewerRequest() async throws {
    let manager = StubParakeetASRManager()
    let selection = ParakeetSelectionProvider()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(selection: selection))
    try await adapter.warmUp(modelReceipt: nil)
    let first = try #require(selection.current)
    manager.isModelLoaded = false
    try await adapter.warmUp(modelReceipt: nil)
    let second = try #require(selection.current)
    #expect(second.generation > first.generation)
    #expect(manager.loadModelCount == 2)
  }

  @Test("warmUp() is idempotent — a no-op when already loaded")
  func warmUpIdempotent() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.warmUp(modelReceipt: nil)
    #expect(manager.loadModelCount == 0)
  }

  // MARK: Load-tick heartbeat (Codex review, #1908 chunk A+B)

  @Test(
    "warmUp() keeps feeding the kernel's load-tick stream during a silent gap in the vendor's own progress callback — RecordingSessionKernel.detectLoadWedge's 1-second window was calibrated against a constant 125ms heartbeat, and real FluidAudio compilation goes silent for multi-second stretches with no callback at all"
  )
  func warmUpTicksDuringSilentVendorGap() async throws {
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let stream = try #require(
      adapter.loadProgress, "Parakeet always exposes a load-progress stream (D5)")
    let warmTask = Task { @MainActor in try? await adapter.warmUp(modelReceipt: nil) }
    while manager.loadModelCount == 0 { await Task.yield() }

    // The manager NEVER calls `loadProgressTickReporter` while gated — this
    // models FluidAudio's `loadModels(_:)` compile step, which emits no
    // vendor progress callback at all. Ticks observed here can only be the
    // adapter's own heartbeat, not a forwarded vendor event.
    var ticksObserved = 0
    let observer = Task {
      for await _ in stream {
        ticksObserved += 1
        if ticksObserved >= 2 { return }
      }
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(1))
    while ticksObserved < 2, ContinuousClock.now < deadline { await Task.yield() }
    observer.cancel()
    #expect(
      ticksObserved >= 2,
      "the adapter must keep ticking the kernel's wedge watcher on its own cadence even when the vendor reports no progress, or a healthy multi-second silent compile step reads as a stall"
    )

    manager.releaseLoadGate()
    _ = await warmTask.value
  }

  // MARK: Streaming-start deadline (Codex review round 3, #1908)

  @Test(
    "beginSession(streaming:) falls back to batch instead of hanging forever when startStreaming outlasts the deadline — ParakeetBackend.startStreaming reaches the same silent FluidAudio loadModels(_:) call the cold-load wedge fix covers, and nothing previously bounded it in-process"
  )
  func beginSessionFallsBackWhenStreamingStartWedges() async throws {
    let manager = StubParakeetASRManager()
    manager.startStreamingDelay = .milliseconds(300)
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 0.05)
    try await adapter.warmUp(modelReceipt: nil)
    let sid = SessionID()
    // Must return promptly (well under the fake's 300ms delay) rather than
    // hanging until the vendor call itself finishes.
    try await adapter.beginSession(sid, options: .default, streaming: true)
    #expect(manager.startStreamingCount == 1, "the vendor call was genuinely attempted")
    #expect(
      manager.cancelInFlightStreamingStartCount == 1,
      "a timed-out attempt must be invalidated so its late completion cannot publish streaming state behind this session's back (Codex review round 4)"
    )

    manager.transcribeResult = makeResult("batch fallback")
    let outcome = await adapter.finalize(batchSamples: [0.1, 0.2])
    #expect(
      manager.finalizeStreamingCount == 0,
      "a wedged start must leave streamingActive false, so finalize takes the batch path")
    #expect(manager.transcribeCount == 1, "finalize must decode via the batch path instead")
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript via batch decode, got \(outcome)")
      return
    }
    #expect(result.text == "batch fallback")
  }

  // MARK: Streaming finalize + batch rescue (§3.2a)

  @Test("finalize: streaming success returns the streaming transcript")
  func streamingSuccess() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("streamed text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.beginSession(SessionID(), options: .default, streaming: true)
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "streamed text")
    #expect(manager.transcribeCount == 0, "no batch rescue when streaming succeeds")
  }

  @Test(
    "finalize: streaming empty + speech evidence runs the batch rescue over the kernel-supplied samples"
  )
  func streamingEmptyTriggersBatchRescue() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("")  // streaming returns empty
    manager.transcribeResult = makeResult("rescued text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1, 0.2, 0.3], session: sid)
    feed(adapter, samples: [0.4, 0.5], session: sid)
    let outcome = await adapter.finalize(batchSamples: [0.6, 0.7, 0.8])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "rescued text")
    #expect(manager.transcribeCount == 1, "the batch rescue ran")
    #expect(
      manager.lastTranscribeSamples == [0.6, 0.7, 0.8],
      "the batch rescue decoded the kernel-supplied samples, not the streamed buffers")
  }

  @Test("finalize: streaming-finalize throwing falls back to the batch rescue")
  func streamingThrowTriggersBatchRescue() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingThrows = true
    manager.transcribeResult = makeResult("rescued after throw")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.7], session: sid)
    let outcome = await adapter.finalize(batchSamples: [0.7])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "rescued after throw")
  }

  @Test("finalize: streaming + batch both empty returns .empty(hadSpeechEvidence: true)")
  func bothEmpty() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("")
    manager.transcribeResult = makeResult("")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)
    let outcome = await adapter.finalize(batchSamples: [0.1])
    guard case .empty(let hadSpeechEvidence) = outcome else {
      Issue.record("expected .empty, got \(outcome)")
      return
    }
    #expect(hadSpeechEvidence, "past the kernel's VAD gate, an empty decode is a real ASR failure")
  }

  @Test("beginSession(streaming: false) opens no live stream — batch decode after stop")
  func batchModeSkipsStreaming() async throws {
    let manager = StubParakeetASRManager()
    manager.transcribeResult = makeResult("batch decoded")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    // The user disabled live transcription — the kernel passes streaming: false.
    try await adapter.beginSession(sid, options: .default, streaming: false)
    feed(adapter, samples: [0.1, 0.2], session: sid)
    #expect(manager.startStreamingCount == 0, "streaming disabled — no live stream opened")
    let outcome = await adapter.finalize(batchSamples: [0.3, 0.4])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "batch decoded")
    #expect(manager.finalizeStreamingCount == 0, "no streaming finalize when streaming was off")
    #expect(manager.transcribeCount == 1, "the batch decode ran once")
    #expect(
      manager.lastTranscribeSamples == [0.3, 0.4],
      "the batch decode ran over the kernel-supplied samples, not the fed buffers")
  }

  // MARK: #959 — cheap cancel() vs heavy recoverFromWedge() seam split

  @Test("#959 cancel() preserves a loaded model — no service-kill, readiness stays .ready")
  func cancelPreservesLoadedModel() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    await adapter.cancel()
    #expect(
      manager.cancelInFlightLoadCount == 0,
      "ordinary discard must NOT call cancelInFlightLoad — the bug was tearing down a healthy engine"
    )
    #expect(manager.isModelLoaded, "resident model stays loaded after a cheap discard")
    #expect(adapter.readiness == .ready, "readiness must remain .ready after a discard (#959)")
  }

  @Test("#959 recoverFromWedge() tears the engine down — cancelInFlightLoad fires exactly once")
  func recoverFromWedgeTearsDownEngine() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.warmUp(modelReceipt: nil)
    await adapter.recoverFromWedge()
    #expect(
      manager.cancelInFlightLoadCount == 1,
      "wedge recovery is the ONLY path that invokes the #445 service-kill")
  }

  @Test("#959 cancel() still cancels an active streaming session (cheap-discard duties intact)")
  func cancelStillCancelsStreaming() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    await adapter.cancel()
    #expect(manager.cancelStreamingCount == 1, "cancel() must still tear down streaming")
    #expect(manager.cancelInFlightLoadCount == 0, "but must NOT kill the model load")
  }

  @Test(
    "#959 cancel() releases an in-flight cold load; #5626 a freed model keeps loading",
    arguments: [false, true])
  func cancelDuringInFlightLoadReleasesIt(freed: Bool) async throws {
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    manager.modelFreedByIdleUnload = freed
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let warmTask = Task { @MainActor in try? await adapter.warmUp(modelReceipt: nil) }
    // Wait until warmUp() has entered loadModel() (parked on the gate) — now a
    // load is genuinely in flight (`isLoadInFlight == true`).
    while manager.loadModelCount == 0 { await Task.yield() }
    await adapter.cancel()
    #expect(
      manager.cancelInFlightLoadCount == (freed ? 0 : 1),
      "cancel during an in-flight cold load must release it so the kernel's warmUp await unblocks")
    await adapter.cancelSessionlessWarmup()
    #expect(manager.cancelInFlightLoadCount == (freed ? 1 : 2), "the sessionless Cancel stops it")
    manager.releaseLoadGate()
    _ = await warmTask.value
  }

  // MARK: - #4052 wedge recovery under a meeting's engine lease

  @Test("wedge recovery unloads and cancels the load when no meeting holds the engine")
  func wedgeRecoveryRunsWhenUnheld() async {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      isSharedEngineHeldByOtherWorkload: { false })
    await adapter.recoverFromWedge()
    #expect(manager.cancelInFlightLoadCount == 1)
    #expect(manager.attemptWedgeRecoveryUnloadCount == 1)
  }

  @Test("wedge recovery leaves the model alone while a meeting holds the engine")
  func wedgeRecoverySkipsWhileMeetingHolds() async {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      isSharedEngineHeldByOtherWorkload: { true })
    await adapter.recoverFromWedge()
    #expect(manager.cancelInFlightLoadCount == 0)
    #expect(manager.attemptWedgeRecoveryUnloadCount == 0)
  }

  @Test("a meeting that takes the engine while the session is being discarded keeps its model")
  func wedgeRecoveryRereadsAfterDiscard() async throws {
    let manager = StubParakeetASRManager()
    var held = false
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      isSharedEngineHeldByOtherWorkload: { held })
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    // The discard suspends in cancelStreaming; the meeting takes the lease there.
    manager.onCancelStreaming = { held = true }
    await adapter.recoverFromWedge()
    #expect(manager.cancelStreamingCount == 1, "the discard reached its suspension point")
    #expect(manager.cancelInFlightLoadCount == 0)
    #expect(manager.attemptWedgeRecoveryUnloadCount == 0)
  }

  @Test("finalize drains in-flight streaming feeds before finalizeStreaming")
  func finalizeDrainsStreamingFeeds() async throws {
    let manager = StubParakeetASRManager()
    manager.slowFeed = true  // feedAudio tasks are still in flight at finalize
    manager.finalizeStreamingResult = makeResult("streamed text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)
    feed(adapter, samples: [0.2], session: sid)
    _ = await adapter.finalize(batchSamples: [0.1, 0.2])
    #expect(
      manager.feedAudioCount == 2,
      "finalize() waited for every dispatched feed — no tail buffer dropped")
  }

  @Test(
    "acceptAudio does not count a buffer whose feed throws (#867)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/867",
      "feed-throw overcounts streamingBuffersFed")
  )
  func feedThrowDoesNotIncrementBuffersFed() async throws {
    let manager = StubParakeetASRManager()
    manager.feedAudioThrows = true  // every feed fails (transient ASR/XPC)
    manager.finalizeStreamingResult = makeResult("streamed text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)
    feed(adapter, samples: [0.2], session: sid)
    _ = await adapter.finalize(batchSamples: [0.1, 0.2])
    let diag = try #require(adapter.lastASRDiagnostics)
    #expect(diag.streamingBuffersDispatched == 2, "both buffers were dispatched")
    #expect(
      diag.streamingBuffersFed == 0,
      "neither buffer counts as fed because the feed threw, preserving the dropped-feed signal for empty-result triage (#867)"
    )
  }

  @Test("acceptAudio counts every buffer whose feed succeeds (#867 success bracket)")
  func successfulFeedsAreAllCounted() async throws {
    let manager = StubParakeetASRManager()
    // feedAudioThrows stays false — every feed succeeds.
    manager.finalizeStreamingResult = makeResult("streamed text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)
    feed(adapter, samples: [0.2], session: sid)
    _ = await adapter.finalize(batchSamples: [0.1, 0.2])
    let diag = try #require(adapter.lastASRDiagnostics)
    #expect(diag.streamingBuffersDispatched == 2)
    #expect(
      diag.streamingBuffersFed == 2,
      "the normal path still counts every successfully-fed buffer (no regression)")
  }

  // MARK: Stale-async session guards (Codex r2)

  @Test("a feed queued before a cancel is not fed into the terminated session")
  func staleFeedGuardOnCancel() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)  // dispatches a feed task
    // Capture the in-flight feed task BEFORE cancel (cancel clears the array).
    // cancel()'s synchronous prefix sets isTerminal/streamingActive before it
    // suspends, so the queued feed task runs after and sees the terminated
    // session. Await the captured handle deterministically — it guards on the
    // session check and returns without feeding (bounded; no fixed yield).
    let pendingFeeds = adapter.feedTasksForUnitTests
    await adapter.cancel()
    for task in pendingFeeds { await task.value }
    #expect(manager.feedAudioCount == 0, "the queued feed saw the terminated session and skipped")
  }

  @Test("a stale finalize does not clobber a session that began during its await")
  func staleFinalizeGuard() async throws {
    let manager = StubParakeetASRManager()
    manager.slowFinalizeStreaming = true
    manager.finalizeStreamingResult = makeResult("session A text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sidA)
    // finalize() for session A suspends inside the slow finalizeStreaming.
    async let outcomeA = adapter.finalize(batchSamples: [0.1])
    // Signal-wait until finalize actually entered finalizeStreaming, rather
    // than racing a fixed yield budget (#875).
    await manager.waitForFinalizeStreamingCount(1)
    // Session B begins while A's finalize is still suspended.
    try await adapter.beginSession(SessionID(), options: .default, streaming: true)
    _ = await outcomeA
    #expect(
      adapter.lastResult == nil,
      "the stale finalize skipped its post-await mutations — session B's state is intact")
  }

  // MARK: MUST / MUST NOT clauses (PR-1 §B.2.2)

  @Test("acceptAudio after a terminal session is a no-op")
  func acceptAudioAfterTerminalIsNoOp() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("done")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    _ = await adapter.finalize(batchSamples: [])
    let before = manager.feedAudioCount
    feed(adapter, samples: [0.9], session: sid)  // post-terminal — must be ignored
    #expect(manager.feedAudioCount == before, "no audio fed after a terminal session")
  }

  @Test("finalize() after cancel() returns .cancelled (never partial text)")
  func finalizeAfterCancel() async throws {
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("would-be text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.beginSession(SessionID(), options: .default, streaming: true)
    await adapter.cancel()
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(outcome)")
      return
    }
  }

  @Test("cancel() is idempotent")
  func cancelIdempotent() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    try await adapter.beginSession(SessionID(), options: .default, streaming: true)
    await adapter.cancel()
    await adapter.cancel()
    await adapter.cancel()
    // Three cancels behave as one — the adapter stays terminal-cancelled.
    let outcome = await adapter.finalize(batchSamples: [])
    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(outcome)")
      return
    }
  }

  @Test("beginSession cancels a pending model-unload timer from a prior session")
  func beginSessionCancelsIdleTimer() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    // A prior session armed a delayed unload.
    adapter.applyUnloadPolicy(.fiveMinutes)
    try await adapter.beginSession(SessionID(), options: .default, streaming: true)
    #expect(
      manager.cancelIdleTimerCount == 1,
      "beginSession cancels the idle timer so no unload fires mid-session")
  }

  @Test("applyUnloadPolicy forwards the policy to the ASR manager")
  func applyUnloadPolicy() {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    adapter.applyUnloadPolicy(.fiveMinutes)
    #expect(manager.lastUnloadPolicy == .fiveMinutes)
  }

  @Test("Parakeet leaves ASR service interruption ownership to ASREventRouter")
  func engineInterruptedCallbackOwnership() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    var fired = false
    adapter.onEngineInterrupted = { fired = true }
    // Fixer item #7 made ASREventRouter the sole owner of onServiceInterrupted;
    // the adapter-local hook remains optional and is not wired from this callback.
    #expect(manager.onServiceInterrupted == nil)
    #expect(!fired)
  }

  // MARK: #1707 — recoverFromASRInterruption

  @Test("recoverFromASRInterruption(): confirms readiness when the reload succeeds")
  func recoverFromASRInterruptionSucceeds() async {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 2.0)
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(outcome == .readyForBatchDecode)
    #expect(manager.loadModelCount == 1, "recovery reuses warmUp()'s real load path, not a stub")
  }

  @Test("recoverFromASRInterruption(): returns .failed when the reload throws")
  func recoverFromASRInterruptionFailsOnThrow() async {
    struct SimulatedReloadFailure: Error {}
    let manager = StubParakeetASRManager()
    manager.loadModelError = SimulatedReloadFailure()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 2.0)
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(outcome == .failed)
  }

  @Test(
    "recoverFromASRInterruption(): deadline expiry returns .failed and ACTIVELY cancels the stale load"
  )
  func recoverFromASRInterruptionTimesOutAndSupersedes() async {
    // #1707 — the grounded-review r3/r4 fix: a bare abandoned `withDeadline`
    // would leave `cancelInFlightLoadCount == 0` (the load just keeps running
    // in the background); the ordered executor's synchronous `onTimeout`
    // must actively call `cancelInFlightLoad()` before this returns.
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true  // never released — forces the deadline to win
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 0.05)
    let outcome = await adapter.recoverFromASRInterruption()
    #expect(outcome == .failed)
    #expect(
      manager.cancelInFlightLoadCount == 1,
      "timeout must actively supersede the stale load, not just abandon it")
  }

  @Test("recoverFromASRInterruption(): succeeds when the reload completes just before the deadline")
  func recoverFromASRInterruptionSlowButSuccessful() async {
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 2.0)
    let task = Task { await adapter.recoverFromASRInterruption() }
    while manager.loadModelCount == 0 { await Task.yield() }
    manager.releaseLoadGate()
    let outcome = await task.value
    #expect(outcome == .readyForBatchDecode)
    #expect(
      manager.cancelInFlightLoadCount == 0,
      "a successful reload must never trigger the timeout's active-cancel path")
  }

  @Test(
    "recoverFromASRInterruption(): a new session starting mid-attempt supersedes it — returns .cancelled"
  )
  func recoverFromASRInterruptionSupersededByNewSession() async {
    // #1707 — the attempt-scoped token's whole purpose: a stale recovery must
    // never report readiness for a session it no longer belongs to.
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 2.0)
    let task = Task { await adapter.recoverFromASRInterruption() }
    while manager.loadModelCount == 0 { await Task.yield() }
    try? await adapter.beginSession(SessionID(), options: .default, streaming: false)
    manager.releaseLoadGate()
    let outcome = await task.value
    #expect(outcome == .cancelled)
  }

  @Test(
    "recoverFromASRInterruption(): a timed-out attempt's late-unwinding warmUp() does not clobber a legitimate successor warmUp() still in flight"
  )
  func recoverFromASRInterruptionStaleCleanupDoesNotClobberSuccessor() async {
    // Codex code-diff review r1 (P2): cancellation is cooperative — the
    // abandoned `warmUp()` behind a timed-out recovery attempt does not stop
    // just because its Task was `.cancel()`ed; it can unwind LATE, and its
    // `defer` would (without the `warmUpGeneration` fix) unconditionally
    // clear `loadProgressTickReporter`/`isLoadInFlight` out from under a
    // genuinely newer `warmUp()` call — e.g. the NEXT dictation's own
    // pre-recording warm-up starting immediately after the timeout.
    let manager = StubParakeetASRManager()
    manager.gateLoadModel = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting(),
      asrInterruptionRecoveryDeadlineSec: 0.05)

    // Attempt #1 (stale): times out, but its own `warmUp()` Task stays parked
    // on the gate — the deadline firing does not unstick it.
    let recoveryOutcome = await adapter.recoverFromASRInterruption()
    #expect(recoveryOutcome == .failed)
    #expect(manager.loadModelCount == 1)

    // Attempt #2 (legitimate successor): genuinely in flight, its own
    // `loadProgressTickReporter` now installed.
    let task2 = Task { try? await adapter.warmUp(modelReceipt: nil) }
    while manager.loadModelCount < 2 { await Task.yield() }
    #expect(
      manager.loadProgressTickReporter != nil, "attempt #2 must have installed its own reporter")

    // Release ONLY attempt #1's (oldest, stale) gate — its `warmUp()` finally
    // unwinds and its `defer` runs while attempt #2 is STILL parked.
    manager.releaseLoadGate()
    for _ in 0..<20 { await Task.yield() }  // let attempt #1's Task actually unwind

    #expect(
      manager.loadProgressTickReporter != nil,
      "attempt #1's stale defer must not clear the reporter attempt #2 (still in flight) owns")

    manager.releaseLoadGate()  // release attempt #2, clean up
    _ = await task2.value
    #expect(
      manager.loadProgressTickReporter == nil,
      "attempt #2's OWN defer correctly clears it once IT concludes")
  }

  @Test(
    "recoverFromASRInterruption(): retires stale streamingActive so finalize does not try the streaming path first"
  )
  func recoverFromASRInterruptionRetiresStreamingState() async throws {
    // Premise 3: the crash handlers force `asrManager.isStreaming` false, but
    // this adapter's OWN `streamingActive` survives untouched — left
    // uncorrected, `finalize()` would try `finalizeStreamingWithRescue()`
    // first against a manager that no longer thinks it's streaming.
    let manager = StubParakeetASRManager()
    manager.finalizeStreamingResult = makeResult("streamed text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1, 0.2, 0.3], session: sid)

    _ = await adapter.recoverFromASRInterruption()

    let outcome = await adapter.finalize(batchSamples: [0.1, 0.2, 0.3])
    #expect(
      manager.finalizeStreamingCount == 0,
      "recovery must retire streamingActive so finalize takes the batch path")
    #expect(manager.transcribeCount == 1, "finalize must decode via the batch path instead")
    if case .transcript(let result) = outcome {
      #expect(result.text == manager.transcribeResult.text)
    } else {
      Issue.record("expected .transcript via batch decode, got \(outcome)")
    }
  }

  // MARK: #1707 Phase 2 — post-capture decode retry

  @Test("retryDecode() decodes the given samples and commits lastResult on success")
  func retryDecodeSucceeds() async throws {
    let manager = StubParakeetASRManager()
    manager.transcribeResult = makeResult("retried text")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)

    let outcome = await adapter.retryDecode(inputSamples: [0.1, 0.2, 0.3])
    guard case .transcript(let result) = outcome else {
      Issue.record("expected .transcript, got \(outcome)")
      return
    }
    #expect(result.text == "retried text")
    #expect(adapter.lastResult?.text == "retried text")
    #expect(manager.transcribeCount == 1)
    #expect(manager.lastTranscribeSamples == [0.1, 0.2, 0.3])
  }

  @Test(
    "an adapter's own internal streaming-then-batch-rescue fallback and an explicit Phase-2 retryDecode are two distinct decode calls, never one shared budget"
  )
  func internalRescueAndPhase2RetryAreDistinctDecodeCalls() async throws {
    let manager = StubParakeetASRManager()
    // Streaming returns empty -> the internal batch-rescue fallback engages.
    manager.finalizeStreamingResult = ASRResult(
      text: "", language: "en", duration: 1, processingTime: 0, backendType: .parakeet)
    // The internal rescue's own batch decode also fails for real, exactly the
    // condition that makes the KERNEL spend its one Phase-2 retry.
    manager.transcribeThrows = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: true)
    feed(adapter, samples: [0.1], session: sid)

    let outcome = await adapter.finalize(batchSamples: [0.1])
    guard case .failed = outcome else {
      Issue.record("expected the internal rescue to also fail, got \(outcome)")
      return
    }
    #expect(
      manager.transcribeCount == 1,
      "the internal streaming-then-batch-rescue fallback is ONE decode call")

    // The kernel now spends its one Phase-2 retry — a second, independent
    // decode call, not a continuation of the internal rescue's own budget.
    manager.transcribeThrows = false
    manager.transcribeResult = makeResult("phase 2 retry text")
    let retryOutcome = await adapter.retryDecode(inputSamples: [0.4, 0.5])
    guard case .transcript(let retryResult) = retryOutcome else {
      Issue.record("expected the Phase-2 retry to recover a transcript, got \(retryOutcome)")
      return
    }
    #expect(retryResult.text == "phase 2 retry text")
    #expect(
      manager.transcribeCount == 2,
      "the internal fallback and the explicit Phase-2 retry are two distinct decode calls")
  }

  @Test(
    "retryDecode's readiness-gated repair re-checks staleness before spending the decode — a session change during the repair returns .cancelled and never decodes"
  )
  func retryDecodePostRepairStalenessRecheck() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: false)

    // Simulate the XPC helper dying mid-transcribe: readiness drops below
    // .ready, so retryDecode's repair-before-retry gate engages warmUp().
    manager.isModelLoaded = false
    manager.gateLoadModel = true
    async let outcome = adapter.retryDecode(inputSamples: [0.1, 0.2])
    // Wait until the repair warmUp() has genuinely entered loadModel().
    while manager.loadModelCount == 0 { await Task.yield() }

    // A new session begins while the repair is still in flight.
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    manager.releaseLoadGate()

    guard case .cancelled = await outcome else {
      Issue.record("expected .cancelled from the post-repair staleness recheck")
      return
    }
    #expect(
      manager.transcribeCount == 0,
      "the decode attempt must never be spent once the repair discovers staleness")
  }

  @Test(
    "bumpRetryGeneration() — mirroring the kernel's own onTimeout closure — supersedes an in-flight retry so its eventual late completion is discarded, idempotently"
  )
  func bumpRetryGenerationSupersedesInFlightRetry() async throws {
    let manager = StubParakeetASRManager()
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)

    // Force retryDecode down its readiness-repair path so it parks on the
    // gated loadModel() — a deterministic stand-in for "the kernel's
    // withMainActorOrderedDeadline decided this retry took too long."
    manager.isModelLoaded = false
    manager.gateLoadModel = true
    manager.transcribeResult = makeResult("should be discarded")
    async let outcome = adapter.retryDecode(inputSamples: [0.1])
    while manager.loadModelCount == 0 { await Task.yield() }

    // Mirrors the kernel's onTimeout closure: bump the retry generation
    // (called twice — idempotent, never throws) BEFORE the parked repair
    // resolves.
    adapter.bumpRetryGeneration()
    adapter.bumpRetryGeneration()
    manager.releaseLoadGate()

    guard case .cancelled = await outcome else {
      Issue.record("expected the superseded retry to resolve .cancelled, not commit its decode")
      return
    }
    #expect(adapter.lastResult == nil, "the discarded retry's result must never reach lastResult")
  }

  @Test(
    "#1707 Codex r7: a retry's warmUp() repair throwing AFTER it was superseded by a new session must not write its stale error into lastFailureError"
  )
  func supersededRetryWarmUpFailureDoesNotPolluteNewSessionError() async throws {
    struct SimulatedRepairFailure: Error {}
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)

    // Readiness drops below .ready, so retryDecode's repair-before-retry gate
    // engages warmUp() -> loadModel(). Park it, then queue a failure for
    // when it's released.
    manager.isModelLoaded = false
    manager.gateLoadModel = true
    manager.loadModelError = SimulatedRepairFailure()
    async let outcome = adapter.retryDecode(inputSamples: [0.1, 0.2])
    while manager.loadModelCount == 0 { await Task.yield() }

    // A new session begins BEFORE the parked repair resolves — mirrors the
    // kernel's onTimeout/new-session paths that make this retry stale.
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    manager.releaseLoadGate()

    guard case .failed = await outcome else {
      Issue.record("expected the stale repair failure to still report .failed")
      return
    }
    #expect(
      adapter.lastFailureError == nil,
      "a stale, superseded retry's repair failure must never write lastFailureError — it would corrupt the NEW session's own error attribution"
    )
  }

  @Test(
    "#1707 Codex r8/r9: retryDecodeTimeoutSeconds(forSampleCount:) scales with audio length, not a flat constant"
  )
  func retryDecodeTimeoutScalesWithSampleCount() {
    let manager = StubParakeetASRManager()
    // Default asrInterruptionRecoveryDeadlineSec (8.0) is the fixed floor —
    // GitHub cloud review (PR #1725): reused directly since retryDecode's
    // readiness-gated repair calls warmUp() before the second decode, and
    // the whole call (repair included) is bounded by this ONE deadline.
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())
    // 16kHz mono — 16_000 samples/sec (AudioConstants.sampleRate).
    let zero = adapter.retryDecodeTimeoutSeconds(forSampleCount: 0)
    let oneMinute = adapter.retryDecodeTimeoutSeconds(forSampleCount: 16_000 * 60)
    let oneHour = adapter.retryDecodeTimeoutSeconds(forSampleCount: 16_000 * 3600)
    #expect(
      zero == 8.0, "the fixed floor with zero audio matches asrInterruptionRecoveryDeadlineSec")
    #expect(oneMinute > zero, "a longer recording must get a longer budget")
    #expect(oneHour > oneMinute, "budget keeps scaling for the longest supported recording")
    #expect(abs(oneMinute - 17.0) < 0.01)
    #expect(abs(oneHour - 548.0) < 0.01)
  }

  @Test(
    "late cancelSession(A) never cancels session B and stale audio is dropped; cancelSession(B) aborts suspended beginSession(B)",
    .tags(.productOutcome))
  func sessionScopedCancelProtectsNewerAndAbortsMatching() async throws {
    let manager = StubParakeetASRManager()
    manager.isModelLoaded = true
    manager.supportsStreaming = true
    manager.gateCancelStreaming = true
    manager.transcribeResult = makeResult("session b")
    let adapter = ParakeetEngineAdapter(
      asrManager: manager, parakeetUpgrade: .legacyForTesting())

    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: true)
    let cancelA = Task { await adapter.cancelSession(sidA) }
    await manager.waitForCancelStreamingEntered()

    let sidB = SessionID()
    // Must complete BEFORE Take A's cancel gate releases, degrading to batch without stalling.
    try await adapter.beginSession(sidB, options: .default, streaming: true)
    manager.releaseCancelStreamingGate()
    await cancelA.value
    await adapter.cancelSession(sidA)  // stale cancel after B is active

    feed(adapter, samples: [Float](repeating: 0.1, count: 160), session: sidA)
    let outcomeB = await adapter.finalize(batchSamples: [0.1, 0.2])
    guard case .transcript(let result) = outcomeB else {
      Issue.record("expected transcript for session B, got \(outcomeB)")
      return
    }
    #expect(result.text == "session b")
    #expect(manager.feedAudioCount == 0)

    let sidC = SessionID()
    manager.gateStartStreaming = true
    let beginC = Task {
      try await adapter.beginSession(sidC, options: .default, streaming: true)
    }
    await manager.waitForStartStreamingEntered()
    await adapter.cancelSession(sidC)
    manager.releaseStartStreamingGate()
    try await beginC.value
    let outcomeC = await adapter.finalize(batchSamples: [0.1, 0.2])
    if case .cancelled = outcomeC {
    } else {
      Issue.record("expected .cancelled for session C, got \(outcomeC)")
    }
  }

  // MARK: Helpers

  /// Feed one synthetic buffer stamped with `session` — the kernel always
  /// hands the adapter buffers stamped with the begun session, and the
  /// adapter's streaming-feed guard drops a mismatched stamp.
  private func feed(_ adapter: ParakeetEngineAdapter, samples: [Float], session: SessionID) {
    guard let buffer = FakeAudioCapture.makeBuffer(samples: samples) else {
      Issue.record("failed to synthesize a test buffer")
      return
    }
    adapter.acceptAudio(
      AudioBufferHandoff(
        buffer: buffer, frameCount: samples.count, sequence: 1, sessionID: session))
  }

  private func makeResult(_ text: String) -> ASRResult {
    ASRResult(
      text: text, language: "en", duration: 1, processingTime: 0.1, backendType: .parakeet)
  }
}

// MARK: - StubParakeetASRManager

/// Configurable `ASRManagerInterface` stub for `ParakeetEngineAdapterTests`.
@MainActor
final class StubParakeetASRManager: ASRManagerInterface {
  var activeBackendType: ASRBackendType = .parakeet
  var isModelLoaded = false
  let vendorDecodeOccupancy = VendorDecodeOccupancy()
  var onVendorDecodeChunkScheduled: (@MainActor @Sendable () -> Void)?
  var onTranscriptionProgress: (@MainActor @Sendable (Double) -> Void)?
  /// #3546: the identity a loaded model publishes; tests set it before releasing a load.
  var publishedModelIdentity: ASRModelIdentity?
  /// #3546: the inference observation the last batch decode carried, HELD rather than
  /// called, so a test decides when the vendor entry happens.
  var heldInferenceObserver: ASRInferenceEntryObserver?
  /// #3546: the window observation each streaming start carried, in order; a test calls
  /// one to stand in for the vendor entering a window of that stream.
  var startedWindowObservers: [ASRInferenceEntryObserver?] = []
  var isStreaming = false
  var downloadPhase = "idle"
  var downloadDetail = ""
  var onServiceInterrupted: (() -> Void)?
  var loadProgressTickReporter: (@MainActor @Sendable (Date?, String) -> Void)?

  // Configurable behavior
  var supportsStreaming = true
  var startStreamingThrows = false
  /// #1908: when set, `startStreaming()` sleeps this long before returning —
  /// models a vendor call slower than the adapter's deadline, so a test can
  /// exercise `attemptStreamingStart`'s timeout branch deterministically
  /// without an unresolved gate (which would leak a suspended continuation
  /// for the rest of the test process).
  var startStreamingDelay: Duration?
  var finalizeStreamingThrows = false
  var finalizeStreamingResult = ASRResult(
    text: "default", language: "en", duration: 1, processingTime: 0, backendType: .parakeet)
  var transcribeResult = ASRResult(
    text: "default-batch", language: "en", duration: 1, processingTime: 0,
    backendType: .parakeet)
  var transcribeThrows = false
  /// Settable so a test can inject a SPECIFIC error rather than the fixed
  /// `FakeASRError.decode` `transcribeThrows` always throws. Checked first.
  var transcribeError: (any Error)?
  /// When set, `feedAudio` throws — models a transient ASR/XPC feed failure that
  /// the per-buffer feed task swallows (#867).
  var feedAudioThrows = false
  /// When set, `feedAudio` yields many times before completing — models a
  /// streaming feed still in flight when `finalize()` is called.
  var slowFeed = false
  /// When set, `finalizeStreaming` yields many times before returning — models
  /// a finalize suspended in ASR while a new session begins.
  var slowFinalizeStreaming = false
  /// #959: when set, `loadModel()` parks until `releaseLoadGate()` so a test can
  /// drive `cancel()` while a cold load is genuinely in flight (`isLoadInFlight`).
  /// #1707: a QUEUE (not a single slot) — lets a test park two independent
  /// overlapping `loadModel()` calls (e.g. a timed-out recovery attempt and a
  /// legitimate successor `warmUp()`) and release them in a specific order,
  /// which single-slot semantics could not represent (the second call would
  /// silently orphan the first's continuation).
  var gateLoadModel = false
  private var loadGates: [CheckedContinuation<Void, Never>] = []
  var gateCancelStreaming = false
  private var cancelStreamingGate: CheckedContinuation<Void, Never>?
  private var cancelStreamingEnteredWaiters = CountWaiters("cancelStreamingEntered")
  private var cancelStreamingEnteredCount = 0
  var gateStartStreaming = false
  private var startStreamingGate: CheckedContinuation<Void, Never>?
  private var startStreamingEnteredWaiters = CountWaiters("startStreamingEntered")
  private var startStreamingEnteredCount = 0

  // Observed counters
  var loadModelCount = 0
  var startStreamingCount = 0
  var feedAudioCount = 0
  var finalizeStreamingCount = 0
  var cancelStreamingCount = 0
  var transcribeCount = 0
  var cancelInFlightLoadCount = 0
  var attemptWedgeRecoveryUnloadCount = 0
  var modelFreedByIdleUnload = false
  /// #4052: runs inside `cancelStreaming`, while the adapter's discard is suspended there.
  var onCancelStreaming: (@MainActor () -> Void)?
  var cancelInFlightStreamingStartCount = 0
  var cancelIdleTimerCount = 0
  var lastUnloadPolicy: ModelUnloadPolicy?
  var lastTranscribeSamples: [Float] = []

  // Signal-based waiter for `finalizeStreamingCount` — `finalize` suspends
  // inside the slow finalizeStreaming, so the test awaits
  // `waitForFinalizeStreamingCount(1)` to know it entered, instead of
  // yield-polling (#875).
  private var finalizeStreamingWaiters = CountWaiters("finalizeStreamingCount")

  /// #1525 PR I-B: when set, `loadModel()` throws it on the NEXT call only,
  /// then clears itself — lets a test exercise `loadModelWithTransportRecovery`'s
  /// one-shot retry (a retry that SUCCEEDS second time) without looping forever.
  var loadModelError: (any Error)?
  /// #3546: when set, runs on every `loadModel()` after `loadModelError`, as
  /// the manager's load body would (the upgrade policy tests drive the
  /// selection provider's hooks and script failures here); a throw fails the load.
  var loadModelScript: (@MainActor () throws -> Void)?

  func loadModel() async throws {
    loadModelCount += 1
    if gateLoadModel {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in loadGates.append(c) }
    }
    // Checked AFTER the gate parks/releases so a test can script a load that
    // throws once resumed (#1707 Codex r7), not only an immediate throw.
    if let error = loadModelError {
      loadModelError = nil
      throw error
    }
    try loadModelScript?()
    isModelLoaded = true
  }

  /// Releases the OLDEST still-parked `loadModel()` call (FIFO) — with one
  /// gated call in flight this is exactly the original single-slot behavior;
  /// with two, it lets a test control release order explicitly.
  func releaseLoadGate() {
    guard !loadGates.isEmpty else { return }
    loadGates.removeFirst().resume()
  }
  func unloadModel() async {}
  func setInitialBackendType(_ type: ASRBackendType) { activeBackendType = type }
  func switchBackend(to type: ASRBackendType) async { activeBackendType = type }

  var activeBackendSupportsStreaming: Bool { get async { supportsStreaming } }

  func transcribe(
    audioSamples: [Float], options: TranscriptionOptions,
    onInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws -> ASRResult {
    transcribeCount += 1
    heldInferenceObserver = onInferenceEntered
    lastTranscribeSamples = audioSamples
    if let transcribeError { throw transcribeError }
    if transcribeThrows { throw FakeASRError.decode }
    return transcribeResult
  }

  func startStreaming(
    options: TranscriptionOptions, attemptID: UUID,
    onWindowInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws {
    startStreamingCount += 1
    startedWindowObservers.append(onWindowInferenceEntered)
    if gateStartStreaming {
      startStreamingEnteredCount += 1
      startStreamingEnteredWaiters.notify(reached: startStreamingEnteredCount)
      await withCheckedContinuation { startStreamingGate = $0 }
    }
    if let startStreamingDelay {
      try? await Task.sleep(for: startStreamingDelay)  // settle: deliberately outlasts the caller's own deadline under test
    }
    if startStreamingThrows { throw FakeASRError.streamingSetup }
    isStreaming = true
  }

  func waitForStartStreamingEntered(_ target: Int = 1, timeout: Duration = .seconds(5)) async {
    if startStreamingEnteredCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)  // deadline-fallback: net around the count signal
      self?.startStreamingEnteredWaiters.resume(id: id)
    }
    await withCheckedContinuation {
      startStreamingEnteredWaiters.install(id: id, target: target, $0)
    }
    timeoutTask.cancel()
  }

  func releaseStartStreamingGate() {
    startStreamingGate?.resume()
    startStreamingGate = nil
  }

  func feedAudio(_ buffer: AVAudioPCMBuffer) async throws {
    if slowFeed {
      for _ in 0..<100 { await Task.yield() }
    }
    if feedAudioThrows { throw FakeASRError.feed }
    feedAudioCount += 1
  }

  func finalizeStreaming() async throws
    -> ASRResult
  {
    finalizeStreamingCount += 1
    finalizeStreamingWaiters.notify(reached: finalizeStreamingCount)
    if slowFinalizeStreaming {
      for _ in 0..<200 { await Task.yield() }
    }
    if finalizeStreamingThrows { throw FakeASRError.decode }
    return finalizeStreamingResult
  }

  /// Await until `finalizeStreamingCount >= target`. Resolves immediately if
  /// already reached; always resolves within `timeout`.
  func waitForFinalizeStreamingCount(_ target: Int, timeout: Duration = .seconds(5)) async {
    if finalizeStreamingCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      self?.resumeFinalizeStreamingWaiter(id)
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      finalizeStreamingWaiters.install(id: id, target: target, continuation)
    }
    timeoutTask.cancel()
  }

  private func resumeFinalizeStreamingWaiter(_ id: UUID) {
    finalizeStreamingWaiters.resume(id: id)
  }

  func attemptWedgeRecoveryUnload() async { attemptWedgeRecoveryUnloadCount += 1 }
  func cancelStreaming() async {
    onCancelStreaming?()
    cancelStreamingCount += 1
    if gateCancelStreaming {
      cancelStreamingEnteredCount += 1
      cancelStreamingEnteredWaiters.notify(reached: cancelStreamingEnteredCount)
      await withCheckedContinuation { cancelStreamingGate = $0 }
    }
    isStreaming = false
  }

  func waitForCancelStreamingEntered(_ target: Int = 1, timeout: Duration = .seconds(5)) async {
    if cancelStreamingEnteredCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)  // deadline-fallback: net around the count signal
      self?.cancelStreamingEnteredWaiters.resume(id: id)
    }
    await withCheckedContinuation {
      cancelStreamingEnteredWaiters.install(id: id, target: target, $0)
    }
    timeoutTask.cancel()
  }

  func releaseCancelStreamingGate() {
    cancelStreamingGate?.resume()
    cancelStreamingGate = nil
  }
  func noteTranscriptionComplete(policy: ModelUnloadPolicy) { lastUnloadPolicy = policy }
  func cancelIdleTimer() { cancelIdleTimerCount += 1 }
  @discardableResult
  func cancelInFlightStreamingStart(attemptID: UUID) -> Task<Void, Never>? {
    cancelInFlightStreamingStartCount += 1
    return nil
  }
  func cancelInFlightLoad() {
    cancelInFlightLoadCount += 1
    // Mirrors the real ASRManagerProxy.cancelInFlightLoad(), which
    // synchronously clears isModelLoaded (GitHub cloud review, PR #1725) —
    // a stub that only counted the call without this side effect could not
    // distinguish "readiness now reflects reality" from "still stale".
    isModelLoaded = false
  }

  enum FakeASRError: Error { case streamingSetup, decode, feed }
}
