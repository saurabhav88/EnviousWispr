@preconcurrency import AVFoundation
import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprServices
import Foundation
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
      init(_ initial: Bool) { self.stored = initial }
      func set(_ value: Bool) { lock.withLock { stored = value } }
      func read() -> Bool {
        lock.withLock {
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
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true))
      svc.dismissAccessibilityWarning()
      #expect(svc.accessibilityWarningDismissed == true)

      granted.set(false)
      svc.refreshAccessibilityStatus()
      try await BoundedWait.until(emitted)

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
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: false))

      granted.set(true)
      svc.refreshAccessibilityStatus()
      try await BoundedWait.until(emitted)

      #expect(
        telemetry
          == [
            TelemetryRecord(permission: "accessibility", status: "granted", context: "changed")
          ])
    }

    @MainActor
    @Test("no state change emits nothing (idempotent)")
    func noChangeNoEmit() async {
      var telemetryCount = 0
      let svc = PermissionsService(
        accessibilityReader: { true },
        emitTelemetry: { _, _, _ in telemetryCount += 1 },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: true))

      svc.refreshAccessibilityStatus()
      svc.refreshAccessibilityStatus()
      _ = await svc.refreshCalendarStatusAsync()

      #expect(telemetryCount == 0)
    }

    @MainActor
    @Test(
      "accessibilityGrantedLive reflects a fresh grant the cache hasn't seen, with no side effect")
    func liveReadDivergesFromStaleCacheWithoutSideEffect() {
      let live = BoolBox(false)
      var telemetryCount = 0
      let svc = PermissionsService(
        accessibilityReader: { live.read() },
        emitTelemetry: { _, _, _ in telemetryCount += 1 },
        initialSnapshot: PermissionsService.Snapshot(accessibilityGranted: false))
      #expect(svc.accessibilityGranted == false)

      live.set(true)
      #expect(svc.accessibilityGrantedLive == true)
      #expect(svc.accessibilityGranted == false)
      #expect(telemetryCount == 0)
    }

    @MainActor
    @Test("#4017: the live microphone read sees a grant the polled copy has not")
    func microphoneLiveRead() {
      let live = MicStatusBox(.denied)
      let svc = PermissionsService(
        accessibilityReader: { true },
        microphoneReader: { live.read() },
        initialSnapshot: PermissionsService.Snapshot(
          microphoneStatus: .denied, accessibilityGranted: true))
      live.set(.authorized)
      #expect(svc.microphoneStatus == .denied)
      #expect(svc.microphoneStatusLive == .authorized)
    }

    @MainActor
    @Test("#4017: the stored calendar status follows a refusal once refreshed")
    func calendarStatusRefreshes() async {
      let live = CalendarBox(.notAsked)
      let svc = PermissionsService(
        accessibilityReader: { true },
        calendarReader: { live.read() },
        initialSnapshot: PermissionsService.Snapshot(
          calendarStatus: .notAsked, accessibilityGranted: true))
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
        calendarReader: { .notAsked })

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
          microphoneStatus: .notDetermined, calendarStatus: .granted, accessibilityGranted: true))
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
    // and menu-bar status (`microphonePermissionIsDenied`) must never block `@MainActor` when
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
        })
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
        calendarReader: { .notAsked })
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
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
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
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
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
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: true))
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
          microphoneStatus: .denied, calendarStatus: .notAsked, accessibilityGranted: false))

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
        calendarReader: { .notAsked })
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
        calendarReader: { .notAsked })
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
        calendarReader: { .granted })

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
        kernelDriver: DictationRuntimeFixtures.makeParakeetDriver(
          audioCapture: audioCapture, asrManager: asrManager, store: store),
        whisperKernelDriver: DictationRuntimeFixtures.makeWhisperPipeline(
          audioCapture: audioCapture, store: store),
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
          microphoneStatus: .notDetermined, calendarStatus: .notAsked, accessibilityGranted: true))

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
        calendarReader: { .notAsked })
      defer { axSem.signal() }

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
      try? await Task.sleep(for: .milliseconds(30))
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
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: true))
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
          microphoneStatus: .authorized, calendarStatus: .notAsked, accessibilityGranted: false))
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
        calendarReader: { .notAsked })
      defer { sem.signal() }

      #expect(svc.resolvedMicrophoneStatus == nil)
      svc.openMicrophoneSettingsPane()
      #expect(
        openedURL?.absoluteString
          == "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }
  }

#endif
