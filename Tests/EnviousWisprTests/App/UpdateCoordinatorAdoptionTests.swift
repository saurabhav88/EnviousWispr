import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Issue #5480: unit tests covering Lever 1 (automatic silent idle apply,
/// preference KVO/setter ordering, opt-out fallback, quit attribution, silent
/// relaunch window suppression, unified user action funnel) and Lever 2
/// (versions-behind counting, 2+-versions-behind prompt gating, deferred idle
/// prompting, prompt-once tracking, and `.skip` cleanup).
@MainActor
@Suite("UpdateCoordinator adoption", .serialized, .tags(.productOutcome))
struct UpdateCoordinatorAdoptionTests {

  @MainActor
  final class FakePreferenceProbe: AutomaticUpdatesPreferenceProbe {
    enum WriteEvent: Equatable {
      case autoChecks(Bool)
      case autoDownloads(Bool)
    }

    var automaticallyChecksForUpdates: Bool {
      didSet { writeLog.append(.autoChecks(automaticallyChecksForUpdates)) }
    }
    var automaticallyDownloadsUpdates: Bool {
      didSet { writeLog.append(.autoDownloads(automaticallyDownloadsUpdates)) }
    }
    var allowsAutomaticUpdates: Bool
    var lastUpdateCheckDate: Date?
    var sessionInProgress: Bool
    private(set) var backgroundCheckCount = 0
    private(set) var writeLog: [WriteEvent] = []

    init(
      autoChecks: Bool = true,
      autoDownloads: Bool = true,
      allowsAutomatic: Bool = true,
      lastCheck: Date? = nil,
      sessionInProgress: Bool = false
    ) {
      self.automaticallyChecksForUpdates = autoChecks
      self.automaticallyDownloadsUpdates = autoDownloads
      self.allowsAutomaticUpdates = allowsAutomatic
      self.lastUpdateCheckDate = lastCheck
      self.sessionInProgress = sessionInProgress
    }

    func checkForUpdatesInBackground() {
      backgroundCheckCount += 1
    }
  }

  @MainActor
  final class FakeIdleProbe: SystemIdleProbing {
    var idleSeconds: TimeInterval?
    var activeDisplayAssertion: Bool?

    init(idleSeconds: TimeInterval? = 0, activeDisplayAssertion: Bool? = false) {
      self.idleSeconds = idleSeconds
      self.activeDisplayAssertion = activeDisplayAssertion
    }

    func secondsSinceLastUserInput() -> TimeInterval? {
      idleSeconds
    }

    func hasActiveDisplaySleepAssertion() -> Bool? {
      activeDisplayAssertion
    }
  }

  @MainActor
  final class FakeNotifier: UpdateNotifying {
    var onInstallTapped: (() -> Void)?
    var onInstallVersionTapped: ((String?) -> Void)?
    private(set) var posted: [String] = []
    func post(displayVersion: String) { posted.append(displayVersion) }
    func activateTapRouting() {}
  }

  @MainActor
  final class FakeConfirmationPresenter: ParkedUpdateConfirmationPresenting {
    var nextResult: Bool = false
    private(set) var presentedVersions: [String] = []

    func confirmInstall(displayVersion: String) async -> Bool {
      presentedVersions.append(displayVersion)
      return nextResult
    }
  }

  @MainActor
  final class FakeSleeper {
    private(set) var recordedDurations: [Duration] = []
    private var waiters:
      [(id: UUID, duration: Duration, continuation: CheckedContinuation<Void, any Error>)] = []

    func sleep(_ duration: Duration) async throws {
      recordedDurations.append(duration)
      let id = UUID()
      try await withTaskCancellationHandler {
        try await self.registerSleepWaiter(id: id, duration: duration)
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.cancelWaiter(id: id)
        }
      }
    }

    private func registerSleepWaiter(id: UUID, duration: Duration) async throws {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          cont.resume(throwing: CancellationError())
        } else {
          waiters.append((id: id, duration: duration, continuation: cont))
        }
      }
    }

    func cancelWaiter(id: UUID) {
      guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
      let waiter = waiters.remove(at: idx)
      waiter.continuation.resume(throwing: CancellationError())
    }

    func waitForSleepCount(_ count: Int) async {
      for _ in 0..<100 {
        if recordedDurations.count >= count { return }
        await Task.yield()
      }
    }

    func waitForDuration(_ target: Duration) async {
      for _ in 0..<100 {
        if waiters.contains(where: { $0.duration == target }) { return }
        await Task.yield()
      }
    }

    func resumeFirst() async {
      for _ in 0..<50 {
        if !waiters.isEmpty { break }
        await Task.yield()
      }
      guard !waiters.isEmpty else { return }
      let waiter = waiters.removeFirst()
      waiter.continuation.resume()
      await Task.yield()
    }

    func resumeWaiter(matching target: Duration) async {
      for _ in 0..<50 {
        if waiters.contains(where: { $0.duration == target }) { break }
        await Task.yield()
      }
      guard let idx = waiters.firstIndex(where: { $0.duration == target }) else { return }
      let waiter = waiters.remove(at: idx)
      waiter.continuation.resume()
      await Task.yield()
    }
  }

  @MainActor
  final class MutableClock {
    var now: Date
    init(_ now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
      self.now = now
    }
  }

  private func ephemeralDefaults() -> UserDefaults {
    let suite = "issue5480-adoption-tests-\(UUID().uuidString)"
    let defaults = TestDefaults.suite(suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  private func drainMainTasks() async {
    for _ in 0..<5 {
      await Task.yield()
    }
  }

  private func makeCoordinator(
    defaults: UserDefaults? = nil,
    probe: FakePreferenceProbe = FakePreferenceProbe(),
    idleProbe: FakeIdleProbe = FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false),
    notifier: FakeNotifier = FakeNotifier(),
    confirmationPresenter: FakeConfirmationPresenter = FakeConfirmationPresenter(),
    clock: MutableClock = MutableClock(),
    sleeper: FakeSleeper = FakeSleeper(),
    workspaceCenter: NotificationCenter = NotificationCenter(),
    distributedCenter: NotificationCenter = NotificationCenter(),
    launchDate: Date? = nil,
    currentBundleVersion: String = "100",
    hasOpenUserWindow: (@MainActor () -> Bool)? = { false },
    attendedCheck: (@MainActor () -> Void)? = nil,
    isDisplayAsleepProvider: (@MainActor () -> Bool)? = nil,
    isScreenLockedProvider: (@MainActor () -> Bool)? = nil,
    displayAsleepSnapshotReader: (@MainActor () -> Bool?)? = nil,
    screenLockedSnapshotReader: (@MainActor () -> Bool?)? = nil
  ) -> UpdateCoordinator {
    let coordinator = UpdateCoordinator(
      updaterController: nil,
      defaults: defaults ?? ephemeralDefaults(),
      notifier: notifier,
      attendedCheck: attendedCheck,
      preferenceProbe: probe,
      systemIdleProbe: idleProbe,
      parkedConfirmationPresenter: confirmationPresenter,
      nowProvider: { clock.now },
      sleepHandler: { duration in try await sleeper.sleep(duration) },
      performOnMainRunLoop: { block in block() },
      workspaceNotificationCenter: workspaceCenter,
      distributedNotificationCenter: distributedCenter,
      launchDate: launchDate ?? clock.now,
      currentBundleVersion: currentBundleVersion,
      isDisplayAsleepProvider: isDisplayAsleepProvider,
      isScreenLockedProvider: isScreenLockedProvider,
      displayAsleepSnapshotReader: displayAsleepSnapshotReader,
      screenLockedSnapshotReader: screenLockedSnapshotReader
    )
    coordinator.hasOpenUserWindowProvider = hasOpenUserWindow
    return coordinator
  }

  // MARK: - Lever 1: Preferences, Opt-Out, and Rearm

  @Test("enabling automaticallyInstallsUpdates sets automaticallyChecksForUpdates first")
  func enablingAutoInstallSetsAutoChecksBeforeAutoDownloads() {
    let probe = FakePreferenceProbe(autoChecks: false, autoDownloads: false)
    let coordinator = makeCoordinator(probe: probe)

    #expect(coordinator.automaticallyInstallsUpdates == false)
    coordinator.setAutomaticallyInstallsUpdates(true)

    #expect(coordinator.automaticallyInstallsUpdates == true)
    #expect(probe.automaticallyChecksForUpdates == true)
    #expect(probe.automaticallyDownloadsUpdates == true)
    #expect(probe.writeLog == [.autoChecks(true), .autoDownloads(true)])
  }

  @Test("disabling automaticallyInstallsUpdates while parked surfaces available update cues")
  func disablingAutoInstallWhileParkedSurfacesAvailableUpdate() async {
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: true)
    let sleeper = FakeSleeper()
    let idleProbe = FakeIdleProbe(idleSeconds: 50, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(probe: probe, idleProbe: idleProbe, sleeper: sleeper)

    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {}
    await sleeper.waitForSleepCount(1)
    #expect(coordinator.service.state == .none)

    coordinator.setAutomaticallyInstallsUpdates(false)

    #expect(coordinator.automaticallyInstallsUpdates == false)
    if case .available(let update) = coordinator.service.state {
      #expect(update.versionString == "101")
      #expect(update.displayVersion == "2.1.0")
    } else {
      Issue.record("Expected service.state to become .available after opt-out")
    }
  }

  @Test("re-enabling automaticallyInstallsUpdates with pending parked update rearms idle watch")
  func reenablingAutoInstallWithParkedUpdateRearmsIdleWatch() async {
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: false)
    let idleProbe = FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(probe: probe, idleProbe: idleProbe)

    var handlerCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerCalls += 1
    }
    await Task.yield()
    #expect(handlerCalls == 0)

    coordinator.setAutomaticallyInstallsUpdates(true)
    await drainMainTasks()
    #expect(handlerCalls == 1)
  }

  @Test("re-enabling automaticallyInstallsUpdates OFF -> ON while parked clears .available UI state")
  func reenablingAutoInstallClearsAvailableUiState() async {
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: true)
    let sleeper = FakeSleeper()
    let idleProbe = FakeIdleProbe(idleSeconds: 10, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(probe: probe, idleProbe: idleProbe, sleeper: sleeper)

    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {}
    await sleeper.waitForSleepCount(1)

    coordinator.setAutomaticallyInstallsUpdates(false)
    #expect(coordinator.service.state != .none)

    coordinator.setAutomaticallyInstallsUpdates(true)
    #expect(coordinator.service.state == .none)
  }

  @Test("re-enabling automaticallyInstallsUpdates without parked handler triggers background check when .available")
  func reenablingAutoInstallWithoutParkedUpdateTriggersBackgroundCheckWhenAvailable() {
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: false)
    let coordinator = makeCoordinator(probe: probe)
    coordinator.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: false
      )
    )

    coordinator.setAutomaticallyInstallsUpdates(true)

    #expect(probe.backgroundCheckCount == 1)
  }

  // MARK: - Lever 1: Silent Idle Apply, Adaptive Sleep & Power Matrix

  @Test("silent idle install fires when idle >= 300s, clears UI noise, and stamps silent_idle attribution")
  func silentIdleInstallFiresWhenEligible() async {
    let defaults = ephemeralDefaults()
    let clock = MutableClock()
    let idleProbe = FakeIdleProbe(idleSeconds: 300, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(defaults: defaults, idleProbe: idleProbe, clock: clock)

    var handlerInvoked = false
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerInvoked = true
    }

    await Task.yield()

    #expect(handlerInvoked == true)
    #expect(coordinator.lastInstallSource == "silent_idle")
    #expect(coordinator.silentInstallTriggered == true)
    #expect(defaults.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == "silent_idle")
    #expect(defaults.string(forKey: "com.enviouswispr.updateBanner.lastAttemptVersion") == "101")
    #expect(defaults.double(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) == clock.now.timeIntervalSince1970)
  }

  @Test("adaptive idle check sleeps clamped 30...60s until idle threshold is reached")
  func adaptiveIdleSleepClampsAndFiresOnThreshold() async {
    let idleProbe = FakeIdleProbe(idleSeconds: 100, activeDisplayAssertion: false)
    let sleeper = FakeSleeper()
    let coordinator = makeCoordinator(idleProbe: idleProbe, sleeper: sleeper)

    var handlerCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerCalls += 1
    }

    await sleeper.waitForSleepCount(1)
    #expect(sleeper.recordedDurations.first == .seconds(60))
    #expect(handlerCalls == 0)

    idleProbe.idleSeconds = 270
    await sleeper.resumeFirst()
    await sleeper.waitForSleepCount(2)
    #expect(sleeper.recordedDurations[1] == .seconds(30))
    #expect(handlerCalls == 0)

    idleProbe.idleSeconds = 301
    await sleeper.resumeFirst()
    await Task.yield()
    #expect(handlerCalls == 1)
  }

  @Test("display sleep and screen lock permit Lever 1 silent idle install without cancelling idle watch")
  func displaySleepAndScreenLockPermitSilentIdleInstall() async {
    let workspaceCenter = NotificationCenter()
    let distributedCenter = NotificationCenter()
    let idleProbe = FakeIdleProbe(idleSeconds: 270, activeDisplayAssertion: false)
    let sleeper = FakeSleeper()
    let coordinator = makeCoordinator(
      idleProbe: idleProbe,
      sleeper: sleeper,
      workspaceCenter: workspaceCenter,
      distributedCenter: distributedCenter
    )

    var handlerCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerCalls += 1
    }

    await sleeper.waitForSleepCount(1)
    workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    distributedCenter.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    await Task.yield()

    #expect(coordinator.isDisplayAsleep == true)
    #expect(coordinator.isScreenLocked == true)

    idleProbe.idleSeconds = 310
    await sleeper.resumeFirst()
    await Task.yield()

    #expect(handlerCalls == 1)
  }

  @Test("system sleep pauses idle watch and didWake restarts it")
  func systemSleepPausesAndWakeRestartsIdleWatch() async {
    let workspaceCenter = NotificationCenter()
    let idleProbe = FakeIdleProbe(idleSeconds: 270, activeDisplayAssertion: false)
    let sleeper = FakeSleeper()
    let coordinator = makeCoordinator(
      idleProbe: idleProbe,
      sleeper: sleeper,
      workspaceCenter: workspaceCenter
    )

    var handlerCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerCalls += 1
    }

    await sleeper.waitForSleepCount(1)
    workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    await Task.yield()
    #expect(coordinator.isSystemAsleep == true)

    idleProbe.idleSeconds = 400
    await sleeper.resumeFirst()
    await Task.yield()
    #expect(handlerCalls == 0)

    workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    await drainMainTasks()
    #expect(coordinator.isSystemAsleep == false)
    #expect(handlerCalls == 1)
  }

  @Test("silent idle install fails closed on open user window, unwired window provider, busy state, and probe errors")
  func silentIdleInstallFailsClosedAcrossGates() async {
    // 1. Unwired window provider fails closed
    let unwiredCoordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false),
      hasOpenUserWindow: nil
    )
    var unwiredCalls = 0
    unwiredCoordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      unwiredCalls += 1
    }
    await Task.yield()
    #expect(unwiredCalls == 0)

    // 2. Open user window blocks silent install
    let windowedCoordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false),
      hasOpenUserWindow: { true }
    )
    var windowedCalls = 0
    windowedCoordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      windowedCalls += 1
    }
    await Task.yield()
    #expect(windowedCalls == 0)

    // 3. Busy provider blocks silent install
    let busyCoordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false),
      hasOpenUserWindow: { false }
    )
    busyCoordinator.extraBusyProvider = { true }
    var busyCalls = 0
    busyCoordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      busyCalls += 1
    }
    await Task.yield()
    #expect(busyCalls == 0)

    // 4. Display sleep assertion blocks silent install
    let assertionCoordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: true),
      hasOpenUserWindow: { false }
    )
    var assertionCalls = 0
    assertionCoordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      assertionCalls += 1
    }
    await Task.yield()
    #expect(assertionCalls == 0)

    // 5. Probe failure (`nil` assertion status or `nil` idle seconds) fails closed
    let failedProbeCoordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: nil, activeDisplayAssertion: nil),
      hasOpenUserWindow: { false }
    )
    var failedProbeCalls = 0
    failedProbeCoordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      failedProbeCalls += 1
    }
    await Task.yield()
    #expect(failedProbeCalls == 0)
  }

  // MARK: - Lever 1: Refusal Recovery + Quit Attribution + Relaunch Suppression

  @Test("silent install recovers after 60s refusal timeout, clears pending relaunch token, and backs off 900s")
  func silentInstallRefusalRecoveryAndBackoff() async {
    let defaults = ephemeralDefaults()
    let clock = MutableClock()
    let sleeper = FakeSleeper()
    let idleProbe = FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(
      defaults: defaults,
      idleProbe: idleProbe,
      clock: clock,
      sleeper: sleeper
    )

    var handlerCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      handlerCalls += 1
    }

    // Immediate idle dispatch fires handler and arms 60s refusal recovery sleep
    await sleeper.waitForSleepCount(1)
    #expect(handlerCalls == 1)
    #expect(sleeper.recordedDurations[0] == .seconds(60))
    #expect(coordinator.silentInstallTriggered == true)
    #expect(defaults.double(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) > 0)

    // Simulate 60s elapsing without relaunch -> recovery clears flag and sets 900s backoff
    clock.now = clock.now.addingTimeInterval(60)
    await sleeper.resumeFirst()
    await sleeper.waitForSleepCount(2)

    #expect(coordinator.silentInstallTriggered == false)
    #expect(coordinator.hasParkedSilentInstall == true)
    #expect(defaults.object(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) == nil)
    #expect(sleeper.recordedDurations[1] == .seconds(60))
    #expect(handlerCalls == 1)

    // Advance past 900s backoff -> handler retries cleanly
    clock.now = clock.now.addingTimeInterval(900)
    await sleeper.resumeFirst()
    await Task.yield()

    #expect(handlerCalls == 2)
    #expect(coordinator.silentInstallTriggered == true)
  }

  @Test("quit attribution emits install_on_quit only when parked handler was not silently triggered")
  func quitAttributionMatrix() async {
    let defaults1 = ephemeralDefaults()
    let c1 = makeCoordinator(
      defaults: defaults1,
      idleProbe: FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false)
    )
    c1.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {}
    c1.recordInstallOnQuitBeforeTerminationIfNeeded()
    #expect(c1.lastInstallSource == "install_on_quit")
    #expect(defaults1.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == "install_on_quit")
    #expect(defaults1.object(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) == nil)

    // When idle trigger already set silent_idle, quit must NOT overwrite it
    let defaults2 = ephemeralDefaults()
    let clock = MutableClock()
    let c2 = makeCoordinator(
      defaults: defaults2,
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false),
      clock: clock
    )
    c2.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {}
    await drainMainTasks()
    #expect(c2.silentInstallTriggered == true)
    c2.recordInstallOnQuitBeforeTerminationIfNeeded()
    #expect(c2.lastInstallSource == "silent_idle")
    #expect(defaults2.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == "silent_idle")
  }

  @Test("consumeSilentRelaunchSuppression honors 120s TTL and clears persisted marker")
  func silentRelaunchSuppressionTTL() {
    let clock = MutableClock()

    let freshDefaults = ephemeralDefaults()
    freshDefaults.set(
      clock.now.addingTimeInterval(-30).timeIntervalSince1970,
      forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp
    )
    let freshCoordinator = makeCoordinator(defaults: freshDefaults, clock: clock)
    #expect(freshCoordinator.consumeSilentRelaunchSuppression() == true)
    #expect(freshDefaults.object(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) == nil)

    let staleDefaults = ephemeralDefaults()
    staleDefaults.set(
      clock.now.addingTimeInterval(-121).timeIntervalSince1970,
      forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp
    )
    let staleCoordinator = makeCoordinator(defaults: staleDefaults, clock: clock)
    #expect(staleCoordinator.consumeSilentRelaunchSuppression() == false)
    #expect(staleDefaults.object(forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp) == nil)
  }

  // MARK: - Lever 1: Unified User Action Funnel

  @Test("requestUserUpdateAction shows parked confirmation alert and installs only on confirm")
  func unifiedFunnelParkedConfirmationBehavior() async {
    let defaults = ephemeralDefaults()
    let presenter = FakeConfirmationPresenter()
    var attendedChecks = 0
    let coordinator = makeCoordinator(
      defaults: defaults,
      idleProbe: FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false),
      confirmationPresenter: presenter,
      attendedCheck: { attendedChecks += 1 }
    )

    var parkedInstallCalls = 0
    coordinator.parkSilentInstall(versionString: "101", displayVersion: "2.1.0", isCriticalUpdate: false) {
      parkedInstallCalls += 1
    }

    // Later leaves parked update intact
    presenter.nextResult = false
    let cancelTask = coordinator.requestUserUpdateAction(source: "menu", mode: .checkForUpdates)
    await cancelTask?.value
    #expect(presenter.presentedVersions == ["2.1.0"])
    #expect(parkedInstallCalls == 0)
    #expect(attendedChecks == 0)
    #expect(coordinator.hasParkedSilentInstall == true)

    // Install and Relaunch invokes handler with menu source and holds parked record until cycle end
    presenter.nextResult = true
    let confirmTask = coordinator.requestUserUpdateAction(source: "menu", mode: .checkForUpdates)
    await confirmTask?.value
    #expect(presenter.presentedVersions == ["2.1.0", "2.1.0"])
    #expect(parkedInstallCalls == 1)
    #expect(attendedChecks == 0)
    #expect(coordinator.lastInstallSource == "menu")
    #expect(defaults.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == "menu")
    #expect(coordinator.silentInstallTriggered == true)
    #expect(coordinator.hasParkedSilentInstall == true)

    coordinator.handleUpdateCycleDidFinish()
    #expect(coordinator.hasParkedSilentInstall == false)
    #expect(coordinator.silentInstallTriggered == false)
  }

  @Test("confirmed parked install waits on waitUntilRelaunchIsSafe while work is in flight")
  func confirmedParkedInstallWaitsForWorkInFlight() async {
    let presenter = FakeConfirmationPresenter()
    presenter.nextResult = true
    let sleeper = FakeSleeper()
    let coordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false),
      confirmationPresenter: presenter,
      sleeper: sleeper
    )
    var workInFlight = true
    coordinator.workInFlightProvider = { workInFlight }

    var parkedInstallCalls = 0
    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {
      parkedInstallCalls += 1
    }

    let confirmTask = coordinator.requestUserUpdateAction(source: "menu", mode: .checkForUpdates)
    await sleeper.waitForDuration(.milliseconds(500))
    #expect(parkedInstallCalls == 0)

    workInFlight = false
    await sleeper.resumeWaiter(matching: .milliseconds(500))
    await confirmTask?.value
    #expect(parkedInstallCalls == 1)
    #expect(coordinator.lastInstallSource == "menu")
  }

  @Test("requestUserUpdateAction routes banner/menu/notification through parked handler when .available matches")
  func unifiedFunnelInstallAvailableWithParkedHandler() {
    for source in ["banner", "menu_update_item", "notification"] {
      let defaults = ephemeralDefaults()
      var attendedChecks = 0
      let coordinator = makeCoordinator(
        defaults: defaults,
        idleProbe: FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false),
        attendedCheck: { attendedChecks += 1 }
      )
      var parkedCalls = 0
      coordinator.parkSilentInstall(
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: false
      ) {
        parkedCalls += 1
      }
      // While parked silently with .none state, .installAvailable must refuse instead of acting on stale cues
      coordinator.requestUserUpdateAction(source: source, mode: .installAvailable)
      #expect(parkedCalls == 0)

      // Opting out surfaces .available for the matching parked update -> installAvailable invokes parked handler
      coordinator.setAutomaticallyInstallsUpdates(false)
      coordinator.requestUserUpdateAction(source: source, mode: .installAvailable)
      #expect(parkedCalls == 1)
      #expect(attendedChecks == 0)
      #expect(defaults.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == source)
    }
  }

  @Test("offeredDisplayVersion extracts identifier suffix and rejects unrecognized IDs")
  func offeredDisplayVersionExtraction() {
    #expect(
      UpdateNotificationPresenter.offeredDisplayVersion(
        fromRequestIdentifier: "com.enviouswispr.updateReady.2.1.0"
      ) == "2.1.0"
    )
    #expect(
      UpdateNotificationPresenter.offeredDisplayVersion(
        fromRequestIdentifier: "com.enviouswispr.updateReady."
      ) == ""
    )
    #expect(
      UpdateNotificationPresenter.offeredDisplayVersion(
        fromRequestIdentifier: "other.category.2.1.0"
      ) == ""
    )
    #expect(
      UpdateNotificationPresenter.offeredDisplayVersion(fromRequestIdentifier: "") == ""
    )
  }

  @Test("stale notification and mismatched banner version cannot trigger a different parked or available update")
  func staleNotificationAndMismatchedBannerVersionGuards() {
    let notifier = FakeNotifier()
    var attendedChecks = 0
    let coordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 0, activeDisplayAssertion: false),
      notifier: notifier,
      attendedCheck: { attendedChecks += 1 }
    )

    var parkedCalls = 0
    coordinator.parkSilentInstall(
      versionString: "102",
      displayVersion: "2.2.0",
      isCriticalUpdate: false
    ) {
      parkedCalls += 1
    }

    // 1. Version A notification tap while version B is silently parked (`service.state == .none`) is ignored
    notifier.onInstallVersionTapped?("2.1.0")
    notifier.onInstallVersionTapped?("")
    #expect(parkedCalls == 0)
    #expect(attendedChecks == 0)

    // 2. After opting out (`service.state == .available("102" / "2.2.0")`), mismatched notification/banner versions still fail
    coordinator.setAutomaticallyInstallsUpdates(false)
    notifier.onInstallVersionTapped?("2.1.0")
    notifier.onInstallVersionTapped?("")
    coordinator.handleBannerClicked(version: "101", isCritical: false, secondsVisible: 3)
    #expect(parkedCalls == 0)
    #expect(attendedChecks == 0)

    // 3. Matching notification ("2.2.0") invokes the parked handler cleanly
    notifier.onInstallVersionTapped?("2.2.0")
    #expect(parkedCalls == 1)
    #expect(attendedChecks == 0)

    // 4. Matching unparked banner ("103") triggers attendedCheck; mismatched banner ("101") does not
    coordinator.handleUpdateCycleDidFinish()
    coordinator.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: "103",
        displayVersion: "2.3.0",
        isCriticalUpdate: false
      )
    )
    coordinator.handleBannerClicked(version: "101", isCritical: false, secondsVisible: 2)
    #expect(attendedChecks == 0)
    coordinator.handleBannerClicked(version: "103", isCritical: false, secondsVisible: 2)
    #expect(attendedChecks == 1)
  }

  @Test("requestUserUpdateAction routes unparked installAvailable directly through service.installAction")
  func unifiedFunnelUnparkedRoutesToAttendedCheck() {
    let defaults = ephemeralDefaults()
    var attendedChecks = 0
    let coordinator = makeCoordinator(defaults: defaults, attendedCheck: { attendedChecks += 1 })
    coordinator.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: false
      )
    )

    coordinator.requestUserUpdateAction(source: "menu_update_item", mode: .installAvailable)
    #expect(attendedChecks == 1)
    #expect(coordinator.lastInstallSource == "menu_update_item")
    #expect(defaults.string(forKey: "com.enviouswispr.updateBanner.lastAttemptSource") == "menu_update_item")
  }

  // MARK: - Lever 2: 2+-Versions-Behind Prompting, Deferral & Skip

  @Test("versionsBehindCount counts distinct eligible items strictly > current and <= candidate without SemVer fallback")
  func versionsBehindCountingRules() {
    let coordinator = makeCoordinator(currentBundleVersion: "100")

    let count = coordinator.versionsBehindCount(
      currentVersion: "100",
      appcastVersions: ["99", "100", "101", "102", "102", "103"],
      selectedCandidateVersion: "102"
    )
    #expect(count == 2)

    let singleCount = coordinator.versionsBehindCount(
      currentVersion: "100",
      appcastVersions: ["100", "101"],
      selectedCandidateVersion: "101"
    )
    #expect(singleCount == 1)

    let emptyFeedCount = coordinator.versionsBehindCount(
      currentVersion: "100",
      appcastVersions: [],
      selectedCandidateVersion: "105"
    )
    #expect(emptyFeedCount == 0)
  }

  @Test("evaluateScheduledPrompt shows at launch <= 20s only when non-silent relaunch, awake, unlocked, not busy, and >= 2 behind")
  func evaluateScheduledPromptDecisionMatrix() {
    let clock = MutableClock()
    let defaults = ephemeralDefaults()
    let launchAt = clock.now
    let coordinator = makeCoordinator(
      defaults: defaults,
      idleProbe: FakeIdleProbe(idleSeconds: 5, activeDisplayAssertion: false),
      clock: clock,
      launchDate: launchAt,
      currentBundleVersion: "100"
    )

    // 1 version behind stays gentle
    let oneBehind = coordinator.evaluateScheduledPrompt(
      version: "101",
      isCritical: false,
      appcastVersions: ["100", "101"]
    )
    #expect(oneBehind == .gentleOnly)

    // 2 versions behind within 20s launch window shows immediately
    clock.now = launchAt.addingTimeInterval(15)
    let twoBehindAtLaunch = coordinator.evaluateScheduledPrompt(
      version: "102",
      isCritical: false,
      appcastVersions: ["100", "101", "102"]
    )
    #expect(twoBehindAtLaunch == .showNow)

    // Stamp last prompted -> subsequent check for same version becomes gentleOnly
    let safeToPresent = coordinator.confirmApprovedPromptPresentationIfSafe(
      version: "102",
      sessionInProgress: true
    )
    #expect(safeToPresent == true)
    #expect(defaults.string(forKey: UpdateCoordinator.kLastPromptedVersion) == "102")
    let alreadyPrompted = coordinator.evaluateScheduledPrompt(
      version: "102",
      isCritical: false,
      appcastVersions: ["100", "101", "102"]
    )
    #expect(alreadyPrompted == .gentleOnly)
  }

  @Test("silent relaunch suppresses immediate 2+-behind prompt within 20s launch window and defers until idle")
  func silentRelaunchDefersTwoVersionsBehindPromptWithinLaunchWindow() {
    let clock = MutableClock()
    let defaults = ephemeralDefaults()
    defaults.set(
      clock.now.addingTimeInterval(-10).timeIntervalSince1970,
      forKey: UpdateCoordinator.kSilentRelaunchPendingTimestamp
    )
    let coordinator = makeCoordinator(
      defaults: defaults,
      idleProbe: FakeIdleProbe(idleSeconds: 5, activeDisplayAssertion: false),
      clock: clock,
      launchDate: clock.now,
      currentBundleVersion: "100"
    )
    #expect(coordinator.consumeSilentRelaunchSuppression() == true)

    let decision = coordinator.evaluateScheduledPrompt(
      version: "102",
      isCritical: false,
      appcastVersions: ["100", "101", "102"]
    )
    #expect(decision == .deferUntilIdle)
    #expect(coordinator.pendingDeferredPromptVersion == "102")
  }

  @Test("deferred 2+-behind prompt waits while screen locked or busy and triggers check once awake, unlocked, idle >= 300s")
  func deferredTwoVersionsBehindPromptTriggersOnIdleUnlock() async {
    let clock = MutableClock()
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: false)
    let idleProbe = FakeIdleProbe(idleSeconds: 10, activeDisplayAssertion: false)
    let sleeper = FakeSleeper()
    let distributedCenter = NotificationCenter()
    let launchAt = clock.now
    clock.now = launchAt.addingTimeInterval(25)  // past 20s launch window

    let coordinator = makeCoordinator(
      probe: probe,
      idleProbe: idleProbe,
      clock: clock,
      sleeper: sleeper,
      distributedCenter: distributedCenter,
      launchDate: launchAt,
      currentBundleVersion: "100"
    )
    distributedCenter.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)

    let decision = coordinator.evaluateScheduledPrompt(
      version: "102",
      isCritical: false,
      appcastVersions: ["100", "101", "102"]
    )
    #expect(decision == .deferUntilIdle)
    await sleeper.waitForSleepCount(1)
    #expect(probe.backgroundCheckCount == 0)

    // Still locked even at idle >= 300s -> keeps waiting
    idleProbe.idleSeconds = 320
    await sleeper.resumeFirst()
    await sleeper.waitForSleepCount(2)
    #expect(probe.backgroundCheckCount == 0)

    // Screen unlocks -> resumes check
    distributedCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    await sleeper.resumeFirst()
    await Task.yield()
    #expect(probe.backgroundCheckCount == 1)
  }

  @Test("confirmApprovedPromptPresentationIfSafe rejects when screen locked, display asleep, busy, or session ended")
  func confirmApprovedPromptPresentationNextTurnSafety() {
    let defaults = ephemeralDefaults()
    var displayAsleep = true
    var screenLocked = false
    let coordinator = makeCoordinator(
      defaults: defaults,
      isDisplayAsleepProvider: { displayAsleep },
      isScreenLockedProvider: { screenLocked }
    )

    #expect(coordinator.confirmApprovedPromptPresentationIfSafe(version: "102", sessionInProgress: true) == false)
    displayAsleep = false
    screenLocked = true
    #expect(coordinator.confirmApprovedPromptPresentationIfSafe(version: "102", sessionInProgress: true) == false)
    screenLocked = false
    coordinator.extraBusyProvider = { true }
    #expect(coordinator.confirmApprovedPromptPresentationIfSafe(version: "102", sessionInProgress: true) == false)
    coordinator.extraBusyProvider = { false }
    #expect(coordinator.confirmApprovedPromptPresentationIfSafe(version: "102", sessionInProgress: false) == false)
    #expect(defaults.string(forKey: UpdateCoordinator.kLastPromptedVersion) == nil)

    #expect(coordinator.confirmApprovedPromptPresentationIfSafe(version: "102", sessionInProgress: true) == true)
    #expect(defaults.string(forKey: UpdateCoordinator.kLastPromptedVersion) == "102")
  }

  @Test("handleUserSkippedVersion clears matching .available state and ignores mismatched version")
  func userSkippedVersionClearsMatchingAvailable() {
    let coordinator = makeCoordinator()
    coordinator.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: "102",
        displayVersion: "2.2.0",
        isCriticalUpdate: false
      )
    )

    coordinator.handleUserSkippedVersion("101")
    #expect(coordinator.service.state != .none)

    coordinator.handleUserSkippedVersion("102")
    #expect(coordinator.service.state == .none)

    // Skip during .resolving clears persisted/state so resolving watchdog cannot restore .available
    coordinator.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: "104",
        displayVersion: "2.4.0",
        isCriticalUpdate: false
      )
    )
    coordinator.service.triggerInstall()
    #expect(coordinator.service.state == .resolving)
    coordinator.handleUserSkippedVersion("103")
    #expect(coordinator.service.state == .resolving)
    coordinator.handleUserSkippedVersion("104")
    #expect(coordinator.service.state == .none)
  }

  @Test("hardware display and lock snapshots seed at init and refresh on wake and presentation gate")
  func hardwareDisplayAndLockSnapshotRefreshLifecycle() {
    var displaySnapshot: Bool? = true
    var lockSnapshot: Bool? = true
    let workspaceCenter = NotificationCenter()
    let distributedCenter = NotificationCenter()
    let clock = MutableClock()
    let coordinator = makeCoordinator(
      idleProbe: FakeIdleProbe(idleSeconds: 350, activeDisplayAssertion: false),
      clock: clock,
      workspaceCenter: workspaceCenter,
      distributedCenter: distributedCenter,
      launchDate: clock.now,
      currentBundleVersion: "100",
      displayAsleepSnapshotReader: { displaySnapshot },
      screenLockedSnapshotReader: { lockSnapshot }
    )

    #expect(coordinator.isDisplayAsleep == true)
    #expect(coordinator.isScreenLocked == true)

    // System sleep followed by didWake with awake/unlocked snapshots refreshes state; nil preserves last known
    workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    displaySnapshot = false
    lockSnapshot = false
    workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(coordinator.isDisplayAsleep == false)
    #expect(coordinator.isScreenLocked == false)

    // Next-turn presentation check refreshes snapshots right before approving focus
    lockSnapshot = true
    #expect(
      coordinator.confirmApprovedPromptPresentationIfSafe(
        version: "102",
        sessionInProgress: true
      ) == false
    )
    #expect(coordinator.isScreenLocked == true)

    // Unknown snapshot (nil) retains previously known state
    lockSnapshot = nil
    displaySnapshot = nil
    workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(coordinator.isScreenLocked == true)
  }

  @Test("deferred 2+-behind offline check applies 900s retry backoff instead of stranding or spinning")
  func deferredPromptOfflineFailureAppliesRetryBackoff() async {
    let clock = MutableClock()
    let probe = FakePreferenceProbe(autoChecks: true, autoDownloads: false)
    let idleProbe = FakeIdleProbe(idleSeconds: 10, activeDisplayAssertion: false)
    let sleeper = FakeSleeper()
    let launchAt = clock.now
    clock.now = launchAt.addingTimeInterval(25)

    let coordinator = makeCoordinator(
      probe: probe,
      idleProbe: idleProbe,
      clock: clock,
      sleeper: sleeper,
      launchDate: launchAt,
      currentBundleVersion: "100"
    )

    #expect(
      coordinator.evaluateScheduledPrompt(
        version: "102",
        isCritical: false,
        appcastVersions: ["100", "101", "102"]
      ) == .deferUntilIdle
    )
    await sleeper.waitForSleepCount(1)

    // Become idle >= 300s -> triggers first check
    idleProbe.idleSeconds = 350
    await sleeper.resumeFirst()
    await drainMainTasks()
    #expect(probe.backgroundCheckCount == 1)

    // Simulate offline failure (`reachedFeed: false`): keeps pendingDeferredPromptVersion and sleeps backoff
    coordinator.handleUpdateCycleDidFinish(suppressedGentleDeferral: false, reachedFeed: false)
    #expect(coordinator.pendingDeferredPromptVersion == "102")
    await sleeper.waitForSleepCount(2)
    #expect(sleeper.recordedDurations[1] == .seconds(60))

    // Before 900s elapses, waking sleeper still waits instead of spinning
    clock.now = clock.now.addingTimeInterval(300)
    await sleeper.resumeFirst()
    await sleeper.waitForSleepCount(3)
    #expect(probe.backgroundCheckCount == 1)

    // After full 900s backoff, retry fires cleanly
    clock.now = clock.now.addingTimeInterval(600)
    await sleeper.resumeFirst()
    await drainMainTasks()
    #expect(probe.backgroundCheckCount == 2)

    // Reaching feed without further deferral clears pendingDeferredPromptVersion
    coordinator.handleUpdateCycleDidFinish(suppressedGentleDeferral: false, reachedFeed: true)
    #expect(coordinator.pendingDeferredPromptVersion == nil)
  }

  @Test("gentle deferral cycle finish preserves deferred idle watch while real cycle end cleans parked state")
  func updateCycleDidFinishCleanupRules() async {
    let sleeper = FakeSleeper()
    let idleProbe = FakeIdleProbe(idleSeconds: 5, activeDisplayAssertion: false)
    let coordinator = makeCoordinator(idleProbe: idleProbe, sleeper: sleeper)

    coordinator.parkSilentInstall(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    ) {}
    await sleeper.waitForSleepCount(1)

    coordinator.handleUpdateCycleDidFinish(suppressedGentleDeferral: true)
    #expect(coordinator.hasParkedSilentInstall == true)

    coordinator.handleUpdateCycleDidFinish(suppressedGentleDeferral: false)
    #expect(coordinator.hasParkedSilentInstall == false)
    #expect(coordinator.silentInstallTriggered == false)
  }
}
