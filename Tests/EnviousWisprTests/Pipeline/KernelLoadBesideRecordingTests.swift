import EnviousWisprCore
import Foundation
import Testing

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
    loadTicks: Int = 2, failingLoads: Int = 0, needsPerson: Bool = false
  ) -> Rig {
    let clock = FakeClock()
    // No progress streams, as Cohere and Whisper: the only sleepers are the loads and the limit.
    let engine = FakeEngine(
      behavior: .slowLoad(ticksToReady: loadTicks), clock: clock, loadProgressAbsent: true,
      finalizeProgressAbsent: true)
    engine.canRecordWhileReloading = true
    engine.failingLoads = failingLoads
    engine.loadFailureNeedsPerson = needsPerson
    let capture = FakeAudioCapture()
    let vad = FakeVADSignalSource()
    vad.segments = [SpeechSegment(startSample: 0, endSample: 48000)]
    let session = KernelRecordingSession(
      engine: engine, capture: capture, vad: vad, clock: clock, paste: FakePasteTarget())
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

  @Test("the stop's wait for the load ends at Cancel or at the 60 s limit", arguments: [true, false])
  func theWaitCanEnd(cancel: Bool) async {
    let rig = makeRig(loadTicks: 10_000)
    await rig.pressAndSpeak()
    await rig.session.apply(.stop)
    await rig.clock.waitForRegistrations(2)
    if cancel {
      await rig.session.apply(.cancel)
    } else {
      rig.clock.advance(by: 599)
      await rig.session.drainReadyWork()
      #expect(rig.kernel.recordingOutcome == nil, "a slow load is not cut before the limit")
      rig.clock.advance(by: 1)
    }
    await rig.session.drainUntilConcluded()
    #expect(rig.kernel.recordingOutcome == (cancel ? .cancelled : .failed(.modelLoadFailed)))
    rig.clock.drainPending()
  }
}
