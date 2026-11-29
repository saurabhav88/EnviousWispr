@preconcurrency import AVFoundation
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprPipeline

/// #4601 §3a: one press has ONE microphone-start budget. When these fail, a stuck audio driver
/// can hold the app's start past five seconds, because a later step (the take's own start or its
/// one rebuild) silently began a fresh budget. Drives the real kernel through `FakeAudioCapture`.
@MainActor
@Suite("RecordingSessionKernel — #4601 microphone start budget", .tags(.productOutcome))
struct KernelMicrophoneStartBudgetTests {

  private func makeWrapper(modelLoaded: Bool = false) async -> (
    FakeAudioCapture, KernelRecordingSession
  ) {
    let (capture, wrapper, _, _) = await makeControlled(modelLoaded: modelLoaded)
    return (capture, wrapper)
  }

  private func makeControlled(
    modelLoaded: Bool = false, behavior: FakeEngineBehavior = .batchSuccess(text: "hello")
  ) async -> (FakeAudioCapture, KernelRecordingSession, FakeEngine, FakeClock) {
    let clock = FakeClock()
    let engine = FakeEngine(behavior: behavior, clock: clock)
    if modelLoaded { try? await engine.warmUp(modelReceipt: nil) }
    let capture = FakeAudioCapture()
    let wrapper = KernelRecordingSession(
      engine: engine, capture: capture, vad: FakeVADSignalSource(), clock: clock,
      paste: FakePasteTarget())
    return (capture, wrapper, engine, clock)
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

  /// #4601 §5: a press given up before its session existed keeps its press-time deadline, so the
  /// capture manager's abandonment check (which reads the press from the deadline) still refuses it.
  @Test("a start already given up exits early without calling the microphone")
  func abandonedStartKeepsItsDeadline() async {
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

  @Test("pre-warm spends the press's deadline")
  func preWarmUsesThePressDeadline() async throws {
    let (capture, wrapper) = await makeWrapper()
    let deadline = ContinuousClock.now + .seconds(2)

    try await wrapper.testKernel.preWarm(microphoneStartDeadline: deadline)

    #expect(capture.preWarmDeadlines == [deadline])
  }

  #if DEBUG
    @Test("a shifted budget abandoned before microphone entry exits with zero microphone calls")
    func shiftedBudgetAbandonedBeforeMicEntryMakesZeroMicCalls() async throws {
      var now = ContinuousClock.now
      func shifted(_ loaded: Bool) async -> (FakeAudioCapture, KernelRecordingSession, FakeEngine, MicrophoneStartBudget.PressBudget, ContinuousClock.Instant) {
        let (c, w, e, _) = await makeControlled(modelLoaded: loaded)
        w.testKernel.budgetClockNow = { now }
        let b = MicrophoneStartBudget.PressBudget(pressOrigin: now)
        b.excludePreflight(.seconds(2), isAbandoned: false)
        return (c, w, e, b, b.deadline)
      }
      let (c1, w1, e1, b1, exp1) = await shifted(true)
      e1.blockWarmUpFromCache = true
      let t1 = Task { try await w1.testKernel.preWarm(microphoneStartBudget: b1) }
      await e1.waitForWarmUpFromCacheCount(1)
      now = now.advanced(by: .seconds(1))
      c1.startAbandoned = true
      e1.releaseWarmUpFromCacheBlocker()
      await #expect(throws: CancellationError.self) { try await t1.value }
      #expect(b1.deadline == exp1 && c1.preWarmDeadlines.isEmpty)
      let (c2, w2, _, b2, exp2) = await shifted(false)
      c2.startAbandoned = true
      w2.testKernel.start(config: .testDefault(), microphoneStartBudget: b2)
      await w2.drainReadyWork()
      #expect(b2.deadline == exp2 && c2.startEnginePhaseDeadlines.isEmpty && w2.testKernel.recordingOutcome == .cancelled)
      let (c3, w3, _, b3, exp3) = await shifted(true)
      c3.stabilizationResults = [false, true]
      c3.duringStartEnginePhase = { [weak c3] in c3?.startAbandoned = true }
      defer { c3.duringStartEnginePhase = nil }
      w3.testKernel.start(config: .testDefault(), microphoneStartBudget: b3)
      await w3.drainReadyWork()
      #expect(c3.rebuildEngineCallCount == 0 && w3.testKernel.captureStabilizationTelemetry.rebuiltForFormat == false)
      #expect(c3.startEnginePhaseDeadlines == [exp3] && w3.testKernel.recordingOutcome == .cancelled)
    }

    @Test("stop or cancel during cold model warm-up leaves budget unchanged and skips the mic", arguments: [false, true])
    func stopOrCancelDuringColdWarmUpLeavesBudgetUnchanged(cancel: Bool) async {
      let (capture, wrapper, engine, clock) = await makeControlled(behavior: .slowLoad(ticksToReady: 3))
      var now = ContinuousClock.now
      wrapper.testKernel.budgetClockNow = { now }
      let budget = MicrophoneStartBudget.PressBudget(pressOrigin: now)
      wrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: budget)
      await wrapper.drainReadyWork()
      #expect(engine.warmUpCallCount == 1)
      now = now.advanced(by: .seconds(2))
      if cancel {
        wrapper.testKernel.cancel(origin: .systemOrFault)
      } else {
        wrapper.testKernel.requestStop()
      }
      clock.advance(by: 3)
      await wrapper.drainReadyWork()
      #expect(budget.deadline == budget.originDeadline && capture.startEnginePhaseDeadlines.isEmpty)
      #expect(wrapper.testKernel.recordingOutcome == (cancel ? .cancelled : .discarded(.releasedBeforeRecording)))
    }
  #endif

  @Test("cancellation and supersession during cache warm bail cleanly before healthy next start")
  func cancelAndSupersessionDuringCacheWarmThenHealthyStart() async throws {
    let (capture, wrapper, engine, _) = await makeControlled(modelLoaded: true)
    engine.blockWarmUpFromCache = true
    let bCancel = MicrophoneStartBudget.PressBudget(pressOrigin: .now)
    let tCancel = Task { try await wrapper.testKernel.preWarm(microphoneStartBudget: bCancel) }
    await engine.waitForWarmUpFromCacheCount(1)
    tCancel.cancel()
    engine.releaseWarmUpFromCacheBlocker()
    await #expect(throws: CancellationError.self) { try await tCancel.value }
    #expect(bCancel.deadline == bCancel.originDeadline && capture.preWarmDeadlines.isEmpty)
    engine.blockWarmUpFromCache = true
    let (bSup, bHealthy) = (MicrophoneStartBudget.PressBudget(pressOrigin: .now), MicrophoneStartBudget.PressBudget(pressOrigin: .now))
    let tSup = Task { try await wrapper.testKernel.preWarm(microphoneStartBudget: bSup) }
    await engine.waitForWarmUpFromCacheCount(2)
    wrapper.testKernel.start(config: .testDefault(), microphoneStartBudget: bHealthy)
    engine.releaseWarmUpFromCacheBlocker()
    try await tSup.value
    await wrapper.drainReadyWork()
    #expect(bSup.deadline == bSup.originDeadline && capture.preWarmDeadlines.isEmpty && capture.startEnginePhaseDeadlines == [bHealthy.deadline])
  }

  #if DEBUG
    @MainActor
    final class LifecycleStubSource: AudioInputSource {
      var onSamples: (@Sendable ([Float], Float) -> Void)?
      var onBufferCaptured: (@Sendable (AVAudioPCMBuffer) -> Void)?
      var onInterrupted: ((EngineInterruptionCause) -> Void)?
      var onLifecycleSignal: (@Sendable (String) -> Void)?
      var onInputResolutionAttemptFinalized: ((FinalizedInputResolutionAttempt) -> Void)?
      var onCaptureStalled: ((CaptureStallContext) -> Void)?
      var debugZeroFillController: DebugZeroFillController?
      var wakeDiagnostic: (firstNonZeroRoutedIndex: Int?, routedCountAtActivation: Int?) { (nil, nil) }
      var drainedPreRollSampleCount: Int { 0 }
      var captureGeneration: UInt64 { 1 }
      var captureSourceType: String { "hal_device_input" }
      var isCapturing: Bool { false }
      var isRunning: Bool { true }
      var hasCommittedUnit: Bool { true }
      var prepareHook: (() async throws -> Void)?
      var stabHook: (() async -> Bool)?
      var startCaptureHook: (() async -> Void)?
      private(set) var prepareCount = 0

      func isRunningOnLane(deadline: ContinuousClock.Instant?, attempt: AudioUnitLane.Attempt?) async -> Bool { true }
      func abandonPendingStart() {}
      func abortPrepare() {}
      func deactivateCapture() {}
      func stop() async -> [Float] { [] }
      func rebuild() {}
      func prepare() async throws -> BoundInputDevice {
        prepareCount += 1
        if let hook = prepareHook { try await hook() }
        return BoundInputDevice(deviceID: 1, deviceUID: "builtin", transportLabel: "built_in", resolutionSource: "system_default", inputChannel: 0)
      }
      func waitForFormatStabilization(maxWait: TimeInterval, pollInterval: TimeInterval) async -> Bool {
        if let hook = stabHook { return await hook() }
        return true
      }
      func startCapture() async throws -> AsyncStream<AVAudioPCMBuffer> {
        if let hook = startCaptureHook { await hook() }
        return AsyncStream { $0.finish() }
      }
    }

    @Test("sleep or ServiceRestarted during Toggle prepare, failed prepare, format stabilization, or activation cancels silently without reopen or warning")
    func lifecycleInvalidationCancelsSilentlyAcrossStartStabilizationAndActivation() async throws {
      enum Phase { case prepare, prepareFailure, stabilization, activation }
      for phase in [Phase.prepare, .prepareFailure, .stabilization, .activation] {
        let clock = FakeClock()
        let engine = FakeEngine(behavior: .batchSuccess(text: "ok"), clock: clock)
        try? await engine.warmUp(modelReceipt: nil)
        let manager = AudioCaptureManager()
        let source = LifecycleStubSource()
        switch phase {
        case .prepare:
          source.prepareHook = { manager.tearDownWarmEngineForSystemSleep() }
        case .prepareFailure:
          source.prepareHook = {
            manager.handleAudioServiceRestarted()
            throw AudioError.microphoneNotResponding(source: "stale_open")
          }
        case .stabilization:
          source.stabHook = {
            manager.handleAudioServiceRestarted()
            return false
          }
        case .activation:
          source.startCaptureHook = { manager.tearDownWarmEngineForSystemSleep() }
        }
        manager.installSourceFactoryForTesting { _ in source }
        let terminalReached = AudioUnitLaneTests.Signal()
        let kernel = RecordingSessionKernel(
          adapter: engine, audioCapture: manager, vad: FakeVADSignalSource(),
          currentTick: { 0 }, sleepTicks: { _ in },
          processText: { raw, _ in raw }, store: { _, _, _ in },
          deliver: { _, _ in .clipboardOnly },
          engineMutationScope: .alwaysAllowedForTesting,
          sessionTerminalTelemetry: { _ in terminalReached.fire() })
        kernel.start(config: .testDefault(), microphoneStartBudget: .init(pressOrigin: .now))
        #expect(await terminalReached.wait(), "phase \(phase) must conclude instead of stranding")
        #expect(kernel.recordingOutcome == .cancelled)
        #expect(source.prepareCount == 1)
        #expect(kernel.captureStabilizationTelemetry.rebuiltForFormat != true)
      }
      // PTT preWarm stale native error also normalizes to CancellationError.
      let (pttManager, pttSource) = (AudioCaptureManager(), LifecycleStubSource())
      pttSource.prepareHook = {
        pttManager.handleAudioServiceRestarted()
        throw AudioError.microphoneNotResponding(source: "stale_prewarm")
      }
      pttManager.installSourceFactoryForTesting { _ in pttSource }
      await #expect(throws: CancellationError.self) {
        try await pttManager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      let (wClock, wManager, wSource) = (FakeClock(), AudioCaptureManager(), LifecycleStubSource())
      wManager.installSourceFactoryForTesting { _ in wSource }
      let wEngine = FakeEngine(behavior: .slowLoad(ticksToReady: 2), clock: wClock)
      wEngine.blockWarmUpFromCache = true
      let wDone = AudioUnitLaneTests.Signal()
      let wKernel = RecordingSessionKernel(
        adapter: wEngine, audioCapture: wManager, vad: FakeVADSignalSource(),
        currentTick: { 0 }, sleepTicks: { _ in }, processText: { raw, _ in raw },
        store: { _, _, _ in }, deliver: { _, _ in .clipboardOnly },
        engineMutationScope: .alwaysAllowedForTesting, sessionTerminalTelemetry: { _ in wDone.fire() })
      func awaitBounded(_ work: @escaping @MainActor () async -> Void) async -> Bool {
        let ready = AudioUnitLaneTests.Signal()
        let task = Task { @MainActor in
          await work()
          ready.fire()
        }
        let ok = await ready.wait()
        if !ok { task.cancel() }
        return ok
      }
      let cacheTask = Task { try await wKernel.preWarm(microphoneStartBudget: .init(pressOrigin: .now)) }
      try #require(await awaitBounded { await wEngine.waitForWarmUpFromCacheCount(1) })
      wManager.tearDownWarmEngineForSystemSleep()
      wEngine.releaseWarmUpFromCacheBlocker()
      await #expect(throws: CancellationError.self) { try await cacheTask.value }
      wKernel.start(config: .testDefault(), microphoneStartBudget: .init(pressOrigin: .now))
      try #require(await awaitBounded { await wClock.waitForRegistrations(1) })
      #expect(wEngine.warmUpCallCount == 1)
      wManager.tearDownWarmEngineForSystemSleep()
      wClock.advance(by: 2)
      #expect(await wDone.wait() && wKernel.recordingOutcome == .cancelled && wSource.prepareCount == 0)
      // Failed or wedged warmUp after sleep/wake also cancels silently instead of failing model load.
      for triggerWedge in [false, true] {
        let (fClock, fDone) = (FakeClock(), AudioUnitLaneTests.Signal())
        let fEngine = FakeEngine(behavior: .wedgeOnLoad, clock: fClock)
        let fKernel = RecordingSessionKernel(
          adapter: fEngine, audioCapture: wManager, vad: FakeVADSignalSource(),
          currentTick: { fClock.now }, sleepTicks: { await fClock.sleep(ticks: $0) },
          processText: { raw, _ in raw }, store: { _, _, _ in }, deliver: { _, _ in .clipboardOnly },
          engineMutationScope: .alwaysAllowedForTesting, sessionTerminalTelemetry: { _ in fDone.fire() })
        fKernel.start(config: .testDefault(), microphoneStartBudget: .init(pressOrigin: .now))
        try #require(await awaitBounded { await fClock.waitForRegistrations(1) })
        wManager.tearDownWarmEngineForSystemSleep()
        if triggerWedge { fClock.advance(by: 2) } else { await fEngine.recoverFromWedge() }
        #expect(await fDone.wait() && fKernel.recordingOutcome == .cancelled && wSource.prepareCount == 0)
      }
      // Sleep/wake arriving after `start(...)` acceptance but BEFORE `runForwardPath` runs also cancels silently.
      let qDone = AudioUnitLaneTests.Signal()
      let qEngine = FakeEngine(behavior: .batchSuccess(text: "ok"), clock: wClock)
      try? await qEngine.warmUp(modelReceipt: nil)
      let qKernel = RecordingSessionKernel(
        adapter: qEngine, audioCapture: wManager, vad: FakeVADSignalSource(),
        currentTick: { 0 }, sleepTicks: { _ in }, processText: { raw, _ in raw },
        store: { _, _, _ in }, deliver: { _, _ in .clipboardOnly },
        engineMutationScope: .alwaysAllowedForTesting, sessionTerminalTelemetry: { _ in qDone.fire() })
      qKernel.start(config: .testDefault(), microphoneStartBudget: .init(pressOrigin: .now))
      wManager.reconcileAfterSystemWake()
      #expect(await qDone.wait() && qKernel.recordingOutcome == .cancelled && wSource.prepareCount == 0)
    }
  #endif
}
