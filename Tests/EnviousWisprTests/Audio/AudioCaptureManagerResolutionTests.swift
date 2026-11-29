@preconcurrency import AVFoundation
import CoreAudio
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprAudio

#if DEBUG

  /// #4601 §3.5, §5 & #4934: AudioCaptureManager zero-HAL route resolution, warm probes on the
  /// lane, lifecycle-generation fencing across awaits, and sleep/wake/ServiceRestarted handling.
  @MainActor
  @Suite("AudioCaptureManager source resolution on the lane — #4601", .tags(.productOutcome))
  struct AudioCaptureManagerResolutionTests {

    typealias Signal = AudioUnitLaneTests.Signal
    typealias Gate = AudioUnitLaneTests.Gate

    nonisolated private static let boundUID = "usb-interface-uid"
    nonisolated private static let boundDeviceID: AudioDeviceID = 77

    /// Fires once the manager has minted its second resolution request.
    private static func secondRequestMinted(_ manager: AudioCaptureManager) -> Signal {
      let minted = Signal()
      var count = 0
      manager.onResolveRequestMintedForTesting = { _ in
        count += 1
        if count == 2 { minted.fire() }
      }
      return minted
    }

    /// A warm HAL source on Auto, bound to the system default on channel 0. No `AudioUnit`
    /// exists; liveness is forced.
    private static func warmSource(
      lane: AudioUnitLane,
      defaultInputProvider: @escaping @Sendable () -> AudioDeviceID? = { boundDeviceID }
    ) -> HALDeviceInputSource {
      let source = HALDeviceInputSource()
      source.lane = lane
      source.targetDeviceUID = nil
      source.inputDeviceResolver = InputDeviceResolver(
        defaultInputDeviceID: defaultInputProvider,
        inputDeviceSnapshot: { .success(candidates: [], complete: true) },
        transportForDevice: { _ in nil })
      source.setBoundInputDeviceForTesting(
        BoundInputDevice(
          deviceID: boundDeviceID, deviceUID: boundUID, transportLabel: "usb",
          resolutionSource: "system_default", inputChannel: 0),
        nativeChannelCount: 1)
      source.isRunningOverrideForTesting = true
      return source
    }

    private static func makeManager(lane: AudioUnitLane) -> AudioCaptureManager {
      let manager = AudioCaptureManager()
      manager.lane = lane
      manager.preferredInputDeviceIDOverride = ""
      manager.inputChannelByDeviceUID = [:]
      manager.deviceSnapshotProvider = {
        DeviceSnapshotState(snapshot: nil, freshness: .missing)
      }
      return manager
    }

    // MARK: - Healthy paths & zero-HAL cold route resolution (#4934)

    @Test("cold resolveSource submits zero AudioUnitLane reads even while the lane is wedged")
    func coldResolveSubmitsZeroLaneReads() async throws {
      let timers = AudioUnitLaneTests.ManualTimers()
      let laneJobs = AudioUnitLaneTests.Log()
      let lane = AudioUnitLane(
        label: "test.manager.resolve.zero-reads",
        schedule: { delay, fire in timers.schedule(delay, fire) },
        now: { AudioUnitLaneTests.base },
        hooks: .init(completed: { _, name, _ in laneJobs.add(name) }))
      // Wedge `queue` with a stuck read so any hidden lane read during cold resolve would fail.
      let gate = Gate()
      defer { gate.open() }
      let entered = Signal()
      let stuck = Task {
        await lane.run("probe") { () -> Int in
          entered.fire()
          gate.block()
          return 0
        }
      }
      #expect(await entered.wait())
      #expect(await timers.scheduled(AudioUnitLane.readLimit))
      timers.fire(AudioUnitLane.readLimit)
      #expect(lane.isWedged)

      let manager = Self.makeManager(lane: lane)
      let deadline = ContinuousClock.now + .seconds(5)
      let resolved = try await manager.resolveSourceForTesting(deadline: deadline)

      let hal = try #require(resolved as? HALDeviceInputSource)
      #expect(hal.lane === lane)
      #expect(hal.startDeadline == deadline)
      #expect(manager.hasActiveSourceForTesting)
      #expect(laneJobs.all.isEmpty, "cold resolveSource must submit 0 lane reads")
      gate.open()
      _ = await stuck.value
      await lane.drainForTesting()
    }

    @Test("a healthy warm microphone is reused after its lane checks answer")
    func healthyWarmReuse() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.warm")
      let manager = Self.makeManager(lane: lane)
      let warm = Self.warmSource(lane: lane)
      manager.installCapturedSourceForTesting(warm, sessionID: 1)

      #expect(try await manager.resolveSourceForTesting() === warm)
    }

    @Test("a warm microphone for a different device is replaced, not reused")
    func incompatibleWarmIsReplaced() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.incompatible")
      let manager = Self.makeManager(lane: lane)
      let warm = Self.warmSource(lane: lane)
      manager.installCapturedSourceForTesting(warm, sessionID: 1)
      manager.preferredInputDeviceIDOverride = "some-other-microphone"

      let resolved = try await manager.resolveSourceForTesting()

      #expect(resolved !== warm)
      #expect((resolved as? HALDeviceInputSource)?.targetDeviceUID == "some-other-microphone")
    }

    // MARK: - Policy & attribution during in-flight starts

    @Test("turning Keep engine warm off during a start leaves the microphone it is opening")
    func warmPolicyWaitsForAStartInFlight() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.policy")
      let manager = Self.makeManager(lane: lane)
      let gated = GatedSource(step: "opening")
      manager.installSourceFactoryForTesting { _ in gated }

      let start = Task { () -> Bool in
        do {
          try await manager.startEnginePhase(startDeadline: .now + .seconds(5))
          return true
        } catch {
          return false
        }
      }
      #expect(await gated.entered.wait())
      manager.warmEnginePolicy = .off
      #expect(manager.hasActiveSourceForTesting, "the opening start keeps its microphone")
      gated.release.fire()
      #expect(await start.value)
    }

    @Test("a start that fails in resolution reports no microphone choice, not the previous one")
    func failedResolutionClearsAttribution() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.attribution")
      let manager = Self.makeManager(lane: lane)
      manager.setCurrentInputResolutionSourceForTesting("system_default")

      let ok: Bool
      do {
        try await manager.startEnginePhase(startDeadline: ContinuousClock.now - .seconds(1))
        ok = true
      } catch {
        ok = false
      }
      #expect(ok == false)
      #expect(manager.currentInputResolutionSource == nil)
    }

    // MARK: - Supersession & abandonment

    @Test("a replaced start cannot tear down the warm microphone the newer start reuses")
    func supersededResolutionCannotRetireWarm() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.superseded-warm")
      let manager = Self.makeManager(lane: lane)
      let probeEntered = Signal()
      let probeGate = Gate()
      defer { probeGate.open() }
      let probeCalls = OSAllocatedUnfairLock(initialState: 0)
      let warm = Self.warmSource(lane: lane) {
        let call = probeCalls.withLock { c -> Int in
          c += 1
          return c
        }
        if call == 1 {
          probeEntered.fire()
          probeGate.block()
          return 999  // would mismatch if older won
        }
        return Self.boundDeviceID
      }
      manager.installCapturedSourceForTesting(warm, sessionID: 1)
      let minted = Self.secondRequestMinted(manager)

      let older = Task { () -> String in
        do {
          _ = try await manager.resolveSourceForTesting()
          return "resolved"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await probeEntered.wait())
      let newer = Task { (try await manager.resolveSourceForTesting()) === warm }
      #expect(await minted.wait(), "the newer request exists before the older read is released")
      probeGate.open()

      #expect(await older.value == "cancelled")
      #expect(try await newer.value, "the older start must not have torn `warm` down")
      #expect(probeGate.didExpire == false)
    }

    @Test("giving up during a warm probe resumes the start at once, before the probe answers")
    func abandonDuringWarmProbeResumesAtOnce() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.abandon-warm")
      let manager = Self.makeManager(lane: lane)
      let probeEntered = Signal()
      let probeGate = Gate()
      defer { probeGate.open() }
      let warm = Self.warmSource(lane: lane) {
        probeEntered.fire()
        probeGate.block()
        return Self.boundDeviceID
      }
      manager.installCapturedSourceForTesting(warm, sessionID: 1)

      let start = Task { () -> String in
        do {
          try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          return "prepared"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await probeEntered.wait())
      manager.abandonPendingStart()

      #expect(await start.value == "cancelled")
      probeGate.open()
      await lane.drainForTesting()
      #expect(probeGate.didExpire == false)
    }

    @Test("giving up during the microphone open resumes the start at once and keeps no unit")
    func abandonDuringOpenResumesAtOnce() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.abandon-open")
      let manager = Self.makeManager(lane: lane)
      let gate = Gate()
      let entered = Signal()
      let natives = HALPrepareLifecycleTests.Natives()
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in
          entered.fire()
          gate.block()
          return HALPrepareLifecycleTests.opened(natives)
        }
        built = source
        return source
      }

      let start = Task { () -> String in
        do {
          try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          return "prepared"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await entered.wait())
      manager.abandonPendingStart()

      #expect(await start.value == "cancelled", "the open is still blocked; the start is not")
      gate.open()
      await lane.drainForTesting()
      #expect(built?.hasCommittedUnit == false, "the late unit is retired, never kept")
      #expect(natives.disposals == 1)
      #expect(gate.didExpire == false)
    }

    @Test("a start given up before it reached the manager opens nothing; a later press does")
    func abandonedBeforeArrivalOpensNothing() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.abandon-early")
      let manager = Self.makeManager(lane: lane)
      var built = 0
      let later = GatedSource(step: "later")
      manager.installSourceFactoryForTesting { _ in
        built += 1
        return later
      }
      let olderDeadline = MicrophoneStartBudget.deadline(from: .now)
      manager.abandonPendingStart()

      var olderCancelled = false
      do {
        try await manager.preWarm(startDeadline: olderDeadline)
      } catch is CancellationError {
        olderCancelled = true
      }
      #expect(olderCancelled, "the given-up press is abandonment, not an error")
      #expect(built == 0, "nothing was built or opened for it")

      let newer = Task { () -> Bool in
        (try? await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now)))
          != nil
      }
      #expect(await later.entered.wait(), "the later press reached its microphone prepare")
      later.release.fire()
      #expect(await newer.value, "a press after the release still starts")
      #expect(built == 1)
    }

    @Test("a start whose budget is already spent opens nothing and gets no fresh budget")
    func spentBudgetOpensNothing() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.spent")
      let manager = Self.makeManager(lane: lane)
      var built = 0
      manager.installSourceFactoryForTesting { _ in
        built += 1
        return GatedSource(step: "never")
      }

      var failure: String?
      do {
        try await manager.preWarm(startDeadline: ContinuousClock.now - .seconds(1))
      } catch AudioError.microphoneNotResponding(let source) {
        failure = source
      }

      #expect(failure == "AudioCaptureManager.route.timed_out")
      #expect(built == 0, "no microphone source may be built or opened")
    }

    // MARK: - Lifecycle-generation fencing & ownership (#4934)

    @Test("successful preWarm followed by cold route replacement and capture succeeds cleanly")
    func preWarmThenColdRouteReplacementSucceeds() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.prewarm-replace")
      let manager = Self.makeManager(lane: lane)
      let first = GatedSource(step: "first")
      first.release.fire()
      let second = GatedSource(step: "second")
      second.release.fire()
      var queue: [GatedSource] = [first, second]
      manager.installSourceFactoryForTesting { _ in queue.removeFirst() }

      try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      // Force route mismatch by marking first not running (cold replacement).
      first.running = false
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      #expect(manager.isCapturing)
      _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
    }

    @Test("format rebuild retry after prepared identity succeeds cleanly")
    func formatRebuildRetrySucceeds() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.rebuild-retry")
      let manager = Self.makeManager(lane: lane)
      let first = GatedSource(step: "first")
      first.release.fire()
      let second = GatedSource(step: "second")
      second.release.fire()
      var queue: [GatedSource] = [first, second]
      manager.installSourceFactoryForTesting { _ in queue.removeFirst() }

      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      manager.rebuildEngine()
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      #expect(manager.isCapturing)
      _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
    }

    @Test(
      "sleep while cold prepare is parked retires the returned unit immediately with no wake needed",
      arguments: [false, true])
    func sleepDuringColdPrepareRetiresOwnedUnit(usesPreWarm: Bool) async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.sleep-prepare")
      let manager = Self.makeManager(lane: lane)
      let entered = Signal()
      let gate = Gate()
      defer { gate.open() }
      let natives = HALPrepareLifecycleTests.Natives()
      var reportedAttempts = 0
      manager.onFinalizedInputResolutionAttempt = { _ in reportedAttempts += 1 }
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in
          entered.fire()
          gate.block()
          return HALPrepareLifecycleTests.opened(natives)
        }
        built = source
        return source
      }

      let task = Task { () -> String in
        do {
          if usesPreWarm {
            try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          } else {
            try await manager.startEnginePhase(
              startDeadline: MicrophoneStartBudget.deadline(from: .now))
          }
          return "ok"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await entered.wait())
      // Display-only sleep: bumps audioLifecycleGeneration without tearing down in-flight start.
      manager.tearDownWarmEngineForSystemSleep()
      gate.open()

      #expect(await task.value == "cancelled")
      await lane.drainForTesting()
      #expect(built?.hasCommittedUnit == false, "returned unit must be retired immediately")
      #expect(natives.disposals == 1)
      #expect(manager.hasActiveSourceForTesting == false)
      #expect(reportedAttempts == 1, "cancelled attempt still reports its telemetry row exactly once")
      #expect(manager.currentInputResolutionSource == nil, "must not publish stale bind attribution")
      #expect(manager.zeroSignalDiscriminatorDevice == nil, "must not publish stale discriminator")
    }

    @Test("a superseding request reusing the same warm unit is never retired by an older preWarm")
    func supersedingWarmReuseNotRetiredByStalePreWarm() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.same-warm-fence")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      let (stabSleepEntered, stabSleepRelease) = (Signal(), Signal())
      defer { stabSleepRelease.fire() }
      let rateCalls = OSAllocatedUnfairLock(initialState: 0)
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        source.nativeCalls.isRunning = { _ in true }
        source.inputDeviceResolver = InputDeviceResolver(
          defaultInputDeviceID: { 7 },
          inputDeviceSnapshot: { .success(candidates: [], complete: true) },
          transportForDevice: { _ in nil })
        source.nativeRateReader = { _ in
          let n = rateCalls.withLock { c -> Int in
            c += 1
            return c
          }
          return n == 1 ? 44_100 : 48_000
        }
        source.stabilizationSleepForTesting = { _ in
          stabSleepEntered.fire()
          _ = await stabSleepRelease.wait()
        }
        built = source
        return source
      }

      let olderPreWarm = Task { () -> String in
        do {
          try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          return "ok"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      try #require(await stabSleepEntered.wait())
      let originalGen = try #require(built?.liveGeneration)

      // A newer start reuses the EXACT same warm unit and begins live capture while olderPreWarm is deterministically held in stabilization sleep.
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      // Bump lifecycle generation while live capture owns the adopted unit, THEN release olderPreWarm's sleep.
      manager.tearDownWarmEngineForSystemSleep()
      stabSleepRelease.fire()
      #expect(built?.liveGeneration == originalGen)
      #expect(await olderPreWarm.value == "cancelled")
      await lane.drainForTesting()
      #expect(natives.disposals == 0, "stale preWarm must never retire a unit adopted by a newer request")
      #expect(built?.liveGeneration == originalGen)

      // Clean up the live unit.
      manager.stopForTermination()
      await lane.drainForTesting()
      #expect(natives.disposals == 1)
    }

    @Test("a stale beginCapturePhase continuation never retires a newer request's active source")
    func staleBeginCaptureNeverRetiresAdoptedWarmUnit() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.begin-capture-fence")
      let manager = Self.makeManager(lane: lane)
      let startEntered = Signal()
      let startRelease = Signal()
      let first = GatedSource(step: "first")
      first.release.fire()
      first.onStartCapture = {
        startEntered.fire()
        _ = await startRelease.wait()
      }
      let second = GatedSource(step: "second")
      second.release.fire()
      var queue: [GatedSource] = [first, second]
      manager.installSourceFactoryForTesting { _ in queue.removeFirst() }

      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      let olderBegin = Task { () -> String in
        do {
          _ = try await manager.beginCapturePhase()
          return "started"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await startEntered.wait())

      // A newer request replaces/adopts preparedCaptureIdentity and starts capturing.
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      // Bump lifecycle generation while live capture is running (sleep does not interrupt live
      // capture): olderBegin sees BOTH `preparedCaptureIdentity != expected` AND a changed
      // `audioLifecycleGeneration`, yet must exit without touching the newer request's capture.
      manager.tearDownWarmEngineForSystemSleep()
      startRelease.fire()

      #expect(await olderBegin.value == "cancelled")
      #expect(manager.isCapturing, "the newer request's live capture must stay active")
      #expect(second.rebuildCallCount == 0, "stale beginCapturePhase must never retire the newer source")
      _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
    }

    @Test("beginCapturePhase returning while a newer request is parked in a warm probe rejects without activating or retiring")
    func beginCaptureRejectsWhileNewerRequestParkedInWarmProbe() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.begin-vs-resolving")
      let manager = Self.makeManager(lane: lane)
      let startEntered = Signal()
      let startRelease = Signal()
      let probeEntered = Signal()
      let probeRelease = Signal()
      let first = GatedSource(step: "first")
      first.release.fire()
      first.onStartCapture = {
        startEntered.fire()
        _ = await startRelease.wait()
      }
      first.onIsRunningOnLane = {
        probeEntered.fire()
        _ = await probeRelease.wait()
        return true
      }
      let second = GatedSource(step: "second")
      second.release.fire()
      var queue: [GatedSource] = [first, second]
      manager.installSourceFactoryForTesting { _ in queue.removeFirst() }

      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      let olderBegin = Task { () -> String in
        do {
          _ = try await manager.beginCapturePhase()
          return "started"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await startEntered.wait())

      // Newer start enters `resolveSource`, advances `resolveRequestID` & `captureSessionCounter`,
      // and parks inside `isRunningOnLane` BEFORE overwriting `preparedCaptureIdentity`!
      let newerStart = Task {
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await probeEntered.wait())

      // Older `beginCapturePhase` resumes now while `preparedCaptureIdentity` is still `expected`,
      // but live counters moved past it: must reject with CancellationError without activating or
      // retiring `first`!
      startRelease.fire()
      #expect(await olderBegin.value == "cancelled")
      #expect(manager.isCapturing == false, "superseded beginCapturePhase must not activate capture")
      #expect(first.rebuildCallCount == 0, "superseded beginCapturePhase must not retire resolving source")

      // Release newer request's warm probe: newer start finishes and captures cleanly.
      probeRelease.fire()
      try await newerStart.value
      _ = try await manager.beginCapturePhase()
      #expect(manager.isCapturing)
      _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
    }

    @Test("beginCapturePhase retires an invalidated unit when a newer probing request abandons before adoption")
    func beginCaptureRetiresInvalidatedUnitWhenNewerAbandonsBeforeAdoption() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.begin-cleanup-after-abandon")
      let manager = Self.makeManager(lane: lane)
      let startEntered = Signal()
      let startRelease = Signal()
      let probeEntered = Signal()
      let probeRelease = Signal()
      let first = GatedSource(step: "first")
      first.release.fire()
      first.onStartCapture = {
        startEntered.fire()
        _ = await startRelease.wait()
      }
      first.onIsRunningOnLane = {
        probeEntered.fire()
        _ = await probeRelease.wait()
        return true
      }
      manager.installSourceFactoryForTesting { _ in first }

      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      let olderBegin = Task { () -> String in
        do {
          _ = try await manager.beginCapturePhase()
          return "started"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await startEntered.wait())

      // Newer start enters `resolveSource`, advances `resolveRequestID` & `captureSessionCounter`,
      // and parks inside `isRunningOnLane` BEFORE adopting or replacing `preparedCaptureIdentity`.
      let newerStart = Task { () -> String in
        do {
          try await manager.startEnginePhase(
            startDeadline: MicrophoneStartBudget.deadline(from: .now))
          return "ok"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await probeEntered.wait())

      // Sleep invalidates lifecycle while `startsInFlight == 1` (teardown deferred), then the newer
      // request is abandoned BEFORE adopting `first` (so `preparedCaptureIdentity` is still `first`'s).
      manager.tearDownWarmEngineForSystemSleep()
      manager.abandonPendingStart()
      probeRelease.fire()
      #expect(await newerStart.value == "cancelled")

      // Older `beginCapturePhase` returns now: nobody adopted `first`, and lifecycle invalidated it,
      // so the separate cleanup predicate MUST retire `first` and clear `activeSource`!
      startRelease.fire()
      #expect(await olderBegin.value == "cancelled")
      #expect(manager.isCapturing == false)
      #expect(first.rebuildCallCount == 1, "invalidated unadopted unit must be retired on return")
      #expect(manager.hasActiveSourceForTesting == false)
    }

    @Test("a retired and detached HALDeviceInputSource deallocates cleanly with no callback retain cycle")
    func detachedSourceDeallocatesAfterTeardown() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.dealloc")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      weak var weakSource: HALDeviceInputSource?

      do {
        manager.installSourceFactoryForTesting { _ in
          let source = HALDeviceInputSource()
          source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
          weakSource = source
          return source
        }
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
        #expect(weakSource != nil)
        // Clear factory, then detach & retire through the manager.
        manager.installSourceFactoryForTesting(nil)
        manager.stopForTermination()
        await lane.drainForTesting()
      }

      #expect(natives.disposals == 1)
      #expect(
        weakSource == nil,
        "onInputResolutionAttemptFinalized and other closures must not retain HALDeviceInputSource")
    }

    @Test("live ServiceRestarted tears down unit before interrupting while preserving activeSource for salvage")
    func liveServiceRestartedTearsDownAndPreservesSalvage() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.service-restarted")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        source.livenessReader = { _ in .alive }
        built = source
        return source
      }

      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      manager.ingestSamples([0.2, 0.3, 0.4], level: 0.3)

      var cause: EngineInterruptionCause?
      var hadUnitDuringCallback: Bool?
      manager.onEngineInterrupted = {
        cause = $0
        hadUnitDuringCallback = built?.hasCommittedUnit
      }

      manager.handleAudioServiceRestarted()

      #expect(cause == .engineLost)
      #expect(hadUnitDuringCallback == false, "teardownUnit runs BEFORE onInterrupted")
      #expect(manager.hasActiveSourceForTesting, "activeSource stays non-nil for salvage & stop metadata")
      let result = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
      #expect(result.samples == [0.2, 0.3, 0.4])
      await lane.drainForTesting()
      #expect(natives.disposals == 1)
    }

    @Test("idle sleep, wake, and ServiceRestarted tear down warm units cleanly across repeated cycles")
    func repeatedLifecycleResetsRetireWarmUnitsCleanly() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.repeated-resets")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        return source
      }

      for step in 0..<3 {
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
        switch step {
        case 0: manager.tearDownWarmEngineForSystemSleep()
        case 1: manager.reconcileAfterSystemWake()
        default: manager.handleAudioServiceRestarted()
        }
        await lane.drainForTesting()
        #expect(manager.hasActiveSourceForTesting == false)
      }
      #expect(natives.disposals == 3)
      #expect(lane.usedUnitSlotCountForTesting == 0)
    }

    // MARK: - Attribution of a replaced start

    /// A source whose `prepare()` waits for the test, then reports `attempt` and returns.
    final class GatedSource: AudioInputSource {
      var onSamples: (@Sendable ([Float], Float) -> Void)?
      var onBufferCaptured: (@Sendable (AVAudioPCMBuffer) -> Void)?
      var onInterrupted: ((EngineInterruptionCause) -> Void)?
      var onLifecycleSignal: (@Sendable (String) -> Void)?
      var onCaptureStalled: ((CaptureStallContext) -> Void)?
      var onInputResolutionAttemptFinalized: ((FinalizedInputResolutionAttempt) -> Void)?
      var captureGeneration: UInt64 = 0
      var drainedPreRollSampleCount: Int = 0
      let captureSourceType = "stub"
      var running = true
      var isCapturing = false
      var isRunning: Bool { running }
      private(set) var rebuildCallCount = 0
      private(set) var abandonCallCount = 0
      func abandonPendingStart() { abandonCallCount += 1 }
      #if DEBUG
        var debugZeroFillController: DebugZeroFillController?
        var wakeDiagnostic: (firstNonZeroRoutedIndex: Int?, routedCountAtActivation: Int?) {
          (nil, nil)
        }
      #endif

      let step: String
      let entered = Signal()
      let release = Signal()
      var onStartCapture: (() async -> Void)?
      var onIsRunningOnLane: (() async -> Bool)?
      init(step: String) { self.step = step }

      func isRunningOnLane(
        deadline: ContinuousClock.Instant?, attempt: AudioUnitLane.Attempt?
      ) async -> Bool {
        if let hook = onIsRunningOnLane {
          onIsRunningOnLane = nil
          return await hook()
        }
        return running
      }

      func prepare() async throws -> BoundInputDevice {
        entered.fire()
        _ = await release.wait()
        onInputResolutionAttemptFinalized?(
          .unavailable(failure: .microphoneNotResponding(source: step)))
        return BoundInputDevice(
          deviceID: 1, deviceUID: "uid-\(step)", transportLabel: "stub",
          resolutionSource: step, inputChannel: 0)
      }
      func startCapture() async throws -> AsyncStream<AVAudioPCMBuffer> {
        if let hook = onStartCapture {
          onStartCapture = nil
          await hook()
        }
        return AsyncStream { $0.finish() }
      }
      func stop() async -> [Float] {
        running = false
        return []
      }
      func deactivateCapture() {}
      func waitForFormatStabilization(maxWait: TimeInterval, pollInterval: TimeInterval) async
        -> Bool
      { true }
      func abortPrepare() {}
      func rebuild() {
        rebuildCallCount += 1
        running = false
      }
    }

    @Test("a start replaced before its open committed gives that open up")
    func replacedPendingOpenIsGivenUp() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.pending-replace")
      let manager = Self.makeManager(lane: lane)
      let older = GatedSource(step: "older")
      older.running = false
      let newer = GatedSource(step: "newer")
      var built: [GatedSource] = [older, newer]
      manager.installSourceFactoryForTesting { _ in built.removeFirst() }

      let olderStart = Task {
        try? await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await older.entered.wait())
      let newerStart = Task {
        try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await newer.entered.wait())
      #expect(older.abandonCallCount == 1, "the replaced start's pending open was given up")
      #expect(older.rebuildCallCount == 0, "nothing was committed, so nothing is torn down")

      newer.release.fire()
      try await newerStart.value
      older.release.fire()
      _ = await olderStart.value
    }

    @Test(
      "a replaced start still reports its own attempt once but cannot overwrite the newer start's",
      .tags(.observabilityContract))
    func supersededAttemptEmitsOnceWithoutAdoption() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.attribution")
      let manager = Self.makeManager(lane: lane)
      let older = GatedSource(step: "older")
      let newer = GatedSource(step: "newer")
      var built: [GatedSource] = [older, newer]
      manager.installSourceFactoryForTesting { _ in built.removeFirst() }
      var reported: [String?] = []
      manager.onFinalizedInputResolutionAttempt = { reported.append($0.prepareFailedStep) }

      let olderStart = Task { () -> String in
        do {
          try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          return "prepared"
        } catch is CancellationError {
          return "cancelled"
        } catch {
          return "other: \(error)"
        }
      }
      #expect(await older.entered.wait())
      let newerStart = Task {
        try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await newer.entered.wait())
      #expect(older.rebuildCallCount == 1, "the newer start released the older microphone")
      #expect(older.abandonCallCount == 1, "and gave up the older start's pending open")

      newer.release.fire()
      try await newerStart.value
      #expect(manager.currentInputResolutionSource == "newer")

      older.release.fire()
      #expect(await olderStart.value == "cancelled")
      #expect(reported == ["newer", "older"], "each attempt is reported exactly once")
      #expect(
        manager.currentInputResolutionSource == "newer",
        "the replaced start must not overwrite the newer start's attribution")
    }

    @Test("route decision and transport telemetry stay frozen to the same snapshot across prepare()")
    func routeDecisionAndTransportTelemetryStayFrozenToOneSnapshot() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.frozen-snapshot")
      var currentState = DeviceSnapshotState(snapshot: nil, freshness: .missing)
      let manager = Self.makeManager(lane: lane)
      manager.deviceSnapshotProvider = { currentState }
      let source = GatedSource(step: "frozen")
      manager.installSourceFactoryForTesting { _ in source }
      let btSnapshot = AudioDeviceSnapshot(
        listReadSucceeded: true, devices: [], channelsComplete: true, identitiesComplete: true,
        resolvedAutoDeviceID: 1, defaultDeviceID: 1,
        defaultDeviceTransport: kAudioDeviceTransportTypeBluetooth, defaultInputDeviceUID: "bt-uid",
        defaultOutputDeviceID: 2, defaultOutputDeviceTransport: kAudioDeviceTransportTypeBluetooth)
      let startTask = Task {
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await source.entered.wait())
      currentState = DeviceSnapshotState(snapshot: btSnapshot, freshness: .current)
      source.release.fire()
      try await startTask.value
      let route = try #require(manager.currentResolvedRoute)
      #expect(
        route.routeReason == CaptureRouteReason.unknownBTAutoInput.rawValue
          && route.outputTransport == "unknown" && route.effective == "stub")
    }

    @Test("wake withdraws an in-grace open without starting the mic, keeps next press valid, and retires pre-wake live take on stop")
    func wakeWithdrawsInGraceOpenAndRetiresPreWakeLiveTakeOnStop() async throws {
      let inGrace = Signal()
      let lane = AudioUnitLane(
        label: "test.manager.resolve.wake-lifecycle",
        schedule: { delay, _ in if delay <= AudioUnitLane.retireGraceWindow { inGrace.fire() } },
        now: { .now })
      let manager = Self.makeManager(lane: lane)
      manager.warmEnginePolicy = .seconds30
      let (retireEntered, retireGate) = (Signal(), Gate())
      defer { retireGate.open() }
      lane.retire {
        retireEntered.fire()
        retireGate.block()
      }
      #expect(await retireEntered.wait())
      let natives = HALPrepareLifecycleTests.Natives()
      let nativeOpens = OSAllocatedUnfairLock(initialState: 0)
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in
          nativeOpens.withLock { $0 += 1 }
          return HALPrepareLifecycleTests.opened(natives)
        }
        source.nativeCalls.isRunning = { _ in true }
        return source
      }
      let first = Task {
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await inGrace.wait())
      manager.reconcileAfterSystemWake()
      await #expect(throws: CancellationError.self) { try await first.value }
      retireGate.open()
      await lane.drainForTesting()
      #expect(nativeOpens.withLock { $0 } == 0 && !manager.hasActiveSourceForTesting)
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      manager.reconcileAfterSystemWake()
      #expect(manager.isCapturing && natives.disposals == 0)
      _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
      await lane.drainForTesting()
      #expect(!manager.hasActiveSourceForTesting && natives.disposals == 1)
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      #expect(nativeOpens.withLock { $0 } == 2)
      manager.stopForTermination()
      await lane.drainForTesting()
    }

    @Test("abnormally stopped prepared unit surfaces a capture-start failure instead of silent cancellation")
    func abnormalStopBeforeBeginCaptureSurfacesRealFailure() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.abnormal-begin")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        source.livenessReader = { _ in .alive }
        built = source
        return source
      }
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      built?.retireIfMatching(unitGeneration: built?.liveGeneration)
      await lane.drainForTesting()
      var caughtSource: String?
      do {
        _ = try await manager.beginCapturePhase()
      } catch AudioError.formatCreationFailed(let source, _) {
        caughtSource = source
      }
      #expect(caughtSource == "AudioCaptureManager.beginCapturePhase.unit_stopped")
      #expect(!manager.hasActiveSourceForTesting && natives.disposals == 1)
      // Latched abnormal stop before queued teardown runs is rejected in shared HAL startCapture()
      // (both dictation via AudioCaptureManager and direct HALDeviceInputSource callers like meetings).
      for viaManager in [true, false] {
        let latchNatives = HALPrepareLifecycleTests.Natives()
        let latchBox = OSAllocatedUnfairLock<HALAbnormalStopLatch?>(initialState: nil)
        let makeLatchedSource: @MainActor () -> HALDeviceInputSource = {
          let source = HALDeviceInputSource()
          source.lane = lane
          source.startDeadline = ContinuousClock.now + .seconds(5)
          source.openWorkForTesting = { _ in
            let res = HALPrepareLifecycleTests.opened(latchNatives)
            if case .opened(let opened) = res { latchBox.withLock { $0 = opened.resources.abnormalStopLatch } }
            return res
          }
          return source
        }
        var latchedErr: String?
        if viaManager {
          manager.installSourceFactoryForTesting { _ in makeLatchedSource() }
          try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          latchBox.withLock { $0 }?.set()
          do { _ = try await manager.beginCapturePhase() } catch AudioError.formatCreationFailed(let s, _) {
            latchedErr = s
          }
          #expect(!manager.hasActiveSourceForTesting)
        } else {
          let direct = makeLatchedSource()
          _ = try await direct.prepare()
          latchBox.withLock { $0 }?.set()
          do { _ = try await direct.startCapture() } catch AudioError.formatCreationFailed(let s, _) {
            latchedErr = s
          }
          #expect(direct.liveGenerationForTesting == nil)
        }
        await lane.drainForTesting()
        #expect(latchedErr == "HALDeviceInputSource.startCapture.io_stopped_abnormally")
        #expect(latchNatives.disposals == 1)
      }
    }

    @Test("interrupted dictation keeps stop metadata across handleAudioServiceRestarted until stopCapture")
    func interruptedDictationPreservesStopMetadataAcrossServiceRestart() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.restart-metadata")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      var built: HALDeviceInputSource?
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        source.livenessReader = { _ in .alive }
        built = source
        return source
      }
      let interrupted = Signal()
      manager.onEngineInterrupted = { _ in interrupted.fire() }
      try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      _ = try await manager.beginCapturePhase()
      let sid = manager.currentCaptureSessionID
      let gen = try #require(built?.liveGenerationForTesting)
      built?.deliverIOStoppedAbnormallyForTesting(generation: gen)
      #expect(await interrupted.wait() && !manager.isCapturing)
      manager.handleAudioServiceRestarted()
      #expect(!manager.hasActiveSourceForTesting)
      let result = await manager.stopCapture(sessionID: sid)
      await lane.drainForTesting()
      #expect(result.metadata?.nativeChannelCount == 1)
      #expect(result.metadata?.inputChannel == 0)
      #expect(result.metadata?.nativeRateHz == 48_000)
      #expect(natives.disposals == 1)
    }

    @Test("warm reuse falling back to cold open in prepare() adopts replacement unit and retires it on sleep")
    func warmReuseFallbackToColdOpenTracksReplacementUnit() async throws {
      for sleepDuringFallback in [false, true] {
        let lane = AudioUnitLane(label: "test.manager.resolve.warm-fallback.\(sleepDuringFallback)")
        let manager = Self.makeManager(lane: lane)
        manager.warmEnginePolicy = .always
        let natives = HALPrepareLifecycleTests.Natives()
        let openCount = OSAllocatedUnfairLock(initialState: 0)
        var built: HALDeviceInputSource?
        manager.installSourceFactoryForTesting { _ in
          let source = HALDeviceInputSource()
          source.nativeCalls.isRunning = { _ in true }
          source.inputDeviceResolver = InputDeviceResolver(
            defaultInputDeviceID: { 7 },
            inputDeviceSnapshot: { .success(candidates: [], complete: true) },
            transportForDevice: { _ in nil })
          source.openWorkForTesting = { _ in
            openCount.withLock { $0 += 1 }
            return HALPrepareLifecycleTests.opened(natives)
          }
          built = source
          return source
        }
        try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
        _ = try await manager.beginCapturePhase()
        _ = await manager.stopCapture(sessionID: manager.currentCaptureSessionID)
        let builtSource = try #require(built)
        let firstGen = try #require(builtSource.liveGeneration)
        // Kill the warm unit right after resolveSource() chooses warm reuse and before prepare() runs.
        manager.onLifecycleSignal = { signal in
          guard signal == "manager_prepare_entered" else { return }
          MainActor.assumeIsolated {
            builtSource.retireIfMatching(unitGeneration: firstGen)
          }
        }
        if sleepDuringFallback {
          manager.onFinalizedInputResolutionAttempt = { _ in
            manager.tearDownWarmEngineForSystemSleep()
          }
        }
        if sleepDuringFallback {
          await #expect(throws: CancellationError.self) {
            try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          }
          await lane.drainForTesting()
          #expect(!manager.hasActiveSourceForTesting && openCount.withLock { $0 } == 2 && natives.disposals == 2)
        } else {
          try await manager.startEnginePhase(startDeadline: MicrophoneStartBudget.deadline(from: .now))
          let replacementGen = try #require(built?.liveGeneration)
          #expect(replacementGen != firstGen && openCount.withLock { $0 } == 2)
          _ = try await manager.beginCapturePhase()
          #expect(manager.isCapturing)
          manager.stopForTermination()
          await lane.drainForTesting()
          #expect(natives.disposals == 2)
        }
      }
    }

    @Test("sleep during PTT preWarm stabilization retires the idle unit and withdraws the native_rate probe promptly")
    func sleepDuringPreWarmStabilizationRetiresUnitAndWithdrawsProbe() async throws {
      let lane = AudioUnitLane(label: "test.manager.resolve.sleep-stab")
      let manager = Self.makeManager(lane: lane)
      let natives = HALPrepareLifecycleTests.Natives()
      let (probeEntered, probeGate) = (Signal(), Gate())
      defer { probeGate.open() }
      manager.installSourceFactoryForTesting { _ in
        let source = HALDeviceInputSource()
        source.openWorkForTesting = { _ in HALPrepareLifecycleTests.opened(natives) }
        source.nativeRateReader = { _ in
          probeEntered.fire()
          probeGate.block()
          return 48_000
        }
        return source
      }
      let preWarm = Task {
        try await manager.preWarm(startDeadline: MicrophoneStartBudget.deadline(from: .now))
      }
      #expect(await probeEntered.wait())
      manager.tearDownWarmEngineForSystemSleep()
      await #expect(throws: CancellationError.self) { try await preWarm.value }
      #expect(!manager.hasActiveSourceForTesting)
      probeGate.open()
      await lane.drainForTesting()
      #expect(natives.disposals == 1)
    }
  }

#endif
