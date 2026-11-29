#if DEBUG
  import CoreAudio
  import Foundation
  import Testing
  import os

  @testable import EnviousWisprAudio

  // #4601 §3.2: one owner per native microphone unit. When these fail, the user
  // sees a crash at microphone release (callback storage freed while a render
  // callback can still run) or a microphone left open after a failed start.
  // Native calls are injected; no hardware is touched.
  @Suite("HAL unit ownership — #4601", .tags(.productOutcome))
  struct HALUnitOwnershipTests {

    /// Records every native call in order, thread-safely.
    final class Recorder: Sendable {
      private let calls = OSAllocatedUnfairLock<[String]>(initialState: [])
      func record(_ call: String) { calls.withLock { $0.append(call) } }
      var log: [String] { calls.withLock { $0 } }
    }

    static func calls(
      _ recorder: Recorder, stop: OSStatus = noErr, dispose: OSStatus = noErr,
      beforeStop: @escaping @Sendable () -> Void = {}
    ) -> HALNativeCalls {
      HALNativeCalls(
        stop: { _ in
          recorder.record("stop")
          beforeStop()
          return stop
        },
        uninitialize: { _ in
          recorder.record("uninitialize")
          return noErr
        },
        dispose: { _ in
          recorder.record("dispose")
          return dispose
        },
        removeListener: { object, _, _, _ in
          recorder.record("removeListener(\(object))")
          return noErr
        },
        storageReleased: { recorder.record("storageReleased") })
    }

    @Test("a started unit retires in order and frees callback storage last")
    func startedUnitRetiresInOrder() {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder), listenerCount: 2)

      let report = resources.retire()

      #expect(
        recorder.log == [
          "stop", "uninitialize", "dispose", "removeListener(1)", "removeListener(2)",
          "storageReleased",
        ])
      #expect(report.storageReleased)
      #expect(report.stop == noErr && report.uninitialize == noErr && report.dispose == noErr)
      #expect(report.skippedDispose == false)
      #expect(resources.holdsCallbackStorage == false)
      #expect(resources.stoppedFlagIsSetForTesting)
    }

    @Test(
      "a failed open undoes only what it reached, and disposes before freeing storage",
      arguments: [
        (HALUnitResources.Stage.created, ["dispose", "storageReleased"]),
        (HALUnitResources.Stage.initialized, ["uninitialize", "dispose", "storageReleased"]),
      ])
    func failedOpenUndoesOnlyItsStage(stage: HALUnitResources.Stage, expected: [String]) {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(stage: stage, native: Self.calls(recorder))

      let report = resources.retire()

      #expect(recorder.log == expected)
      #expect(report.stop == nil)
      #expect(report.storageReleased)
    }

    @Test("callback storage stays alive while a native stop is blocked")
    func storageHeldAcrossBlockedStop() {
      let recorder = Recorder()
      let stopEntered = DispatchSemaphore(value: 0)
      let gate = DispatchSemaphore(value: 0)
      let finished = DispatchSemaphore(value: 0)
      nonisolated(unsafe) let resources = HALUnitResources.makeForTesting(
        stage: .started,
        native: Self.calls(
          recorder,
          beforeStop: {
            stopEntered.signal()
            gate.wait()
          }))

      Thread {
        resources.retire()
        finished.signal()
      }.start()

      // settle: hang guard around the subject-fired stop signal, never a sleep.
      #expect(stopEntered.wait(timeout: .now() + 5) == .success, "stop was never called")
      // The retiring thread is parked inside stop: nothing after it has run.
      #expect(recorder.log.contains("storageReleased") == false)
      #expect(recorder.log.contains("dispose") == false)
      gate.signal()
      // settle: hang guard around the subject-fired completion signal.
      #expect(finished.wait(timeout: .now() + 5) == .success, "retirement never finished")
      #expect(recorder.log.last == "storageReleased")
      #expect(resources.holdsCallbackStorage == false)
    }

    @Test(
      "a failed stop or dispose keeps callback storage instead of freeing it",
      arguments: [(stop: OSStatus(-50), dispose: noErr), (stop: noErr, dispose: OSStatus(-50))])
    func unsafeRetirementKeepsStorage(stop: OSStatus, dispose: OSStatus) {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder, stop: stop, dispose: dispose))

      let report = resources.retire()

      #expect(report.storageReleased == false)
      #expect(resources.holdsCallbackStorage)
      #expect(recorder.log.contains("storageReleased") == false)
      #expect(recorder.log.contains("dispose"), "dispose still runs after a failed stop")
    }

    @Test("retiring twice performs no second native teardown")
    func secondRetireIsInert() {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder), listenerCount: 1)

      let first = resources.retire()
      let callsAfterFirst = recorder.log
      let second = resources.retire()

      #expect(second == first)
      #expect(recorder.log == callsAfterFirst)
    }

    @Test("a failed open keeps its own setup step and status when cleanup also fails")
    func failedOpenKeepsSetupFailure() {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(
        stage: .initialized, native: Self.calls(recorder, dispose: OSStatus(-50)))
      let original = AudioError.formatCreationFailed(
        source: "HALDeviceInputSource.prepare.start", osStatus: 60)

      let thrown = HALDeviceInputSource.failedOpenError(retiring: resources, failure: original)

      guard case .formatCreationFailed(let source, let status) = thrown else {
        Issue.record("expected formatCreationFailed, got \(thrown)")
        return
      }
      #expect(source == "HALDeviceInputSource.prepare.start")
      #expect(status == 60)
      #expect(
        resources.report?.dispose == -50, "the cleanup failure is in the report, not the error")
    }

    @Test(
      "empirical StopIO timeout return codes skip uninitialize and dispose, keep storage, and still remove listeners",
      arguments: [OSStatus(ETIMEDOUT), HALUnitResources.machRcvTimedOut])
    func empiricalStopTimeoutSkipsStackedDispose(timeoutStatus: OSStatus) {
      let recorder = Recorder()
      let progress = AudioUnitLane.ReleaseProgress()
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder, stop: timeoutStatus), listenerCount: 2)

      let report = resources.retire(progress: progress)

      #expect(recorder.log == ["stop", "removeListener(1)", "removeListener(2)"])
      #expect(report.stop == timeoutStatus)
      #expect(report.uninitialize == nil)
      #expect(report.dispose == nil)
      #expect(report.skippedDispose)
      #expect(report.storageReleased == false)
      #expect(resources.holdsCallbackStorage)
      #expect(progress.unitDisposed == false)
      #expect(
        progress.recoveryDetail
          == AudioUnitLane.RecoveryDetail(
            stopStatus: timeoutStatus, uninitializeStatus: nil, disposeStatus: nil,
            skippedDispose: true))
    }

    @Test("hot-unplug stop errors still run uninitialize and dispose")
    func hotUnplugStillDisposes() {
      let recorder = Recorder()
      let progress = AudioUnitLane.ReleaseProgress()
      let badDevice = OSStatus(kAudioHardwareBadDeviceError)
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder, stop: badDevice, dispose: noErr),
        listenerCount: 1)

      let report = resources.retire(progress: progress)

      #expect(recorder.log == ["stop", "uninitialize", "dispose", "removeListener(1)"])
      #expect(report.skippedDispose == false)
      #expect(report.dispose == noErr)
      #expect(report.storageReleased == false, "failed stop keeps storage even when dispose succeeds")
      #expect(progress.unitDisposed, "unit was disposed, so slot is released")
    }

    @Test("probeGate defers retirement until an active probe exits, closes render admission immediately, and blocks new probes")
    func probeGateFencesProbeAgainstDispose() {
      let recorder = Recorder()
      let resources = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(recorder), forwarder: PreRollForwarder())
      let probeEntered = DispatchSemaphore(value: 0)
      let releaseProbe = DispatchSemaphore(value: 0)
      let retired = DispatchSemaphore(value: 0)
      let releasedNormally = OSAllocatedUnfairLock(initialState: false)
      defer { releaseProbe.signal() }

      Thread {
        let running = resources.withNativeUnitForProbe { _ in
          recorder.record("probe_begin")
          probeEntered.signal()
          // deadline-fallback: unblocks if claimRetirement ever regresses to waiting for active probes.
          if releaseProbe.wait(timeout: .now() + 5) == .success {
            releasedNormally.withLock { $0 = true }
          }
          recorder.record("probe_end")
          return true
        }
        #expect(running)
      }.start()

      #expect(probeEntered.wait(timeout: .now() + 5) == .success)
      resources.claimRetirement {
        resources.retire()
        retired.signal()
      }
      #expect(recorder.log == ["probe_begin"], "retirement must stay deferred while probe is active")
      // Render admission must ALREADY be closed when retirement is claimed (before retire() runs).
      resources.renderAndDrainForTesting()
      #expect(
        resources.livenessWasReceivedForTesting == false,
        "claimRetirement must close render admission before native retire() executes")
      // A second probe after claimRetirement must not touch native code.
      let lateProbeRan = OSAllocatedUnfairLock(initialState: false)
      let lateResult = resources.withNativeUnitForProbe { _ in
        lateProbeRan.withLock { $0 = true }
        return true
      }
      #expect(lateResult == false)
      #expect(lateProbeRan.withLock { $0 } == false)

      releaseProbe.signal()
      #expect(retired.wait(timeout: .now() + 5) == .success)
      #expect(releasedNormally.withLock { $0 }, "probe must be released by test, never deadline fallback")
      #expect(recorder.log.prefix(3) == ["probe_begin", "probe_end", "stop"])
    }

    @Test("a stopped retiring unit draining buffered audio never marks liveness past the post-route guard, and liveness is per-unit")
    func stoppedDrainDoesNotMarkLiveness() {
      // Positive control: an unstopped unit draining routed audio marks its own liveness flag.
      let activeForwarder = PreRollForwarder()
      let activeUnit = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(Recorder()), forwarder: activeForwarder)
      defer { _ = activeUnit.retire() }
      #expect(activeUnit.livenessWasReceivedForTesting == false)
      activeUnit.renderAndDrainForTesting()
      #expect(activeUnit.livenessWasReceivedForTesting, "control: active unit marks its own liveness")

      // Stopped mid-drain: enter `drainAndForward`'s loop while unstopped, pop and convert a real
      // chunk, flip `stopped` inside `debugBeforeRoute` (BEFORE `.routed` returns), and prove the
      // post-route `!stopped.isSet()` guard suppresses `liveness.markReceived()`.
      let stoppedForwarder = PreRollForwarder()
      let stoppedUnit = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(Recorder()), forwarder: stoppedForwarder)
      defer { _ = stoppedUnit.retire() }
      let beforeRouteFired = OSAllocatedUnfairLock(initialState: false)
      stoppedUnit.setBeforeRouteForTesting {
        beforeRouteFired.withLock { $0 = true }
        stoppedUnit.markStopping()
      }
      stoppedUnit.renderAndDrainForTesting()
      #expect(beforeRouteFired.withLock { $0 }, "drain must enter the loop and reach the pre-route seam")
      #expect(stoppedUnit.stoppedFlagIsSetForTesting)
      #expect(
        stoppedUnit.livenessWasReceivedForTesting == false,
        "post-route guard must prevent a stopped retiring unit from marking liveness")

      // Fresh replacement unit has its own isolated liveness flag (unaffected by activeUnit).
      let freshUnit = HALUnitResources.makeForTesting(
        stage: .started, native: Self.calls(Recorder()), forwarder: PreRollForwarder())
      defer { _ = freshUnit.retire() }
      #expect(freshUnit.livenessWasReceivedForTesting == false)
    }

    @Test("all per-unit HAL listeners preserve exact (object, address, queue, ObjC block) identity across Add and Remove")
    func perUnitListenersPreserveExactBlockIdentity() {
      struct RegistrationRecord: Equatable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let element: AudioObjectPropertyElement
        let queueID: ObjectIdentifier?
        let blockID: ObjectIdentifier
      }

      let added = OSAllocatedUnfairLock(initialState: [RegistrationRecord]())
      let removed = OSAllocatedUnfairLock(initialState: [RegistrationRecord]())
      /// Guarded by its own lock; test-only single-thread holder for `@convention(block)`.
      final class BlockBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: ())
        private var stored: HALUnitResources.ListenerBlock?
        func set(_ block: @escaping HALUnitResources.ListenerBlock) {
          lock.withLockUnchecked { _ in stored = block }
        }
        func invoke(address: inout AudioObjectPropertyAddress) {
          let block = lock.withLockUnchecked { _ in stored }
          if let block {
            withUnsafePointer(to: &address) { block(1, $0) }
          }
        }
      }
      let abnormalBlock = BlockBox()
      let abnormalSinkFired = OSAllocatedUnfairLock(initialState: false)

      var native = Self.calls(Recorder())
      native.addListener = { object, address, queue, block in
        let blockID = ObjectIdentifier(block as AnyObject)
        let queueID = queue.map(ObjectIdentifier.init)
        added.withLock {
          $0.append(
            RegistrationRecord(
              object: object,
              selector: address.mSelector,
              scope: address.mScope,
              element: address.mElement,
              queueID: queueID,
              blockID: blockID))
        }
        if address.mSelector == kAudioDevicePropertyIOStoppedAbnormally {
          abnormalBlock.set(block)
        }
        return noErr
      }
      native.removeListener = { object, address, queue, block in
        let blockID = ObjectIdentifier(block as AnyObject)
        let queueID = queue.map(ObjectIdentifier.init)
        removed.withLock {
          $0.append(
            RegistrationRecord(
              object: object,
              selector: address.mSelector,
              scope: address.mScope,
              element: address.mElement,
              queueID: queueID,
              blockID: blockID))
        }
        return noErr
      }

      let resources = HALUnitResources.makeForTesting(stage: .started, native: native)
      let sink = HALUnitNative.ListenerSink(
        deviceMayHaveVanished: { _, _ in },
        formatMayHaveChanged: { _, _, _ in },
        ioStoppedAbnormally: { _, _ in abnormalSinkFired.withLock { $0 = true } })

      HALUnitNative.registerIOStoppedAbnormallyListener(deviceID: 77, resources: resources, sink: sink)
      HALUnitNative.registerDeviceIsAliveListener(deviceID: 77, resources: resources, sink: sink)
      HALUnitNative.registerFormatChangeListeners(deviceID: 77, resources: resources, sink: sink)

      let addedRecords = added.withLock { $0 }
      #expect(addedRecords.count == 4, "expected IOStoppedAbnormally + DeviceIsAlive + 2 format listeners")
      #expect(
        addedRecords.first { $0.selector == kAudioDevicePropertyIOStoppedAbnormally }?.queueID == nil,
        "IOStoppedAbnormally registers with queue: nil for synchronous latch delivery")

      // Invoking the registered abnormal-stop block sets the standalone latch and notifies sink.
      var dummyAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyIOStoppedAbnormally,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
      abnormalBlock.invoke(address: &dummyAddr)
      #expect(resources.abnormalStopLatch.isSet())
      #expect(abnormalSinkFired.withLock { $0 })

      _ = resources.retire()
      let removedRecords = removed.withLock { $0 }
      #expect(
        removedRecords == addedRecords,
        "every listener removal must pass the exact (object, address, queue, block pointer) from Add")
    }

    @Test("abnormal stop latch stays independent of HALUnitResources without retaining it")
    func abnormalStopLatchHasNoRetainCycle() {
      weak var weakResources: HALUnitResources?
      var capturedLatch: HALAbnormalStopLatch?
      do {
        let resources = HALUnitResources.makeForTesting(
          stage: .started, native: Self.calls(Recorder()))
        weakResources = resources
        capturedLatch = resources.abnormalStopLatch
        #expect(capturedLatch?.isSet() == false)
        capturedLatch?.set()
        #expect(resources.abnormalStopLatch.isSet())
        _ = resources.retire()
      }
      #expect(weakResources == nil, "retaining the latch must not retain HALUnitResources")
      #expect(capturedLatch?.isSet() == true)
    }
  }
#endif
