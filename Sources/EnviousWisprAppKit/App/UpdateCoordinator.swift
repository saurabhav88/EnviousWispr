import AppKit
import CoreGraphics
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import IOKit
import IOKit.pwr_mgt
import Observation
@preconcurrency import Sparkle
import SwiftUI

/// Issue #958: narrow test seam over the subset of `SPUUpdater` the proactive
/// check reads/calls. `SPUUpdater.init` is `NS_UNAVAILABLE` and real
/// construction touches defaults/appcast/signing, so `checkForUpdatesProactively`
/// depends on this protocol; the real `SPUUpdater` satisfies it via the
/// isolated conformance below, and `UpdateCoordinatorProactiveCheckTests`
/// injects a fake. All members are main-thread-only (Sparkle requirement), so
/// the protocol is `@MainActor`.
@MainActor
protocol ProactiveUpdaterProbe: AnyObject {
  var automaticallyChecksForUpdates: Bool { get }
  var lastUpdateCheckDate: Date? { get }
  var sessionInProgress: Bool { get }
  func checkForUpdatesInBackground()
}

/// Issue #5480: extended probe over `SPUUpdater` automatic-update preferences
/// so Settings UI and `UpdateCoordinator` can read and update automatic check
/// and automatic download/install settings via one protocol seam.
@MainActor
protocol AutomaticUpdatesPreferenceProbe: ProactiveUpdaterProbe {
  var automaticallyChecksForUpdates: Bool { get set }
  var automaticallyDownloadsUpdates: Bool { get set }
  var allowsAutomaticUpdates: Bool { get }
}

/// Isolated conformance (per swift-concurrency-patterns isolated-conformance-first):
/// pins satisfaction to `@MainActor` without widening `SPUUpdater`'s contract.
@MainActor extension SPUUpdater: AutomaticUpdatesPreferenceProbe {}

/// Issue #5480: idle and power-assertion probe for background silent install
/// and deferred 2+-behind update prompts. Fails closed (`false`) whenever
/// CoreGraphics or IOKit state cannot be queried.
@MainActor
protocol SystemIdleProbing: AnyObject {
  func secondsSinceLastUserInput() -> TimeInterval?
  func hasActiveDisplaySleepAssertion() -> Bool?
  func isSystemIdleForUpdate(minimumIdleSeconds: TimeInterval) -> Bool
}

extension SystemIdleProbing {
  func isSystemIdleForUpdate(minimumIdleSeconds: TimeInterval) -> Bool {
    guard
      let idleSeconds = secondsSinceLastUserInput(),
      let hasAssertion = hasActiveDisplaySleepAssertion()
    else {
      return false
    }
    return idleSeconds >= minimumIdleSeconds && !hasAssertion
  }
}

@MainActor
final class LiveSystemIdleProbe: SystemIdleProbing {
  private static let anyInputEventType = CGEventType(rawValue: UInt32.max)

  func secondsSinceLastUserInput() -> TimeInterval? {
    guard let eventType = Self.anyInputEventType else { return nil }
    let seconds = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: eventType)
    guard seconds.isFinite, seconds >= 0 else { return nil }
    return seconds
  }

  func hasActiveDisplaySleepAssertion() -> Bool? {
    var rawAssertions: Unmanaged<CFDictionary>?
    let status = IOPMCopyAssertionsByProcess(&rawAssertions)
    guard status == kIOReturnSuccess, let dictionary = rawAssertions?.takeRetainedValue() else {
      return nil
    }
    guard let byProcess = dictionary as? [AnyHashable: Any] else {
      return nil
    }
    for value in byProcess.values {
      guard let assertions = value as? [[String: Any]] else { continue }
      for assertion in assertions {
        guard
          let type = assertion[kIOPMAssertionTypeKey] as? String,
          let level = assertion[kIOPMAssertionLevelKey] as? NSNumber
        else { continue }
        guard level.uint32Value != 0 else { continue }
        if type == kIOPMAssertionTypeNoDisplaySleep
          || type == kIOPMAssertionTypePreventUserIdleDisplaySleep
        {
          return true
        }
      }
    }
    return false
  }
}

/// Issue #5480: attended confirmation alert seam when a downloaded silent
/// update is parked and the user clicks Check for Updates.
@MainActor
protocol ParkedUpdateConfirmationPresenting: AnyObject {
  func confirmInstall(displayVersion: String) async -> Bool
}

/// App-target coordinator for the in-app update banner (issue #343).
/// Owns the `UpdateAvailabilityService` and the `installAction` closure that
/// invokes Sparkle. Limb classification: keeps update-banner state in a
/// dedicated home rather than a shared state bag (epic #763).
@MainActor
@Observable
final class UpdateCoordinator {
  enum UserUpdateActionMode {
    case checkForUpdates
    case installAvailable
  }

  enum ScheduledPromptDecision: Equatable {
    case showNow
    case deferUntilIdle
    case gentleOnly
  }

  struct PendingSilentInstall {
    let versionString: String
    let displayVersion: String
    let isCriticalUpdate: Bool
    let handler: @MainActor @Sendable () -> Void
    let parkedAt: Date

    var asAvailableUpdate: UpdateAvailabilityService.AvailableUpdate {
      UpdateAvailabilityService.AvailableUpdate(
        versionString: versionString,
        displayVersion: displayVersion,
        isCriticalUpdate: isCriticalUpdate
      )
    }
  }

  let service: UpdateAvailabilityService

  /// Mirrored from `SPUUpdater.automaticallyDownloadsUpdates` via KVO so Settings UI
  /// updates live when automatic installation changes.
  private(set) var automaticallyInstallsUpdates: Bool

  /// Set by entry points (banner click, menu wrapper, default-modal delegate,
  /// install-on-quit delegate) so cross-launch correlation can attribute
  /// `update.install_completed` / `update.install_cancelled` to a source.
  @ObservationIgnored var lastInstallSource: String?

  // Cross-launch correlation persistence keys.
  private static let kLastAttemptVersion = "com.enviouswispr.updateBanner.lastAttemptVersion"
  private static let kLastAttemptTimestamp = "com.enviouswispr.updateBanner.lastAttemptTimestamp"
  private static let kLastAttemptSource = "com.enviouswispr.updateBanner.lastAttemptSource"

  /// #1019: persisted "we already fired the macOS notification for this version"
  /// marker, so the notification is once-per-version across relaunch.
  private static let kLastNotifiedVersion = "com.enviouswispr.updateBanner.lastNotifiedVersion"

  /// #5480: persistence keys and timing thresholds for silent idle apply,
  /// silent relaunch suppression, and 2+-versions-behind prompting.
  static let kLastPromptedVersion = "com.enviouswispr.update.lastPromptedVersion"
  static let kSilentRelaunchPendingTimestamp =
    "com.enviouswispr.update.silentRelaunchPendingTimestamp"

  static let idleThresholdSeconds: TimeInterval = 300
  static let launchPromptWindowSeconds: TimeInterval = 20
  static let silentRelaunchTTLSeconds: TimeInterval = 120
  static let silentRetryBackoffSeconds: TimeInterval = 900
  static let refusalRecoveryDelaySeconds: TimeInterval = 60
  static let adaptiveCheckIntervalMin: TimeInterval = 30
  static let adaptiveCheckIntervalMax: TimeInterval = 60

  // In-memory dedup for `update.banner_shown` (per app launch, per version).
  @ObservationIgnored private var bannerShownReportedVersions: Set<String> = []

  @ObservationIgnored private weak var updaterController: SPUStandardUpdaterController?
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let attendedCheck: @MainActor () -> Void
  @ObservationIgnored private let notifier: any UpdateNotifying
  @ObservationIgnored private let preferenceProbeStorage: (any AutomaticUpdatesPreferenceProbe)?
  @ObservationIgnored private let systemIdleProbe: any SystemIdleProbing
  @ObservationIgnored private let now: @MainActor () -> Date
  @ObservationIgnored private let sleepHandler: @MainActor (Duration) async throws -> Void
  @ObservationIgnored private let performOnMainRunLoop:
    @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
  @ObservationIgnored private let workspaceNotificationCenter: NotificationCenter
  @ObservationIgnored private let distributedNotificationCenter: NotificationCenter
  @ObservationIgnored private let launchDate: Date
  @ObservationIgnored private let currentBundleVersion: String
  @ObservationIgnored private let isDisplayAsleepProvider: (@MainActor () -> Bool)?
  @ObservationIgnored private let isScreenLockedProvider: (@MainActor () -> Bool)?
  @ObservationIgnored private let displayAsleepSnapshotReader: (@MainActor () -> Bool?)?
  @ObservationIgnored private let screenLockedSnapshotReader: (@MainActor () -> Bool?)?

  /// #1019: refresh hook for the menu-bar surface. The menu-bar home sets this
  /// so the status-item icon flips to / from the "update waiting" cue the
  /// moment availability changes, even with no window or menu open.
  @ObservationIgnored var onAvailabilityChange: (() -> Void)?

  /// #1019, #3194: reads whether a relaunch now would lose work in flight, so the install
  /// affordances never relaunch the app mid-capture, mid file transcription (engine still held
  /// after Stop included) or mid speaker-analysis retry. Wired in `WisprBootstrapper` to
  /// `AppRelauncher.workInFlight`, the one owner the language relaunch reads too, so the two
  /// relaunch paths cannot disagree.
  @ObservationIgnored var workInFlightProvider: (() -> Bool)?

  /// #2197: reads whether clipboard cleanup is still outstanding.
  ///
  /// Since #2197 the clipboard restore runs just after a dictation finishes
  /// rather than inside it, so there is now a ~200 ms window where the session
  /// is over (and `workInFlightProvider` therefore reports false) while the
  /// user's clipboard has not been handed back yet. A Sparkle install relaunches
  /// the app, which would take the process down inside that window and lose it.
  ///
  /// Declining to START an install for 200 ms is a strictly smaller refusal than
  /// the mid-dictation one already shipping beside it. Wired in
  /// `WisprBootstrapper` to `ClipboardCleanup.hasPending`.
  @ObservationIgnored var clipboardCleanupPendingProvider: (() -> Bool)?

  /// #5480: additional activity gates (meeting, external import, export,
  /// suspended hotkeys, modal/sheet, Quick Add, incomplete onboarding).
  @ObservationIgnored var extraBusyProvider: (() -> Bool)?

  /// #5480: returns true if any user-facing window is visible or
  /// miniaturized. Nil defaults fail closed (`true`) to prevent closing active windows.
  @ObservationIgnored var hasOpenUserWindowProvider: (() -> Bool)?

  /// #5480: presenter for parked update confirmation when clicking Check for Updates.
  @ObservationIgnored var parkedConfirmationPresenter: (any ParkedUpdateConfirmationPresenting)?

  /// #1019: when the last update-check cycle FINISHED having reached the feed
  /// (update found, none found, or user-cancelled install). Nil until the first
  /// such outcome. A genuine network/parse failure does NOT update this, so the
  /// event-driven cooldown is not consumed and the next wake/network trigger
  /// re-checks.
  @ObservationIgnored private(set) var lastCheckOutcomeAt: Date?

  @ObservationIgnored private(set) var pendingSilentInstall: PendingSilentInstall?
  @ObservationIgnored private(set) var silentInstallTriggered: Bool = false
  @ObservationIgnored private(set) var pendingDeferredPromptVersion: String?
  @ObservationIgnored private(set) var isSystemAsleep: Bool = false
  @ObservationIgnored private(set) var isDisplayAsleep: Bool = false
  @ObservationIgnored private(set) var isScreenLocked: Bool = false

  @ObservationIgnored private var approvedScheduledPromptVersion: String?
  @ObservationIgnored private var silentRetryBackoffUntil: Date?
  @ObservationIgnored private var deferredPromptRetryBackoffUntil: Date?
  @ObservationIgnored private var didConsumeSilentRelaunchSuppression: Bool = false
  @ObservationIgnored private var hasReceivedInitialPreferenceKVO: Bool = false
  @ObservationIgnored private var updaterPreferenceObservation: NSKeyValueObservation?
  @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
  @ObservationIgnored private var distributedObservers: [NSObjectProtocol] = []
  @ObservationIgnored private var idleWatchTask: Task<Void, Never>?
  @ObservationIgnored private var refusalRecoveryTask: Task<Void, Never>?
  @ObservationIgnored private var activeConfirmationTask: Task<Void, Never>?

  init(
    updaterController: SPUStandardUpdaterController?,
    defaults: UserDefaults = .standard,
    notifier: (any UpdateNotifying)? = nil,
    attendedCheck: (@MainActor () -> Void)? = nil,
    preferenceProbe: (any AutomaticUpdatesPreferenceProbe)? = nil,
    systemIdleProbe: (any SystemIdleProbing)? = nil,
    parkedConfirmationPresenter: (any ParkedUpdateConfirmationPresenting)? = nil,
    nowProvider: (@MainActor () -> Date)? = nil,
    sleepHandler: (@MainActor (Duration) async throws -> Void)? = nil,
    performOnMainRunLoop: (@MainActor (@escaping @MainActor @Sendable () -> Void) -> Void)? = nil,
    workspaceNotificationCenter: NotificationCenter? = nil,
    distributedNotificationCenter: NotificationCenter? = nil,
    launchDate: Date? = nil,
    currentBundleVersion: String? = nil,
    isDisplayAsleepProvider: (@MainActor () -> Bool)? = nil,
    isScreenLockedProvider: (@MainActor () -> Bool)? = nil,
    displayAsleepSnapshotReader: (@MainActor () -> Bool?)? = nil,
    screenLockedSnapshotReader: (@MainActor () -> Bool?)? = nil
  ) {
    let resolvedNow = nowProvider ?? { Date() }
    let resolvedBundleVersion = currentBundleVersion ?? AppConstants.appVersion
    let resolvedAttendedCheck =
      attendedCheck ?? { [weak updaterController] in
        updaterController?.checkForUpdates(nil)
      }
    let resolvedDisplaySnapshotReader: (@MainActor () -> Bool?)? =
      displayAsleepSnapshotReader
      ?? ((isDisplayAsleepProvider == nil && workspaceNotificationCenter == nil)
        ? Self.readAllDisplaysAsleep : nil)
    let resolvedScreenLockedSnapshotReader: (@MainActor () -> Bool?)? =
      screenLockedSnapshotReader
      ?? ((isScreenLockedProvider == nil && distributedNotificationCenter == nil)
        ? Self.readCurrentScreenLocked : nil)

    self.updaterController = updaterController
    self.defaults = defaults
    self.attendedCheck = resolvedAttendedCheck
    self.notifier = notifier ?? UpdateNotificationPresenter()
    self.preferenceProbeStorage = preferenceProbe
    self.systemIdleProbe = systemIdleProbe ?? LiveSystemIdleProbe()
    self.parkedConfirmationPresenter = parkedConfirmationPresenter
    self.now = resolvedNow
    self.sleepHandler = sleepHandler ?? { duration in
      try await Task.sleep(for: duration)
    }
    self.performOnMainRunLoop =
      performOnMainRunLoop ?? { block in
        RunLoop.main.perform(inModes: [.default]) {
          MainActor.assumeIsolated {
            block()
          }
        }
      }
    self.workspaceNotificationCenter =
      workspaceNotificationCenter ?? NSWorkspace.shared.notificationCenter
    self.distributedNotificationCenter =
      distributedNotificationCenter ?? DistributedNotificationCenter.default()
    self.launchDate = launchDate ?? resolvedNow()
    self.currentBundleVersion = resolvedBundleVersion
    self.isDisplayAsleepProvider = isDisplayAsleepProvider
    self.isScreenLockedProvider = isScreenLockedProvider
    self.displayAsleepSnapshotReader = resolvedDisplaySnapshotReader
    self.screenLockedSnapshotReader = resolvedScreenLockedSnapshotReader
    self.isDisplayAsleep =
      isDisplayAsleepProvider?() ?? resolvedDisplaySnapshotReader?() ?? false
    self.isScreenLocked =
      isScreenLockedProvider?() ?? resolvedScreenLockedSnapshotReader?() ?? false
    self.automaticallyInstallsUpdates =
      preferenceProbe?.automaticallyDownloadsUpdates
      ?? updaterController?.updater.automaticallyDownloadsUpdates
      ?? false

    self.service = UpdateAvailabilityService(
      installAction: resolvedAttendedCheck,
      defaults: defaults,
      currentBundleVersion: resolvedBundleVersion
    )
    // #1019: react to every availability change — fire the once-per-version
    // notification and refresh the menu-bar icon.
    self.service.onAvailabilityChange = { [weak self] in
      self?.handleAvailabilityChanged()
    }
    // Route a notification tap through the active-dictation and version guard.
    self.notifier.onInstallTapped = { [weak self] in
      self?.handleNotificationInstallTapped()
    }
    self.notifier.onInstallVersionTapped = { [weak self] offeredDisplayVersion in
      self?.handleNotificationInstallTapped(expectedDisplayVersion: offeredDisplayVersion)
    }
    // #1019 (Codex P1): `rehydratePendingIfNewer()` runs INSIDE the service
    // initializer above — before this hook is installed. So a persisted-pending
    // update newer than the current bundle would set `.available` with the hook
    // still nil and miss its once-per-version notification (and a later
    // same-version `noteAvailable` returns early). Replay the current
    // availability now that the hook is live; the per-version marker keeps this
    // idempotent across relaunch.
    if case .available = service.state {
      handleAvailabilityChanged()
    }

    observeUpdaterAutomaticDownloadsIfAvailable()
    registerPowerAndLockObservers()
  }

  isolated deinit {
    idleWatchTask?.cancel()
    refusalRecoveryTask?.cancel()
    activeConfirmationTask?.cancel()
    updaterPreferenceObservation?.invalidate()
    for observer in workspaceObservers {
      workspaceNotificationCenter.removeObserver(observer)
    }
    for observer in distributedObservers {
      distributedNotificationCenter.removeObserver(observer)
    }
  }

  private var resolvedPreferenceProbe: (any AutomaticUpdatesPreferenceProbe)? {
    preferenceProbeStorage ?? updaterController?.updater
  }

  var allowsAutomaticUpdates: Bool {
    resolvedPreferenceProbe?.allowsAutomaticUpdates ?? false
  }

  var hasParkedSilentInstall: Bool {
    pendingSilentInstall != nil
  }

  private func observeUpdaterAutomaticDownloadsIfAvailable() {
    guard preferenceProbeStorage == nil, let updater = updaterController?.updater else { return }
    updaterPreferenceObservation = updater.observe(
      \.automaticallyDownloadsUpdates,
      options: [.initial, .new]
    ) { [weak self] _, change in
      let newValue = change.newValue
      guard let newValue else { return }
      if Thread.isMainThread {
        MainActor.assumeIsolated {
          self?.handleKVOAutomaticallyDownloadsUpdate(newValue)
        }
      } else {
        Task { @MainActor [weak self] in
          self?.handleKVOAutomaticallyDownloadsUpdate(newValue)
        }
      }
    }
  }

  private func handleKVOAutomaticallyDownloadsUpdate(_ newValue: Bool) {
    if !hasReceivedInitialPreferenceKVO {
      hasReceivedInitialPreferenceKVO = true
      automaticallyInstallsUpdates = newValue
      return
    }
    applyAutomaticallyDownloadsUpdate(to: newValue)
  }

  private func registerPowerAndLockObservers() {
    let willSleep = workspaceNotificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.handleSystemWillSleep()
      }
    }
    let didWake = workspaceNotificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.handleSystemDidWake()
      }
    }
    let screensDidSleep = workspaceNotificationCenter.addObserver(
      forName: NSWorkspace.screensDidSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.isDisplayAsleep = true
      }
    }
    let screensDidWake = workspaceNotificationCenter.addObserver(
      forName: NSWorkspace.screensDidWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.isDisplayAsleep = false
      }
    }
    workspaceObservers = [willSleep, didWake, screensDidSleep, screensDidWake]

    let screenLocked = distributedNotificationCenter.addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.isScreenLocked = true
      }
    }
    let screenUnlocked = distributedNotificationCenter.addObserver(
      forName: Notification.Name("com.apple.screenIsUnlocked"),
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.isScreenLocked = false
      }
    }
    distributedObservers = [screenLocked, screenUnlocked]
  }

  private func handleSystemWillSleep() {
    isSystemAsleep = true
    idleWatchTask?.cancel()
    idleWatchTask = nil
  }

  private func handleSystemDidWake() {
    isSystemAsleep = false
    refreshHardwareDisplayAndLockState()
    armIdleWatchIfNeeded()
  }

  /// Queries online displays; returns `nil` if display list is unavailable.
  static func readAllDisplaysAsleep() -> Bool? {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
      return nil
    }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 else {
      return nil
    }
    return displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
  }

  /// Reads lock state from the Core Graphics session dictionary; returns `nil`
  /// when unavailable so callers retain the last known state.
  static func readCurrentScreenLocked() -> Bool? {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return nil
    }
    return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
  }

  private func refreshHardwareDisplayAndLockState() {
    if let displayAsleep = displayAsleepSnapshotReader?() {
      isDisplayAsleep = displayAsleep
    }
    if let screenLocked = screenLockedSnapshotReader?() {
      isScreenLocked = screenLocked
    }
  }

  /// Toggles automatic background download/idle install preference.
  func setAutomaticallyInstallsUpdates(_ enabled: Bool) {
    if let probe = resolvedPreferenceProbe {
      if enabled {
        // Sparkle silently ignores automaticallyDownloadsUpdates = true when
        // automaticallyChecksForUpdates is false (SPUUpdaterSettings.m:332).
        probe.automaticallyChecksForUpdates = true
      }
      probe.automaticallyDownloadsUpdates = enabled
    }
    applyAutomaticallyDownloadsUpdate(to: enabled)
  }

  private func applyAutomaticallyDownloadsUpdate(to enabled: Bool) {
    let previous = automaticallyInstallsUpdates
    automaticallyInstallsUpdates = enabled
    guard enabled != previous else { return }

    if !enabled {
      idleWatchTask?.cancel()
      idleWatchTask = nil
      if let pending = pendingSilentInstall {
        service.noteAvailable(pending.asAvailableUpdate)
      }
      return
    }

    pendingDeferredPromptVersion = nil
    deferredPromptRetryBackoffUntil = nil
    if pendingSilentInstall != nil {
      silentRetryBackoffUntil = nil
      if case .none = service.state {} else {
        service.noteResolved(installedVersion: nil)
      }
      armIdleWatchIfNeeded()
    } else if case .available = service.state,
      let probe = resolvedPreferenceProbe,
      !probe.sessionInProgress
    {
      probe.checkForUpdatesInBackground()
    }
  }

  // MARK: - Proactive update checks (issue #958)

  /// Cooldown for the `launch` trigger, anchored on Sparkle's own
  /// `lastUpdateCheckDate`. 1h matches the scheduled cadence (`SUScheduledCheckInterval`),
  /// which is also Sparkle's enforced minimum interval. Launch coalesces with
  /// Sparkle's scheduled background checks across relaunch.
  static let proactiveCheckCooldown: TimeInterval = 3600

  /// #1019: cooldown for the event-driven triggers (`foreground`/`wake`/
  /// `network`). Anchored on `UpdateCoordinator`'s OWN outcome timestamp
  /// (`lastCheckOutcomeAt`), NOT Sparkle's `lastUpdateCheckDate` — Sparkle
  /// stamps its date when the driver *starts* (before the outcome is known), so
  /// it cannot distinguish a failed check from a successful one. 30 min gives an
  /// always-on user near-current freshness on wake/reconnect without hammering
  /// the feed; Sparkle's hourly scheduled check remains the floor.
  static let foregroundCheckCooldown: TimeInterval = 1800

  /// Triggers gated on the local outcome-aware cooldown (vs `launch`, which
  /// stays on Sparkle's check-date).
  private static let outcomeAwareTriggers: Set<String> = ["foreground", "wake", "network"]

  /// Issue #958: proactive, cooldown-gated background update check. Fires
  /// Sparkle's BACKGROUND driver (→ gentle banner via the user-driver delegate
  /// for non-critical updates), NOT the attended `checkForUpdates`. Called on
  /// launch (right after `startUpdater()`) and on app-foreground. Returns
  /// whether a check was actually triggered (for tests + telemetry).
  ///
  /// The `automaticallyChecksForUpdates` guard is a PRODUCT choice (respect a
  /// user who explicitly opted out), not a Sparkle requirement — the direct
  /// background call would run regardless. The cooldown is anchored on
  /// `lastUpdateCheckDate` so launch / foreground / scheduled checks coalesce
  /// (Sparkle also no-ops a background check while a session is in progress).
  @discardableResult
  func checkForUpdatesProactively(
    trigger: String,
    now: Date = Date(),
    probe: (any ProactiveUpdaterProbe)? = nil
  ) -> Bool {
    let resolved: (any ProactiveUpdaterProbe)? = probe ?? updaterController?.updater
    guard let updater = resolved else {
      reportProactive(trigger: trigger, fired: false, reason: "no_updater")
      return false
    }
    guard updater.automaticallyChecksForUpdates else {
      reportProactive(trigger: trigger, fired: false, reason: "auto_checks_off")
      return false
    }
    // Sparkle no-ops `checkForUpdatesInBackground` while a session is already in
    // progress (SPUUpdater.m:664-667 / SPUUpdater.h:130). Skip here so we never
    // claim `fired=true` for a call that would do nothing.
    guard !updater.sessionInProgress else {
      reportProactive(trigger: trigger, fired: false, reason: "session_in_progress")
      return false
    }
    // #1019: event-driven triggers gate on the local outcome-aware timestamp;
    // `launch` keeps Sparkle's check-date anchor (coalesces with scheduled
    // background checks across relaunch).
    let elapsed: TimeInterval
    let cooldown: TimeInterval
    if Self.outcomeAwareTriggers.contains(trigger) {
      elapsed = lastCheckOutcomeAt.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
      cooldown = Self.foregroundCheckCooldown
    } else {
      elapsed =
        updater.lastUpdateCheckDate.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
      cooldown = Self.proactiveCheckCooldown
    }
    guard elapsed >= cooldown else {
      reportProactive(trigger: trigger, fired: false, reason: "cooldown")
      return false
    }
    reportProactive(trigger: trigger, fired: true, reason: "fired")
    updater.checkForUpdatesInBackground()
    return true
  }

  /// #1019: records the outcome of an update-check cycle (called from
  /// `SparkleUpdateController.didFinishUpdateCycleFor`). `success` means the
  /// cycle reached the feed — update found, none found, or user-cancelled
  /// install — vs a genuine network/parse failure. Only a successful outcome
  /// consumes the event-driven cooldown; a failure leaves `lastCheckOutcomeAt`
  /// untouched so the next wake/network trigger re-checks instead of waiting
  /// out a cooldown that was never earned.
  func recordUpdateCheckOutcome(success: Bool, at date: Date = Date()) {
    guard success else { return }
    lastCheckOutcomeAt = date
  }

  /// Emits telemetry on EVERY proactive-check return path (bounded `reason`:
  /// fired / cooldown / auto_checks_off / no_updater / session_in_progress) plus
  /// an `.info` breadcrumb in `~/Library/Logs/EnviousWispr/app.log` for field
  /// diagnosis + runtime UAT. `.info` (not `.debug`) so the line is not filtered
  /// out by the file-sink log level. The breadcrumb is an unstructured `Task`
  /// (AppLogger is an actor, this is a sync @MainActor method); a single
  /// fire-and-forget log emit cannot affect the update limb.
  private func reportProactive(trigger: String, fired: Bool, reason: String) {
    TelemetryService.shared.updateProactiveCheckTriggered(
      trigger: trigger, fired: fired, reason: reason)
    Task {
      await AppLogger.shared.log(
        "proactive check trigger=\(trigger) fired=\(fired) reason=\(reason)",
        level: .info, category: "Update")
    }
  }

  /// #3385: assign attribution only when this click can begin a new session.
  /// Still forward an active-session click so Sparkle can bring its UI forward.
  func checkForUpdatesFromWhatsNew(
    probe: (any ProactiveUpdaterProbe)? = nil
  ) {
    requestUserUpdateAction(source: "whats_new_menu", mode: .checkForUpdates, probe: probe)
  }

  /// Sparkle also reports user-initiated checks through its default-UI callback.
  /// Keep that entry point's source; a scheduled presentation owns its own source.
  /// With no explicit source, the default UI is the only attribution we know.
  func noteSparkleShowingUpdate(userInitiated: Bool) {
    if userInitiated == false || lastInstallSource == nil {
      lastInstallSource = "sparkle_default"
    }
  }

  // MARK: - Availability surfaces (#1019)

  /// Fired on every `UpdateAvailabilityService.state` mutation. Fires the
  /// once-per-version macOS notification (non-critical only) and re-publishes
  /// to the menu-bar icon-refresh hook.
  private func handleAvailabilityChanged() {
    fireUpdateNotificationIfNeeded()
    onAvailabilityChange?()
  }

  /// Posts exactly one macOS notification per newly-available non-critical
  /// version. Critical updates route to Sparkle's own UX, so they get no gentle
  /// notification. The per-version marker persists across relaunch so a
  /// rehydrated pending state does not re-fire.
  private func fireUpdateNotificationIfNeeded() {
    guard case .available(let update) = service.state, !update.isCriticalUpdate else { return }
    guard defaults.string(forKey: Self.kLastNotifiedVersion) != update.versionString else { return }
    defaults.set(update.versionString, forKey: Self.kLastNotifiedVersion)
    notifier.post(displayVersion: update.displayVersion)
  }

  /// #1029: install the notification tap delegate eagerly at launch, decoupled
  /// from posting. Called once from `WisprBootstrapper.applicationWillFinishLaunching`
  /// (NOT from `init`, which runs in unit tests and must keep the notifier inert).
  /// Without this, a relaunch where the pending update matches the last-notified
  /// version returns from `fireUpdateNotificationIfNeeded` before `post`, leaving
  /// the delegate uninstalled — so a tap on the already-delivered notification (or
  /// a cold launch from it) would route nowhere.
  func activateNotificationTapRouting() {
    notifier.activateTapRouting()
  }

  /// Unified user-action funnel consolidating Menu Check, What's New Check,
  /// Menu Install, Banner click, and Notification tap.
  @discardableResult
  func requestUserUpdateAction(
    source: String,
    mode: UserUpdateActionMode,
    probe: (any ProactiveUpdaterProbe)? = nil,
    expectedVersionString: String? = nil,
    expectedDisplayVersion: String? = nil
  ) -> Task<Void, Never>? {
    switch mode {
    case .checkForUpdates:
      if let pending = pendingSilentInstall, !silentInstallTriggered {
        if let existingTask = activeConfirmationTask {
          return existingTask
        }
        guard let presenter = parkedConfirmationPresenter else {
          return nil
        }
        let task = Task { @MainActor [weak self] in
          guard let self else { return }
          defer { self.activeConfirmationTask = nil }
          let confirmed = await presenter.confirmInstall(displayVersion: pending.displayVersion)
          guard confirmed else { return }
          await self.waitUntilRelaunchIsSafe()
          guard !Task.isCancelled else { return }
          guard let currentPending = self.pendingSilentInstall, !self.silentInstallTriggered else {
            return
          }
          self.installParkedSilentUpdate(currentPending, source: source)
        }
        activeConfirmationTask = task
        return task
      }
      let updater: (any ProactiveUpdaterProbe)? =
        probe ?? updaterController?.updater
      if updater?.sessionInProgress != true {
        lastInstallSource = source
      }
      attendedCheck()
      return nil

    case .installAvailable:
      guard !installRefusedNow else { return nil }
      guard case .available(let update) = service.state else { return nil }
      if let expectedVersionString, update.versionString != expectedVersionString {
        return nil
      }
      if let expectedDisplayVersion, update.displayVersion != expectedDisplayVersion {
        return nil
      }
      if let pending = pendingSilentInstall,
        !silentInstallTriggered,
        pending.versionString == update.versionString
      {
        installParkedSilentUpdate(pending, source: source)
        return nil
      }
      triggerGuardedInstall(source: source)
      return nil
    }
  }

  /// Install entry from the menu-bar "update ready" item. Guarded on active
  /// dictation (defense-in-depth — the item is also disabled in that state).
  func installFromMenu() {
    requestUserUpdateAction(source: "menu_update_item", mode: .installAvailable)
  }

  /// Install entry from a notification tap. Guarded on active dictation so a
  /// tap mid-dictation never relaunches the app and destroys in-flight work;
  /// the user can tap again once dictation ends.
  private func handleNotificationInstallTapped(expectedDisplayVersion: String? = nil) {
    requestUserUpdateAction(
      source: "notification",
      mode: .installAvailable,
      expectedDisplayVersion: expectedDisplayVersion
    )
  }

  /// Whether an install must be refused right now.
  ///
  /// ONE authority, read by both the guard below and the menu's `installEnabled`
  /// (#2197). They were briefly separate, and the menu rendered an ENABLED
  /// Install item that this guard then silently swallowed — found in diff review.
  /// Anything that can refuse an install belongs here, not in a second copy of
  /// the condition.
  var installRefusedNow: Bool {
    (workInFlightProvider?() ?? false) || (clipboardCleanupPendingProvider?() ?? false)
  }

  var isBusyForAutomatedUpdate: Bool {
    installRefusedNow || (extraBusyProvider?() ?? false)
  }

  var effectiveDisplayAsleep: Bool {
    isDisplayAsleepProvider?() ?? isDisplayAsleep
  }

  var effectiveScreenLocked: Bool {
    isScreenLockedProvider?() ?? isScreenLocked
  }

  /// #3194 (cloud review): the relaunch boundary. `installRefusedNow` gates the click, but Sparkle
  /// confirms and relaunches later, so work that starts in between (a file transcription begun
  /// while the update dialog resolves) would still be cut off. Sparkle asks
  /// `shouldPostponeRelaunchForUpdate` right before it relaunches; the controller holds the
  /// relaunch until this returns. Returns at once when nothing refuses.
  func waitUntilRelaunchIsSafe(pollInterval: Duration = .milliseconds(500)) async {
    while installRefusedNow, !Task.isCancelled {
      try? await sleepHandler(pollInterval)
    }
  }

  private func triggerGuardedInstall(source: String) {
    guard !installRefusedNow else { return }
    // #1029: only install when an update is actually available. With the tap
    // delegate now active on every launch, a tap on a STALE delivered
    // notification (its version already installed, pending state cleared by
    // rehydrate) must not start a spurious Sparkle check — `triggerInstall()`
    // flips the surface to `.resolving` and, with nothing persisted, the
    // watchdog cannot restore it, wedging the menu-bar cue. Menu/banner
    // affordances render only while `.available`, so this is a no-op for them.
    guard case .available(let update) = service.state else { return }
    lastInstallSource = source
    recordInstallAttempt(version: update.versionString, source: source)
    service.triggerInstall()
  }

  private func installParkedSilentUpdate(_ pending: PendingSilentInstall, source: String) {
    lastInstallSource = source
    silentInstallTriggered = true
    recordInstallAttempt(version: pending.versionString, source: source)
    idleWatchTask?.cancel()
    idleWatchTask = nil
    refusalRecoveryTask?.cancel()
    refusalRecoveryTask = nil
    let handler = pending.handler
    performOnMainRunLoop {
      handler()
    }
  }

  // MARK: - Silent idle apply, quit attribution & relaunch suppression (#5480)

  /// Parks Sparkle's deferred installation handler so it can fire automatically
  /// once the system has been idle with no open user windows.
  func parkSilentInstall(
    versionString: String,
    displayVersion: String,
    isCriticalUpdate: Bool,
    immediateInstallHandler: @escaping @MainActor @Sendable () -> Void
  ) {
    let wasSameVersion = pendingSilentInstall?.versionString == versionString
    refusalRecoveryTask?.cancel()
    refusalRecoveryTask = nil
    silentInstallTriggered = false
    if !wasSameVersion {
      silentRetryBackoffUntil = nil
    }
    pendingSilentInstall = PendingSilentInstall(
      versionString: versionString,
      displayVersion: displayVersion,
      isCriticalUpdate: isCriticalUpdate,
      handler: immediateInstallHandler,
      parkedAt: now()
    )
    // Stay quiet in UI cues while auto-install is waiting for idle.
    if case .none = service.state {} else {
      service.noteResolved(installedVersion: nil)
    }
    armIdleWatchIfNeeded()
  }

  func armIdleWatchIfNeeded() {
    guard !isSystemAsleep else { return }
    let needsSilentWatch =
      pendingSilentInstall != nil && automaticallyInstallsUpdates && !silentInstallTriggered
    let needsDeferredPromptWatch = pendingDeferredPromptVersion != nil
    guard needsSilentWatch || needsDeferredPromptWatch else { return }

    idleWatchTask?.cancel()
    idleWatchTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.runIdleWatchLoop()
    }
  }

  private func runIdleWatchLoop() async {
    while !Task.isCancelled {
      guard !isSystemAsleep else { break }

      let currentNow = now()
      let wantsSilentInstall =
        pendingSilentInstall != nil && automaticallyInstallsUpdates && !silentInstallTriggered
      let wantsDeferredPrompt = pendingDeferredPromptVersion != nil
      guard wantsSilentInstall || wantsDeferredPrompt else { break }

      let sleepSeconds = nextIdleWatchDelay(
        wantsSilentInstall: wantsSilentInstall,
        wantsDeferredPrompt: wantsDeferredPrompt,
        nowDate: currentNow
      )

      if sleepSeconds == 0 {
        let dispatched = dispatchReadyIdleAction(
          wantsSilentInstall: wantsSilentInstall,
          wantsDeferredPrompt: wantsDeferredPrompt
        )
        if dispatched {
          break
        }
        do {
          try await sleepHandler(.seconds(Self.adaptiveCheckIntervalMin))
        } catch {
          break
        }
        continue
      }

      do {
        try await sleepHandler(.seconds(sleepSeconds))
      } catch {
        break
      }
    }
  }

  private func nextIdleWatchDelay(
    wantsSilentInstall: Bool,
    wantsDeferredPrompt: Bool,
    nowDate: Date
  ) -> TimeInterval {
    guard let idleSeconds = systemIdleProbe.secondsSinceLastUserInput() else {
      return Self.adaptiveCheckIntervalMin
    }
    let remainingIdle = Self.idleThresholdSeconds - idleSeconds
    if remainingIdle > 0 {
      return min(Self.adaptiveCheckIntervalMax, max(Self.adaptiveCheckIntervalMin, remainingIdle))
    }

    if wantsSilentInstall,
      let backoffUntil = silentRetryBackoffUntil,
      backoffUntil > nowDate
    {
      let remainingBackoff = backoffUntil.timeIntervalSince(nowDate)
      return min(
        Self.adaptiveCheckIntervalMax,
        max(Self.adaptiveCheckIntervalMin, remainingBackoff)
      )
    }

    if !wantsSilentInstall,
      wantsDeferredPrompt,
      let backoffUntil = deferredPromptRetryBackoffUntil,
      backoffUntil > nowDate
    {
      let remainingBackoff = backoffUntil.timeIntervalSince(nowDate)
      return min(
        Self.adaptiveCheckIntervalMax,
        max(Self.adaptiveCheckIntervalMin, remainingBackoff)
      )
    }

    if wantsSilentInstall && canFireSilentIdleInstallRightNow(nowDate: nowDate) {
      return 0
    }
    if wantsDeferredPrompt && canTriggerDeferredPromptRightNow(nowDate: nowDate) {
      return 0
    }
    return Self.adaptiveCheckIntervalMin
  }

  private func canFireSilentIdleInstallRightNow(nowDate: Date) -> Bool {
    guard !isSystemAsleep else { return false }
    guard automaticallyInstallsUpdates else { return false }
    guard !silentInstallTriggered, pendingSilentInstall != nil else { return false }
    if let backoffUntil = silentRetryBackoffUntil, backoffUntil > nowDate {
      return false
    }
    guard !isBusyForAutomatedUpdate else { return false }
    // Fail closed (`true`) when no window provider is wired.
    guard !(hasOpenUserWindowProvider?() ?? true) else { return false }
    return systemIdleProbe.isSystemIdleForUpdate(minimumIdleSeconds: Self.idleThresholdSeconds)
  }

  private func canTriggerDeferredPromptRightNow(nowDate: Date) -> Bool {
    guard !isSystemAsleep else { return false }
    refreshHardwareDisplayAndLockState()
    guard !effectiveDisplayAsleep, !effectiveScreenLocked else { return false }
    guard !isBusyForAutomatedUpdate else { return false }
    guard pendingDeferredPromptVersion != nil else { return false }
    if let backoffUntil = deferredPromptRetryBackoffUntil, backoffUntil > nowDate {
      return false
    }
    guard let probe = resolvedPreferenceProbe, !probe.sessionInProgress else { return false }
    return systemIdleProbe.isSystemIdleForUpdate(minimumIdleSeconds: Self.idleThresholdSeconds)
  }

  @discardableResult
  private func dispatchReadyIdleAction(
    wantsSilentInstall: Bool,
    wantsDeferredPrompt: Bool
  ) -> Bool {
    let currentNow = now()
    if wantsSilentInstall && canFireSilentIdleInstallRightNow(nowDate: currentNow) {
      performOnMainRunLoop { [weak self] in
        self?.executeSilentIdleInstallIfStillValid()
      }
      return true
    }
    if wantsDeferredPrompt && canTriggerDeferredPromptRightNow(nowDate: currentNow) {
      performOnMainRunLoop { [weak self] in
        self?.executeDeferredPromptCheckIfStillValid()
      }
      return true
    }
    return false
  }

  private func executeSilentIdleInstallIfStillValid() {
    let currentNow = now()
    guard canFireSilentIdleInstallRightNow(nowDate: currentNow),
      let pending = pendingSilentInstall
    else {
      armIdleWatchIfNeeded()
      return
    }

    lastInstallSource = "silent_idle"
    silentInstallTriggered = true
    defaults.set(currentNow.timeIntervalSince1970, forKey: Self.kSilentRelaunchPendingTimestamp)
    recordInstallAttempt(version: pending.versionString, source: "silent_idle")
    scheduleSilentInstallRefusalRecovery()
    pending.handler()
  }

  private func executeDeferredPromptCheckIfStillValid() {
    let currentNow = now()
    guard canTriggerDeferredPromptRightNow(nowDate: currentNow), let probe = resolvedPreferenceProbe else {
      armIdleWatchIfNeeded()
      return
    }
    deferredPromptRetryBackoffUntil = currentNow.addingTimeInterval(Self.silentRetryBackoffSeconds)
    probe.checkForUpdatesInBackground()
  }

  private func scheduleSilentInstallRefusalRecovery() {
    refusalRecoveryTask?.cancel()
    refusalRecoveryTask = Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await self.sleepHandler(.seconds(Self.refusalRecoveryDelaySeconds))
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
      self.recoverFromSilentInstallTimeoutIfStillAlive()
    }
  }

  private func recoverFromSilentInstallTimeoutIfStillAlive() {
    guard pendingSilentInstall != nil, silentInstallTriggered else { return }
    defaults.removeObject(forKey: Self.kSilentRelaunchPendingTimestamp)
    silentInstallTriggered = false
    silentRetryBackoffUntil = now().addingTimeInterval(Self.silentRetryBackoffSeconds)
    armIdleWatchIfNeeded()
  }

  /// Consumes the cross-launch silent-relaunch window suppression token.
  /// Returns `true` when this launch happened within `silentRelaunchTTLSeconds`
  /// after a silent idle install triggered relaunch.
  func consumeSilentRelaunchSuppression() -> Bool {
    defer {
      defaults.removeObject(forKey: Self.kSilentRelaunchPendingTimestamp)
    }
    let timestamp = defaults.double(forKey: Self.kSilentRelaunchPendingTimestamp)
    guard timestamp > 0 else { return false }
    let age = now().timeIntervalSince1970 - timestamp
    guard age >= 0, age <= Self.silentRelaunchTTLSeconds else { return false }
    didConsumeSilentRelaunchSuppression = true
    return true
  }

  /// Emits `install_on_quit` attribution on app termination ONLY when a parked
  /// silent update has not already been fired via silent idle apply.
  func recordInstallOnQuitBeforeTerminationIfNeeded() {
    guard let pending = pendingSilentInstall, !silentInstallTriggered else { return }
    lastInstallSource = "install_on_quit"
    recordInstallAttempt(version: pending.versionString, source: "install_on_quit")
    TelemetryService.shared.updateInstallStarted(
      version: pending.versionString,
      isCritical: pending.isCriticalUpdate,
      source: "install_on_quit"
    )
    TelemetryService.shared.flushTelemetry(reason: .updateInstall)
  }

  // MARK: - 2+-versions-behind prompt scheduling (#5480)

  func versionsBehindCount(
    currentVersion: String,
    appcastVersions: [String],
    selectedCandidateVersion: String
  ) -> Int {
    var distinctEligible: Set<String> = []
    for version in appcastVersions {
      guard UpdateAvailabilityService.compareVersions(version, currentVersion) > 0 else {
        continue
      }
      guard UpdateAvailabilityService.compareVersions(version, selectedCandidateVersion) <= 0 else {
        continue
      }
      distinctEligible.insert(version)
    }
    return distinctEligible.count
  }

  func evaluateScheduledPrompt(
    version: String,
    isCritical: Bool,
    appcastVersions: [String]
  ) -> ScheduledPromptDecision {
    if isCritical {
      return .showNow
    }
    let behindCount = versionsBehindCount(
      currentVersion: currentBundleVersion,
      appcastVersions: appcastVersions,
      selectedCandidateVersion: version
    )
    guard behindCount >= 2 else {
      return .gentleOnly
    }
    guard defaults.string(forKey: Self.kLastPromptedVersion) != version else {
      return .gentleOnly
    }

    refreshHardwareDisplayAndLockState()

    let canShowAtLaunch: Bool = {
      let elapsedSinceLaunch = now().timeIntervalSince(launchDate)
      let withinLaunchWindow =
        elapsedSinceLaunch >= 0 && elapsedSinceLaunch <= Self.launchPromptWindowSeconds
      return withinLaunchWindow && !wasSilentRelaunchThisLaunch()
    }()
    let canShowAtIdle =
      systemIdleProbe.isSystemIdleForUpdate(minimumIdleSeconds: Self.idleThresholdSeconds)

    if !isSystemAsleep,
      !effectiveDisplayAsleep,
      !effectiveScreenLocked,
      !isBusyForAutomatedUpdate,
      canShowAtLaunch || canShowAtIdle
    {
      approvedScheduledPromptVersion = version
      return .showNow
    }

    deferredPromptRetryBackoffUntil = nil
    pendingDeferredPromptVersion = version
    armIdleWatchIfNeeded()
    return .deferUntilIdle
  }

  private func wasSilentRelaunchThisLaunch() -> Bool {
    if didConsumeSilentRelaunchSuppression {
      return true
    }
    let timestamp = defaults.double(forKey: Self.kSilentRelaunchPendingTimestamp)
    guard timestamp > 0 else { return false }
    let age = now().timeIntervalSince1970 - timestamp
    return age >= 0 && age <= Self.silentRelaunchTTLSeconds
  }

  func consumeApprovedScheduledPrompt(version: String, userInitiated: Bool) -> Bool {
    guard !userInitiated, approvedScheduledPromptVersion == version else { return false }
    approvedScheduledPromptVersion = nil
    return true
  }

  /// Final next-turn safety gate before bringing an approved fresh 2+-behind
  /// Sparkle window forward and marking the version prompted.
  func confirmApprovedPromptPresentationIfSafe(
    version: String,
    sessionInProgress: Bool
  ) -> Bool {
    guard sessionInProgress else { return false }
    refreshHardwareDisplayAndLockState()
    guard !isSystemAsleep, !effectiveDisplayAsleep, !effectiveScreenLocked else { return false }
    guard !isBusyForAutomatedUpdate else { return false }
    defaults.set(version, forKey: Self.kLastPromptedVersion)
    if pendingDeferredPromptVersion == version {
      pendingDeferredPromptVersion = nil
    }
    deferredPromptRetryBackoffUntil = nil
    return true
  }

  func handleUserSkippedVersion(_ versionString: String) {
    if pendingDeferredPromptVersion == versionString {
      pendingDeferredPromptVersion = nil
      deferredPromptRetryBackoffUntil = nil
    }
    if pendingSilentInstall?.versionString == versionString {
      pendingSilentInstall = nil
      silentInstallTriggered = false
      refusalRecoveryTask?.cancel()
      refusalRecoveryTask = nil
    }
    service.clearSkippedUpdate(version: versionString)
  }

  func handleUpdateCycleDidFinish(
    suppressedGentleDeferral: Bool = false,
    reachedFeed: Bool = true
  ) {
    approvedScheduledPromptVersion = nil
    if suppressedGentleDeferral {
      deferredPromptRetryBackoffUntil = nil
      return
    }
    if pendingSilentInstall != nil {
      pendingSilentInstall = nil
      silentInstallTriggered = false
      refusalRecoveryTask?.cancel()
      refusalRecoveryTask = nil
      defaults.removeObject(forKey: Self.kSilentRelaunchPendingTimestamp)
    }
    if pendingDeferredPromptVersion != nil {
      if reachedFeed {
        pendingDeferredPromptVersion = nil
        deferredPromptRetryBackoffUntil = nil
      } else {
        let currentNow = now()
        if deferredPromptRetryBackoffUntil == nil || (deferredPromptRetryBackoffUntil ?? currentNow) <= currentNow {
          deferredPromptRetryBackoffUntil = currentNow.addingTimeInterval(Self.silentRetryBackoffSeconds)
        }
        armIdleWatchIfNeeded()
        return
      }
    }
    if pendingDeferredPromptVersion == nil {
      idleWatchTask?.cancel()
      idleWatchTask = nil
    }
  }

  // MARK: - Install-attempt persistence (cross-launch correlation)

  /// Persists "we just kicked off an install" so the next launch can decide
  /// whether to fire `update.install_completed` or `update.install_cancelled`.
  /// Independent of whether the click-time PostHog event survived relaunch.
  func recordInstallAttempt(version: String, source: String) {
    defaults.set(version, forKey: Self.kLastAttemptVersion)
    defaults.set(Date().timeIntervalSince1970, forKey: Self.kLastAttemptTimestamp)
    defaults.set(source, forKey: Self.kLastAttemptSource)
  }

  /// Called early in `applicationDidFinishLaunching`. Reads the lastAttempt
  /// keys, compares to current bundle, and tells the caller which event to
  /// fire (if any). Clears keys after.
  func evaluateLastInstallAttempt(currentBundleVersion: String) -> InstallAttemptOutcome {
    guard
      let attemptVersion = defaults.string(forKey: Self.kLastAttemptVersion),
      let attemptSource = defaults.string(forKey: Self.kLastAttemptSource)
    else {
      return .none
    }
    let attemptTs = defaults.double(forKey: Self.kLastAttemptTimestamp)
    let elapsed = Date().timeIntervalSince1970 - attemptTs

    defer {
      defaults.removeObject(forKey: Self.kLastAttemptVersion)
      defaults.removeObject(forKey: Self.kLastAttemptTimestamp)
      defaults.removeObject(forKey: Self.kLastAttemptSource)
    }

    // Bundle version compare via the single version-comparison authority
    // (#1451: now `static` on the service).
    let cmp = UpdateAvailabilityService.compareVersions(currentBundleVersion, attemptVersion)
    if cmp == 0 {
      // Bundle matches the attempted version exactly → install completed.
      return .completed(version: attemptVersion, source: attemptSource)
    }
    if cmp > 0 {
      // Bundle is even newer than what we attempted (user did manual DMG install
      // or a chained update). Don't claim attribution.
      return .unattributable
    }
    // Bundle unchanged.
    if elapsed < 3600 {
      return .cancelled(version: attemptVersion, source: attemptSource)
    }
    return .stale  // user quit before Sparkle finished; not actionable
  }

  // MARK: - Banner-driven entry points (called from UpdateAvailableBanner)

  /// Banner `.onAppear`. Fires `update.banner_shown` once per (version, app launch).
  func handleBannerShown(version: String, isCritical: Bool, dismissedPreviously: Bool) {
    guard !bannerShownReportedVersions.contains(version) else { return }
    bannerShownReportedVersions.insert(version)
    let secondsSinceAvailable = Int(
      Date().timeIntervalSince1970
        - defaults.double(forKey: UpdateAvailabilityService.kPendingTimestamp)
    )
    TelemetryService.shared.updateBannerShown(
      version: version,
      isCritical: isCritical,
      dismissedPreviously: dismissedPreviously,
      secondsSinceAvailable: max(0, secondsSinceAvailable)
    )
  }

  /// Banner click. Tags source, persists install attempt, fires telemetry,
  /// flushes PostHog (so the event survives Sparkle's relaunch), then triggers
  /// the install via the service.
  /// #2197: routed through `triggerGuardedInstall` like the other two entry
  /// points, rather than calling `service.triggerInstall()` directly.
  ///
  /// This closes a hole that PREDATES this issue. #1019 added the
  /// active-dictation guard so an install could never relaunch the app
  /// mid-capture, and wired it to the menu item and the notification tap — but
  /// the banner kept its own direct call, so a banner click has been able to
  /// relaunch mid-dictation the whole time. The clipboard-cleanup clause would
  /// have inherited exactly the same gap.
  ///
  /// Found by the diff review sweeping the SET of install entry points after
  /// this change added a new member to the refusal condition; I had swept two of
  /// three (workflow-process.md RULE: self-review-and-grep-before-codex — an
  /// entity sweep finds wrong statements, a member sweep finds omissions).
  ///
  /// The click telemetry still fires on refusal, because the user DID click and
  /// a dropped event would misreport banner engagement. Only the install is
  /// withheld.
  func handleBannerClicked(version: String, isCritical: Bool, secondsVisible: Int) {
    TelemetryService.shared.updateBannerClicked(
      version: version,
      isCritical: isCritical,
      secondsVisible: secondsVisible
    )
    TelemetryService.shared.flushTelemetry(reason: .updateInstall)
    requestUserUpdateAction(
      source: "banner",
      mode: .installAvailable,
      expectedVersionString: version
    )
  }

  enum InstallAttemptOutcome: Equatable {
    case none
    case completed(version: String, source: String)
    case cancelled(version: String, source: String)
    case unattributable
    case stale
  }
}

// MARK: - SwiftUI Environment injection (issue #739)

/// Stable `@Observable` wrapper around the coordinator instance. We can't pass
/// the optional coordinator directly into SwiftUI's environment because
/// `appDelegate.updateCoordinator` is nil at the moment SwiftUI evaluates the
/// App body and captures the env value (delegate methods run after scene
/// construction). The holder is a stable instance whose `coordinator`
/// property goes from nil → non-nil once AppDelegate finishes init; the
/// `@Observable` macro guarantees SwiftUI re-evaluates dependent views when
/// the property changes.
@Observable
@MainActor
final class UpdateCoordinatorHolder {
  var coordinator: UpdateCoordinator?
  init() {}
}
