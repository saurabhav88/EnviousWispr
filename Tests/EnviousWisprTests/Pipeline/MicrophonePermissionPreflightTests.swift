import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

// MARK: - MicrophonePermissionPreflightTests (#2549 / #4973)

@MainActor
@Suite("RecordingSessionKernel — microphone-permission preflight (#2549 / #4973)", .tags(.productOutcome))
struct MicrophonePermissionPreflightTests {

  private func makeSession(
    engine: FakeEngine? = nil,
    capture: FakeAudioCapture? = nil,
    clock: FakeClock? = nil,
    checkMicrophonePermissionDenied: @escaping @MainActor (
      _ deadline: ContinuousClock.Instant
    ) async -> PermissionQueryOutcome<Bool>
  ) -> (wrapper: KernelRecordingSession, capture: FakeAudioCapture) {
    let usedClock = clock ?? FakeClock()
    let usedEngine = engine ?? FakeEngine(behavior: .batchSuccess(text: "hello"), clock: usedClock)
    let usedCapture = capture ?? FakeAudioCapture()
    let vad = FakeVADSignalSource()
    let paste = FakePasteTarget()
    let wrapper = KernelRecordingSession(
      engine: usedEngine, capture: usedCapture, vad: vad, clock: usedClock, paste: paste,
      checkMicrophonePermissionDenied: checkMicrophonePermissionDenied)
    return (wrapper, usedCapture)
  }

  @Test("denied mic ends .failed(.permissionDenied) without ever starting the engine")
  func deniedMicSkipsEngineStart() async {
    let (wrapper, capture) = makeSession(checkMicrophonePermissionDenied: { _ in .value(true) })
    await wrapper.apply(.start)
    await wrapper.drainUntilConcluded()

    let kernel = wrapper.testKernel
    #expect(kernel.recordingOutcome == .failed(.permissionDenied))
    #expect(
      capture.startEnginePhaseCallCount == 0,
      "a denied-mic take must never reach the capture engine at all")
    #expect(capture.releaseUnstartedCaptureCallCount == 1)
  }

  @Test("granted mic is unaffected — defaulted behavior is byte-identical to before #2549")
  func grantedMicUnaffected() async {
    let (wrapper, capture) = makeSession(checkMicrophonePermissionDenied: { _ in .value(false) })
    await wrapper.apply(.start)
    await wrapper.drainReadyWork()
    capture.deliverBuffer(frameCount: 48000, amplitude: 0.25)
    await wrapper.drainReadyWork()
    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()

    #expect(capture.startEnginePhaseCallCount == 1)
    #expect(wrapper.testKernel.recordingOutcome == .completed)
    #expect(capture.releaseUnstartedCaptureCallCount == 0, "a captured take releases by stopping")
  }

  /// #5350: when this fails, a press that ran out of time before the open is reported to Sentry as
  /// a failed microphone open, and gets diagnosed as the wrong fault.
  @Test(
    "an unanswered mic check skips that open and reports the start limit, not a failed open",
    arguments: [false, true])
  func unavailableMicCheckReportsStartLimit(atRebuild: Bool) async {
    let capture = FakeAudioCapture()
    capture.stabilizationResults = [false]
    var checks = 0
    let (wrapper, _) = makeSession(
      capture: capture,
      checkMicrophonePermissionDenied: { _ in
        checks += 1
        return atRebuild && checks == 1 ? .value(false) : .unavailable
      })
    await wrapper.apply(.start)
    await wrapper.drainUntilConcluded()

    #expect(wrapper.testKernel.recordingOutcome == .failed(.micNotResponding))
    #expect(capture.startEnginePhaseCallCount == (atRebuild ? 1 : 0))
    #expect(capture.rebuildEngineCallCount == (atRebuild ? 1 : 0))

    // The real sink, reading the state the kernel left behind.
    var reported: [String?] = []
    let sink = KernelLifecycleTelemetrySink(
      backend: .parakeet, audioCapture: capture, context: KernelSessionContext(),
      captureTelemetry: wrapper.captureTelemetry, telemetryState: wrapper.telemetryState,
      updateRecordingState: { _, _, _ in }, updateTakeID: { _ in },
      captureError: { error, _, _, extra in
        reported += [error.sentrySemanticID, extra?["capture.failure_mode"] as? String]
      })
    sink.emit(.failed(.micNotResponding))
    #expect(reported == ["kernel.microphone_start_limit_reached", "start_limit_reached"])
  }

  @MainActor
  private final class PreflightSignal {
    private var fired = false
    private var waiter: CheckedContinuation<Bool, Never>?

    func fire() {
      fired = true
      waiter?.resume(returning: true)
      waiter = nil
    }

    func wait(timeout: Duration = .seconds(2)) async -> Bool {
      if fired { return true }
      return await withCheckedContinuation { continuation in
        waiter = continuation
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: timeout)
          guard let self, let pending = self.waiter else { return }
          self.waiter = nil
          pending.resume(returning: false)
        }
      }
    }
  }

  @Test("post-await stop or cancel during preflight wins over permissionDenied")
  func stopOrCancelDuringPreflightWinsOverPermissionDenied() async {
    var continuation: CheckedContinuation<PermissionQueryOutcome<Bool>, Never>?
    let entered = PreflightSignal()
    let (wrapper, capture) = makeSession(checkMicrophonePermissionDenied: { _ in
      await withCheckedContinuation {
        continuation = $0
        entered.fire()
      }
    })

    let startTask = Task { @MainActor in
      await wrapper.apply(.start)
      await wrapper.drainReadyWork()
    }
    #expect(await entered.wait(), "permission check did not enter before timeout")
    #expect(continuation != nil)
    await wrapper.apply(.stop)
    continuation?.resume(returning: .value(true))
    await startTask.value
    await wrapper.drainUntilConcluded()

    #expect(wrapper.testKernel.recordingOutcome == .discarded(.releasedBeforeRecording))
    #expect(capture.startEnginePhaseCallCount == 0)
  }

  @Test("cold warm-up shifts permission deadline by exact coldCredit once without double credit, and rebuild reuses it")
  func coldWarmUpCreditedToInitialPermissionDeadlineOnce() async {
    let clock = FakeClock()
    let engine = FakeEngine(behavior: .batchSuccess(text: "hello"), clock: clock)
    let capture = FakeAudioCapture()
    capture.stabilizationResults = [false, true]
    var permissionDeadlines: [ContinuousClock.Instant] = []
    let (wrapper, _) = makeSession(
      engine: engine, capture: capture, clock: clock,
      checkMicrophonePermissionDenied: { deadline in
        permissionDeadlines.append(deadline)
        return .value(false)
      })

    let deadline = ContinuousClock.now + .seconds(3)
    wrapper.microphoneStartDeadlineForTesting = deadline
    await wrapper.apply(.start)
    await wrapper.drainReadyWork()
    capture.deliverBuffer(frameCount: 48000, amplitude: 0.25)
    await wrapper.drainReadyWork()
    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()

    #expect(permissionDeadlines.count == 2)
    #expect(capture.startEnginePhaseDeadlines.count == 2)
    #expect(permissionDeadlines == capture.startEnginePhaseDeadlines)
    #expect(permissionDeadlines.allSatisfy { $0 > deadline })
  }
}
