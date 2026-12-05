@preconcurrency import AVFoundation
import EnviousWisprServices
import Foundation
import Testing

#if DEBUG

  /// Telemetry Bible Phase 3 (#1172): `refreshAccessibilityStatus()` emits a
  /// `permission.status context=changed` event on a real grant/revoke flip, at
  /// the detection points the app already runs (background poll / onboarding /
  /// launch / pre-record). The injected `accessibilityReader` drives the flip
  /// deterministically. Bodies are synchronous (set hook -> flip -> refresh ->
  /// read -> restore, no await), so the process-global `testEventHook` stays
  /// flake-immune per swift-patterns RULE: tests-no-process-global-mutable-delegate.
  @Suite("Permissions service permission.status", .serialized)
  struct PermissionsServiceTests {
    final class EventBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: [CapturedTelemetryEvent] = []
      func add(_ event: CapturedTelemetryEvent) { lock.withLock { stored.append(event) } }
      var events: [CapturedTelemetryEvent] { lock.withLock { stored } }
    }

    @MainActor
    @Test("revoke flip emits accessibility/denied/changed and re-arms the warning")
    func revokeEmitsAndRearms() {
      var granted = true
      let svc = PermissionsService(
        accessibilityReader: { granted }, flagStore: TestDefaults.permissionFlags())
      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarningDismissed == true)

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "permission.status" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      var edges = 0  // #4532 D3: the grant edge that installs the shortcut listener at once
      svc.onAccessibilityGranted = { edges += 1 }
      granted = false
      svc.refreshAccessibilityStatus()
      granted = true
      svc.simulated = .init(accessibility: false)
      svc.simulated = nil  // ending a simulation re-reads the real grant: no edge
      #expect(edges == 0)

      #expect(box.events.count == 1)
      let event = box.events.first
      #expect(event?.stringProps["permission"] == "accessibility")
      #expect(event?.stringProps["status"] == "denied")
      #expect(event?.stringProps["context"] == "changed")
      // Revocation re-arms the warning so it shows again.
      #expect(svc.accessibilityWarningDismissed == false)
    }

    @MainActor
    @Test("grant flip emits accessibility/granted/changed")
    func grantEmits() {
      var granted = false
      let svc = PermissionsService(
        accessibilityReader: { granted }, flagStore: TestDefaults.permissionFlags())

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "permission.status" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      // The press's own reader stays false until its prompt answers: the grant comes from the
      // prompt's result, not from the live read the press does first.
      var pressedTrusted = false
      let pressed = PermissionsService(
        accessibilityReader: { pressedTrusted },
        accessibilityPrompter: {
          pressedTrusted = true
          return true
        }, selfHeal: nil,
        flagStore: TestDefaults.permissionFlags())
      var edges = 0
      svc.onAccessibilityGranted = { edges += 1 }
      pressed.onAccessibilityGranted = { edges += 10 }
      granted = true
      svc.refreshAccessibilityStatus()
      svc.refreshAccessibilityStatus()  // a repeated true read is no second edge
      #expect(pressed.requestAccessibilityAccess())  // the Grant press answers trusted
      #expect(pressed.accessibilityGranted)
      #expect(edges == 11)

      // #4532: the prompt's answer is applied as one `changed` flip, then the press reports its
      // `request`.
      #expect(box.events.map { $0.stringProps["context"] } == ["changed", "changed", "request"])
      #expect(box.events.allSatisfy { $0.stringProps["status"] == "granted" })
    }

    @MainActor
    @Test("no state change emits nothing (idempotent)")
    func noChangeNoEmit() {
      let svc = PermissionsService(
        accessibilityReader: { true }, flagStore: TestDefaults.permissionFlags())
      svc.onAccessibilityGranted = { Issue.record("the initial granted read is not an edge") }

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "permission.status" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      // No flip: state stays granted across repeated refreshes.
      svc.refreshAccessibilityStatus()
      svc.refreshAccessibilityStatus()

      #expect(box.events.isEmpty)
    }

    @MainActor
    @Test(
      "accessibilityGrantedLive reflects a fresh grant the cache hasn't seen, with no side effect")
    func liveReadDivergesFromStaleCacheWithoutSideEffect() {
      // #1176 cloud Codex review r3: the onboarding-abandon posture must observe the
      // RESOLVED accessibility value, not the lagging cache.
      var live = false
      let svc = PermissionsService(
        accessibilityReader: { live }, flagStore: TestDefaults.permissionFlags())
      #expect(svc.accessibilityGranted == false)  // cached at init

      let box = EventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "permission.status" { box.add(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      live = true  // user grants in System Settings, before any poll refresh
      #expect(svc.accessibilityGrantedLive == true)  // live read sees it
      #expect(svc.accessibilityGranted == false)  // pure read did NOT mutate the cache
      #expect(box.events.isEmpty)  // and did NOT emit a flip event
    }

    @MainActor
    @Test("#4017: the live microphone read sees a grant the polled copy has not")
    func microphoneLiveRead() {
      var live: AVAuthorizationStatus = .denied
      let svc = PermissionsService(
        accessibilityReader: { true }, microphoneReader: { live }, flagStore: TestDefaults.permissionFlags())
      live = .authorized
      #expect(svc.microphoneStatus == .denied)
      #expect(svc.microphoneStatusLive == .authorized)
    }

    @MainActor
    @Test("#4017: the stored calendar status follows a refusal once refreshed")
    func calendarStatusRefreshes() {
      // The EnviousMeet page's Calendar row reads this property; a refusal from the
      // page's switch must show there, with the System Settings button.
      var live: CalendarAccess.Status = .notAsked
      let svc = PermissionsService(
        accessibilityReader: { true }, calendarReader: { live }, flagStore: TestDefaults.permissionFlags())
      #expect(svc.calendarStatus == .notAsked)
      live = .denied
      #expect(svc.calendarStatus == .notAsked)
      svc.refreshCalendarStatus()
      #expect(svc.calendarStatus == .denied)
    }

    // #2549: `requestMicrophoneAccessOrOpenSettings()` — the denied branch is
    // fully injectable and testable. The not-denied branch calls the real,
    // un-injectable `AVCaptureDevice.requestAccess` (a pre-existing limit of
    // `requestMicrophoneAccess()` this change does not alter), so it is not
    // exercised here — matches the existing untested shape of that call.
    @MainActor
    @Test("requestMicrophoneAccessOrOpenSettings opens System Settings when already denied")
    func deniedOpensSystemSettings() async {
      final class OpenedURLBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: URL?
        func set(_ url: URL) { lock.withLock { stored = url } }
        var opened: URL? { lock.withLock { stored } }
      }
      let box = OpenedURLBox()
      let svc = PermissionsService(
        microphoneReader: { .denied },
        openMicrophoneSettings: { box.set($0) },
        flagStore: TestDefaults.permissionFlags()
      )

      await svc.requestMicrophoneAccessOrOpenSettings()

      #expect(
        box.opened?.absoluteString
          == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    // #2549: runs the monitor loop for real (fast injected interval, no
    // mocked comparison logic) through the exact transition class two
    // cloud-review rounds found broken: a not-yet-authorized mic status
    // changing to a DIFFERENT not-yet-authorized status. Round 1's bug and
    // round 2's bug both collapsed the four real statuses to a yes/no
    // "authorized" flag somewhere in this loop, so a not-determined-to-denied
    // change looked like no change at all under either buggy version. This
    // test fails against both prior versions and only passes once the loop
    // compares the real status value, closing the class rather than the one
    // reported instance of it. Uses `CountWaiters` (Pipeline/TestSupport) to
    // park on the callback firing instead of polling real time.
    @MainActor
    @Test("permission monitor notices a change between two not-yet-authorized mic states")
    func monitorNoticesNotDeterminedToDeniedTransition() async {
      final class MicStatusBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: AVAuthorizationStatus = .notDetermined
        func set(_ status: AVAuthorizationStatus) { lock.withLock { stored = status } }
        var current: AVAuthorizationStatus { lock.withLock { stored } }
      }

      let micStatus = MicStatusBox()
      var observed: [AVAuthorizationStatus] = []
      var waiters = CountWaiters("permission-monitor-changes")
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { micStatus.current },
        permissionPollIntervalNanoseconds: 5_000_000,  // 5ms: fast, deterministic ticks
        flagStore: TestDefaults.permissionFlags()
      )
      svc.onPermissionChange = {
        observed.append(svc.microphoneStatus)
        waiters.notify(reached: observed.count)
      }

      func waitForChange(count: Int) async {
        if observed.count >= count { return }
        let id = UUID()
        let timeoutTask = Task {
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: fail fast if the monitor tick never fires
          waiters.resume(id: id)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          waiters.install(id: id, target: count, continuation)
        }
        timeoutTask.cancel()
      }

      svc.startMonitoring()
      micStatus.set(.denied)
      await waitForChange(count: 1)

      #expect(observed == [.denied])
      #expect(svc.microphoneStatus == .denied)

      micStatus.set(.authorized)
      await waitForChange(count: 2)

      #expect(observed == [.denied, .authorized])
    }
  }

  /// #4532 W1'': which Accessibility warning shows, and what Grant then does.
  ///
  /// Product Outcome: when this fails, a stuck dictation shortcut shows no warning, or the warning
  /// promises a restart that Grant does not do, or a dismissed warning never comes back.
  @Suite("Accessibility stuck warning (#4532)", .tags(.productOutcome), .serialized)
  @MainActor
  struct AccessibilityStuckWarningTests {
    typealias Harness = AccessibilitySmartGrantTests.Harness
    typealias Relauncher = AccessibilityRepairRelaunchTests.Relauncher

    /// #4532: when this fails, a denial seen outside the monitor (a listener retry, Grant's first
    /// read) leaves polling off, and a re-grant made in System Settings is never noticed.
    @Test("an observed denial resumes polling, so a re-grant outside the app is seen")
    func observedDenialResumesPolling() async {
      let h = Harness()
      h.trusted = true
      let svc = h.service(poll: 2_000_000, microphone: .authorized)  // both granted: no polling
      h.trusted = false
      svc.refreshAccessibilityStatus()  // the denial, read once from outside the monitor
      #expect(!svc.accessibilityGranted)
      h.trusted = true  // turned back on in System Settings; nobody else reads
      let reads = h.reads
      #expect(await h.wait({ h.reads }, reaches: reads + 1))  // the resumed monitor's tick
      #expect(svc.accessibilityGranted)
    }

    @Test("stuck shows the restart warning; a dismissal hides that episode only")
    func stuckWarningAndEpisodeDismissal() {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      let relauncher = Relauncher(svc)
      let dismissedBefore = svc.accessibilityWarningDismissed
      #expect(svc.accessibilityProblem == nil && svc.accessibilityWarning == nil)
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityWarning == .stuckWillRestart)
      #expect(svc.shouldShowAccessibilityWarning && svc.hasAccessibilityPermission)
      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarning == nil)  // the History banner hides
      #expect(svc.accessibilityProblem == .stuckWillRestart)  // Settings still offers Fix Now
      #expect(svc.menuAccessibilityWarning == .stuckWillRestart)  // the menu keeps warning
      #expect(svc.accessibilityWarningDismissed == dismissedBefore)  // the saved flag is untouched
      svc.setAccessibilityStuck(false)
      #expect(svc.accessibilityProblem == nil)
      svc.setAccessibilityStuck(true)  // a later episode warns again
      #expect(svc.accessibilityWarning == .stuckWillRestart)
      _ = svc.requestAccessibilityAccess()  // the wording matches the action: a restart request
      #expect(relauncher.commits.count == 1 && h.paneOpens == 0)
    }

    @Test("after the repair restart, or with no restart available, the warning says open settings")
    func paneOnlyWording() {
      let h = Harness()
      h.trusted = true
      h.flags.set(
        ["t": h.clock.timeIntervalSince1970, "id": UUID().uuidString],
        forKey: PermissionsService.healAfterRelaunchKey)
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.refreshOnLaunch()
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityWarning == .stuckOpensSettings)
      _ = svc.requestAccessibilityAccess()  // the wording matches the action: the pane only
      #expect(relauncher.commits.isEmpty && h.paneOpens == 1)
      svc.noteListenerInstalled()  // a real install re-arms the restart
      svc.setAccessibilityStuck(false)
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityWarning == .stuckWillRestart)

      let unwired = Harness()
      unwired.trusted = true
      let bare = unwired.service()  // no restart wired: Grant opens the pane
      bare.setAccessibilityStuck(true)
      #expect(bare.accessibilityWarning == .stuckOpensSettings)
      _ = bare.requestAccessibilityAccess()
      #expect(unwired.paneOpens == 1)
    }

    @Test("not allowed keeps the ordinary warning and its saved dismissal")
    func ordinaryPath() {
      let h = Harness()
      h.trusted = false
      let svc = h.service()
      #expect(svc.accessibilityProblem == .notAllowed)
      let expected: PermissionsService.AccessibilityWarning? =
        svc.accessibilityWarningDismissed ? nil : .notAllowed
      #expect(svc.accessibilityWarning == expected)
      #expect(svc.menuAccessibilityWarning == expected)
      #expect(!svc.hasAccessibilityPermission)
    }

    @Test("stuck cleared by a retry that reads Accessibility off: the not-allowed warning takes over")
    func stuckClearedByRevocationWarnsNotAllowed() {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityProblem == .stuckOpensSettings)  // no restart wired here
      h.trusted = false  // switched off; the next listener retry reads it and ends the streak
      svc.setAccessibilityStuck(false)
      #expect(svc.accessibilityProblem == .notAllowed)
      #expect(!svc.hasAccessibilityPermission)
    }

    @Test("a denial first seen by Grant re-arms a dismissed warning")
    func grantSeenDenialRearmsWarning() async {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      svc.dismissAccessibilityWarning()  // the saved not-allowed dismissal from an earlier outage
      defer { svc.resetAccessibilityWarningDismissal() }
      #expect(svc.accessibilityWarningDismissed)
      var menuRedraws = 0
      svc.onPermissionChange = { menuRedraws += 1 }
      h.trusted = false  // switched off; no poll has read it yet
      _ = svc.requestAccessibilityAccess()  // Smart Grant reads the denial first
      #expect(menuRedraws >= 1)  // the menu bar icon learns of it too
      #expect(!svc.accessibilityWarningDismissed)
      #expect(svc.accessibilityWarning == .notAllowed)
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
    }

    @Test("stuck shows no stuck wording when Grant cannot repair it (no repair, or simulated)")
    func stuckWordingFollowsGrantEligibility() {
      var prompts = 0
      let plain = PermissionsService(
        accessibilityReader: { true }, accessibilityPrompter: { prompts += 1; return true },
        selfHeal: nil,
        flagStore: TestDefaults.permissionFlags())
      plain.setAccessibilityStuck(true)
      #expect(plain.accessibilityProblem == nil && plain.menuAccessibilityWarning == nil)
      _ = plain.requestAccessibilityAccess()  // the ordinary prompt path, as no wording promised
      #expect(prompts == 1)

      let h = Harness()
      h.trusted = true
      let simulated = h.service()
      simulated.simulated = .init(accessibility: true)
      simulated.setAccessibilityStuck(true)
      #expect(simulated.accessibilityProblem == nil)
      simulated.simulated = nil
    }
  }

#endif
