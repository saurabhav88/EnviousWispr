@preconcurrency import AVFoundation
import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import os
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprLLM
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage

#if DEBUG

  @Suite("Permissions service permission.status", .serialized)
  struct PermissionsServiceTests {
    final class EventBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: [CapturedTelemetryEvent] = []
      func add(_ event: CapturedTelemetryEvent) { lock.withLock { stored.append(event) } }
      var events: [CapturedTelemetryEvent] { lock.withLock { stored } }
    }

    final class BoolBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: Bool
      private var reads = 0
      private var offMainGate: DispatchSemaphore?
      private var offMainEntered: BoundedWait.Signal?
      init(_ initial: Bool) { self.stored = initial }
      func set(_ value: Bool) { lock.withLock { stored = value } }
      /// Holds off-main reads before reading `stored` until `releaseOffMain()`, so a test can
      /// keep a triggered background refresh from racing a main-thread flip.
      func holdOffMain(entered: BoundedWait.Signal) {
        lock.withLock {
          offMainGate = DispatchSemaphore(value: 0)
          offMainEntered = entered
        }
      }
      func releaseOffMain() {
        let held: DispatchSemaphore? = lock.withLock {
          offMainEntered = nil
          defer { offMainGate = nil }
          return offMainGate
        }
        for _ in 0..<16 { held?.signal() }
      }
      func read() -> Bool {
        if !Thread.isMainThread {
          let (held, signal) = lock.withLock { (offMainGate, offMainEntered) }
          if let held {
            signal?.fire()
            _ = held.wait(timeout: .now() + 5)
          }
        }
        return lock.withLock {
          reads += 1
          return stored
        }
      }
      var readCount: Int { lock.withLock { reads } }
    }

    final class MicStatusBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: AVAuthorizationStatus
      private var reads = 0
      init(_ initial: AVAuthorizationStatus = .notDetermined) { self.stored = initial }
      func set(_ status: AVAuthorizationStatus) { lock.withLock { stored = status } }
      func read() -> AVAuthorizationStatus {
        lock.withLock {
          reads += 1
          return stored
        }
      }
      var readCount: Int { lock.withLock { reads } }
    }

    final class CalendarBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: CalendarAccess.Status
      init(_ initial: CalendarAccess.Status = .notAsked) { self.stored = initial }
      func set(_ status: CalendarAccess.Status) { lock.withLock { stored = status } }
      func read() -> CalendarAccess.Status { lock.withLock { stored } }
    }

    @MainActor
    @Test("revoke flip emits accessibility/denied/changed and re-arms the warning")
    func revokeEmitsAndRearms() async throws {
      struct TelemetryRecord: Equatable {
        let permission: String
        let status: String
        let context: String
      }
      let granted = BoolBox(true)
      var telemetry: [TelemetryRecord] = []
      let emitted = BoundedWait.Signal()
      let svc = PermissionsService(
        accessibilityReader: { granted.read() },
        emitTelemetry: { permission, status, context in
          telemetry.append(
            TelemetryRecord(permission: permission, status: status, context: context))
          emitted.fire()
        },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarningDismissed == true)
      var edges = 0  // #4532 D3: the grant edge that installs the shortcut listener at once
      svc.onAccessibilityGranted = { edges += 1 }

      granted.set(false)
      svc.refreshAccessibilityStatus()
      try await BoundedWait.until(emitted)
      svc.simulated = .init(accessibility: true)  // a simulated grant is never a real edge
      #expect(edges == 0)
      svc.simulated = nil
      await svc.refreshAccessibilityStatusAsync()  // the real value (still denied) returns
      #expect(edges == 0)

      #expect(
        telemetry
          == [
            TelemetryRecord(permission: "accessibility", status: "denied", context: "changed")
          ])
      #expect(svc.accessibilityWarningDismissed == false)
    }

    @MainActor
    @Test("grant flip emits accessibility/granted/changed")
    func grantEmits() async throws {
      struct TelemetryRecord: Equatable {
        let permission: String
        let status: String
        let context: String
      }
      let granted = BoolBox(false)
      var telemetry: [TelemetryRecord] = []
      let emitted = BoundedWait.Signal()
      let svc = PermissionsService(
        accessibilityReader: { granted.read() },
        emitTelemetry: { permission, status, context in
          telemetry.append(
            TelemetryRecord(permission: permission, status: status, context: context))
          emitted.fire()
        },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: false),
        flagStore: TestDefaults.permissionFlags())
      var edges = 0
      svc.onAccessibilityGranted = { edges += 1 }

      granted.set(true)
      svc.refreshAccessibilityStatus()
      try await BoundedWait.until(emitted)
      await svc.refreshAccessibilityStatusAsync()  // a repeated granted read is no second edge
      #expect(edges == 1)

      #expect(
        telemetry
          == [
            TelemetryRecord(permission: "accessibility", status: "granted", context: "changed")
          ])
    }

    @MainActor
    @Test("#4532: a Grant prompt that answers trusted is one grant edge and one request event")
    func grantPressAnsweredTrusted() {
      let trusted = BoolBox(false)
      var telemetry: [String] = []
      var edges = 0
      let svc = PermissionsService(
        accessibilityReader: { trusted.read() },
        accessibilityPrompter: {
          trusted.set(true)
          return true
        },
        emitTelemetry: { _, status, context in telemetry.append("\(status)/\(context)") },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: false),
        selfHeal: nil,
        flagStore: TestDefaults.permissionFlags())
      svc.onAccessibilityGranted = { edges += 1 }
      // The press reads live first (still untrusted), then the prompt's answer is applied.
      #expect(svc.requestAccessibilityAccess())
      #expect(svc.accessibilityGranted)
      #expect(edges == 1)
      #expect(telemetry == ["granted/request"])
    }

    @MainActor
    @Test("#4532: the first resolved Accessibility read is the launch state, not a grant edge")
    func firstResolvedReadIsNoEdge() async {
      let svc = PermissionsService(
        accessibilityReader: { true }, flagStore: TestDefaults.permissionFlags())
      svc.onAccessibilityGranted = { Issue.record("the initial granted read is not an edge") }
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityGranted)
    }

    @MainActor
    @Test("no state change emits nothing (idempotent)")
    func noChangeNoEmit() async {
      var telemetryCount = 0
      let svc = PermissionsService(
        accessibilityReader: { true },
        emitTelemetry: { _, _, _ in telemetryCount += 1 },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())

      svc.refreshAccessibilityStatus()
      svc.refreshAccessibilityStatus()
      // A real read after both triggers: a timed-out read would leave the count at zero too.
      #expect(await svc.refreshAccessibilityStatusAsync() == .value(true))
      _ = await svc.refreshCalendarStatusAsync()

      #expect(telemetryCount == 0)
    }

    @MainActor
    @Test(
      "resolvedAccessibilityGranted stays nil while unresolved and liveAccessibilityGranted has no telemetry side effect"
    )
    func resolvedAccessibilityUpdatesOffMainWithoutTelemetry() async {
      let live = BoolBox(false)
      var telemetryCount = 0
      let svc = PermissionsService(
        accessibilityReader: { live.read() },
        microphoneReader: { .authorized },
        calendarReader: { .granted },
        emitTelemetry: { _, _, _ in telemetryCount += 1 },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: false),
        flagStore: TestDefaults.permissionFlags())
      #expect(svc.accessibilityGranted == false)
      #expect(svc.resolvedAccessibilityGranted == false)

      live.set(true)
      #expect(svc.accessibilityGranted == false)
      let outcome = await svc.liveAccessibilityGranted(deadline: .now + .seconds(2))
      #expect(outcome == .value(true))
      // Non-publishing live query leaves cached snapshot and telemetry unchanged; refresh publishes it.
      #expect(svc.accessibilityGranted == false)
      #expect(svc.resolvedAccessibilityGranted == false)
      #expect(telemetryCount == 0)

      final class ChangeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var result: Bool?

        func complete(_ value: Bool) {
          let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard result == nil else { return nil }
            result = value
            let pending = continuation
            continuation = nil
            return pending
          }
          cont?.resume(returning: value)
        }

        func wait() async -> Bool {
          await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let existing: Bool? = lock.withLock {
              if let result { return result }
              continuation = cont
              return nil
            }
            if let existing { cont.resume(returning: existing) }
          }
        }
      }

      let changeBox = ChangeBox()
      svc.onPermissionChange = { changeBox.complete(true) }
      svc.refreshAccessibilityStatus()
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: DispatchTime.now() + 2) {
        changeBox.complete(false)
      }
      let updated = await changeBox.wait()
      #expect(updated)
      #expect(svc.accessibilityGranted == true)
      #expect(svc.resolvedAccessibilityGranted == true)
      #expect(telemetryCount == 1)
    }

    @MainActor
    @Test("#4017: the live microphone read sees a grant the polled copy has not")
    func microphoneLiveRead() async {
      let live = MicStatusBox(.denied)
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { live.read() },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .denied, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      live.set(.authorized)
      #expect(svc.microphoneStatus == .denied)
      #expect(svc.cachedMicrophoneAuthorized == false)
      #expect(await svc.liveMicrophoneStatus() == .value(.authorized))
      #expect(svc.cachedMicrophoneAuthorized == false)
      #expect(await svc.refreshMicrophoneStatusAsync() == .value(.authorized))
      #expect(svc.cachedMicrophoneAuthorized == true)
      #expect(svc.cachedMicrophoneNeedsAsking == false)
    }

    @MainActor
    @Test("#4017: the stored calendar status follows a refusal once refreshed")
    func calendarStatusRefreshes() async {
      let live = CalendarBox(.notAsked)
      let svc = PermissionsService(
        accessibilityReader: { true },
        calendarReader: { live.read() },
        initialSnapshot: PermissionsService.Snapshot(
          calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      #expect(svc.calendarStatus == .notAsked)
      live.set(.denied)
      #expect(svc.calendarStatus == .notAsked)
      await svc.refreshCalendarStatusAsync()
      #expect(svc.calendarStatus == .denied)
    }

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
        accessibilityReader: { true },
        microphoneReader: { .denied },
        openMicrophoneSettings: { box.set($0) },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())

      await svc.requestMicrophoneAccessOrOpenSettings()

      #expect(
        box.opened?.absoluteString
          == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    @MainActor
    @Test("permission monitor notices a change between two not-yet-authorized mic states")
    func monitorNoticesNotDeterminedToDeniedTransition() async {
      let micStatus = MicStatusBox(.notDetermined)
      var observed: [AVAuthorizationStatus] = []
      var waiters = CountWaiters("permission-monitor-changes")
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { micStatus.read() },
        calendarReader: { .granted },
        permissionPollIntervalNanoseconds: 5_000_000,
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .notDetermined, calendarStatus: .granted, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      svc.onPermissionChange = {
        observed.append(svc.microphoneStatus)
        waiters.notify(reached: observed.count)
      }

      func waitForChange(count: Int) async {
        if observed.count >= count { return }
        let id = UUID()
        let timeoutTask = Task {
          try? await Task.sleep(for: .seconds(5))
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

    // #4973 / #4974: activation refresh (`refreshCalendarStatus` / `refreshAccessibilityStatus`)
    // and menu-bar status (`cachedMicrophonePermissionIsDenied`) must never block `@MainActor` when
    // EventKit / TCC / AVCapture readers stall. Fails on pre-fix `origin/main` because all three
    // paths execute the reader closure synchronously on `@MainActor`.
    @MainActor
    @Test("blocked TCC/EventKit/AVCapture readers never block @MainActor on refresh or menu-bar reads")
    func blockedReadersDoNotBlockMainActor() async {
      final class BlockingGate: @unchecked Sendable {
        private let lock = NSLock()
        private let releaseSemaphore = DispatchSemaphore(value: 0)
        private var armed = false
        private var waitTimedOut = false

        func arm() { lock.withLock { armed = true } }
        func disarmAndRelease() {
          lock.withLock { armed = false }
          for _ in 0..<8 { releaseSemaphore.signal() }
        }

        func blockIfArmed() {
          let shouldBlock = lock.withLock { armed }
          guard shouldBlock else { return }
          if releaseSemaphore.wait(timeout: .now() + 2) == .timedOut {
            lock.withLock { waitTimedOut = true }
          }
        }

        var didTimeOut: Bool { lock.withLock { waitTimedOut } }
      }

      let gate = BlockingGate()
      let svc = PermissionsService(
        accessibilityReader: {
          gate.blockIfArmed()
          return true
        },
        microphoneReader: {
          gate.blockIfArmed()
          return .denied
        },
        calendarReader: {
          gate.blockIfArmed()
          return .granted
        },
        flagStore: TestDefaults.permissionFlags())
      defer { gate.disarmAndRelease() }

      gate.arm()
      let watchdog = DispatchQueue(label: "test.permissions.watchdog")
      watchdog.asyncAfter(deadline: .now() + .milliseconds(150)) {
        gate.disarmAndRelease()
      }

      let startedAt = ContinuousClock.now
      svc.refreshCalendarStatus()
      svc.refreshAccessibilityStatus()
      _ = svc.cachedMicrophonePermissionIsDenied
      let elapsed = ContinuousClock.now - startedAt

      #expect(!gate.didTimeOut)
      #expect(
        elapsed < .milliseconds(100),
        "@MainActor stalled for \(elapsed) while permission readers were blocked")
    }

    @MainActor
    @Test("launch hydration stays non-blocking and suppresses warnings until resolved")
    func unresolvedLaunchSuppressesWarningsUntilResolved() async throws {
      let axSem = DispatchSemaphore(value: 0)
      let micSem = DispatchSemaphore(value: 0)
      let axEntered = BoundedWait.Signal()
      let releaseSignal = BoundedWait.Signal()

      let svc = PermissionsService(
        accessibilityReader: {
          axEntered.fire()
          _ = axSem.wait(timeout: .now() + 2)
          return false
        },
        microphoneReader: {
          _ = micSem.wait(timeout: .now() + 2)
          return .denied
        },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())
      defer {
        axSem.signal()
        micSem.signal()
      }

      svc.onPermissionChange = {
        if svc.resolvedAccessibilityGranted != nil {
          releaseSignal.fire()
        }
      }

      try await BoundedWait.until(axEntered)
      #expect(svc.resolvedAccessibilityGranted == nil)
      #expect(svc.resolvedMicrophoneStatus == nil)
      #expect(svc.shouldShowAccessibilityWarning == false)

      axSem.signal()
      try await BoundedWait.until(releaseSignal)
      #expect(svc.resolvedAccessibilityGranted == false)
      #expect(svc.shouldShowAccessibilityWarning == true)
      #expect(svc.resolvedMicrophoneStatus == nil)
      micSem.signal()
    }

    @MainActor
    @Test("coalesced single-flight lane collapses repeated triggers while one read is occupied")
    func coalescedSingleFlightCollapsesBurst() async throws {
      final class CountBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        func increment() -> Int {
          lock.withLock {
            stored += 1
            return stored
          }
        }
        var current: Int { lock.withLock { stored } }
      }
      let releaseSem = DispatchSemaphore(value: 0)
      let entered = BoundedWait.Signal()
      let box = CalendarBox(.notAsked)
      let calls = CountBox()

      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { .authorized },
        calendarReader: {
          let callNumber = calls.increment()
          if callNumber == 1 {
            entered.fire()
            _ = releaseSem.wait(timeout: .now() + 2)
          }
          return box.read()
        },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      defer { for _ in 0..<4 { releaseSem.signal() } }

      svc.refreshCalendarStatus()
      try await BoundedWait.until(entered)

      box.set(.granted)
      svc.refreshCalendarStatus()
      svc.refreshCalendarStatus()
      svc.refreshCalendarStatus()
      releaseSem.signal()

      await svc.refreshCalendarStatusAsync()
      let totalCalls = calls.current
      #expect(totalCalls <= 3)
      #expect(svc.calendarStatus == .granted)
    }

    @MainActor
    @Test("requestCalendarAccess calls prompt once, waits bounded read, and returns .unavailable on stall")
    func calendarPromptBoundsPostRead() async throws {
      let promptCalls = BoolBox(false)
      let releaseSem = DispatchSemaphore(value: 0)
      let blockedSvc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { .authorized },
        calendarReader: {
          _ = releaseSem.wait(timeout: .now() + 2)
          return .granted
        },
        calendarRequester: {
          promptCalls.set(true)
          return false
        },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      defer { for _ in 0..<4 { releaseSem.signal() } }

      let outcome = await blockedSvc.requestCalendarAccess(bound: .milliseconds(50))
      #expect(promptCalls.read() == true)
      #expect(outcome == .unavailable)
      #expect(blockedSvc.calendarStatus == .notAsked)
    }

    @MainActor
    @Test("requestMicrophoneAccessOrOpenSettings opens Settings on timeout without prompting and does nothing when cancelled")
    func micSettingsActionDoesNotMisrouteOnTimeout() async {
      let releaseSem = DispatchSemaphore(value: 0)
      let opened = BoolBox(false)
      let requested = BoolBox(false)

      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: {
          _ = releaseSem.wait(timeout: .now() + 2)
          return .denied
        },
        microphoneRequester: {
          requested.set(true)
          return false
        },
        openMicrophoneSettings: { _ in opened.set(true) },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      defer {
        releaseSem.signal()
        releaseSem.signal()
      }

      // When cancelled before completion, neither prompts nor opens Settings.
      let task = Task { @MainActor in
        await svc.requestMicrophoneAccessOrOpenSettings(bound: .seconds(1))
      }
      task.cancel()
      await task.value
      #expect(opened.read() == false)
      #expect(requested.read() == false)

      // When the live read stalls (.unavailable), opens System Settings directly for user recovery
      // without invoking a system permission prompt.
      await svc.requestMicrophoneAccessOrOpenSettings(bound: .milliseconds(40))
      #expect(opened.read() == true)
      #expect(requested.read() == false)
    }

    @MainActor
    @Test("partial DEBUG simulated override keeps non-overridden domain synced and restores real on clear")
    func partialSimulationUpdatesRealAndRestoresOnClear() async throws {
      let micBox = MicStatusBox(.denied)
      let axBox = BoolBox(false)
      let svc = PermissionsService(
        accessibilityReader: { axBox.read() },
        microphoneReader: { micBox.read() },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .denied, calendarStatus: .notAsked, accessibilityGranted: false),
        flagStore: TestDefaults.permissionFlags())

      // Override only microphone; accessibility stays real/un-overridden.
      svc.simulated = PermissionsService.SimulatedPermissions(microphone: .authorized, accessibility: nil)
      #expect(svc.microphoneStatus == .authorized)
      #expect(svc.accessibilityGranted == false)

      let changed = BoundedWait.Signal()
      svc.onPermissionChange = {
        if svc.accessibilityGranted { changed.fire() }
      }
      axBox.set(true)
      svc.refreshAccessibilityStatus()
      try await BoundedWait.until(changed)
      #expect(svc.accessibilityGranted == true)
      #expect(svc.microphoneStatus == .authorized)

      // Clearing simulation immediately restores real microphone (.denied).
      svc.simulated = nil
      #expect(svc.microphoneStatus == .denied)
    }

    @MainActor
    @Test("afterInitialDictationSnapshot skips emission past deadline when launch resolution stays wedged")
    func afterInitialDictationSnapshotSkipsOnDeadline() async throws {
      let releaseSem = DispatchSemaphore(value: 0)
      let svc = PermissionsService(
        accessibilityReader: {
          _ = releaseSem.wait(timeout: .now() + 2)
          return true
        },
        microphoneReader: {
          _ = releaseSem.wait(timeout: .now() + 2)
          return .authorized
        },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())
      defer {
        releaseSem.signal()
        releaseSem.signal()
      }

      var emitted = false
      svc.afterInitialDictationSnapshot(deadline: .now + .milliseconds(30)) {
        emitted = true
      }
      try? await Task.sleep(for: .milliseconds(80))
      #expect(emitted == false)
    }

    @MainActor
    @Test("afterInitialDictationSnapshot runs only after launch AX dismissal reset completes")
    func afterInitialDictationSnapshotWaitsForLaunchAXDismissalReset() async throws {
      let axSem = DispatchSemaphore(value: 0)
      let axEntered = BoundedWait.Signal()
      let emitted = BoundedWait.Signal()

      let svc = PermissionsService(
        accessibilityReader: {
          axEntered.fire()
          _ = axSem.wait(timeout: .now() + 2)
          return false
        },
        microphoneReader: { .authorized },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())
      defer { axSem.signal() }

      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarningDismissed == true)

      svc.refreshOnLaunch()
      var observedDismissedAtEmit: Bool?
      svc.afterInitialDictationSnapshot(deadline: .now + .seconds(2)) {
        observedDismissedAtEmit = svc.accessibilityWarningDismissed
        emitted.fire()
      }

      try await BoundedWait.until(axEntered)
      #expect(observedDismissedAtEmit == nil)
      axSem.signal()

      try await BoundedWait.until(emitted)
      #expect(observedDismissedAtEmit == false)
    }

    @MainActor
    @Test("MenuBarController.updateIcon stays non-blocking when microphone/accessibility readers stall (#4974)")
    func menuBarUpdateIconStaysNonBlockingWhenReadersStall() {
      _ = NSApplication.shared
      let sem = DispatchSemaphore(value: 0)
      defer {
        for _ in 0..<6 { sem.signal() }
      }
      let permissions = PermissionsService(
        accessibilityReader: {
          _ = sem.wait(timeout: .now() + 2)
          return true
        },
        microphoneReader: {
          _ = sem.wait(timeout: .now() + 2)
          return .denied
        },
        calendarReader: { .granted },
        flagStore: TestDefaults.permissionFlags())

      let defaults = TestDefaults.suite("ew.tests.4974.menubar.\(UUID().uuidString)")!
      let settings = SettingsManager(defaults: defaults)
      let asrManager = ASRManager(
        engineMutationScope: .alwaysAllowedForTesting,
        parakeetSelection: ParakeetSelectionProvider())
      let audioCapture: any AudioCaptureInterface = RouterTestAudioCapture()
      let store = TranscriptStore(
        directory: TestTemporaryDirectory.url.appendingPathComponent(
          "permissions-menubar-\(UUID().uuidString)"))
      let liveRecordingState = LiveRecordingState(
        drivers: DictationDriverRoster(
          parakeet: DictationRuntimeFixtures.makeParakeetDriver(
            audioCapture: audioCapture, asrManager: asrManager, store: store),
          whisper: DictationRuntimeFixtures.makeWhisperPipeline(
            audioCapture: audioCapture, store: store)),
        audioCapture: audioCapture, asrManager: asrManager)
      let backendMetadata = BackendMetadata(
        settings: settings,
        llmDiscovery: LLMModelDiscoveryCoordinator(
          keychainManager: KeychainManager(), discoverModels: { _, _ in [] }),
        cloudModelList: { nil },
        activeModelLoaded: { false },
        parakeetModelLabel: { "Parakeet v3" })
      let sparkle = SparkleUpdateController(
        holder: UpdateCoordinatorHolder(),
        updateDialogPresenter: RecordingUpdateDialogPresenter(),
        bundleVersionProvider: { "v-test" },
        updaterFactory: SparkleUpdaterFactory { _, _ in nil })
      let controller = MenuBarController(
        liveRecordingState: liveRecordingState,
        backendMetadata: backendMetadata,
        sparkleUpdateController: sparkle,
        settings: settings,
        permissions: permissions,
        actions: MenuBarActions(
          addSelectedWord: { _, _ in },
          continueOnboarding: {},
          openMainWindow: {},
          openHelpCenter: {},
          microphoneChoices: { [] },
          chooseMicrophone: { _ in },
          openTranscribeFile: {},
          openPermissions: {},
          polishSetupWarning: { nil },
          openAIPolish: { _ in },
          toggleRecording: {},
          meetingPhase: { .idle },
          requestMeetingStart: {},
          stopMeeting: {},
          meetingMenuFacts: { nil },
          showMeeting: { _ in },
          quit: {},
          lastDictation: { nil },
          pasteLastDictation: { _, _ in },
          polishDownload: { nil },
          openAIPolishForDownload: {},
          resumePolishDownload: { _ in },
          performRecoveryDiscard: { _ in },
          overlayCard: { nil },
          performOverlayCardAction: { _, _ in }))

      let startedAt = ContinuousClock.now
      controller.updateIcon()
      let elapsed = ContinuousClock.now - startedAt

      #expect(elapsed < .milliseconds(100))
    }

    @MainActor
    @Test("requestMicrophoneAccess grant is not downgraded by a lagging .notDetermined OS read")
    func micPromptGrantNotDowngradedByLaggingNotDeterminedRead() async {
      let micBox = MicStatusBox(.notDetermined)
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { micBox.read() },
        microphoneRequester: { true },
        emitTelemetry: { _, _, _ in },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())

      let granted = await svc.requestMicrophoneAccess()
      #expect(granted == true)
      #expect(svc.microphoneStatus == .authorized)

      // Post-prompt OS status read still reports `.notDetermined` briefly: must stay `.authorized`.
      await svc.refreshMicrophoneStatusAsync()
      #expect(svc.microphoneStatus == .authorized)

      // A later conclusive status (`.denied`) supersedes the prompt confirmation cleanly.
      micBox.set(.denied)
      await svc.refreshMicrophoneStatusAsync()
      #expect(svc.microphoneStatus == .denied)
    }

    @MainActor
    @Test("afterInitialDictationSnapshot enforces waiter deadline at resolution even before timer fires")
    func afterInitialDictationSnapshotEnforcesDeadlineAtCompletion() async throws {
      let axSem = DispatchSemaphore(value: 0)
      let axEntered = BoundedWait.Signal()
      let svc = PermissionsService(
        accessibilityReader: {
          axEntered.fire()
          _ = axSem.wait(timeout: .now() + 2)
          return true
        },
        microphoneReader: { .authorized },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())
      defer { axSem.signal() }

      let resolved = BoundedWait.Signal()
      svc.onPermissionChange = {
        if svc.resolvedAccessibilityGranted != nil { resolved.fire() }
      }

      try await BoundedWait.until(axEntered)
      await svc.refreshMicrophoneStatusAsync()

      var emitted = false
      // Register a 40ms deadline, release the AX read immediately so its @MainActor completion
      // queues at ~t=1ms (well before the 40ms expiry timer), and hold @MainActor for 60ms so the
      // already-queued completion executes at ~t=60ms > deadline while the waiter is still active.
      svc.afterInitialDictationSnapshot(deadline: .now + .milliseconds(40)) {
        emitted = true
      }

      @MainActor
      func blockMainActorPastDeadline() {
        Thread.sleep(forTimeInterval: 0.06)
      }

      axSem.signal()
      blockMainActorPastDeadline()
      // A busy Mac can bring the answer late: wait for the service to report it, not for a time.
      try await BoundedWait.until(resolved)
      #expect(svc.resolvedAccessibilityGranted == true)
      #expect(emitted == false)
    }

    @MainActor
    @Test("requestCalendarAccess honors confirmed true grant even when status read stalls or lags .notAsked")
    func calendarPromptHonorsConfirmedGrantEvenWhenReadStalls() async throws {
      let releaseSem = DispatchSemaphore(value: 0)
      let firstReadEntered = BoundedWait.Signal()
      let blockFirstRead = BoolBox(true)
      let stalledNotAskedReturned = BoolBox(false)
      let calBox = CalendarBox(.notAsked)
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { .authorized },
        calendarReader: {
          if blockFirstRead.read() {
            firstReadEntered.fire()
            _ = releaseSem.wait(timeout: .now() + 2)
          }
          let status = calBox.read()
          if status == .notAsked {
            stalledNotAskedReturned.set(true)
          }
          return status
        },
        calendarRequester: { true },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true),
        flagStore: TestDefaults.permissionFlags())
      defer { releaseSem.signal() }

      let outcome = await svc.requestCalendarAccess(bound: .milliseconds(40))
      #expect(outcome == .value(.granted))
      #expect(svc.calendarStatus == .granted)

      // Unblock the stalled `.notAsked` read and require the service to return `.value(.notAsked)`
      // (proving `applyCalendarResult(.notAsked)` ran without timing out) while keeping `.granted`.
      try await BoundedWait.until(firstReadEntered)
      blockFirstRead.set(false)
      releaseSem.signal()
      let notAskedOutcome = await svc.refreshCalendarStatusAsync()
      #expect(stalledNotAskedReturned.read())
      #expect(notAskedOutcome == .value(.notAsked))
      #expect(svc.calendarStatus == .granted)

      // A later conclusive revocation (`.denied`) supersedes the confirmed grant.
      calBox.set(.denied)
      let deniedOutcome = await svc.refreshCalendarStatusAsync()
      #expect(deniedOutcome == .value(.denied))
      #expect(svc.calendarStatus == .denied)
    }

    @MainActor
    @Test("requestAccessibilityAccess notifies menu bar immediately when prompt finds a grant")
    func accessibilityPromptNotifiesMenuBarOnGrant() {
      let svc = PermissionsService(
        accessibilityReader: { false },
        accessibilityPrompter: { true },
        emitTelemetry: { _, _, _ in },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: false),
        flagStore: TestDefaults.permissionFlags())
      var notified = 0
      svc.onPermissionChange = { notified += 1 }

      let granted = svc.requestAccessibilityAccess()
      #expect(granted == true)
      #expect(svc.accessibilityGranted == true)
      #expect(notified == 1)
    }

    @MainActor
    @Test("openMicrophoneSettingsPane opens System Settings without blocking while unresolved")
    func openMicrophoneSettingsPaneWorksWhenUnresolved() {
      let sem = DispatchSemaphore(value: 0)
      var openedURL: URL?
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: {
          _ = sem.wait(timeout: .now() + 2)
          return .denied
        },
        openMicrophoneSettings: { openedURL = $0 },
        calendarReader: { .notAsked },
        flagStore: TestDefaults.permissionFlags())
      defer { sem.signal() }

      #expect(svc.resolvedMicrophoneStatus == nil)
      svc.openMicrophoneSettingsPane()
      #expect(
        openedURL?.absoluteString
          == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    @MainActor
    @Test("liveMicrophoneStatus and liveAccessibilityGranted do not mutate refresh caches or notifications")
    func liveQueriesDoNotMutateCacheOrTelemetry() async {
      let axBox = BoolBox(true)
      let micBox = MicStatusBox(.authorized)
      let svc = PermissionsService(
        accessibilityReader: { axBox.read() },
        microphoneReader: { micBox.read() },
        calendarReader: { .notAsked },
        emitTelemetry: { _, _, _ in Issue.record("live query must not emit telemetry") },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: false))
      var notifications = 0
      svc.onPermissionChange = { notifications += 1 }
      svc.dismissAccessibilityWarning()

      let axOutcome = await svc.liveAccessibilityGranted()
      let micOutcome = await svc.liveMicrophoneStatus()
      let deniedOutcome = await svc.liveMicrophonePermissionIsDenied()
      let askOutcome = await svc.liveMicrophoneNeedsAsking()

      #expect(axOutcome == .value(true))
      #expect(micOutcome == .value(.authorized))
      #expect(deniedOutcome == .value(false))
      #expect(askOutcome == .value(false))
      #expect(svc.accessibilityGranted == false, "live query must not publish into cache")
      #expect(svc.microphoneStatus == .notDetermined, "live query must not publish into cache")
      #expect(svc.accessibilityWarningDismissed == true)
      #expect(notifications == 0)
    }

    @MainActor
    @Test("liveMicrophoneStatus masks lagging .notDetermined after confirmed microphone grant")
    func liveMicrophoneMasksLagAfterConfirmedGrant() async {
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { .notDetermined },
        microphoneRequester: { true },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: true))

      let granted = await svc.requestMicrophoneAccess()
      #expect(granted == true)
      #expect(await svc.liveMicrophoneStatus() == .value(.authorized))
      #expect(await svc.liveMicrophoneNeedsAsking() == .value(false))
      #expect(await svc.liveMicrophonePermissionIsDenied() == .value(false))
      #expect(await svc.refreshMicrophoneStatusAsync() == .value(.authorized))
      #expect(svc.microphoneStatus == .authorized)
      #expect(svc.cachedMicrophoneAuthorized == true)
      #expect(svc.cachedMicrophoneNeedsAsking == false)
    }

    @MainActor
    @Test("live queries return .unavailable when blocked reader exceeds deadline and .cancelled on cancel")
    func liveQueriesReturnUnavailableOnTimeoutAndCancelledOnCancel() async throws {
      let sem = DispatchSemaphore(value: 0)
      let entered = BoundedWait.Signal()
      let svc = PermissionsService(
        accessibilityReader: {
          entered.fire()
          _ = sem.wait(timeout: .now() + 2)
          return true
        },
        microphoneReader: {
          _ = sem.wait(timeout: .now() + 2)
          return .authorized
        },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
      defer {
        sem.signal()
        sem.signal()
      }

      let timeoutOutcome = await svc.liveAccessibilityGranted(deadline: .now + .milliseconds(40))
      #expect(timeoutOutcome == .unavailable)
      try await BoundedWait.until(entered)

      let cancelledTask = Task { @MainActor in
        await svc.liveMicrophonePermissionIsDenied(deadline: .now + .seconds(2))
      }
      cancelledTask.cancel()
      let cancelledOutcome = await cancelledTask.value
      #expect(cancelledOutcome == .cancelled)
    }

    @MainActor
    @Test("live queries honor simulated overrides, cancellation, and expired deadline on fast path")
    func liveQueriesSimulatedFastPathAndGenerationCheck() async {
      let sem = DispatchSemaphore(value: 0)
      let entered = BoundedWait.Signal()
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: {
          entered.fire()
          _ = sem.wait(timeout: .now() + 2)
          return .denied
        },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
      defer { sem.signal() }

      svc.simulated = .init(microphone: .denied, accessibility: true)
      #expect(await svc.liveMicrophonePermissionIsDenied() == .value(true))
      #expect(await svc.liveAccessibilityGranted() == .value(true))
      #expect(await svc.liveMicrophoneStatus(deadline: .now - .milliseconds(10)) == .unavailable)
      svc.simulated = nil
      #expect(await svc.refreshMicrophoneStatusAsync(deadline: .now - .milliseconds(10)) == .unavailable)
      #expect(svc.microphoneStatus == .authorized, ".unavailable must never overwrite cached status")

      let preCancelled = Task { @MainActor in
        await Task.yield()
        return await svc.liveMicrophoneStatus()
      }
      preCancelled.cancel()
      #expect(await preCancelled.value == .cancelled)

      let preCancelledRefresh = Task { @MainActor in
        await Task.yield()
        return await svc.refreshMicrophoneStatusAsync()
      }
      preCancelledRefresh.cancel()
      #expect(await preCancelledRefresh.value == .cancelled)

      // Separate un-simulated instance so switching `simulated` during an in-flight read does not
      // contend with a prior `simulated = nil` -> `refreshAllStatuses()` cycle.
      let sem2 = DispatchSemaphore(value: 0)
      let entered2 = BoundedWait.Signal()
      let svc2 = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: {
          entered2.fire()
          _ = sem2.wait(timeout: .now() + 2)
          return .denied
        },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
      defer { sem2.signal() }

      let inFlight = Task { @MainActor in
        await svc2.liveMicrophoneStatus(deadline: .now + .seconds(2))
      }
      try? await BoundedWait.until(entered2)
      svc2.simulated = .init(microphone: .authorized, accessibility: true)
      sem2.signal()
      #expect(await inFlight.value == .value(.authorized))
    }

    @MainActor
    @Test("publishing waiter waits for trailing read when onPublish invalidates the lane")
    func publishingWaiterDoesNotReceiveStaleValueWhenOnPublishInvalidates() async throws {
      let sem1 = DispatchSemaphore(value: 0)
      let entered1 = BoundedWait.Signal()
      let calls = OSAllocatedUnfairLock(initialState: 0)
      let svc = PermissionsService(
        accessibilityReader: {
          let call = calls.withLock { count -> Int in
            count += 1
            return count
          }
          if call == 1 {
            entered1.fire()
            _ = sem1.wait(timeout: .now() + 2)
            return false
          }
          if call == 2 {
            return false
          }
          return true
        },
        microphoneReader: { .authorized },
        accessibilityPrompter: { true },
        calendarReader: { .notAsked },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true),
        selfHeal: nil)
      defer { sem1.signal() }

      var invalidatedOnce = false
      svc.onPermissionChange = {
        guard !invalidatedOnce else { return }
        invalidatedOnce = true
        _ = svc.requestAccessibilityAccess()
      }

      let refreshTask = Task { @MainActor in
        await svc.refreshAccessibilityStatusAsync(deadline: .now + .seconds(2))
      }
      try await BoundedWait.until(entered1)
      sem1.signal()

      #expect(await refreshTask.value == .value(true))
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
      await svc.refreshAccessibilityStatusAsync()  // the denial, read once from outside the monitor
      #expect(!svc.accessibilityGranted)
      h.trusted = true  // turned back on in System Settings; only the resumed monitor reads
      #expect(await h.wait(until: { svc.accessibilityGranted }))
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
    func paneOnlyWording() async {
      let h = Harness()
      h.trusted = true
      h.flags.set(
        ["t": h.clock.timeIntervalSince1970, "id": UUID().uuidString],
        forKey: PermissionsService.healAfterRelaunchKey)
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.refreshOnLaunch()
      await svc.awaitRepairMarkerDecision()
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
    func stuckClearedByRevocationWarnsNotAllowed() async {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityProblem == .stuckOpensSettings)  // no restart wired here
      h.trusted = false  // switched off; the next listener retry reads it and ends the streak
      svc.setAccessibilityStuck(false)  // starts a background read of the switch
      #expect(await h.wait(until: { !svc.accessibilityGranted }))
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
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true),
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

  /// #4923: on macOS 27.3 a "Choose Apps" grant leaves Accessibility trusted but blocks event
  /// posting, so the dictation key hears nothing.
  ///
  /// Product Outcome: when this fails, a Choose Apps user sees no warning (or a stuck warning whose
  /// Fix Now runs a repair that cannot help), a fresh grant is shown as fully working before the
  /// app knows, or the app stops watching and never sees the switch to Override.
  @Suite("Accessibility limited state (#4923)", .tags(.productOutcome), .serialized)
  @MainActor
  struct AccessibilityLimitedStateTests {
    typealias BoolBox = PermissionsServiceTests.BoolBox

    /// Fakes the readers and every system effect, and counts them.
    @MainActor
    final class Fixture {
      let ax: BoolBox
      let posting: BoolBox
      var prompts = 0
      var paneOpens = 0
      var resets = 0
      var grantOnPrompt = false
      /// `permission.status` rows: "status context", and limited restart outcomes.
      var events: [String] = []
      var outcomes: [(status: String, id: String, resolved: Bool)] = []
      let flags = TestDefaults.permissionFlags()
      /// #5625: the app's clock and build, for the saved repair.
      var clock: Date?
      var build = "1"
      /// When set, each posting read waits here (off main) until the test releases it.
      var postingGate: PostingGate?

      init(trusted: Bool, posting: Bool) {
        self.ax = BoolBox(trusted)
        self.posting = BoolBox(posting)
      }

      func service(
        postingCheck: Bool = true, seedTrusted: Bool? = nil, seedPosting: Bool? = nil,
        onboarded: Bool = true, poll: UInt64 = 60_000_000_000,
        repairPoll: UInt64 = 60_000_000_000
      ) -> PermissionsService {
        let ax = ax
        let posting = posting
        let trusted = seedTrusted ?? ax.read()
        let gate = postingGate
        let postingReader: (@Sendable () -> Bool)? =
          postingCheck
          ? { @Sendable in
            gate?.pass()
            return posting.read()
          } : nil
        let opener: @MainActor (URL) -> Void = { [weak self] _ in self?.paneOpens += 1 }
        let prompter: @MainActor () -> Bool = { [weak self] in
          self?.prompts += 1
          if self?.grantOnPrompt == true { ax.set(true) }
          return ax.read()
        }
        let reset: @Sendable (String) async -> PermissionsService.AccessibilitySelfHeal.Outcome = {
          [weak self] _ in
          await MainActor.run { self?.resets += 1 }
          return .reset
        }
        let selfHeal = PermissionsService.AccessibilitySelfHeal(
          bundleID: "com.enviouswispr.app.dev", reset: reset, report: { _, _ in })
        let snapshot = PermissionsService.Snapshot(
          microphoneStatus: .authorized, accessibilityGranted: trusted,
          accessibilityEventPosting: seedPosting)
        return PermissionsService(
          accessibilityReader: { ax.read() },
          eventPostingReader: postingReader,
          microphoneReader: { .authorized },
          openMicrophoneSettings: opener,
          accessibilityPrompter: prompter,
          emitTelemetry: { [weak self] _, status, context in self?.events.append("\(status) \(context)") },
          emitLimitedRelaunchOutcome: { [weak self] in self?.outcomes.append(($0, $1, $2)) },
          permissionPollIntervalNanoseconds: poll,
          limitedRepairPollIntervalNanoseconds: repairPoll,
          initialSnapshot: snapshot,
          selfHeal: selfHeal,
          onboardingEverCompleted: { onboarded },
          flagStore: flags,
          now: { [weak self] in self?.clock ?? Date() },
          appBuild: build)
      }
    }

    /// Holds a background posting read until released, so a test can change state mid-read.
    final class PostingGate: @unchecked Sendable {
      private let entered = DispatchSemaphore(value: 0)
      private let release = DispatchSemaphore(value: 0)
      func pass() {
        entered.signal()
        _ = release.wait(timeout: .now() + 5)
      }
      /// Waits (off main) until a read is held.
      func waitForRead() async -> Bool {
        let entered = entered
        return await withCheckedContinuation { done in
          DispatchQueue.global().async { done.resume(returning: entered.wait(timeout: .now() + 5) == .success) }
        }
      }
      func open() { release.signal() }
    }

    @Test("Setup's fresh classification publishes nothing; with the check off it is trust only")
    func setupFreshReadPublishesNothing() async {
      // When this fails, Skip ahead's check changes what Setup and the warnings show, or a Mac
      // without the posting check stops treating a trusted read as ready.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      #expect(svc.resolvedAccessibilityAccess == .limited)
      f.posting.set(true)  // switched to Override; the published state has not seen it yet
      #expect(await svc.liveSetupAccessibility() == .value(.full))
      #expect(svc.accessibilityAccess == .limited && svc.resolvedAccessibilityAccess == .limited)
      f.ax.set(false)
      #expect(await svc.liveSetupAccessibility() == .value(.denied))
      #expect(svc.accessibilityGranted, "a fresh read never publishes")

      let off = Fixture(trusted: true, posting: false)
      let unchecked = off.service(postingCheck: false)
      #expect(unchecked.resolvedAccessibilityAccess == .full)
      #expect(await unchecked.liveSetupAccessibility() == .value(.full) && off.posting.readCount == 0)
    }

    @Test("the trust-only live read answers while a posting read is held")
    func trustReadIgnoresPosting() async {
      // When this fails, History's Paste waits on the posting check and reports it could not
      // paste although Accessibility is allowed.
      let f = Fixture(trusted: true, posting: true)
      let gate = PostingGate()
      f.postingGate = gate
      let svc = f.service(seedPosting: true, onboarded: false)
      let setup = Task { await svc.liveSetupAccessibility(deadline: .now + .seconds(5)) }
      #expect(await gate.waitForRead())  // the paired read is holding posting
      #expect(await svc.liveAccessibilityGranted(deadline: .now + .seconds(1)) == .value(true))
      gate.open()
      _ = await setup.value
    }

    @Test("a newer blocking decision during Setup's fresh read wins over its full answer")
    func newerBlockingDecisionWins() async {
      // When this fails, Skip ahead opens Practice on a fresh "full" answer although Accessibility
      // was turned off (or set to Choose Apps) while that answer was being read.
      let f = Fixture(trusted: true, posting: true)
      let gate = PostingGate()
      f.postingGate = gate
      let svc = f.service(seedPosting: true, onboarded: false)
      let fresh = Task { await svc.liveSetupAccessibility(deadline: .now + .seconds(5)) }
      #expect(await gate.waitForRead())  // the background read is past trust, holding posting
      f.ax.set(false)
      _ = svc.requestAccessibilityAccess()  // Accessibility is off now: published denied
      #expect(svc.resolvedAccessibilityAccess == .denied)
      gate.open()
      #expect(await fresh.value == .unavailable, "the older full answer was accepted")

      // Control: with no newer decision the same held read is accepted.
      let g = Fixture(trusted: true, posting: true)
      let gate2 = PostingGate()
      g.postingGate = gate2
      let svc2 = g.service(seedPosting: true, onboarded: false)
      let fresh2 = Task { await svc2.liveSetupAccessibility(deadline: .now + .seconds(5)) }
      #expect(await gate2.waitForRead())
      gate2.open()
      #expect(await fresh2.value == .value(.full))
    }

    @Test("posting is read only with a reader and a trusted answer, in the same read")
    func postingReadOnlyWhenCheckedAndTrusted() async {
      let off = Fixture(trusted: true, posting: false)
      let unchecked = off.service(postingCheck: false)
      await unchecked.refreshAccessibilityStatusAsync()
      #expect(unchecked.accessibilityAccess == .full && off.posting.readCount == 0)
      let f = Fixture(trusted: false, posting: false)
      let svc = f.service()
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .denied && f.posting.readCount == 0)
      f.ax.set(true)
      #expect(await svc.refreshAccessibilityStatusAsync() == .value(true))  // raw trust contract
      #expect(f.posting.readCount == 1 && svc.accessibilityLimited && svc.accessibilityGranted)
    }

    @Test("limited wins over stuck; Fix Now opens the pane only, even if the grant was just removed")
    func limitedOverStuckOpensSettingsOnly() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      var restarts = 0
      svc.requestRepairRelaunch = { _, _, _, _ in restarts += 1 }
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityWarning == .limited && svc.menuAccessibilityWarning == .limited)
      #expect(svc.requestAccessibilityAccess() == false)
      #expect(f.paneOpens == 1 && f.prompts == 0 && f.resets == 0 && restarts == 0)
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityProblem == .stuckWillRestart)  // stuck takes over once not limited
      svc.setAccessibilityStuck(false)
      f.posting.set(false)
      await svc.refreshAccessibilityStatusAsync()
      f.ax.set(false)  // removed mid-switch; only the click-time read sees it
      _ = svc.requestAccessibilityAccess()
      #expect(f.paneOpens == 2 && f.prompts == 0 && f.resets == 0)  // no Smart Grant reset
    }

    @Test("after the Choose Apps entry is removed, a press opens the pane only: no reset (#5625)")
    func removalDuringRepairDoesNotReset() async {
      // When this fails, Setup's next button press resets the entry the user is about to re-add.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      await svc.refreshAccessibilityStatusAsync()  // confirmed limited: the repair is open
      f.ax.set(false)  // step 2: removed with the minus button
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.requestAccessibilityAccess() == false)
      // Smart Grant resets first and opens the pane later; the repair opens it at once.
      #expect(f.paneOpens == 1 && f.prompts == 0, "the press left the repair for Smart Grant")
    }

    @Test("the repair stays while the re-add is unread, and ends only at a full reading (#5625)")
    func repairLastsUntilFull() async {
      // When this fails, the box flickers away on the re-add, or stays after it worked.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      await svc.refreshAccessibilityStatusAsync()
      f.ax.set(false)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityRepairUnderway && svc.accessibilityAccess == .denied)
      f.ax.set(true)  // re-added; only the click has read it, so no posting answer yet
      #expect(svc.requestAccessibilityAccess() == false)
      #expect(svc.accessibilityAccess == .pending && svc.accessibilityRepairUnderway)
      #expect(f.paneOpens == 1 && f.prompts == 0 && f.resets == 0)
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(!svc.accessibilityRepairUnderway)
      #expect(f.flags.object(forKey: PermissionsService.limitedRepairKey) == nil)
    }

    @Test("a quit mid-repair keeps it for 30 minutes on the same build (#5625)")
    func savedRepairSurvivesQuit() async {
      // When this fails, reopening the app mid-repair resets the entry, or a real stale entry
      // never gets its reset.
      let f = Fixture(trusted: true, posting: false)
      let start = Date(timeIntervalSince1970: 2_000_000_000)
      f.clock = start
      let first = f.service(seedPosting: false)
      await first.refreshAccessibilityStatusAsync()
      f.clock = start + 20 * 60
      f.ax.set(false)  // removed: the 30 minutes start here
      await first.refreshAccessibilityStatusAsync()
      f.clock = start + 25 * 60
      await first.refreshAccessibilityStatusAsync()  // a later poll renews nothing

      f.clock = start + 40 * 60
      let reopened = f.service()
      #expect(!reopened.accessibilityRepairUnderway, "a launch must not open it unread")
      #expect(reopened.requestAccessibilityAccess() == false)  // before any confirmed read
      #expect(f.paneOpens == 1 && f.prompts == 0 && f.resets == 0)
      await reopened.refreshAccessibilityStatusAsync()
      #expect(reopened.accessibilityRepairUnderway)

      f.clock = start + 51 * 60
      let expired = f.service()
      await expired.refreshAccessibilityStatusAsync()
      #expect(!expired.accessibilityRepairUnderway)
      var panes = f.paneOpens
      _ = expired.requestAccessibilityAccess()  // the reset path opens the pane later
      #expect(f.paneOpens == panes, "an old repair still blocked the stale-entry reset")

      f.clock = start + 26 * 60
      f.build = "2"  // updated: a stale entry after an update must get its reset (#4532)
      let updated = f.service()
      await updated.refreshAccessibilityStatusAsync()
      #expect(!updated.accessibilityRepairUnderway)
      panes = f.paneOpens
      _ = updated.requestAccessibilityAccess()
      #expect(f.paneOpens == panes)
    }

    @Test("a launch that reads full after Override opens no repair and grants as usual (#5625)")
    func savedRepairIsDroppedByAFullLaunch() async {
      // When this fails, a user who did everything right sees the repair box after the restart,
      // or their dictation key comes up through a different path.
      let f = Fixture(trusted: true, posting: false)
      let first = f.service(seedPosting: false)
      await first.refreshAccessibilityStatusAsync()  // Override picked, read limited: saved
      #expect(f.flags.object(forKey: PermissionsService.limitedRepairKey) != nil)
      f.posting.set(true)  // the fresh process reads it right
      let relaunched = f.service(seedTrusted: false)
      var grants = 0
      var cleared = 0
      relaunched.onAccessibilityGranted = { grants += 1 }
      relaunched.onAccessibilityLimitCleared = { cleared += 1 }
      _ = relaunched.requestAccessibilityAccess()  // trusted, posting not read yet
      #expect(relaunched.accessibilityAccess == .pending)
      #expect(!relaunched.accessibilityRepairUnderway && grants == 1)
      await relaunched.refreshAccessibilityStatusAsync()
      #expect(relaunched.accessibilityAccess == .full && !relaunched.accessibilityRepairUnderway)
      #expect(f.flags.object(forKey: PermissionsService.limitedRepairKey) == nil)
      #expect(grants == 1 && cleared == 0)
    }

    @Test("a new grant is pending until its paired read and never borrows an earlier answer")
    func newGrantIsPendingAndDoesNotBorrow() async {
      let f = Fixture(trusted: true, posting: true)
      let svc = f.service(seedPosting: true)
      f.ax.set(false)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .denied)
      f.posting.set(false)  // re-added with Choose Apps
      f.ax.set(true)
      var accessAtEdge: PermissionsService.AccessibilityAccess?
      svc.onAccessibilityGranted = { accessAtEdge = svc.accessibilityAccess }
      _ = svc.requestAccessibilityAccess()  // click-time read and prompt: trust only
      #expect(accessAtEdge == .pending)  // published before the grant callback ran
      #expect(svc.accessibilityAccess == .pending && svc.accessibilityWarning == nil)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .limited)
    }

    @Test("a posting-only change notifies observers while raw trust stays the same")
    func postingOnlyChangeNotifies() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      var notified = 0
      var grantEdges = 0
      svc.onPermissionChange = { notified += 1 }
      svc.onAccessibilityGranted = { grantEdges += 1 }
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .full && svc.accessibilityGranted)
      #expect(notified == 1)
      #expect(grantEdges == 0)  // raw trust did not flip: no ordinary grant edge
      await svc.refreshAccessibilityStatusAsync()
      #expect(notified == 1)  // nothing changed, nothing redraws
    }

    @Test("a limited dismissal hides History for that episode only; the menu keeps warning")
    func limitedDismissalIsPerEpisode() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      let savedDismissal = svc.accessibilityWarningDismissed
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityWarning == .limited)
      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarning == nil && svc.menuAccessibilityWarning == .limited)
      #expect(svc.accessibilityWarningDismissed == savedDismissal)
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityProblem == nil)
      f.posting.set(false)  // a later limited episode warns again
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityWarning == .limited)
    }

    @Test("monitoring keeps reading while limited and sees the switch to Override")
    func monitoringWatchesLimited() async throws {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false, poll: 2_000_000)
      let full = BoundedWait.Signal()
      svc.onPermissionChange = { if svc.accessibilityAccess == .full { full.fire() } }
      svc.startMonitoring()
      f.posting.set(true)  // switched to Override; only the monitor reads
      try await BoundedWait.until(full)
      #expect(svc.accessibilityAccess == .full)
    }

    @Test("during a Choose Apps repair the monitor reads at the repair cadence, not the normal one")
    func repairCadenceCatchesTheRemoval() async throws {
      // When this fails, a quick remove and re-add falls between two normal polls and the
      // promised restart never comes.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false, repairPoll: 2_000_000)  // normal poll: 60 s
      await svc.refreshAccessibilityStatusAsync()  // a confirmed limited read starts the repair
      #expect(svc.accessibilityAccess == .limited)
      let off = BoundedWait.Signal()
      svc.onPermissionChange = { if !svc.accessibilityGranted { off.fire() } }
      svc.startMonitoring()
      f.ax.set(false)  // removed with −; only the monitor reads
      try await BoundedWait.until(off)
      #expect(svc.accessibilityAccess == .denied)

      // Detected while a normal-cadence monitor sleeps: the repair replaces it.
      let g = Fixture(trusted: false, posting: false)
      let late = g.service(seedTrusted: false, repairPoll: 2_000_000)
      late.startMonitoring()  // denied: the monitor sleeps 60 s
      g.ax.set(true)
      await late.refreshAccessibilityStatusAsync()  // an activation read finds Choose Apps
      #expect(late.accessibilityAccess == .limited)
      let lateOff = BoundedWait.Signal()
      late.onPermissionChange = { if !late.accessibilityGranted { lateOff.fire() } }
      g.ax.set(false)
      try await BoundedWait.until(lateOff)
    }

    typealias Relauncher = AccessibilityRepairRelaunchTests.Relauncher

    /// Limited, then the user removes EnviousWispr (a confirmed denied read) and adds it back.
    func removeAndReAdd(_ f: Fixture, _ svc: PermissionsService, posting: Bool) async {
      f.ax.set(false)
      await svc.refreshAccessibilityStatusAsync()
      f.posting.set(posting)
      f.ax.set(true)
      await svc.refreshAccessibilityStatusAsync()
    }

    @Test("a re-add to Override replaces the listener once, even after an Accessibility-only grant")
    func reAddToOverrideRecoversListenerOnce() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      let relauncher = Relauncher(svc)
      var cleared = 0
      var ordinaryInstalls = 0
      svc.onAccessibilityLimitCleared = { cleared += 1 }
      svc.onAccessibilityGranted = { ordinaryInstalls += 1 }
      await svc.refreshAccessibilityStatusAsync()  // the confirmed limited sample opens the episode
      f.ax.set(false)
      await svc.refreshAccessibilityStatusAsync()
      f.posting.set(true)
      f.ax.set(true)
      _ = svc.requestAccessibilityAccess()  // an Accessibility-only grant arrives first
      #expect(cleared == 0 && ordinaryInstalls == 0)
      await svc.refreshAccessibilityStatusAsync()  // the paired re-add sample
      await svc.refreshAccessibilityStatusAsync()
      #expect(cleared == 1 && ordinaryInstalls == 0 && relauncher.kinds.isEmpty)
      #expect(svc.accessibilityAccess == .full)
      // Outside the episode the ordinary Accessibility-return install is unchanged.
      await removeAndReAdd(f, svc, posting: true)
      #expect(ordinaryInstalls == 1 && cleared == 1)
    }

    @Test("a direct switch to full clears once; the launch state never restarts")
    func directRecoveryAndNoLaunchRestart() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      let relauncher = Relauncher(svc)
      var cleared = 0
      svc.onAccessibilityLimitCleared = { cleared += 1 }
      await svc.refreshAccessibilityStatusAsync()
      await svc.refreshAccessibilityStatusAsync()
      #expect(relauncher.kinds.isEmpty)  // limited at launch: no re-add, no restart
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(cleared == 1)
    }

    @Test(
      "a first grant made while running that still reads limited asks one restart",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/5279", "first grant reads limited"))
    func firstGrantStillLimitedRestartsOnce() async throws {
      let f = Fixture(trusted: false, posting: false)
      let svc = f.service()
      let relauncher = Relauncher(svc)
      await svc.refreshAccessibilityStatusAsync()  // confirmed denied
      f.ax.set(true)  // Override granted; this process still reads posting false
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .limited)
      try #require(relauncher.kinds == [.limited] && relauncher.stillWanted[0]())
      relauncher.refusals[0](false)
      await svc.refreshAccessibilityStatusAsync()
      #expect(relauncher.kinds == [.limited])  // the edge is consumed once, not retried
    }

    @Test("a re-add still limited asks one restart; a refusal is kept and not retried")
    func reAddStillLimitedRestartsOnce() async {
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      let relauncher = Relauncher(svc)
      await svc.refreshAccessibilityStatusAsync()
      await removeAndReAdd(f, svc, posting: false)
      #expect(relauncher.kinds == [.limited] && relauncher.stillWanted[0]())
      relauncher.refusals[0](false)
      #expect(svc.limitedRelaunchRefused && !relauncher.stillWanted[0]())
      await svc.refreshAccessibilityStatusAsync()
      #expect(relauncher.kinds.count == 1)  // the same edge is not retried
      relauncher.commits[0]()  // a stale callback commits nothing
      #expect(f.flags.object(forKey: PermissionsService.limitedRelaunchKey) == nil)
      await removeAndReAdd(f, svc, posting: false)  // a new edge may ask again
      #expect(relauncher.kinds.count == 2 && svc.limitedRelaunchRefused)
      relauncher.commits[1]()
      let marker = f.flags.dictionary(forKey: PermissionsService.limitedRelaunchKey)
      #expect(UUID(uuidString: marker?["id"] as? String ?? "") != nil && marker?["t"] is Double)
    }

    @Test(
      "restart pending is true only while an admitted limited restart can still run",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/5647", "steps shown before restart"))
    func restartPendingFollowsTheLiveRequest() async throws {
      // When this fails, the box shows repair steps before the app restarts itself, or promises a
      // restart that never comes.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      let relauncher = Relauncher(svc)
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.limitedRestartPending == false)  // limited at launch: no restart
      await removeAndReAdd(f, svc, posting: false)
      #expect(svc.limitedRestartPending)
      relauncher.refusals[0](false)
      #expect(svc.limitedRestartPending == false)
      await removeAndReAdd(f, svc, posting: false)
      #expect(svc.limitedRestartPending && svc.limitedRelaunchRefused)
      f.ax.set(false)
      // requestAccessibilityAccess() also triggers a background paired read; park it before it
      // reads `ax` so it cannot confirm `off` before `f.ax.set(true)` simulates a transient read.
      let triggeredRead = BoundedWait.Signal()
      f.ax.holdOffMain(entered: triggeredRead)
      defer { f.ax.releaseOffMain() }
      _ = svc.requestAccessibilityAccess()  // a trust-only read sees it off
      #expect(svc.limitedRestartPending == false)
      try await BoundedWait.until(triggeredRead)
      f.ax.set(true)
      f.ax.releaseOffMain()
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.limitedRestartPending == false)  // the dropped restart is never revived

      let unhooked = Fixture(trusted: true, posting: false)
      let bare = unhooked.service(seedPosting: false)
      await removeAndReAdd(unhooked, bare, posting: false)
      #expect(bare.limitedRestartPending == false)  // no restart hook, so none is coming
    }

    @Test("one restart slot: a limited edge waits for a stuck owner, then takes over")
    func oneSlotHandsOverAfterCancellation() async {
      let f = Fixture(trusted: true, posting: true)
      let svc = f.service(seedPosting: true)
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)
      _ = svc.requestAccessibilityAccess()
      #expect(relauncher.kinds == [.stuck])
      f.posting.set(false)
      await svc.refreshAccessibilityStatusAsync()
      #expect(!relauncher.stillWanted[0]())  // stuck is not wanted once limited
      await removeAndReAdd(f, svc, posting: false)
      await removeAndReAdd(f, svc, posting: false)  // a second re-add while cancellation is pending
      #expect(relauncher.kinds == [.stuck] && svc.limitedRestartPending)  // waiting counts
      relauncher.refusals[0](true)  // the stuck owner is cancelled
      #expect(relauncher.kinds == [.stuck, .limited] && relauncher.stillWanted[1]())
      svc.simulated = .init(accessibility: true, accessibilityLimited: true)
      svc.simulated = nil  // on and off before AppKit's next check
      #expect(!relauncher.stillWanted[1]())  // the invalidated request never comes back
      relauncher.commits[1]()
      relauncher.refusals[1](false)  // its late refusal is a cancellation: no hint, no marker
      #expect(!svc.limitedRelaunchRefused)
      #expect(f.flags.object(forKey: PermissionsService.limitedRelaunchKey) == nil)
      svc.setAccessibilityStuck(false)
    }

    @Test("a refusal hands the slot to an eligible waiter; an old callback after a retry does nothing")
    func refusalHandsOverAndStaleCallbacksAreIgnored() async {
      let f = Fixture(trusted: true, posting: true)
      let svc = f.service(seedPosting: true)
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)
      _ = svc.requestAccessibilityAccess()
      relauncher.refusals[0](false)  // refused: the pane opens and the retry stays available
      #expect(f.paneOpens == 1)
      _ = svc.requestAccessibilityAccess()  // the same episode, a new submission
      #expect(relauncher.kinds == [.stuck, .stuck])
      relauncher.refusals[0](false)  // the first submission's late callback
      relauncher.commits[0]()
      #expect(f.paneOpens == 1 && relauncher.stillWanted[1]())
      #expect(f.flags.object(forKey: PermissionsService.healAfterRelaunchKey) == nil)
      svc.setAccessibilityStuck(false)
      // A limited edge waiting behind an owner takes over when the owner is refused.
      f.posting.set(false)
      await svc.refreshAccessibilityStatusAsync()
      await removeAndReAdd(f, svc, posting: false)
      #expect(relauncher.kinds.count == 2)  // the old owner still holds the slot
      relauncher.commits[1]()  // the ended episode's owner commits nothing
      relauncher.refusals[1](false)  // and its refusal opens no pane
      #expect(f.paneOpens == 1)
      #expect(f.flags.object(forKey: PermissionsService.healAfterRelaunchKey) == nil)
      #expect(relauncher.kinds == [.stuck, .stuck, .limited] && relauncher.stillWanted[2]())
    }

    @Test("the limited restart marker resolves once from the first classified launch read")
    func limitedMarkerResolvesFromFirstClassifiedRead() async {
      func launch(posting: Bool, age: Double) -> (Fixture, PermissionsService) {
        let f = Fixture(trusted: true, posting: posting)
        let id = UUID().uuidString
        f.flags.set(
          ["t": Date().timeIntervalSince1970 - age, "id": id],
          forKey: PermissionsService.limitedRelaunchKey)
        let svc = f.service()  // cached: trusted, no posting answer yet (pending)
        svc.refreshOnLaunch()
        #expect(svc.limitedRelaunchResolution == nil)
        #expect(f.flags.object(forKey: PermissionsService.limitedRelaunchKey) == nil)
        return (f, svc)
      }
      // One terminal outcome each, from the permission result; pending sent nothing.
      for (posting, trusted, status, resolved) in [
        (false, false, "denied", false), (false, true, "limited", false), (true, true, "granted", true),
      ] {
        let (f, svc) = launch(posting: posting, age: 1)
        #expect(f.outcomes.isEmpty, "pending settled the restart")
        f.ax.set(trusted)
        await svc.refreshAccessibilityStatusAsync()
        await svc.refreshAccessibilityStatusAsync()
        #expect(svc.limitedRelaunchResolution?.fixed == resolved)
        #expect(f.outcomes.map(\.status) == [status] && f.outcomes.map(\.resolved) == [resolved])
        #expect(f.outcomes.first?.id == svc.limitedRelaunchResolution?.id)
      }
      let (expiredFixture, expired) = launch(posting: true, age: 500)
      await expired.refreshAccessibilityStatusAsync()
      #expect(expired.limitedRelaunchResolution == nil && expiredFixture.outcomes.isEmpty)
      // Posting check off (below 27.3): the marker still settles, but sends no limited row.
      let off = Fixture(trusted: true, posting: false)
      off.flags.set(
        ["t": Date().timeIntervalSince1970 - 1, "id": UUID().uuidString],
        forKey: PermissionsService.limitedRelaunchKey)
      let unchecked = off.service(postingCheck: false)
      unchecked.refreshOnLaunch()
      await unchecked.refreshAccessibilityStatusAsync()
      #expect(unchecked.limitedRelaunchResolution?.fixed == true && off.outcomes.isEmpty)
    }

    @Test("only macOS 27.3 and later get the posting reader, and it runs only after AX trust")
    func liveReaderSelection() async {
      // When this fails, older Macs make a posting call they never needed, or a 27.3 Mac never
      // detects Choose Apps.
      final class Calls: @unchecked Sendable { var count = 0 }
      let calls = Calls()
      let spy: @Sendable () -> Bool = {
        calls.count += 1
        return false
      }
      func os(_ major: Int, _ minor: Int) -> OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
      }
      for old in [os(14, 0), os(26, 4), os(27, 2)] {
        #expect(PermissionsService.liveEventPostingReader(os: old, preflight: spy) == nil)
      }
      #expect(PermissionsService.liveEventPostingReader(os: os(28, 0), preflight: spy) != nil)
      let reader = PermissionsService.liveEventPostingReader(os: os(27, 3), preflight: spy)
      let ax = PermissionsServiceTests.BoolBox(false)
      let svc = PermissionsService(
        accessibilityReader: { ax.read() }, eventPostingReader: reader,
        microphoneReader: { .authorized }, emitTelemetry: { _, _, _ in },
        permissionPollIntervalNanoseconds: 60_000_000_000, selfHeal: nil,
        flagStore: TestDefaults.permissionFlags())
      await svc.refreshAccessibilityStatusAsync()
      #expect(calls.count == 0 && svc.resolvedAccessibilityAccess == .denied)
      ax.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(calls.count == 1 && svc.resolvedAccessibilityAccess == .limited)
    }

    @Test("permission.status follows the committed classification: launch, changes, no repeats")
    func classifiedTelemetry() async {
      // When this fails, a Choose Apps grant is reported as granted, a poll repeats a row, a
      // pending prompt answer counts as full, or a simulation reaches analytics.
      let f = Fixture(trusted: true, posting: false)
      let svc = f.service(seedPosting: false)
      await svc.refreshAccessibilityStatusAsync()
      await svc.refreshAccessibilityStatusAsync()
      #expect(f.events == ["limited launch"])
      f.ax.set(false)  // the user removes the app, then adds it with Override
      await svc.refreshAccessibilityStatusAsync()
      f.ax.set(true)
      f.posting.set(true)
      await svc.refreshAccessibilityStatusAsync()
      #expect(f.events == ["limited launch", "denied changed", "granted changed"])
      #if DEBUG
        svc.simulated = .init(microphone: .authorized, accessibility: true, accessibilityLimited: true)
        svc.simulated = nil
      #endif
      await svc.refreshAccessibilityStatusAsync()
      #expect(f.events.count == 3, "a simulation or an unchanged read sent a row")

      let denied = Fixture(trusted: false, posting: false)
      denied.grantOnPrompt = true
      let fresh = denied.service(onboarded: false)
      await fresh.refreshAccessibilityStatusAsync()
      #expect(fresh.requestAccessibilityAccess())  // trusted, no posting answer yet: pending
      #expect(fresh.resolvedAccessibilityAccess == .pending)
      #expect(denied.events.isEmpty, "a pending prompt answer was reported, in any context")
      await fresh.refreshAccessibilityStatusAsync()
      #expect(denied.events == ["limited changed"])
      let legacy = Fixture(trusted: false, posting: false)
      legacy.grantOnPrompt = true
      let below = legacy.service(postingCheck: false, onboarded: false)
      await below.refreshAccessibilityStatusAsync()
      #expect(below.requestAccessibilityAccess())
      #expect(legacy.events == ["granted request"], "below 27.3 the request row is unchanged")
      let full = Fixture(trusted: true, posting: true)
      let quiet = full.service(seedPosting: true)
      await quiet.refreshAccessibilityStatusAsync()
      #expect(full.events.isEmpty, "a full launch sent a row")
    }

    @Test("a limited restart may close the Setup window; every other busy guard still holds")
    func limitedRestartBusyCheck() {
      typealias B = WisprBootstrapper
      #expect(B.repairRelaunchBusy(kind: .stuck, setupWindowShown: true, otherWorkBusy: false))
      #expect(!B.repairRelaunchBusy(kind: .limited, setupWindowShown: true, otherWorkBusy: false))
      #expect(B.repairRelaunchBusy(kind: .limited, setupWindowShown: false, otherWorkBusy: true))
      #expect(!B.repairRelaunchBusy(kind: .stuck, setupWindowShown: false, otherWorkBusy: false))
      // Setup is saved only for a limited request that is still wanted, and never once completed.
      for (kind, wanted, completed, saves) in [
        (PermissionsService.RepairRelaunchKind.limited, true, false, true), (.limited, false, false, false),
        (.limited, true, true, false), (.stuck, true, false, false),
      ] {
        var saved = false
        B.prepareRepairRelaunch(
          kind: kind, stillWanted: { wanted }, setupCompleted: completed, saveSetup: { saved = true })
        #expect(saved == saves, "\(kind) wanted \(wanted) completed \(completed)")
      }
    }

    @Test("a simulated limited grant shows limited, opens nothing and leaves the real state")
    func simulatedLimitedIsContained() async {
      let f = Fixture(trusted: true, posting: true)
      let svc = f.service(seedPosting: true)
      let readsBefore = f.ax.readCount
      svc.simulated = .init(accessibility: true, accessibilityLimited: true)
      #expect(svc.accessibilityAccess == .limited && svc.accessibilityWarning == .limited)
      #expect(svc.requestAccessibilityAccess() == false)
      #expect(f.paneOpens == 0 && f.prompts == 0 && f.resets == 0)
      svc.simulated = .init(
        accessibility: true, accessibilityLimited: true, accessibilityRestartPending: true)
      #expect(svc.limitedRestartPending)
      svc.simulated = .init(accessibility: false, accessibilityLimited: true)
      #expect(svc.accessibilityAccess == .denied)  // limited applies only to a simulated grant
      svc.simulated = nil
      await svc.refreshAccessibilityStatusAsync()
      #expect(svc.accessibilityAccess == .full)  // the real paired state returns
      #expect(f.ax.readCount > readsBefore)
    }
  }

#endif
