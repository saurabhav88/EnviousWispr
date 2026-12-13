import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing
import os

/// #3544: the keyboard listener, the only reader of bare-modifier shortcuts from P3.
///
/// Product Outcome: when this fails, the listener is left running after the user stops or
/// suspends shortcuts (a tap holding their keys), two listeners run at once, a missing
/// Accessibility grant floods telemetry or never recovers, a held record key is never stopped after
/// a missed key-up, or a valid double tap is lost while the main thread is busy.
@MainActor
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct KeyboardListenerIntegrationTests {

  @MainActor private final class Rig {
    let clock = HotkeyTestClock(500)
    let timers: HotkeyTestScheduler
    let effects = RecordingDesktopHotkeyEffects()
    let service: HotkeyService
    var failures: [(mechanism: String, kind: String, shape: String, stage: String?)] = []
    /// `listenerAwaitingAccessibility` reports (#3848): kind and shape.
    var awaiting: [(kind: String, shape: String)] = []
    var health: [HotkeyListenerHealthReport] = []
    var presses = 0
    var actions = 0

    init() {
      timers = HotkeyTestScheduler(clock: clock)
      final class Box { weak var rig: Rig? }
      let box = Box()
      service = HotkeyService(
        effects: effects,
        telemetry: HotkeyTelemetrySink(
          registrationFailed: { mechanism, kind, _, shape, stage in
            box.rig?.failures.append((mechanism, kind, shape, stage))
          },
          pressed: { _, _, _, _, _, _, _ in box.rig?.presses += 1 },
          listenerHealth: { report in box.rig?.health.append(report) },
          listenerAwaitingAccessibility: { kind, shape in box.rig?.awaiting.append((kind, shape)) }),
        uptime: clock.uptime, scheduler: timers.scheduler)
      box.rig = self
      service.onToggleRecording = { [weak self] _ in self?.actions += 1 }
      service.onStartRecording = { [weak self] _ in
        self?.actions += 1
        return .noRecording
      }
    }

    var listenerFailures: Int { failures.filter { $0.mechanism == "event_tap" }.count }

    /// One failed or successful retry at the poll cadence, waited on through the service's own
    /// retry-resolved signal (`waiter` counts every resolved retry).
    func retry(_ waiter: HotkeyGlobeKeyTests.CallbackWaiter, resolved: Int) async {
      clock.now += TimingConstants.accessibilityPollIntervalSec
      timers.fireDue()
      await waiter.wait(until: resolved)
    }
  }

  @Test("a Toggle record chord's Carbon release hands its two times to the release gate (#5331)")
  func recordChordReleaseRequestsAModifierClear() {
    let rig = Rig()
    rig.service.toggleKeyCode = 49
    rig.service.toggleModifiers = [.control]
    var requests: [ModifierReleaseGate.Press] = []
    rig.service.onChordModifierClearRequestedForTesting = { requests.append($0) }
    rig.service.start()
    rig.service.handleCarbonHotkey(id: 1, isRelease: false, timestamp: 10.003)
    rig.service.handleCarbonHotkey(id: 1, isRelease: true, timestamp: 10.012)
    #expect(requests.count == 1)
    #expect(requests.first?.pressTime == 10.003)
    #expect(requests.first?.releaseTime == 10.012)
    #expect(requests.first?.families == [.control])
    #expect(requests.first?.installation == rig.service.listenerGeneration)
    // A missing Carbon time clears nothing.
    rig.service.handleCarbonHotkey(id: 1, isRelease: false, timestamp: nil)
    rig.service.handleCarbonHotkey(id: 1, isRelease: true, timestamp: 20.012)
    rig.service.handleCarbonHotkey(id: 1, isRelease: false, timestamp: 30.003)
    rig.service.handleCarbonHotkey(id: 1, isRelease: true, timestamp: nil)
    #expect(requests.count == 1)
    rig.service.stop()
  }

  @Test("#5331: a Toggle chord press hands its stop token to its own callback only")
  func toggleChordPressCarriesItsStopToken() async {
    let rig = Rig()
    rig.service.toggleKeyCode = 49
    rig.service.toggleModifiers = [.control]
    var seen: [ModifierReleaseGate.StopToken?] = []
    let service = rig.service
    rig.service.onToggleRecording = { _ in seen.append(service.takeExecutingToggleStopToken()) }
    rig.service.start()
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      rig.service.onQueuedToggleSettledForTesting = { done.resume() }
      rig.service.handleCarbonHotkey(id: 1, isRelease: false, timestamp: 10.003)
    }
    #expect(seen.count == 1)
    #expect(seen.first??.pressTime == 10.003)
    #expect(seen.first??.modifiersRaw == NSEvent.ModifierFlags.control.rawValue)
    #expect(seen.first??.installation == rig.service.listenerGeneration)
    #expect(rig.service.takeExecutingToggleStopToken() == nil, "read once")
    rig.service.stop()
  }

  @Test("start installs one listener and stop removes it")
  func startAndStop() throws {
    let rig = Rig()
    rig.service.start()
    #expect(rig.effects.keyboardListenerInstalls == 1)
    let token = try #require(rig.effects.keyboardListenerToken)
    rig.service.stop()
    #expect(rig.effects.removed.contains(token))
    #expect(rig.effects.keyboardListenerToken == nil)
    #expect(rig.listenerFailures == 0)
  }

  @Test("suspend removes the listener and resume installs a fresh one")
  func suspendAndResume() throws {
    let rig = Rig()
    rig.service.start()
    let first = try #require(rig.effects.keyboardListenerToken)
    let generation = rig.service.listenerGeneration
    rig.service.suspend()
    #expect(rig.effects.removed.contains(first))
    #expect(rig.effects.keyboardListenerToken == nil)
    rig.service.resume()
    #expect(rig.effects.keyboardListenerInstalls == 2)
    let second = try #require(rig.effects.keyboardListenerToken)
    #expect(second != first)
    #expect(rig.service.listenerGeneration > generation)
    rig.service.stop()
  }

  @Test("a shortcut restart replaces the listener exactly once")
  func restartReplacesOnce() {
    let rig = Rig()
    rig.service.start()
    rig.service.restartPreservingCancelArming()
    #expect(rig.effects.keyboardListenerInstalls == 2)
    #expect(rig.effects.keyboardListenerToken != nil)
    rig.service.stop()
  }

  @Test("a failed install is reported once and retried until it succeeds")
  func failedInstallReportsOnceAndRetries() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    rig.service.start()
    #expect(rig.listenerFailures == 1)
    #expect(rig.failures.first?.kind == ShortcutRole.record.telemetryKind)
    #expect(rig.failures.first?.shape == "modifier_only")
    #expect(rig.failures.first?.stage == "tap_creation_failed")
    #expect(rig.timers.requestedDelays == [TimingConstants.accessibilityPollIntervalSec])

    // Still failing: retried, not reported again.
    rig.clock.now += TimingConstants.accessibilityPollIntervalSec
    rig.timers.fireDue()
    await waiter.wait(until: 1)
    #expect(rig.effects.keyboardListenerInstalls == 2)
    #expect(rig.listenerFailures == 1)

    // Installation succeeds on the next retry, which stops retrying.
    rig.effects.failKeyboardListenerInstall = false
    rig.clock.now += TimingConstants.accessibilityPollIntervalSec
    rig.timers.fireDue()
    await waiter.wait(until: 2)
    #expect(rig.effects.keyboardListenerInstalls == 3)
    #expect(rig.effects.keyboardListenerToken != nil)
    #expect(rig.timers.pendingCount == 0)
    #expect(rig.listenerFailures == 1)
    rig.service.stop()
  }

  // MARK: - Failure route by Accessibility grant (#3848)
  //
  // Observability coverage: when these fail, every new install files a Sentry error for the
  // user's own setup step, or a listener that fails with the grant present goes unreported.

  @Test("an install that fails without Accessibility files no registration failure (#3848)")
  func untrustedFailedInstallFilesNoRegistrationFailure() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.start()
    #expect(rig.listenerFailures == 0)
    await rig.retry(waiter, resolved: 1)
    #expect(rig.effects.keyboardListenerInstalls == 2)
    #expect(rig.listenerFailures == 0)
    #expect(rig.awaiting.count == 1)
    #expect(rig.awaiting.first?.kind == ShortcutRole.record.telemetryKind)
    #expect(rig.awaiting.first?.shape == "modifier_only")
    rig.service.stop()
  }

  @Test("the first failure after the grant arrives gets one attempt of grace (#3848)")
  func grantInProgressGetsOneAttemptOfGrace() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.start()
    rig.effects.accessibilityTrusted = true
    await rig.retry(waiter, resolved: 1)
    #expect(rig.awaiting.count == 1)
    #expect(rig.listenerFailures == 0)
    // Grace spent and the listener installs: nothing reaches Sentry for this grant.
    rig.effects.failKeyboardListenerInstall = false
    await rig.retry(waiter, resolved: 2)
    #expect(rig.effects.keyboardListenerToken != nil)
    #expect(rig.listenerFailures == 0)
    #expect(rig.health.map(\.reason) == ["installed_after_failures"])
    rig.service.stop()
  }

  @Test("a listener that keeps failing after the grant is reported once (#3848)")
  func persistentFailureAfterTheGrantReportsOnce() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.start()
    rig.effects.accessibilityTrusted = true
    await rig.retry(waiter, resolved: 1)
    #expect(rig.listenerFailures == 0)
    await rig.retry(waiter, resolved: 2)
    #expect(rig.listenerFailures == 1)
    #expect(rig.failures.last?.mechanism == "event_tap")
    await rig.retry(waiter, resolved: 3)
    #expect(rig.listenerFailures == 1)
    #expect(rig.awaiting.count == 1)
    rig.service.stop()
  }

  @Test("a successful install resets every route, so each later failure run reports (#3848)")
  func successResetsEveryRoute() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    // Trusted failure, success, trusted failure: two reports, no grace.
    rig.effects.failKeyboardListenerInstall = true
    rig.service.start()
    #expect(rig.listenerFailures == 1)
    rig.effects.failKeyboardListenerInstall = false
    await rig.retry(waiter, resolved: 1)
    #expect(rig.effects.keyboardListenerToken != nil)
    rig.effects.failKeyboardListenerInstall = true
    rig.service.restartPreservingCancelArming()
    #expect(rig.listenerFailures == 2)
    // Untrusted failure, success, trusted failure: the success cleared the grace.
    rig.effects.accessibilityTrusted = false
    rig.service.restartPreservingCancelArming()
    #expect(rig.awaiting.count == 1)
    rig.effects.failKeyboardListenerInstall = false
    rig.effects.accessibilityTrusted = true
    rig.service.restartPreservingCancelArming()
    #expect(rig.effects.keyboardListenerToken != nil)
    rig.effects.failKeyboardListenerInstall = true
    rig.service.restartPreservingCancelArming()
    #expect(rig.listenerFailures == 3)
    #expect(rig.awaiting.count == 1)
    // Untrusted failure, success, untrusted failure: the success cleared the awaiting report.
    rig.effects.failKeyboardListenerInstall = false
    rig.service.restartPreservingCancelArming()
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.restartPreservingCancelArming()
    #expect(rig.awaiting.count == 2)
    #expect(rig.listenerFailures == 3)
    rig.service.stop()
  }

  @Test("stop/start and suspend/resume while failing report nothing new (#3848)")
  func lifecycleWhileFailingKeepsTheReports() {
    let rig = Rig()
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.start()
    rig.service.stop()
    rig.service.start()
    rig.service.suspend()
    rig.service.resume()
    #expect(rig.effects.keyboardListenerInstalls == 3)
    #expect(rig.awaiting.count == 1)
    #expect(rig.listenerFailures == 0)
    rig.effects.accessibilityTrusted = true
    rig.service.stop()
    rig.service.start()  // grace
    rig.service.suspend()
    rig.service.resume()  // reports
    rig.service.stop()
    rig.service.start()  // already reported
    #expect(rig.effects.keyboardListenerInstalls == 6)
    #expect(rig.listenerFailures == 1)
    #expect(rig.awaiting.count == 1)
    rig.service.stop()
  }

  @Test("a storm replacement that fails after a healthy install reports afresh (#3848)")
  func stormReplacementFailureReportsAfresh() async throws {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    rig.effects.accessibilityTrusted = false
    rig.service.start()
    rig.effects.failKeyboardListenerInstall = false
    rig.effects.accessibilityTrusted = true
    await rig.retry(waiter, resolved: 1)
    let sink = try #require(rig.effects.keyboardListenerSink)
    rig.effects.keyboardListenerHealthAnswer = KeyboardListenerHealth(
      terminal: .disableStorm, disableEpisodes: 5, reenables: 4, cost: nil)
    await Task.detached {
      sink(KeyEventValue(kind: .stormStopped, keyCode: 0, rawFlags: 0, timestamp: nil))
    }.value
    await ListenerKeyboard.mainTurn()
    #expect(rig.effects.keyboardListenerToken == nil)
    rig.effects.failKeyboardListenerInstall = true
    rig.clock.now += HotkeyService.listenerStormCooldown
    rig.timers.fireDue()
    await waiter.wait(until: 2)
    #expect(rig.listenerFailures == 1)
    #expect(rig.awaiting.count == 1)
    rig.service.stop()
  }

  @Test("a retry scheduled before stop never installs a listener after it")
  func staleRetryInstallsNothing() async {
    let rig = Rig()
    let waiter = HotkeyGlobeKeyTests.CallbackWaiter()
    rig.service.onListenerRetryResolvedForTesting = { waiter.note() }
    rig.effects.failKeyboardListenerInstall = true
    // A cancelled timer that fires anyway, as a handler already running would.
    let fires = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
    let service = HotkeyService(
      effects: rig.effects, telemetry: .noop, uptime: rig.clock.uptime,
      scheduler: { _, fire in
        fires.withLock { $0.append(fire) }
        return RecordGestureEngine.TimerHandle(cancel: {})
      })
    service.onListenerRetryResolvedForTesting = { waiter.note() }
    service.start()
    service.stop()
    rig.effects.failKeyboardListenerInstall = false
    let installs = rig.effects.keyboardListenerInstalls
    fires.withLock { $0 }.first?()
    await waiter.wait(until: 1)
    #expect(rig.effects.keyboardListenerInstalls == installs)
    #expect(rig.effects.keyboardListenerToken == nil)
  }

  @Test("a refused removal keeps the old listener and no second one is installed")
  func refusedRemovalBlocksASecondListener() throws {
    let rig = Rig()
    rig.service.start()
    let token = try #require(rig.effects.keyboardListenerToken)
    rig.effects.refuseRemovals = true
    rig.service.suspend()
    rig.service.resume()
    #expect(rig.effects.keyboardListenerInstalls == 1)
    #expect(rig.effects.keyboardListenerToken == token)
    rig.effects.refuseRemovals = false
    rig.service.stop()
  }

  @Test("Carbon still serves chords beside the listener")
  func carbonServesChords() {
    let rig = Rig()
    rig.service.start()
    #expect(rig.effects.carbonHandlerInstalls == 1)
    #expect(rig.effects.keyboardListenerInstalls == 1)
    rig.service.stop()
  }

  @Test("a stopped or suspended service installs no listener")
  func noListenerWhileStoppedOrSuspended() {
    let rig = Rig()
    rig.service.resume()  // not started: nothing
    #expect(rig.effects.keyboardListenerInstalls == 0)
    rig.service.start()
    rig.service.suspend()
    rig.service.reapplyCancelBinding()  // refused while suspended
    #expect(rig.effects.keyboardListenerInstalls == 1)
    #expect(rig.effects.keyboardListenerToken == nil)
    rig.service.stop()
  }

  @Test("a pending install retry does not keep a released service alive")
  func pendingRetryDoesNotRetainTheService() {
    let effects = RecordingDesktopHotkeyEffects()
    effects.failKeyboardListenerInstall = true
    let fires = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
    weak var weakService: HotkeyService?
    do {
      let service = HotkeyService(
        effects: effects, telemetry: .noop, uptime: { 500 },
        scheduler: { _, fire in
          fires.withLock { $0.append(fire) }
          return RecordGestureEngine.TimerHandle(cancel: {})
        })
      weakService = service
      service.start()
      #expect(fires.withLock { $0.count } == 1)
    }
    #expect(weakService == nil)
  }

  @Test("a failed install of a chord record key reports the chord shape")
  func failedChordInstallReportsChord() {
    let rig = Rig()
    rig.service.toggleKeyCode = ModifierKeyCodes.rightOption
    rig.service.toggleModifiers = [.command]
    rig.effects.failKeyboardListenerInstall = true
    rig.service.start()
    #expect(rig.listenerFailures == 1)
    #expect(rig.failures.last?.mechanism == "event_tap")
    #expect(rig.failures.last?.kind == ShortcutRole.record.telemetryKind)
    #expect(rig.failures.last?.shape == "chord")
    rig.service.stop()
  }

  // MARK: - The listener as the record key's path (#3544 P3)

  /// A push-to-talk service on bare Right Option, started, with its keyboard.
  @MainActor private final class PTT {
    let clock = HotkeyTestClock(500)
    let timers: HotkeyTestScheduler
    let effects = RecordingDesktopHotkeyEffects()
    let service: HotkeyService
    let keys: ListenerKeyboard
    var starts = 0
    var joins = 0
    /// What a join finds: the running session's id, or nil once that session has ended.
    var joinable: String? = "menu"
    var stops = 0
    var published = 0
    init() {
      timers = HotkeyTestScheduler(clock: clock)
      service = HotkeyService(effects: effects, uptime: clock.uptime, scheduler: timers.scheduler)
      keys = ListenerKeyboard(effects)
      service.recordingMode = .pushToTalk
      service.toggleKeyCode = ModifierKeyCodes.rightOption
      service.toggleModifiers = []
      service.onStartRecording = { [unowned self] _ in
        starts += 1
        return .recording("s\(starts)")
      }
      service.onJoinRecording = { [unowned self] in
        joins += 1
        return joinable.map { .recording($0) } ?? .noRecording
      }
      service.onStopRecording = { [unowned self] in stops += 1 }
      service.onLockRequested = { [unowned self] _ in
        published += 1
        return .published
      }
      service.start()
    }
    func at(_ t: TimeInterval) { clock.now = 500 + t }
  }

  @Test("a held record key starts and its release stops, through the listener")
  func holdStartsAndReleaseStops() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 1)
    #expect(ptt.service.isModifierHeld)
    ptt.at(1.5)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 501.5)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.stops == 1)
    #expect(ptt.service.isModifierHeld == false)
  }

  /// The race #3534 is about: the second press arrives while main is still busy. The listener
  /// decides on its own thread, so the lock is decided before the lone-tap deadline even though
  /// main has not run anything since the first release.
  @Test("a double tap is decided while main is withheld, before the lone-tap deadline")
  func doubleTapDecidedOffMain() async throws {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    // Main withheld from here: main blocks on a worker that delivers the quick release and the
    // second press straight into the sink, so nothing queued to main can run before the checks.
    let sink = try #require(ptt.effects.keyboardListenerSink)
    let option = ListenerKeyboard.rawFlags([ModifierKeyCodes.rightOption])
    let clock = ptt.clock
    Self.onWorkerWhileMainWaits {
      clock.now = 500.125
      sink(KeyEventValue(kind: .flagsChanged, keyCode: 61, rawFlags: 0, timestamp: 500.125))
      clock.now = 500.25
      sink(
        KeyEventValue(kind: .flagsChanged, keyCode: 61, rawFlags: option, timestamp: 500.25))
    }
    #expect(ptt.service.isRecordingLocked, "locked by the engine before main ran")
    #expect(ptt.published == 0, "main has not run yet")
    // The lone-tap wait was cancelled by the second press: nothing fires at the deadline.
    ptt.at(0.625)
    ptt.timers.fireDue()
    await ListenerKeyboard.mainTurn()
    #expect(ptt.published == 1)
    #expect(ptt.stops == 0)
  }

  /// #3877: a locked take ended by the menu, the cap, an unplug or VAD auto-stop. Before the fix
  /// the next press was read as "stop the locked take" and did nothing.
  @Test("after a locked take ends outside the key, one press starts the next take")
  func lockedTakeEndedElsewhereThenOnePressStarts() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.service.setRecordingActive(true)
    ptt.at(0.1)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 500.1)
    ptt.at(0.25)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500.25)
    ptt.at(0.35)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 500.35)
    await ListenerKeyboard.mainTurn()
    #expect(ptt.service.isRecordingLocked)
    ptt.service.setRecordingActive(false)  // menu Stop Recording
    #expect(!ptt.service.isRecordingLocked)
    ptt.at(5)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 505)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 2, "the first press after the ending did not start a take")
    #expect(ptt.stops == 0)
  }

  /// The older take's ending arrives after a newer take started and locked: the newer take keeps
  /// its lock, and its next press still stops it.
  @Test("an earlier take's ending leaves a newer locked take and its stop alone")
  func staleEndingSparesTheExecutingTake() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.service.setRecordingActive(true)
    ptt.at(2)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 502)  // a hold stop
    await ListenerKeyboard.mainTurn()
    #expect(ptt.stops == 1)
    ptt.at(3)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 503)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.at(3.1)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 503.1)
    ptt.at(3.25)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 503.25)
    ptt.at(3.35)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 503.35)
    await ListenerKeyboard.mainTurn()
    #expect(ptt.starts == 2 && ptt.service.isRecordingLocked)
    ptt.service.setRecordingActive(false)  // the first take's session ends now
    #expect(ptt.service.isRecordingLocked, "the old ending unlocked the newer take")
    ptt.at(6)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 506)
    await ListenerKeyboard.mainTurn()
    #expect(ptt.stops == 2, "the newer locked take lost its stop")
  }

  /// Run `work` on a worker while main blocks on that worker's own completion (bounded), so main
  /// runs nothing in between.
  private static func onWorkerWhileMainWaits(_ work: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
      work()
      done.signal()
    }
    // deadline-fallback: bound the worker's own completion signal so a regression fails, not hangs.
    #expect(done.wait(timeout: .now() + 5) == .success)
  }

  @Test("a key released while suspended does not swallow the next press")
  func releaseWhileSuspendedDoesNotSwallow() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.service.suspend()  // the shortcut recorder opens; the key comes up unseen
    ptt.service.resume()
    ptt.at(5)
    // A fresh installation and a fresh hold: the next press starts a new dictation.
    await ptt.keys.release(ModifierKeyCodes.rightOption)  // keyboard model only; unheld release
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 505)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 2)
  }

  /// The edge is queued to main while its installation is live; the rebind runs before main
  /// delivers it. Removing the listener cannot recall what it already queued (#1993).
  @Test("a toggle press queued before a rebind is refused when main delivers it")
  func staleMainEdgeIsRefused() async throws {
    let ptt = PTT()
    var toggles = 0
    ptt.service.onToggleRecording = { _ in toggles += 1 }
    ptt.service.recordingMode = .toggle
    var judged: [Bool] = []
    let handled = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onListenerEdgeHandledForTesting = { _, current in
      judged.append(current)
      handled.note()
    }
    let sink = try #require(ptt.effects.keyboardListenerSink)
    let option = ListenerKeyboard.rawFlags([ModifierKeyCodes.rightOption])
    // Live installation: the press is classified and its edge queued to main.
    Self.onWorkerWhileMainWaits {
      sink(KeyEventValue(kind: .flagsChanged, keyCode: 61, rawFlags: option, timestamp: nil))
    }
    // The settings sync's re-registration, before main delivers the edge: enabled again at once.
    ptt.service.stop()
    ptt.service.start()
    defer { ptt.service.stop() }
    await handled.wait(until: 1)
    #expect(judged == [false], "an edge from the replaced installation was judged current")
    #expect(toggles == 0)
  }

  @Test("a Copy Last press queued behind its installation's storm does nothing")
  func staleMainInstallationIsRefusedAfterStorm() async throws {
    let ptt = PTT()
    defer { ptt.service.stop() }
    let key = ModifierKeyCodes.rightCommand
    // A bare Command convenience is refused while higher-priority Paste Last needs
    // Command as its chord prefix. Give that higher role a distinct valid chord here.
    ptt.service.pasteLastModifiers = [.control]
    ptt.service.copyLastKeyCode = key
    ptt.service.copyLastModifiers = []
    try #require(ShortcutMatcher.ownsItsBinding(.copyLast, in: ptt.service.bindings))
    var copies = 0
    var judged: [(KeyboardListenerIngress.MainEdge, Bool)] = []
    let handled = HotkeyGlobeKeyTests.CallbackWaiter()
    let retried = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onCopyLast = { copies += 1 }
    ptt.service.onListenerEdgeHandledForTesting = { edge, current in
      judged.append((edge, current))
      handled.note()
    }
    ptt.service.onListenerRetryResolvedForTesting = { retried.note() }
    let engine = ptt.service.recordGestureEngineForTesting
    let generation = engine.listenerConfigurationGeneration
    let installation = ptt.service.listenerGeneration
    await ptt.keys.press(key, at: 500)
    await handled.wait(until: 1)
    let live = try #require(judged.last)
    try #require(live.0.installation == installation && live.0.role == .copyLast && live.0.isPress)
    try #require(live.1 && copies == 1)
    await ptt.keys.release(key, at: 500.1)
    await handled.wait(until: 2)
    let liveRelease = try #require(judged.last)
    try #require(
      liveRelease.0.role == .copyLast && liveRelease.0.keyCode == key
        && liveRelease.0.isPress == false && liveRelease.0.installation == installation
        && liveRelease.0.generation == generation && liveRelease.1)
    let sink = try #require(ptt.effects.keyboardListenerSink)
    let flags = ListenerKeyboard.rawFlags([key])
    Self.onWorkerWhileMainWaits {
      sink(KeyEventValue(kind: .stormStopped, keyCode: 0, rawFlags: 0, timestamp: nil))
      sink(KeyEventValue(kind: .flagsChanged, keyCode: key, rawFlags: flags, timestamp: nil))
    }
    await handled.wait(until: 3)
    try #require(ptt.service.listenerGeneration != installation)
    try #require(engine.listenerConfigurationGeneration == generation)
    try #require(ptt.service.isEnabled && ptt.service.isSuspended == false)
    let stale = try #require(judged.last)
    try #require(
      stale.0.installation == installation && stale.0.role == .copyLast && stale.0.isPress)
    #expect(stale.1 == false && copies == 1)
    ptt.clock.now = 560
    ptt.timers.fireDue()
    await retried.wait(until: 1)
    let replacement = ptt.service.listenerGeneration
    try #require(replacement != installation && ptt.effects.keyboardListenerToken != nil)
    try #require(engine.listenerConfigurationGeneration == generation)
    await ptt.keys.press(key, at: 560)
    await handled.wait(until: 4)
    let fresh = try #require(judged.last)
    #expect(fresh.0.installation == replacement && fresh.0.role == .copyLast && fresh.0.isPress)
    #expect(fresh.1 && copies == 2)
    await ptt.keys.release(key, at: 560.1)
    await handled.wait(until: 5)
    let freshRelease = try #require(judged.last)
    #expect(
      freshRelease.0.role == .copyLast && freshRelease.0.keyCode == key
        && freshRelease.0.isPress == false && freshRelease.0.installation == replacement
        && freshRelease.0.generation == generation)
    #expect(freshRelease.1)
    #expect(copies == 2, "a release fired another copy")
  }

  /// A live tap can deliver a press before `installKeyboardListener` returns; the engine must
  /// already admit that installation, or the hold records nothing and its release is unowned.
  @Test("a press delivered while the listener is still being installed is recorded")
  func pressDuringInstallIsRecorded() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.service.suspend()
    let option = ListenerKeyboard.rawFlags([ModifierKeyCodes.rightOption])
    let clock = ptt.clock
    ptt.effects.beforeKeyboardListenerInstallReturns = { sink in
      Self.onWorkerWhileMainWaits {
        clock.now = 500
        sink(KeyEventValue(kind: .flagsChanged, keyCode: 61, rawFlags: option, timestamp: 500))
      }
    }
    ptt.service.resume()
    ptt.effects.beforeKeyboardListenerInstallReturns = nil
    await ListenerKeyboard.mainTurn()
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 1)
    ptt.at(1.5)
    await ptt.keys.deliver(ModifierKeyCodes.rightOption, raw: 0, at: 501.5)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.stops == 1)
    #expect(ptt.service.isModifierHeld == false)
  }

  /// Toggle mode, bare Right Command as cancel: cancel, then the record key at once (listener) or
  /// the record chord (Carbon). The toggle must wait until the cancel has finished, or it finds the
  /// cancelled session still active and stops or ignores it instead of starting a new one.
  @Test(
    "a toggle press after a listener cancel waits for the cancel to finish",
    arguments: [false, true])
  func toggleWaitsForTheCancel(viaCarbon: Bool) async throws {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.service.recordingMode = .toggle
    ptt.service.cancelKeyCode = ModifierKeyCodes.rightCommand
    ptt.service.cancelModifiers = []
    var toggles = 0
    var cancels = 0
    var cancelGate: CheckedContinuation<Void, Never>?
    let cancelled = HotkeyGlobeKeyTests.CallbackWaiter()
    let reachedWait = HotkeyGlobeKeyTests.CallbackWaiter()
    let toggled = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onToggleRecording = { _ in
      toggles += 1
      toggled.note()
    }
    ptt.service.onCancelRecording = {
      cancels += 1
      cancelled.note()
      await withCheckedContinuation { cancelGate = $0 }
    }
    ptt.service.onListenerCancellationWaitForTesting = { reachedWait.note() }
    ptt.service.setCancelHotkeyEnabled(true)
    await ptt.keys.press(ModifierKeyCodes.rightCommand)
    await cancelled.wait(until: 1)
    #expect(cancels == 1)
    if viaCarbon {
      ptt.service.handleCarbonHotkey(id: 1, isRelease: false)
    } else {
      await ptt.keys.press(ModifierKeyCodes.rightOption)
    }
    await reachedWait.wait(until: 1)
    #expect(toggles == 0, "the toggle ran while the cancel was still tearing down")
    try #require(cancelGate).resume()
    cancelGate = nil
    await toggled.wait(until: 1)
    #expect(toggles == 1)
  }

  // MARK: - Other-key dismissal on main (#3544 P4, D2)

  private func letterDown(_ ptt: PTT, at t: TimeInterval, kind: KeyEventValue.Kind = .keyDown)
    async
  {
    let sink = ptt.effects.keyboardListenerSink
    let event = KeyEventValue(kind: kind, keyCode: 0, rawFlags: 0, timestamp: 500 + t)
    await Task.detached { sink?(event) }.value
    await ListenerKeyboard.mainTurn()
  }

  @Test(
    "an early other key dismisses exactly the session its press started, once, and stops nothing")
  func dismissalEndsTheStartedSession() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    var dismissed: [String] = []
    let done = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onDismissRecording = { sessionID in
      dismissed.append(sessionID)
      done.note()
    }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.at(0.3)
    await letterDown(ptt, at: 0.3)
    await done.wait(until: 1)
    ptt.at(1.5)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 501.5)
    await ListenerKeyboard.mainTurn()
    #expect(dismissed == ["s1"])
    #expect(ptt.stops == 0, "the dismissed hold's release stopped a recording")
  }

  /// The session may be loading its model (cancel not armed yet), and the listener may have just
  /// been reinstalled by a resume: the running-session signal survives both.
  @Test(
    "an early other key during a recording started elsewhere ends nothing; the release still stops it",
    arguments: [false, true])
  func joinedRecordingSurvivesInterference(resumed: Bool) async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    var dismissed: [String] = []
    ptt.service.onDismissRecording = { dismissed.append($0) }
    ptt.service.setRecordingActive(true)  // a recording from the menu is running, cancel unarmed
    if resumed {
      ptt.service.suspend()
      ptt.service.resume()
      await ListenerKeyboard.mainTurn()
    }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.at(0.3)
    await letterDown(ptt, at: 0.3)
    ptt.at(1.5)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 501.5)
    await ListenerKeyboard.mainTurn()
    #expect(dismissed.isEmpty, "interference ended a recording the press did not start")
    #expect(ptt.stops == 1, "the joined press lost its stop")
    #expect(ptt.joins == 1 && ptt.starts == 0, "a joining press asked to create a session")
  }

  /// A menu recording began after the press was classified, so the press looked fresh; its start
  /// joined that session. From then on interference spares it and the release still stops it.
  @Test("a start that finds it joined a session marks the attempt joined")
  func lateDiscoveredJoinKeepsItsStop() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    var dismissed: [String] = []
    ptt.service.onDismissRecording = { dismissed.append($0) }
    ptt.service.onStartRecording = { [unowned ptt] _ in
      ptt.service.markExecutingStartJoined()
      return .recording("menu")
    }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.at(0.3)
    await letterDown(ptt, at: 0.3)
    ptt.at(1.5)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 501.5)
    await ListenerKeyboard.mainTurn()
    #expect(dismissed.isEmpty, "interference ended a session the start only joined")
    #expect(ptt.stops == 1, "the late-discovered join lost its stop")
  }

  @Test("a press while a dismissed session is still ending starts a fresh take, not a join")
  func pressDuringDismissalTeardownStarts() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    let done = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onDismissRecording = { _ in done.note() }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.service.setRecordingActive(true)  // the take's session is running
    ptt.at(0.3)
    await letterDown(ptt, at: 0.3)
    await done.wait(until: 1)
    ptt.at(0.5)
    await ptt.keys.release(ModifierKeyCodes.rightOption, at: 500.5)
    ptt.at(0.6)
    await letterDown(ptt, at: 0.6, kind: .keyUp)
    ptt.joinable = nil  // the dismissed session is ending
    ptt.at(2)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 502)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 2 && ptt.joins == 0, "starts \(ptt.starts), joins \(ptt.joins)")
  }

  /// The session a press found may end before main runs that press (a stop the engine never
  /// saw). With no ordinary key held the press becomes the fresh take it would have been; with one
  /// held it creates nothing (a new take would start during typing, past typing protection).
  @Test(
    "a joining press whose session ended before it ran starts fresh only with no key held",
    arguments: [false, true])
  func expiredJoin(ordinaryKeyHeld: Bool) async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.service.setRecordingActive(true)
    ptt.joinable = nil  // the menu take concluded before main ran the press
    if ordinaryKeyHeld {
      ptt.at(-0.2)
      await letterDown(ptt, at: -0.2)
    }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.joins == 1)
    #expect(ptt.starts == (ordinaryKeyHeld ? 0 : 1), "starts \(ptt.starts)")
  }

  @Test("a dismissal during a pending start waits for that start and ends its session")
  func dismissalDuringPendingStart() async throws {
    let ptt = PTT()
    defer { ptt.service.stop() }
    var gate: CheckedContinuation<Void, Never>?
    let startEntered = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onStartRecording = { _ in
      startEntered.note()
      await withCheckedContinuation { gate = $0 }
      return .recording("slow")
    }
    var dismissed: [String] = []
    let done = HotkeyGlobeKeyTests.CallbackWaiter()
    ptt.service.onDismissRecording = { sessionID in
      dismissed.append(sessionID)
      done.note()
    }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await startEntered.wait(until: 1)
    ptt.at(0.2)
    await letterDown(ptt, at: 0.2)
    #expect(dismissed.isEmpty, "dismissed before its start produced a session")
    try #require(gate).resume()
    await done.wait(until: 1)
    #expect(dismissed == ["slow"])
  }

  @Test("a dismissed press whose start produced no recording dismisses nothing")
  func dismissalOfARefusedStartDoesNothing() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    ptt.service.onStartRecording = { _ in .noRecording }
    var dismissed: [String] = []
    ptt.service.onDismissRecording = { dismissed.append($0) }
    ptt.at(0)
    await ptt.keys.press(ModifierKeyCodes.rightOption, at: 500)
    await ptt.service.awaitInFlightStartForTesting()
    ptt.at(0.2)
    await letterDown(ptt, at: 0.2)
    await ListenerKeyboard.mainTurn()
    #expect(dismissed.isEmpty, "a refused attempt's dismissal reached the app")
  }

  @Test("our own marked events and key code 179 change nothing")
  func markedAndIgnoredEventsDoNothing() async {
    let ptt = PTT()
    defer { ptt.service.stop() }
    await ptt.keys.deliver(
      ModifierKeyCodes.rightOption, raw: ListenerKeyboard.rawFlags([ModifierKeyCodes.rightOption]),
      isOurs: true)
    await ptt.keys.deliver(179, raw: UInt64(NSEvent.ModifierFlags.function.rawValue))
    await ptt.service.awaitInFlightStartForTesting()
    #expect(ptt.starts == 0)
    #expect(ptt.service.isModifierHeld == false)
  }

  @Test("a stop's teardown health is read after removal")
  func stopReadsHealthAfterRemoval() {
    let rig = Rig()
    rig.service.start()
    let before = rig.effects.keyboardListenerHealthQueries
    rig.service.stop()
    #expect(rig.effects.keyboardListenerHealthQueries > before)
    #expect(rig.effects.keyboardListenerToken == nil)
  }

  #if DEBUG
    @Test("the listener health line names its subject, unit and completeness")
    func healthLineFormat() {
      let line = HotkeyService.listenerHealthLine(
        reason: "stop",
        KeyboardListenerHealth(
          terminal: .removed, disableEpisodes: 1, reenables: 1,
          cost: KeyboardListenerCost(
            samples: 3, maxNanoseconds: 900, p99LowerNanoseconds: 724,
            p99UpperNanoseconds: 862, recordingNanoseconds: 20)),
        complete: true)
      #expect(
        line
          == "[listener] health reason=stop terminal=removed disable_episodes=1 reenables=1 "
          + "cost_subject=callback_entry_to_return_excluding_recording cost_unit=ns samples=3 "
          + "max=900 p99_bucket=[724,862) recording_uncontended_mean=20 complete=true")
    }
  #endif
}
