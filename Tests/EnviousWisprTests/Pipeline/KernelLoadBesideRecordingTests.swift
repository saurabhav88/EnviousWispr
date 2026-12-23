import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline

/// #5622. After the app frees a loaded model (memory event or idle timer), a press records and the
/// model loads beside the take. When these fail, that press records nothing or loses the words.
@MainActor
@Suite("Recording while a freed model loads (#5622)", .tags(.productOutcome))
struct KernelLoadBesideRecordingTests {

  @MainActor
  private struct Rig {
    let clock: FakeClock
    let engine: FakeEngine
    let capture: FakeAudioCapture
    let session: KernelRecordingSession
    var kernel: RecordingSessionKernel { session.testKernel }

    /// Press, wait for the open microphone, and speak.
    func pressAndSpeak() async {
      await session.apply(.start)
      await speak()
    }

    func speak() async {
      await session.drainUntil({ kernel.state == .live }, what: "live")
      capture.deliverBuffer(frameCount: 48000, amplitude: 0.25)
      await session.drainReadyWork()
    }

    /// Let load number `attempt` start, then give it its two ticks.
    func finishLoad(_ attempt: Int) async {
      await clock.waitForRegistrations(attempt)
      clock.advance(by: 2)
    }
  }

  private func makeRig(
    failingLoads: Int = 0, needsPerson: Bool = false, quietLoad: Bool = false,
    adapter: (any ASREngineAdapter)? = nil
  ) -> Rig {
    let clock = FakeClock()
    // No progress streams, as Cohere and Whisper: the only sleepers are the loads and the limit.
    let engine = FakeEngine(
      behavior: quietLoad ? .wedgeOnLoad : .slowLoad(ticksToReady: 2), clock: clock,
      loadProgressAbsent: !quietLoad, finalizeProgressAbsent: true)
    engine.canRecordWhileReloading = true
    engine.failingLoads = failingLoads
    engine.loadFailureNeedsPerson = needsPerson
    let capture = FakeAudioCapture()
    let vad = FakeVADSignalSource()
    vad.segments = [SpeechSegment(startSample: 0, endSample: 48000)]
    let session = KernelRecordingSession(
      engine: engine, capture: capture, vad: vad, clock: clock, paste: FakePasteTarget(),
      adapter: adapter)
    return Rig(clock: clock, engine: engine, capture: capture, session: session)
  }

  @Test("the microphone opens before the load ends, and a release before it ends keeps the words")
  func releaseBeforeTheLoadEndsKeepsTheWords() async {
    let rig = makeRig()
    await rig.pressAndSpeak()
    #expect(rig.engine.readiness != .ready, "the microphone is open while the load runs")
    await rig.session.apply(.stop)
    await rig.clock.waitForRegistrations(2)  // the load, then the stop's limit
    #expect(rig.kernel.recordingOutcome == nil, "the stop waits for the model")
    rig.clock.advance(by: 2)
    await rig.session.drainUntilConcluded()
    #expect(rig.kernel.recordingOutcome == .completed)
    #expect(rig.kernel.deliveredTranscript == "transcribed after slow load")
    rig.clock.drainPending()
  }

  @Test(
    "after the stop the pill names the loading engine, then says Transcribing or shows the error",
    arguments: [
      (loadEndsFirst: true, fails: false), (loadEndsFirst: false, fails: false),
      (loadEndsFirst: false, fails: true),
    ])
  func pillWhileTheStopWaits(_ row: (loadEndsFirst: Bool, fails: Bool)) async {
    let rig = makeRig(failingLoads: row.fails ? 1 : 0, needsPerson: row.fails)
    let driver = DictationRuntimeFixtures.makeFakeEngineDriver(rig.engine, kernel: rig.kernel)
    var pushed: [OverlayIntent] = []
    driver.onOverlayIntentChange = { pushed.append($0) }
    let loading = OverlayIntent.processing(phase: .loadingModel(engineLabel: "Parakeet"))
    let transcribing = OverlayIntent.processing(phase: .transcribing)
    rig.capture.gateStopCaptureCall = 1  // holds `.stopping` open while the load ends
    await rig.pressAndSpeak()
    if row.loadEndsFirst { await rig.finishLoad(1) }
    await rig.session.drainReadyWork()
    await rig.session.apply(.stop)
    await rig.capture.awaitStopCaptureGateReached()
    #expect(driver.overlayIntent == (row.loadEndsFirst ? transcribing : loading))
    if row.loadEndsFirst == false {
      await rig.finishLoad(1)
      await rig.session.drainReadyWork()
      #expect(pushed.contains(transcribing) == !row.fails, "only a ready model says Transcribing")
      #expect(driver.overlayIntent == (row.fails ? loading : transcribing))
    }
    rig.capture.releaseStopCaptureGate()
    await rig.session.drainUntilConcluded()
    #expect(driver.overlayIntent == (row.fails ? .error(reason: .asrFailed) : .hidden))
    rig.clock.drainPending()
  }

  @Test(
    "a failed load gets one more try; a lost take ends by itself and the next press records",
    arguments: [
      (failing: 1, needsPerson: false, loads: 2, delivers: true),
      (failing: 1, needsPerson: true, loads: 1, delivers: false),
      (failing: 2, needsPerson: false, loads: 2, delivers: false),
    ])
  func failedLoads(
    _ row: (failing: Int, needsPerson: Bool, loads: Int, delivers: Bool)
  ) async {
    let rig = makeRig(failingLoads: row.failing, needsPerson: row.needsPerson)
    let driver = DictationRuntimeFixtures.makeFakeEngineDriver(rig.engine, kernel: rig.kernel)
    await rig.session.apply(.start)
    #expect(driver.overlayIntent == .recording(audioLevel: 0), "no loading pill for this take")
    await rig.speak()
    for attempt in 1...row.loads { await rig.finishLoad(attempt) }
    if row.delivers { await rig.session.apply(.stop) }
    await rig.session.drainUntilConcluded()  // a lost take needs no stop press
    #expect(rig.engine.warmUpCallCount == row.loads)
    #expect(rig.kernel.recordingOutcome == (row.delivers ? .completed : .failed(.modelLoadFailed)))
    if row.delivers == false {
      #expect(driver.overlayIntent == .error(reason: .asrFailed), "the words name transcription")
      rig.engine.canRecordWhileReloading = false  // what a failed load does in the real adapters
      await rig.session.apply(.start)
      await rig.finishLoad(row.loads + 1)
      await rig.speak()
      await rig.session.apply(.stop)
      await rig.session.drainUntilConcluded()
      #expect(rig.kernel.recordingOutcome == .completed)
    }
    rig.clock.drainPending()
  }

  @Test(
    "the stop's wait ends at Cancel or at the 5 minute limit; a stuck load is dropped before the end",
    arguments: [(cancelWait: true, cancelDrop: false), (false, false), (false, true)])
  func theWaitCanEnd(_ row: (cancelWait: Bool, cancelDrop: Bool)) async {
    let rig = makeRig(quietLoad: true)  // load ticks, then silence: a stuck Parakeet reload
    rig.engine.holdAbandon = true
    await rig.pressAndSpeak()
    rig.clock.advance(by: 10_000)
    await rig.session.drainReadyWork()
    #expect(rig.kernel.state == .live, "quiet load ticks never throw the recording away")
    await rig.session.apply(.stop)
    await rig.clock.waitForRegistrations(1)  // the stop's limit
    if row.cancelWait {
      await rig.session.apply(.cancel)
    } else {
      rig.clock.advance(by: 2_999)
      await rig.session.drainReadyWork()
      #expect(rig.kernel.recordingOutcome == nil, "a slow load is not cut before the limit")
      rig.clock.advance(by: 1)
      await rig.session.drainUntil({ rig.engine.abandonCount == 1 }, what: "the load is dropped")
      #expect(rig.kernel.recordingOutcome == nil, "a new press cannot meet the old load")
      if row.cancelDrop { await rig.session.apply(.cancel) }
      rig.engine.releaseAbandon()
    }
    await rig.session.drainUntilConcluded()
    let cancelled = row.cancelWait || row.cancelDrop
    #expect(rig.kernel.recordingOutcome == (cancelled ? .cancelled : .failed(.modelLoadFailed)))
    await rig.engine.recoverFromWedge()  // frees the parked load
    rig.clock.drainPending()
  }

  /// A real engine whose model the app freed, with its next load held.
  private func makeHeldReload(_ backendType: ASRBackendType) async throws -> (
    adapter: any ASREngineAdapter, finishLoad: @MainActor () async -> Void,
    unloads: @MainActor () async -> Int
  ) {
    if backendType == .parakeet {
      let manager = StubParakeetASRManager()
      manager.modelFreedByIdleUnload = true
      manager.gateLoadModel = true
      return (
        ParakeetEngineAdapter(asrManager: manager, parakeetUpgrade: .legacyForTesting()),
        { manager.releaseLoadGate() }, { manager.lastUnloadPolicy == nil ? 0 : 1 })
    }
    let backend = FakeCohereBackend()
    let adapter = CohereEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting, modelIdentity: { _ in nil })
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.immediately)
    // deadline-fallback: Cohere's own unload is a detached task with no signal.
    for _ in 0..<500 where !adapter.canRecordWhileReloading {
      try await Task.sleep(for: .milliseconds(10))
    }
    await backend.setHoldPrepare()
    return (adapter, { await backend.releasePrepare() }, { await backend.unloadCount - 1 })
  }

  @Test(
    "a reload take with no text unloads once loaded, unless a newer take or a meeting has it",
    arguments: [
      (ASRBackendType.parakeet, "idle"), (.cohere, "idle"), (.parakeet, "newer take"),
      (.cohere, "meeting"),
    ])
  func unusedReload(_ row: (backend: ASRBackendType, then: String)) async throws {
    let held = try await makeHeldReload(row.backend)
    let rig = makeRig(adapter: held.adapter)
    let (session, kernel) = (rig.session, rig.kernel)
    session.sessionConfigForTesting = .testDefault(
      useStreamingASR: false, modelUnloadPolicy: .immediately)
    kernel.isEngineHeldByOtherWorkload = { row.then == "meeting" }
    await rig.pressAndSpeak()
    await session.apply(.cancel)
    await session.drainUntilConcluded()
    if row.then == "newer take" {
      await session.apply(.reset)
      await rig.pressAndSpeak()
    }
    await held.finishLoad()
    await kernel.unusedReloadUnload?.value
    let expected = row.then == "idle" ? 1 : 0
    // deadline-fallback: as above.
    for _ in 0..<500 where await held.unloads() < expected {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await held.unloads() == expected)
    if row.then == "newer take" {
      await held.finishLoad()
      await session.apply(.stop)
      await session.drainUntilConcluded()
      #expect(kernel.recordingOutcome == .completed, "the model stayed for the newer take")
    }
    rig.clock.drainPending()
  }
}
