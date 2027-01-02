import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline

/// A stale or repeated opportunity can interrupt music after the user stopped dictating.
@MainActor
@Suite(.tags(.productOutcome))
struct BluetoothStartPermissionTests {
  init() { _ = NSApplication.shared }

  private final class Capture: RouterTestAudioCapture, BluetoothPressCapture {
    var offers: [RevocableStartPermission?] = []
    var speakers: [String] = []
    var owners: [ObjectIdentifier?] = []
    let ended = BoundedTestSignal()
    var failStart = false

    func registerSpeakerIntent(takeID: String, permission: RevocableStartPermission?) {
      speakers.append("register \(takeID)")
      owners.append(permission.map(ObjectIdentifier.init))
    }

    func endSpeakerIntent(takeID: String) {
      speakers.append("end \(takeID)")
      ended.fire()
    }

    func preWarm(
      startDeadline: ContinuousClock.Instant, permission: RevocableStartPermission?
    ) async throws {
      speakers.append("prewarm")
      offers.append(permission)
      try await preWarm(startDeadline: startDeadline)
    }

    func startEnginePhase(
      startDeadline: ContinuousClock.Instant, permission: RevocableStartPermission?
    ) async throws {
      speakers.append("start")
      offers.append(permission)
      try await startEnginePhase(startDeadline: startDeadline)
      if failStart { throw FakeCaptureError.engineStartFailed }
    }

    override func waitForFormatStabilization(
      maxWait: TimeInterval, pollInterval: TimeInterval
    ) async -> Bool { startEnginePhaseDeadlines.count > 1 }
  }

  @Test("At most one request wins and withdrawal still wakes both early and late waiters")
  func claimOnce() async {
    let permission = RevocableStartPermission()
    let wins = OSAllocatedUnfairLock(initialState: 0)
    DispatchQueue.concurrentPerform(iterations: 16) { _ in
      if permission.claim(before: .now + .seconds(5)) { wins.withLock { $0 += 1 } }
    }
    #expect(wins.withLock { $0 } == 1)
    let early = BoundedTestSignal()
    let late = BoundedTestSignal()
    permission.whenRevoked { early.fire() }
    permission.revoke()
    permission.whenRevoked { late.fire() }
    #expect(permission.isRevoked)
    #expect(await early.wait())
    #expect(await late.wait())
    #expect(RevocableStartPermission().claim(before: .now) == false)
  }

  @Test("A quick release survives until a lock or the lone-tap decision", arguments: [false, true])
  func quickTap(lock: Bool) throws {
    let clock = HotkeyTestClock(500)
    let timers = HotkeyTestScheduler(clock: clock)
    let engine = RecordGestureEngine(
      binding: .keyboard(keyCode: ModifierKeyCodes.rightOption, modifiers: []),
      mode: .pushToTalk, clock: clock.uptime, scheduler: timers.scheduler)
    func key(_ down: Bool, _ time: Double) {
      clock.now = time
      engine.ingest(isPress: down, input: .accepting(stamp: time, handled: time))
    }
    key(true, 500)
    let first = try #require(engine.startPermission(for: 1))
    key(false, 500.1)
    #expect(first.isRevoked == false)
    if lock {
      key(true, 500.2)
      key(false, 500.3)
    }
    clock.now = 501
    timers.fireDue()
    #expect(first.isRevoked == (lock == false))
    if lock {
      #expect(engine.snapshot.isLocked)
      key(true, 502)
    }
    key(true, 503)
    let second = try #require(engine.startPermission(for: 2))
    engine.reset(attempt: 1)
    #expect(first.claim(before: .now + .seconds(5)) == false)
    #expect(second.claim(before: .now + .seconds(5)))
  }

  @Test("An actual press keeps its identity across an engine wait and a failed join",
    arguments: [false, true])
  func heldPress(joinFails: Bool) async throws {
    let capture = Capture()
    let defaults = try #require(TestDefaults.suite(UUID().uuidString))
    let fx = HotkeyControllerInstallTests.makeFixture(
      audio: capture, settings: SettingsManager(defaults: defaults))
    fx.settings.recordingMode = .pushToTalk
    fx.settings.toggleKeyCode = ModifierKeyCodes.rightOption
    fx.controller.install()
    fx.asr.isModelLoaded = true
    let engine = fx.hotkeyService.recordGestureEngineForTesting
    engine.openListenerAdmission(installation: 1)
    let reached = BoundedTestSignal()
    let resolved = BoundedTestSignal()
    fx.hotkeyService.onStartResolvedForTesting = { resolved.fire() }
    capture.holdPreWarmUntilAbandoned = true
    capture.onPreWarmHeld = { reached.fire() }
    defer { capture.abandonPendingStart() }
    guard case .granted(let meeting) = fx.engineLease.admit(.meeting) else {
      Issue.record("Expected an available engine")
      return
    }
    defer { fx.engineLease.release(meeting) }
    fx.hotkeyService.setRecordingActive(joinFails)
    func key(_ down: Bool, _ stamp: Double) {
      engine.ingestFromListener(
        keyCode: ModifierKeyCodes.rightOption, isPress: down,
        input: .accepting(stamp: stamp, handled: stamp),
        generation: engine.listenerConfigurationGeneration, installation: 1)
    }
    key(true, 500)
    let id = try #require(engine.ownedListenerPress?.attemptID)
    engine.drainForTesting()
    try #require(await fx.turnLog.waitFor(containing: "event=waiting", after: 0))
    let permission = try #require(engine.startPermission(for: id))
    try #require(fx.engineLease.release(meeting))
    try #require(await reached.wait())
    #expect(capture.offers.count == 1 && capture.offers[0] === permission)
    #expect(permission.isRevoked == false)
    key(false, 501)
    // The queued MainActor stop has not run yet.
    #expect(permission.claim(before: .now + .seconds(5)) == false)
    engine.drainForTesting()
    try #require(await resolved.wait())
    let provisional = permission.speakerID.uuidString
    #expect(capture.speakers == ["register \(provisional)", "prewarm", "end \(provisional)"])
    #expect(fx.kernelDriver.hasSession == false)
  }

  @Test("A refused or cancelled prewarm releases the speaker before the gesture ends",
    arguments: [false, true])
  func noSession(taskCancelled: Bool) async throws {
    let capture = Capture()
    let held = BoundedTestSignal()
    capture.onPreWarmHeld = { held.fire() }
    capture.holdPreWarmUntilAbandoned = taskCancelled
    if !taskCancelled { capture.preWarmError = CancellationError() }
    let defaults = try #require(TestDefaults.suite(UUID().uuidString))
    let fx = HotkeyControllerInstallTests.makeFixture(
      audio: capture, settings: SettingsManager(defaults: defaults))
    fx.asr.isModelLoaded = true
    let permission = RevocableStartPermission()
    let press = Task { await fx.starter.start(permission: permission) }
    if taskCancelled {
      defer { capture.abandonPendingStart() }
      try #require(await held.wait())
      press.cancel()
      #expect(permission.isRevoked)
      #expect(await capture.ended.wait())
    }
    let result = await press.value
    #expect(result == .noRecording)
    #expect(capture.offers.count == 1 && capture.offers[0] === permission)
    #expect(permission.isRevoked)
    let provisional = permission.speakerID.uuidString
    #expect(capture.speakers == ["register \(provisional)", "prewarm", "end \(provisional)"])
    #expect(capture.owners == [ObjectIdentifier(permission)])
  }

  @Test("Only user controls grant a direct start and another toggle withdraws it",
    arguments: [TriggerSource.menuBar, .toggleHotkey, .toolbar, .programmatic])
  func secondToggle(source: TriggerSource) async throws {
    let defaults = try #require(TestDefaults.suite(UUID().uuidString))
    weak var starter: RecordingStarter?
    var grant: RevocableStartPermission?
    var checked = false
    let fx = HotkeyControllerInstallTests.makeFixture(
      settings: SettingsManager(defaults: defaults),
      duringRecoveryArm: {
        grant = starter?.pendingRequests.admittedPermission
        #expect(grant?.isRevoked == (source == .programmatic ? nil : false))
        await starter?.toggle(source: source)
        checked = true
      })
    starter = fx.starter
    fx.asr.isModelLoaded = true
    await fx.starter.toggle(source: source)
    #expect(checked)
    #expect(grant?.isRevoked == (source == .programmatic ? nil : true))
    #expect(fx.kernelDriver.hasSession == false)
  }

  enum Route: Sendable { case prewarm, directStop, directCancel, failed, legacy }

  @Test("Prewarm consumes the offer, arming can withdraw it and rebuilds never receive one",
    arguments: [Route.prewarm, .directStop, .directCancel, .failed, .legacy])
  func session(route: Route) async throws {
    let capture = Capture()
    let terminal = BoundedTestSignal()
    let adapter = FakeEngine(behavior: .batchSuccess(text: "ok"), clock: FakeClock())
    try await adapter.warmUp(modelReceipt: nil)
    let kernel = RecordingSessionKernel(
      adapter: adapter, audioCapture: capture, vad: FakeVADSignalSource(),
      currentTick: { 0 }, sleepTicks: { _ in }, processText: { raw, _ in raw },
      store: { _, _, _ in }, deliver: { _, _ in .clipboardOnly },
      engineMutationScope: .alwaysAllowedForTesting,
      sessionTerminalTelemetry: { _ in terminal.fire() })
    let permission = RevocableStartPermission()
    let budget = route == .legacy
      ? MicrophoneStartBudget.PressBudget()
      : MicrophoneStartBudget.PressBudget(pressOrigin: .now, permission: permission)
    if route == .prewarm {
      try await kernel.preWarm(microphoneStartBudget: budget)
    }
    budget.excludePreflight(.seconds(1), isAbandoned: false)
    capture.failStart = route == .failed
    capture.onStartEnginePhase = {
      if route == .failed { return }
      if route == .prewarm && capture.startEnginePhaseDeadlines.count == 1 { return }
      if route == .directCancel { kernel.cancel() } else { kernel.requestStop() }
      #expect(permission.isRevoked == (route != .legacy))
    }
    defer { capture.onStartEnginePhase = nil }
    let provisional = permission.speakerID.uuidString
    kernel.start(config: .testDefault(), microphoneStartBudget: budget)
    let take = kernel.currentSessionID.raw.uuidString
    if route == .prewarm {
      #expect(
        capture.speakers == [
          "register \(provisional)", "prewarm", "register \(take)", "end \(provisional)",
        ])
    }
    budget.revokeUnacceptedStart()
    #expect(permission.isRevoked == false)
    try #require(await terminal.wait())
    let attempts = route == .prewarm ? 2 : 1
    #expect(capture.startEnginePhaseDeadlines == Array(repeating: budget.deadline, count: attempts))
    try #require(capture.offers.count == attempts)
    #expect(capture.offers[0] === (route == .legacy ? nil : permission))
    #expect(capture.offers.dropFirst().allSatisfy { $0 == nil })
    let owner = ObjectIdentifier(permission)
    if route == .prewarm {
      #expect(capture.owners == [owner, owner])
      #expect(capture.speakers == [
        "register \(provisional)", "prewarm", "register \(take)", "end \(provisional)",
        "start", "end \(take)",
      ])
    } else {
      #expect(capture.owners == [route == .legacy ? nil : owner])
      #expect(capture.speakers == ["register \(take)", "start", "end \(take)"])
    }
    #expect(permission.isRevoked == (route != .legacy))
    let expected: RecordingOutcome = switch route {
    case .directCancel: .cancelled
    case .failed: .failed(.captureStartFailed)
    case .prewarm, .directStop, .legacy: .discarded(.releasedBeforeRecording)
    }
    #expect(kernel.recordingOutcome == expected)
  }
}
