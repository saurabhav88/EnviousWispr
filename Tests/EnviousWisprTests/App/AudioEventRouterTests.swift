import AppKit
import CoreAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage

/// PR8 of #763 — unit tests for `AudioEventRouter`.
///
/// Verifies callback installation on construction. End-to-end pipeline-state-flip
/// routing under engine-interruption is covered by Live UAT; here we lock the
/// shape and the most catchable regressions.
@MainActor
@Suite("AudioEventRouter")
struct AudioEventRouterTests {

  @Test("init installs engine/XPC callbacks and legacy VAD fallback when unclaimed")
  func installsAudioCallbacks() {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)

    #expect(audio.onEngineInterrupted == nil)
    // `makeParakeetDriver` runs `KernelDictationDriverFactory.make` which
    // claims `onVADAutoStop` via `CaptureVADSignalSource.bind`. To exercise
    // the App router's unclaimed-fallback path explicitly, clear the slot
    // BEFORE constructing the router. (The kernel-claim-survives path has
    // its own test below.)
    audio.onVADAutoStop = nil

    let router = AudioEventRouter(
      audioCapture: audio,
      drivers: DictationDriverRoster(parakeet: parakeet, whisper: whisperDriver),
      resolveActiveCaptureBackend: { nil }
    )

    #expect(audio.onEngineInterrupted != nil)
    #expect(audio.onVADAutoStop != nil)
    withExtendedLifetime(router) {}
  }

  @Test("init does not overwrite an existing VAD auto-stop owner")
  func preservesExistingVADAutoStopOwner() {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    var existingOwnerCallCount = 0
    audio.onVADAutoStop = { existingOwnerCallCount += 1 }

    let router = AudioEventRouter(
      audioCapture: audio,
      drivers: DictationDriverRoster(parakeet: parakeet, whisper: whisperDriver),
      resolveActiveCaptureBackend: { nil }
    )

    audio.onVADAutoStop?()

    #expect(existingOwnerCallCount == 1)
    withExtendedLifetime(router) {}
  }

  @Test("kernel VAD owner survives App router construction")
  func kernelVADOwnerSurvivesAppRouterConstruction() async throws {
    let audio = FakeAudioCapture()
    let asr = StubParakeetASRManager()
    asr.supportsStreaming = false
    asr.transcribeResult = ASRResult(
      text: "kernel vad stop",
      language: "en",
      duration: 1,
      processingTime: 0.01,
      backendType: .parakeet
    )
    let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(audioCapture: audio)
    let inputs = KernelDictationDriverFactory.ParakeetInputs(
      audioCapture: audio,
      asrManager: asr,
      parakeetUpgrade: .legacyForTesting(),
      vadSignalSource: vad,
      historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: DictationRuntimeFixtures.tempStore()),
      keychainManager: KeychainManager(), localPolishers: .llamaForTests,
      captureTelemetry: CaptureTelemetryState(),
      pasteCompletionRegistry: PasteCompletionRegistry(),
      engineMutationScope: .alwaysAllowedForTesting, revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady, isSharedEngineHeldByOtherWorkload: { false })
    let driver = KernelDictationDriverFactory.makeForParakeet(inputs: inputs)

    // Signal-based state-change waiter. Resumes the instant the driver
    // transitions, so the test does not depend on real-time scheduling
    // precision (swift-patterns.md § "Tests must not depend on real-time
    // scheduling precision"). Installed BEFORE any other wiring so no
    // construction step can drop the subscription.
    let waiter = DriverStateWaiter()
    driver.onStateChange = { state in
      MainActor.assumeIsolated { waiter.receive(state) }
    }

    let legacyStore = DictationRuntimeFixtures.tempStore()
    // Share the SAME VAD source with the Whisper driver, mirroring production
    // (`WisprBootstrapper.swift:101-102`). Without this, the helper's own
    // `makeSharedVADSignalSource` builds a second source and re-binds
    // `audio.onVADAutoStop` to it — orphaning the Parakeet kernel's stop path so
    // `fireVADAutoStop()` reaches nobody and the recording survives to the 300s
    // cap (#882: the false-pass + 5-minute hang this test used to exhibit).
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: legacyStore, sharedVAD: vad)
    // Post-PR-4b.4 of #827: the App router takes the same driver the kernel
    // path uses; there is no separate "legacy Parakeet" pipeline to satisfy.
    let router = AudioEventRouter(
      audioCapture: audio,
      drivers: DictationDriverRoster(parakeet: driver, whisper: whisperDriver),
      resolveActiveCaptureBackend: { .parakeet }
    )

    try await driver.handle(
      event: PipelineEvent.toggleRecording(
        DictationSessionConfig.testDefault(
          autoCopyToClipboard: false,
          vadAutoStop: true,
          useStreamingASR: false
        )))

    // #1548 D1: reaching `.recording` requires the first converted buffer
    // (Arming → Live transport gate). Deliver one, then keep delivering after
    // each non-recording transition so the first buffer cannot race the kernel
    // wiring `onBufferCaptured` during `beginCapturePhase`.
    audio.deliverBuffer()
    while true {
      guard let state = await waiter.next(timeout: .seconds(5)) else {
        Issue.record("driver did not reach .recording within 5s")
        return
      }
      if state == PipelineState.recording { break }
      audio.deliverBuffer()
    }

    // The kernel claims `audio.onVADAutoStop` via the shared `CaptureVADSignalSource`.
    // Firing VAD auto-stop must reach the kernel (claim not overwritten by the
    // Whisper driver's construction, nor by `AudioEventRouter`) and trigger a
    // prompt stop.
    audio.fireVADAutoStop()

    // A correctly-wired VAD-stop transitions in milliseconds. The ONLY other way
    // this recording stops is the 300s max-duration cap — so a sub-2s transition
    // PROVES the manual VAD-stop actually reached the kernel. If the claim were
    // stolen/dropped, no prompt transition fires: this times out and fails fast
    // (#882 — previously it hung to the 300s cap and FALSE-PASSED via the cap's
    // separate `maxDuration` signal path).
    guard let next = await waiter.next(timeout: .seconds(2)) else {
      Issue.record(
        "VAD auto-stop produced no state transition within 2s: the kernel onVADAutoStop claim was not honored (the regression #882 guards against)"
      )
      return
    }
    #expect(next != PipelineState.recording)
    withExtendedLifetime(router) {}
  }

  @Test("resolveActiveCaptureBackend closure is invoked on engine interruption")
  func engineInterruptionCallsResolver() {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)

    var resolverCallCount = 0
    let router = AudioEventRouter(
      audioCapture: audio,
      drivers: DictationDriverRoster(parakeet: parakeet, whisper: whisperDriver),
      resolveActiveCaptureBackend: {
        resolverCallCount += 1
        return nil
      }
    )

    audio.onEngineInterrupted?(.engineLost)

    #expect(resolverCallCount == 1)
    withExtendedLifetime(router) {}
  }

  #if DEBUG
    @Test("AudioSystemEventReporter serializes off-main Add/Remove, deduplicates stale epoch callbacks, routes output-only events separately, delivers new epoch, and suppresses after stop")
    func reporterServiceRestartReRegistersOffMainAndSuppressesAfterStop() async throws {
      let listenerQueue = DispatchQueue(label: "test.audio-system-event-reporter.telemetry")
      let restartQueue = DispatchQueue(label: "test.audio-system-event-reporter.restart")
      let recorder = ReporterNativeRecorder()
      var (deviceEventCount, outputEventCount, restartCount) = (0, 0, 0)
      var restartDeliveries: [Bool] = []
      let (bothHandled, deviceSignal, outputSignal) = (
        AudioUnitLaneTests.Signal(), AudioUnitLaneTests.Signal(), AudioUnitLaneTests.Signal()
      )
      let reporter = AudioSystemEventReporter(
        audioCapture: RouterTestAudioCapture(), asrManager: RouterTestASRManager(),
        pipelineStateProvider: { .idle },
        onAudioDeviceEvent: {
          deviceEventCount += 1
          deviceSignal.fire()
        },
        onAudioOutputDeviceEvent: {
          outputEventCount += 1
          outputSignal.fire()
        },
        onAudioServiceRestarted: { restartCount += 1 },
        listenerQueue: listenerQueue, restartListenerQueue: restartQueue,
        nativeListeners: recorder.nativeListeners, observeCaptureDevices: false)
      reporter.onServiceRestartedHandledForTesting = { delivered in
        restartDeliveries.append(delivered)
        if restartDeliveries.count == 2 {
          bothHandled.fire()
        }
      }
      defer { reporter.onServiceRestartedHandledForTesting = nil }
      listenerQueue.sync {}
      restartQueue.sync {}
      let initialAdds = recorder.addedEntries()
      #expect(initialAdds.count == 3 && initialAdds.allSatisfy { $0.onMainThread == false })
      #expect(Set(initialAdds.map(\.selector)) == Set([
        kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyServiceRestarted,
      ]))
      let restartBlock = try #require(initialAdds.first { $0.selector == kAudioHardwarePropertyServiceRestarted }?.block)
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      restartQueue.sync {
        restartBlock(1, &address)
        restartBlock(1, &address)
      }
      #expect(await bothHandled.wait())
      listenerQueue.sync {}
      restartQueue.sync {}
      #expect(restartDeliveries == [true, false] && restartCount == 1 && deviceEventCount == 0 && outputEventCount == 0)
      let removesAfterRestart = recorder.removedEntries()
      let addsAfterRestart = recorder.addedEntries()
      #expect(removesAfterRestart.count == 3 && removesAfterRestart.allSatisfy { $0.onMainThread == false })
      #expect(Set(removesAfterRestart.map(\.blockID)) == Set(initialAdds.map(\.blockID)) && addsAfterRestart.count == 6)
      let secondGeneration = Array(addsAfterRestart.suffix(3))
      let newOutputBlock = try #require(secondGeneration.first { $0.selector == kAudioHardwarePropertyDefaultOutputDevice }?.block)
      var outputAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      listenerQueue.async { newOutputBlock(1, &outputAddr) }
      #expect(await outputSignal.wait() && outputEventCount == 1 && deviceEventCount == 0)
      let newInputBlock = try #require(secondGeneration.first { $0.selector == kAudioHardwarePropertyDefaultInputDevice }?.block)
      var inputAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      listenerQueue.async { newInputBlock(1, &inputAddr) }
      #expect(await deviceSignal.wait() && deviceEventCount == 1 && outputEventCount == 1)
      reporter.stop()
      listenerQueue.sync {}
      restartQueue.sync {}
      let removesAfterStop = recorder.removedEntries()
      #expect(removesAfterStop.count == 6)
      #expect(Set(Array(removesAfterStop.suffix(3)).map(\.blockID)) == Set(secondGeneration.map(\.blockID)))
      let postStopBlock = try #require(secondGeneration.first { $0.selector == kAudioHardwarePropertyServiceRestarted }?.block)
      restartQueue.sync { postStopBlock(1, &address) }
      #expect(restartCount == 1 && deviceEventCount == 1 && outputEventCount == 1)
    }

    @Test("AudioSystemEventReporter retries transient listener Add failure off-main and recovers on wake")
    func reporterRetriesTransientAddFailureAndRecoversOnWake() async throws {
      let listenerQueue = DispatchQueue(label: "test.audio-system-event-reporter.retry")
      let restartQueue = DispatchQueue(label: "test.audio-system-event-reporter.retry.restart")
      let recorder = ReporterNativeRecorder()
      let failDefaultInput = OSAllocatedUnfairLock(initialState: true)
      let pendingRetries = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())
      let (retryScheduled, restartHandled) = (AudioUnitLaneTests.Signal(), AudioUnitLaneTests.Signal())
      var restartCount = 0
      recorder.onAdd = { selector in
        (selector == kAudioHardwarePropertyDefaultInputDevice && failDefaultInput.withLock({ $0 }))
          ? OSStatus(kAudioHardwareUnspecifiedError) : noErr
      }
      let reporter = AudioSystemEventReporter(
        audioCapture: RouterTestAudioCapture(), asrManager: RouterTestASRManager(),
        pipelineStateProvider: { .idle }, onAudioServiceRestarted: { restartCount += 1 },
        listenerQueue: listenerQueue, restartListenerQueue: restartQueue,
        nativeListeners: recorder.nativeListeners, retryDelays: [.milliseconds(250)],
        scheduleRetry: { _, work in
          pendingRetries.withLock { $0.append(work) }
          retryScheduled.fire()
        },
        observeCaptureDevices: false)
      reporter.onServiceRestartedHandledForTesting = { _ in restartHandled.fire() }
      defer {
        reporter.onServiceRestartedHandledForTesting = nil
        reporter.stop()
      }
      let drainRetries: () -> Int = {
        let work = pendingRetries.withLock { items in
          defer { items = [] }
          return items
        }
        work.forEach { $0() }
        return work.count
      }
      #expect(await retryScheduled.wait())
      listenerQueue.sync {}
      restartQueue.sync {}
      #expect(recorder.addedEntries().count == 3 && recorder.removedEntries().isEmpty)
      failDefaultInput.withLock { $0 = false }
      #expect(drainRetries() == 1)
      listenerQueue.sync {}
      #expect(
        recorder.removedEntries().isEmpty && recorder.addedEntries().count == 4
          && recorder.addedEntries().last?.selector == kAudioHardwarePropertyDefaultInputDevice)
      let restartBlock = try #require(
        recorder.addedEntries().last { $0.selector == kAudioHardwarePropertyServiceRestarted }?.block)
      failDefaultInput.withLock { $0 = true }
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      restartQueue.sync { restartBlock(1, &address) }
      #expect(await restartHandled.wait())
      listenerQueue.sync {}
      restartQueue.sync {}
      #expect(restartCount == 1 && recorder.removedEntries().count == 3 && drainRetries() == 1)
      listenerQueue.sync {}
      restartQueue.sync {}
      let restartHandled2 = AudioUnitLaneTests.Signal()
      reporter.onServiceRestartedHandledForTesting = { if $0 { restartHandled2.fire() } }
      let epoch2RestartBlock = try #require(
        recorder.addedEntries().last { $0.selector == kAudioHardwarePropertyServiceRestarted }?.block)
      failDefaultInput.withLock { $0 = false }
      restartQueue.sync { epoch2RestartBlock(1, &address) }
      reporter.reconcileAfterSystemWake()
      #expect(await restartHandled2.wait())
      listenerQueue.sync {}
      restartQueue.sync {}
      #expect(restartCount == 2)
    }

    @Test("AudioSystemEventReporter installs and delivers ServiceRestarted even when a telemetry listener Add hangs")
    func reporterRestartRecoveryUnaffectedByBlockedTelemetryListener() async throws {
      let telemetryQueue = DispatchQueue(label: "test.audio-system-event-reporter.blocked-telemetry")
      let restartQueue = DispatchQueue(label: "test.audio-system-event-reporter.isolated-restart")
      let recorder = ReporterNativeRecorder()
      let (outputBlocked, releaseOutput, restartHandled) = (
        AudioUnitLaneTests.Signal(), DispatchSemaphore(value: 0), AudioUnitLaneTests.Signal()
      )
      defer { releaseOutput.signal() }
      // Only the first output Add hangs: the restart registers the listeners again, and a second
      // parked Add would sit out the whole guard at the end of the test.
      let parked = OSAllocatedUnfairLock(initialState: false)
      recorder.onAdd = { selector in
        if selector == kAudioHardwarePropertyDefaultOutputDevice,
          parked.withLock({ first in defer { first = true }; return !first })
        {
          outputBlocked.fire()
          // deadline-fallback: released by test
          if releaseOutput.wait(timeout: .now() + 5) == .timedOut {
            Issue.record("the blocked output Add was never released")
          }
        }
        return noErr
      }
      var (restartCount, deviceEventCount) = (0, 0)
      let inputDelivered = AudioUnitLaneTests.Signal()
      let reporter = AudioSystemEventReporter(
        audioCapture: RouterTestAudioCapture(), asrManager: RouterTestASRManager(),
        pipelineStateProvider: { .idle },
        onAudioDeviceEvent: {
          deviceEventCount += 1
          inputDelivered.fire()
        },
        onAudioServiceRestarted: { restartCount += 1 },
        listenerQueue: telemetryQueue, restartListenerQueue: restartQueue,
        nativeListeners: recorder.nativeListeners, observeCaptureDevices: false)
      reporter.onServiceRestartedHandledForTesting = { if $0 { restartHandled.fire() } }
      defer {
        reporter.onServiceRestartedHandledForTesting = nil
        reporter.stop()
      }
      #expect(await outputBlocked.wait())
      restartQueue.sync {}
      let inputEntry = try #require(
        recorder.addedEntries().first { $0.selector == kAudioHardwarePropertyDefaultInputDevice })
      #expect(inputEntry.queueID != ObjectIdentifier(telemetryQueue), "callbacks use dedicated queue")
      var inputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      inputEntry.queue.sync { inputEntry.block(1, &inputAddress) }
      #expect(await inputDelivered.wait() && deviceEventCount == 1)
      let restartEntry = try #require(
        recorder.addedEntries().first { $0.selector == kAudioHardwarePropertyServiceRestarted })
      var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
      restartEntry.queue.sync { restartEntry.block(1, &address) }
      #expect(await restartHandled.wait() && restartCount == 1)
      releaseOutput.signal()
      telemetryQueue.sync {}
    }
  #endif

  @Test("AudioSystemEventReporter post-Add stop check removes an in-flight listener immediately and checks status")
  func reporterStopDuringAddRemovesImmediately() async throws {
    let listenerQueue = DispatchQueue(label: "test.audio-system-event-reporter.stop-race")
    let restartQueue = DispatchQueue(label: "test.audio-system-event-reporter.stop-race.restart")
    let recorder = ReporterNativeRecorder()
    let addEntered = BoundedTestSignal()
    let releaseAdd = DispatchSemaphore(value: 0)
    defer { releaseAdd.signal() }
    recorder.onAdd = { selector in
      if selector == kAudioHardwarePropertyDefaultInputDevice {
        return OSStatus(-50)
      }
      if selector == kAudioHardwarePropertyDefaultOutputDevice {
        addEntered.fire()
        _ = releaseAdd.wait(timeout: .now() + 5)  // deadline-fallback: unblocked by test
      }
      return noErr
    }
    var (deviceEventCount, outputEventCount) = (0, 0)
    let reporter = AudioSystemEventReporter(
      audioCapture: RouterTestAudioCapture(), asrManager: RouterTestASRManager(),
      pipelineStateProvider: { .idle },
      onAudioDeviceEvent: { deviceEventCount += 1 },
      onAudioOutputDeviceEvent: { outputEventCount += 1 },
      listenerQueue: listenerQueue, restartListenerQueue: restartQueue,
      nativeListeners: recorder.nativeListeners, observeCaptureDevices: false)
    #expect(await addEntered.wait())
    restartQueue.sync {}
    reporter.stop()
    releaseAdd.signal()
    listenerQueue.sync {}
    restartQueue.sync {}
    let adds = recorder.addedEntries()
    let removes = recorder.removedEntries()
    let outputAdd = try #require(adds.first { $0.selector == kAudioHardwarePropertyDefaultOutputDevice })
    #expect(removes.contains {
      $0.selector == kAudioHardwarePropertyDefaultOutputDevice && $0.blockID == outputAdd.blockID
        && $0.queueID == outputAdd.queueID
    })
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    listenerQueue.sync { outputAdd.block(1, &address) }
    await Task { @MainActor in }.value
    #expect(deviceEventCount == 0 && outputEventCount == 0)
  }

  @Test("SystemPowerAudioObservers registers and removes all four sleep, display-sleep, lock, and wake observers")
  func systemPowerAudioObserversRegisterAndRemoveAllFour() {
    let (workspace, distributed) = (NotificationCenter(), NotificationCenter())
    var (sleepOrLockCount, wakeCount) = (0, 0)
    let observers = SystemPowerAudioObservers(
      workspaceCenter: workspace, distributedCenter: distributed,
      onSleepOrLock: { sleepOrLockCount += 1 }, onWake: { wakeCount += 1 })
    func postAll() {
      workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
      workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
      distributed.post(name: SystemPowerAudioObservers.screenIsLockedNotification, object: nil)
      workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    }
    observers.start()
    postAll()
    #expect(sleepOrLockCount == 3 && wakeCount == 1)
    observers.stop()
    postAll()
    #expect(sleepOrLockCount == 3 && wakeCount == 1)
  }

}

private final class ReporterNativeRecorder: @unchecked Sendable {
  struct Entry: @unchecked Sendable {
    let selector: AudioObjectPropertySelector
    let queue: DispatchQueue
    let queueID: ObjectIdentifier
    let block: AudioSystemEventReporter.ListenerBlock
    let blockID: ObjectIdentifier
    let onMainThread: Bool
  }
  private let lock = OSAllocatedUnfairLock()
  private var added: [Entry] = []
  private var removed: [Entry] = []
  var onAdd: (@Sendable (AudioObjectPropertySelector) -> OSStatus)?
  func addedEntries() -> [Entry] { lock.withLockUnchecked { added } }
  func removedEntries() -> [Entry] { lock.withLockUnchecked { removed } }
  var nativeListeners: AudioSystemEventReporter.NativeListeners {
    AudioSystemEventReporter.NativeListeners(
      add: { [self] selector, queue, block in
        let e = Entry(
          selector: selector, queue: queue, queueID: ObjectIdentifier(queue), block: block,
          blockID: ObjectIdentifier(block as AnyObject), onMainThread: Thread.isMainThread)
        lock.withLockUnchecked { added.append(e) }
        return onAdd?(selector) ?? noErr
      },
      remove: { [self] selector, queue, block in
        let e = Entry(
          selector: selector, queue: queue, queueID: ObjectIdentifier(queue), block: block,
          blockID: ObjectIdentifier(block as AnyObject), onMainThread: Thread.isMainThread)
        lock.withLockUnchecked { removed.append(e) }
        return noErr
      })
  }
}

/// Signal-based waiter for `KernelDictationDriver.onStateChange`. Resumes
/// the instant the next state is delivered. Buffers states arriving before any
/// `next()` call so the test cannot miss a transition that fires before it gets
/// a chance to await. Mirror of the `SignalPipelineLogger`/`PipelineStateWaiter`
/// shape — including a timeout backstop so a regression FAILS FAST instead of
/// parking the continuation forever and hanging the whole test runner
/// (swift-patterns.md `tests-no-unconditional-continuation-await`, #445/#696).
@MainActor
private final class DriverStateWaiter {
  private var pending: [PipelineState] = []
  private var waiter: CheckedContinuation<PipelineState?, Never>?
  private var timeoutTask: Task<Void, Never>?

  func receive(_ state: PipelineState) {
    if let waiter {
      self.waiter = nil
      timeoutTask?.cancel()
      timeoutTask = nil
      waiter.resume(returning: state)
    } else {
      pending.append(state)
    }
  }

  /// Returns the next state, or `nil` if none arrives within `timeout`. A `nil`
  /// return is the fail-fast signal (the caller records an `Issue`): the only
  /// non-prompt stop in this suite is the 300s max-recording cap, so a
  /// correctly-wired transition always arrives in well under `timeout`. The
  /// timeout task is the only `Task.sleep` here and it never feeds a SUT
  /// measurement — it is a pure deadline backstop (allowed exception in
  /// swift-patterns.md `tests-no-real-time-scheduling-precision`).
  func next(timeout: Duration = .seconds(2)) async -> PipelineState? {
    if !pending.isEmpty {
      return pending.removeFirst()
    }
    return await withCheckedContinuation { (cont: CheckedContinuation<PipelineState?, Never>) in
      waiter = cont
      timeoutTask = Task { @MainActor [weak self] in
        // A cancelled timeout — the common case where `receive` resumed first
        // and cancelled us — must EXIT, not fall through and resume whatever
        // waiter is parked NOW; otherwise a stale drain-loop timeout steals the
        // next await's continuation and resolves it with a spurious nil.
        do { try await Task.sleep(for: timeout) } catch { return }
        guard let self, let parked = self.waiter else { return }
        self.waiter = nil
        self.timeoutTask = nil
        parked.resume(returning: nil)
      }
    }
  }
}
