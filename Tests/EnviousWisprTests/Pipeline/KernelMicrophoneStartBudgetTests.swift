import Foundation
import Testing

@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline

/// #4601 §3a: one press has ONE microphone-start budget. When these fail, a stuck audio driver
/// can hold the app's start past five seconds, because a later step (the take's own start or its
/// one rebuild) silently began a fresh budget. Drives the real kernel through `FakeAudioCapture`.
@MainActor
@Suite("RecordingSessionKernel — #4601 microphone start budget", .tags(.productOutcome))
struct KernelMicrophoneStartBudgetTests {

  private func makeWrapperWithEngine(modelLoaded: Bool = false) async -> (
    FakeEngine, FakeAudioCapture, KernelRecordingSession
  ) {
    let clock = FakeClock()
    let engine = FakeEngine(behavior: .batchSuccess(text: "hello"), clock: clock)
    if modelLoaded { try? await engine.warmUp(modelReceipt: nil) }
    let capture = FakeAudioCapture()
    let wrapper = KernelRecordingSession(
      engine: engine, capture: capture, vad: FakeVADSignalSource(), clock: clock,
      paste: FakePasteTarget())
    return (engine, capture, wrapper)
  }

  private func makeWrapper(modelLoaded: Bool = false) async -> (
    FakeAudioCapture, KernelRecordingSession
  ) {
    let (_, capture, wrapper) = await makeWrapperWithEngine(modelLoaded: modelLoaded)
    return (capture, wrapper)
  }

  @Test("the take's start and its one rebuild both spend the press's deadline")
  func startAndRebuildShareTheDeadline() async {
    let (capture, wrapper) = await makeWrapper()
    capture.stabilizationResults = [false, true]
    let deadline = ContinuousClock.now + .seconds(3)
    wrapper.microphoneStartDeadlineForTesting = deadline

    await wrapper.apply(.start)
    await wrapper.drainReadyWork()

    #expect(capture.rebuildEngineCallCount == 1)
    // The fake engine starts cold, so the model load moved the deadline later once; the rebuild
    // spends the same (moved) instant, never a fresh budget.
    #expect(capture.startEnginePhaseDeadlines.count == 2)
    #expect(Set(capture.startEnginePhaseDeadlines).count == 1)
    #expect(capture.startEnginePhaseDeadlines.allSatisfy { $0 > deadline })
  }

  /// #4601 whole-diff review: a cold speech model can take longer than the whole budget to load
  /// before the microphone is even asked. When this fails, a healthy first dictation after launch
  /// tells the user their microphone cannot be reached.
  @Test("model loading does not spend the microphone budget; a warm model leaves it unchanged")
  func modelLoadIsNotMicrophoneWork() async {
    let deadline = ContinuousClock.now + .seconds(3)

    let (cold, coldWrapper) = await makeWrapper()
    coldWrapper.microphoneStartDeadlineForTesting = deadline
    await coldWrapper.apply(.start)
    await coldWrapper.drainReadyWork()
    #expect(cold.startEnginePhaseDeadlines.count == 1)
    #expect(cold.startEnginePhaseDeadlines.allSatisfy { $0 > deadline })

    // An already loaded model: no load, so the press's deadline reaches capture untouched.
    let (warm, warmWrapper) = await makeWrapper(modelLoaded: true)
    warmWrapper.microphoneStartDeadlineForTesting = deadline
    await warmWrapper.apply(.start)
    await warmWrapper.drainReadyWork()
    #expect(warm.startEnginePhaseDeadlines == [deadline])
  }

  /// #4601 §5 / #4934: a press given up before its session existed exits cleanly before touching
  /// the microphone, even after an earlier preflight shift.
  @Test("a start already given up exits early without calling the microphone")
  func abandonedStartExitsEarlyWithoutCallingMicrophone() async {
    let (capture, wrapper) = await makeWrapper()
    capture.startAbandoned = true
    let deadline = ContinuousClock.now + .seconds(3)
    wrapper.microphoneStartDeadlineForTesting = deadline

    await wrapper.apply(.start)
    await wrapper.drainReadyWork()

    #expect(capture.startEnginePhaseDeadlines.isEmpty)
    #expect(wrapper.testKernel.recordingOutcome == .cancelled)
  }

  /// #4601 §3.7: a take whose own start was not answered ends with the not-responding reason,
  /// projected to the notice the user sees (not the generic capture error).
  @Test("an in-session start that was not answered ends with its own reason and notice")
  func notRespondingInSessionStart() async {
    let (capture, wrapper) = await makeWrapper()
    capture.startEnginePhaseError = AudioError.microphoneNotResponding(
      source: "HALDeviceInputSource.prepare.lane_wedged")

    await wrapper.apply(.start)
    await wrapper.drainReadyWork()

    #expect(wrapper.testKernel.recordingOutcome == .failed(.micNotResponding))
    #expect(RecordingFailureReason.micNotResponding.terminalNoticeReason == .micNotResponding)
  }

  /// #4601 whole-diff review r2: when this fails, a user who stopped or cancelled while a stuck
  /// microphone start was waiting is told to restart their Mac for a take they already ended.
  @Test(
    "a stop or cancel given while the start waits wins over that start's failure",
    arguments: [false, true])
  func userCommandDuringStartWins(cancel: Bool) async {
    let (capture, wrapper) = await makeWrapper()
    capture.startEnginePhaseError = AudioError.microphoneNotResponding(
      source: "HALDeviceInputSource.prepare.timed_out")
    let kernel = wrapper.testKernel
    capture.duringStartEnginePhase = {
      if cancel { kernel.cancel(origin: .systemOrFault) } else { kernel.requestStop() }
    }

    await wrapper.apply(.start)
    await wrapper.drainReadyWork()

    #expect(
      kernel.recordingOutcome == (cancel ? .cancelled : .discarded(.releasedBeforeRecording)))
  }

  @Test("pre-warm forwards the exact press deadline via the legacy Instant adapter")
  func preWarmUsesThePressDeadline() async throws {
    let (capture, wrapper) = await makeWrapper()
    let deadline = ContinuousClock.now + .seconds(2)

    try await wrapper.testKernel.preWarm(microphoneStartDeadline: deadline)

    #expect(capture.preWarmDeadlines == [deadline])
  }

  #if DEBUG
    /// #4934: `warmUpFromCache` is non-microphone work; excluding its wait shifts the shared
    /// `PressBudget`, and PTT carries that shift into `.toggleRecording` (`start`) and rebuild.
    @Test("cache-warm shift carries from pre-warm into start and format rebuild")
    func cacheWarmShiftCarriesIntoStartAndRebuild() async throws {
      let (engine, capture, wrapper) = await makeWrapperWithEngine(modelLoaded: true)
      var clockNow = ContinuousClock.now
      wrapper.testKernel.budgetClockNow = { clockNow }
      engine.blockWarmUpFromCache = true
      capture.stabilizationResults = [false, true]
      let budget = MicrophoneStartBudget.PressBudget(pressOrigin: clockNow)

      let preWarmTask = Task { try await wrapper.testKernel.preWarm(microphoneStartBudget: budget) }
      await engine.waitForWarmUpFromCacheCount(1)
      clockNow = clockNow.advanced(by: .milliseconds(350))
      engine.releaseWarmUpFromCacheBlocker()
      try await preWarmTask.value

      let expected = budget.originDeadline.advanced(by: .milliseconds(350))
      #expect(capture.preWarmDeadlines == [expected])
      #expect(budget.deadline == expected)

      wrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: budget)
      await wrapper.drainReadyWork()

      #expect(capture.rebuildEngineCallCount == 1)
      #expect(capture.startEnginePhaseDeadlines == [expected, expected])
    }

    /// #4934: an earlier preflight shift must never make an abandoned press look newer than
    /// `startsAbandonedAt` at pre-warm, initial start, or format rebuild.
    @Test("a shifted budget abandoned before microphone entry exits with zero microphone calls")
    func shiftedBudgetAbandonedBeforeMicEntryMakesZeroMicCalls() async throws {
      // 1. Pre-warm: budget earned an earlier shift, then user abandons during cache warm.
      let (engine, capture, wrapper) = await makeWrapperWithEngine(modelLoaded: true)
      var clockNow = ContinuousClock.now
      wrapper.testKernel.budgetClockNow = { clockNow }
      let preWarmBudget = MicrophoneStartBudget.PressBudget(pressOrigin: clockNow)
      preWarmBudget.excludePreflight(.seconds(2), isAbandoned: false)
      let shiftedBeforeAbandon = preWarmBudget.deadline
      engine.blockWarmUpFromCache = true

      let preWarmTask = Task {
        try await wrapper.testKernel.preWarm(microphoneStartBudget: preWarmBudget)
      }
      await engine.waitForWarmUpFromCacheCount(1)
      clockNow = clockNow.advanced(by: .seconds(1))
      capture.startAbandoned = true
      engine.releaseWarmUpFromCacheBlocker()
      await #expect(throws: CancellationError.self) { try await preWarmTask.value }
      #expect(preWarmBudget.deadline == shiftedBeforeAbandon)
      #expect(capture.preWarmDeadlines.isEmpty)

      // 2. Initial start: shifted budget abandoned before entering startEnginePhase.
      let (_, coldCapture, coldWrapper) = await makeWrapperWithEngine(modelLoaded: false)
      coldWrapper.testKernel.budgetClockNow = { clockNow }
      let startBudget = MicrophoneStartBudget.PressBudget(pressOrigin: clockNow)
      startBudget.excludePreflight(.seconds(2), isAbandoned: false)
      let startShifted = startBudget.deadline
      coldCapture.startAbandoned = true

      coldWrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: startBudget)
      await coldWrapper.drainReadyWork()
      #expect(startBudget.deadline == startShifted)
      #expect(coldCapture.startEnginePhaseDeadlines.isEmpty)
      #expect(coldWrapper.testKernel.recordingOutcome == .cancelled)

      // 3. Format rebuild retry: shifted budget abandoned before the rebuild retry enters the mic.
      let (_, rebuildCapture, rebuildWrapper) = await makeWrapperWithEngine(modelLoaded: true)
      rebuildWrapper.testKernel.budgetClockNow = { clockNow }
      let rebuildBudget = MicrophoneStartBudget.PressBudget(pressOrigin: clockNow)
      rebuildBudget.excludePreflight(.seconds(2), isAbandoned: false)
      let rebuildShifted = rebuildBudget.deadline
      rebuildCapture.stabilizationResults = [false, true]
      rebuildCapture.duringStartEnginePhase = { rebuildCapture.startAbandoned = true }

      rebuildWrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: rebuildBudget)
      await rebuildWrapper.drainReadyWork()
      #expect(rebuildCapture.rebuildEngineCallCount == 0)
      #expect(rebuildCapture.startEnginePhaseDeadlines == [rebuildShifted])
      #expect(rebuildWrapper.testKernel.recordingOutcome == .cancelled)
    }

    /// #4934: stop or cancel during full model warm-up leaves the press budget unchanged and makes
    /// zero microphone calls.
    @Test(
      "stop or cancel during cold model warm-up leaves budget unchanged and skips the microphone",
      arguments: [false, true])
    func stopOrCancelDuringColdWarmUpLeavesBudgetUnchanged(cancel: Bool) async {
      let clock = FakeClock()
      let engine = FakeEngine(behavior: .slowLoad(ticksToReady: 3), clock: clock)
      let capture = FakeAudioCapture()
      let wrapper = KernelRecordingSession(
        engine: engine, capture: capture, vad: FakeVADSignalSource(), clock: clock,
        paste: FakePasteTarget())
      var clockNow = ContinuousClock.now
      wrapper.testKernel.budgetClockNow = { clockNow }
      let budget = MicrophoneStartBudget.PressBudget(pressOrigin: clockNow)

      wrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: budget)
      await wrapper.drainReadyWork()
      #expect(engine.warmUpCallCount == 1)

      clockNow = clockNow.advanced(by: .seconds(2))
      if cancel {
        wrapper.testKernel.cancel(origin: .systemOrFault)
      } else {
        wrapper.testKernel.requestStop()
      }
      clock.advance(by: 3)
      await wrapper.drainReadyWork()

      #expect(budget.deadline == budget.originDeadline)
      #expect(capture.startEnginePhaseDeadlines.isEmpty)
      #expect(
        wrapper.testKernel.recordingOutcome
          == (cancel ? .cancelled : .discarded(.releasedBeforeRecording)))
    }
  #endif

  /// #4934: cancellation or supersession during `warmUpFromCache` bails before shifting or
  /// pre-warming capture, and a healthy subsequent start succeeds cleanly.
  @Test("cancellation and supersession during cache warm bail cleanly before healthy next start")
  func cancelAndSupersessionDuringCacheWarmThenHealthyStart() async throws {
    // 1. Task cancellation during cache warm.
    let (engine, capture, wrapper) = await makeWrapperWithEngine(modelLoaded: true)
    engine.blockWarmUpFromCache = true
    let cancelledBudget = MicrophoneStartBudget.PressBudget(pressOrigin: .now)
    let cancelledTask = Task {
      try await wrapper.testKernel.preWarm(microphoneStartBudget: cancelledBudget)
    }
    await engine.waitForWarmUpFromCacheCount(1)
    cancelledTask.cancel()
    engine.releaseWarmUpFromCacheBlocker()
    await #expect(throws: CancellationError.self) { try await cancelledTask.value }
    #expect(cancelledBudget.deadline == cancelledBudget.originDeadline)
    #expect(capture.preWarmDeadlines.isEmpty)

    // 2. Superseding start during cache warm.
    engine.blockWarmUpFromCache = true
    let supersededBudget = MicrophoneStartBudget.PressBudget(pressOrigin: .now)
    let supersededTask = Task {
      try await wrapper.testKernel.preWarm(microphoneStartBudget: supersededBudget)
    }
    await engine.waitForWarmUpFromCacheCount(2)
    let healthyBudget = MicrophoneStartBudget.PressBudget(pressOrigin: .now)
    wrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: healthyBudget)
    engine.releaseWarmUpFromCacheBlocker()
    try await supersededTask.value
    await wrapper.drainReadyWork()

    #expect(supersededBudget.deadline == supersededBudget.originDeadline)
    #expect(capture.preWarmDeadlines.isEmpty)
    #expect(capture.startEnginePhaseDeadlines == [healthyBudget.deadline])
  }
}
