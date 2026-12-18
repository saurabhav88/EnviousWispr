import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Foundation
@preconcurrency import Sparkle

/// PR-B.1 of #763 — App-owned home for the Sparkle integration. Replaces
/// the AppDelegate-owned `updaterController` + `updateCoordinator` storage
/// and the two Sparkle delegate extensions.
///
/// Lifecycle is driven by `AppDelegate.applicationWillFinishLaunching`, which
/// calls `startUpdater()` synchronously on the same call stack so the
/// `UpdateCoordinatorHolder` env-carrier (Issue #739) is published BEFORE
/// SwiftUI evaluates the App's first scene body. The invariant is identical
/// to the pre-PR-B.1 inline-AppDelegate code: writing
/// `holder.coordinator = updateCoordinator` synchronously inside
/// `applicationWillFinishLaunching`, before any scene body evaluates.
/// Packages the Sparkle updater-construction closure into a single
/// dependency slot. Mirrors the PR9 `RecordingLockedAccess` shape so the
/// architecture ceiling parser scores it as one collaborator instead of
/// flagging a multi-line closure-typed `let`.
struct SparkleUpdaterFactory: Sendable {
  let make:
    @MainActor (any SPUUpdaterDelegate, any SPUStandardUserDriverDelegate) ->
      SPUStandardUpdaterController?
}

@MainActor
final class SparkleUpdateController: NSObject {
  private let holder: UpdateCoordinatorHolder
  private(set) var updaterController: SPUStandardUpdaterController?
  private(set) var updateCoordinator: UpdateCoordinator?
  private let bundleVersionProvider: () -> String
  private let updaterFactory: SparkleUpdaterFactory
  private let coordinatorNotifier: (any UpdateNotifying)?
  private let displayAsleepProvider: (@MainActor () -> Bool)?
  private let screenLockedProvider: (@MainActor () -> Bool)?

  /// Production factory. Constructed once; the closure builds a real
  /// `SPUStandardUpdaterController` with both delegates wired to the
  /// owning controller.
  static let defaultUpdaterFactory = SparkleUpdaterFactory { delegate, userDriver in
    SPUStandardUpdaterController(
      startingUpdater: true,
      updaterDelegate: delegate,
      userDriverDelegate: userDriver
    )
  }

  /// Test-only seam so `SparkleUpdateControllerTests` can verify the
  /// idempotency contract without crashing the debug test runner.
  /// Production default routes to `assertionFailure` — dev signal unchanged.
  static var assertionHandler: (String) -> Void = { message in
    assertionFailure(message)
  }

  /// #2455 C3: required and non-defaulted, unlike the two parameters below it.
  /// Those have defaults because a test that does not exercise updates still needs
  /// the type; this one has none because the calls it carries are exactly what a
  /// unit test must never make.
  ///
  /// #2480: the Dock-policy owner (`AppWindowCoordinator`), not the raw activation
  /// seam. Sparkle reports its dialog and session; the owner decides the policy.
  private let updateDialogPresenter: any UpdateDialogPresenting

  init(
    holder: UpdateCoordinatorHolder,
    updateDialogPresenter: any UpdateDialogPresenting,
    bundleVersionProvider: @escaping () -> String = { AppConstants.appVersion },
    updaterFactory: SparkleUpdaterFactory = SparkleUpdateController.defaultUpdaterFactory,
    coordinatorNotifier: (any UpdateNotifying)? = nil,
    displayAsleepProvider: (@MainActor () -> Bool)? = nil,
    screenLockedProvider: (@MainActor () -> Bool)? = nil
  ) {
    self.holder = holder
    self.updateDialogPresenter = updateDialogPresenter
    self.bundleVersionProvider = bundleVersionProvider
    self.updaterFactory = updaterFactory
    self.coordinatorNotifier = coordinatorNotifier
    self.displayAsleepProvider = displayAsleepProvider
    self.screenLockedProvider = screenLockedProvider
    super.init()
  }

  private var loadedAppcastVersions: [String] = []

  static let gentleDeferralErrorDomain = "com.enviouswispr.update"
  static let gentleDeferralErrorCode = 1

  static var gentleDeferralError: NSError {
    NSError(
      domain: gentleDeferralErrorDomain,
      code: gentleDeferralErrorCode,
      userInfo: [NSLocalizedDescriptionKey: "Deferred update prompt to gentle notification"]
    )
  }

  static func isGentleDeferralError(_ error: NSError) -> Bool {
    error.domain == gentleDeferralErrorDomain && error.code == gentleDeferralErrorCode
  }

  /// Construct the Sparkle updater + the in-app update coordinator, publish
  /// the coordinator into the env-carrier, and run cross-launch correlation.
  /// Idempotent: second invocation is a debug `assertionFailure` and a
  /// release no-op so a future regression in launch sequencing cannot
  /// silently re-init Sparkle (which does not support multiple
  /// `SPUStandardUpdaterController` instances).
  func startUpdater() {
    // Idempotency: guard on `updateCoordinator` (not `updaterController`)
    // because the updater factory MAY return nil in tests, while the
    // coordinator is always constructed on the first successful call.
    guard updateCoordinator == nil else {
      Self.assertionHandler("SparkleUpdateController.startUpdater() invoked more than once")
      return
    }
    let controller = updaterFactory.make(self, self)
    updaterController = controller
    let coordinator = UpdateCoordinator(
      updaterController: controller,
      notifier: coordinatorNotifier,
      parkedConfirmationPresenter: LiveParkedUpdateConfirmationPresenter(
        updateDialogPresenter: updateDialogPresenter
      ),
      currentBundleVersion: bundleVersionProvider(),
      isDisplayAsleepProvider: displayAsleepProvider,
      isScreenLockedProvider: screenLockedProvider
    )
    updateCoordinator = coordinator
    holder.coordinator = coordinator
    evaluateInstallAttemptOnLaunch()
  }

  /// Menu-gating read. AppDelegate's `populateMenu(_:)` uses this to decide
  /// whether to render the "Check for Updates" item.
  var hasUpdater: Bool {
    updaterController != nil
  }

  /// Menu action target. `@objc` because `NSMenuItem.action` binds to an
  /// Objective-C selector.
  @objc func openUpdateCheckFromMenu(_ sender: Any?) {
    if let coordinator = updateCoordinator {
      coordinator.requestUserUpdateAction(source: "menu", mode: .checkForUpdates)
      return
    }
    updaterController?.checkForUpdates(sender)
  }

  /// Issue #343 cross-launch correlation. Compares the current bundle version
  /// to a persisted "we just attempted to install" marker and fires
  /// `update.install_completed` / `update.install_cancelled` telemetry.
  private func evaluateInstallAttemptOnLaunch() {
    guard let coordinator = updateCoordinator else { return }
    let outcome = coordinator.evaluateLastInstallAttempt(
      currentBundleVersion: bundleVersionProvider()
    )
    switch outcome {
    case .completed(let version, let source):
      TelemetryService.shared.updateInstallCompleted(
        version: version, isCritical: false, source: source
      )
    case .cancelled(let version, let source):
      TelemetryService.shared.updateInstallCancelled(
        version: version, isCritical: false, source: source
      )
    case .none, .unattributable, .stale:
      break
    }
  }
}

// MARK: - SPUStandardUserDriverDelegate

extension SparkleUpdateController: @preconcurrency SPUStandardUserDriverDelegate {
  /// Issue #343: declares support for gentle scheduled update reminders.
  /// Sparkle logs an error if a background app does not declare this.
  /// (sparkle-project.org/documentation/gentle-reminders)
  var supportsGentleScheduledUpdateReminders: Bool { true }

  /// Bring app to front when Sparkle shows an update dialog (LSUIElement fix).
  func standardUserDriverWillShowModalAlert() {
    updateDialogPresenter.updateDialogWillShow()
  }

  /// The entire update session ended. This hook fires on every attended-check
  /// outcome (dismissed, error, or an update found), so the owner re-decides the
  /// Dock policy rather than dropping it: a main window the user still has open,
  /// even minimized, keeps it (#1392), and so does "Show app in Dock" (#2480).
  func standardUserDriverWillFinishUpdateSession() {
    updateDialogPresenter.updateSessionDidEnd()
  }

  /// Issue #5480: always let Sparkle present scheduled updates that reach the UI
  /// driver (critical updates, resumed updates, and approved 2+-versions-behind
  /// prompts). Fresh non-critical scheduled checks that should stay gentle or wait
  /// for idle are already filtered earlier in `updater(_:shouldProceedWithUpdate:)`.
  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem,
    andInImmediateFocus immediateFocus: Bool
  ) -> Bool {
    true
  }

  /// Issue #343 / #5480: side-effect callback after the showing decision.
  /// Captures availability state into the service, attributes source, emits
  /// `update.sparkle_default_shown` with bounded reason, and focuses approved
  /// fresh 2+-versions-behind presentations on the next main-queue turn.
  func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool,
    forUpdate update: SUAppcastItem,
    state: SPUUserUpdateState
  ) {
    processWillHandleShowingUpdate(
      handleShowingUpdate: handleShowingUpdate,
      versionString: update.versionString,
      displayVersion: update.displayVersionString,
      isCriticalUpdate: update.isCriticalUpdate,
      userInitiated: state.userInitiated
    )
  }

  func processWillHandleShowingUpdate(
    handleShowingUpdate: Bool,
    versionString: String,
    displayVersion: String,
    isCriticalUpdate: Bool,
    userInitiated: Bool
  ) {
    let available = UpdateAvailabilityService.AvailableUpdate(
      versionString: versionString,
      displayVersion: displayVersion,
      isCriticalUpdate: isCriticalUpdate
    )
    updateCoordinator?.service.noteAvailable(available)

    guard handleShowingUpdate else { return }

    let approvedTwoVersionsBehind =
      updateCoordinator?.consumeApprovedScheduledPrompt(
        version: versionString,
        userInitiated: userInitiated
      ) ?? false

    let reason: String = {
      if isCriticalUpdate { return "critical" }
      if approvedTwoVersionsBehind { return "two_versions_behind" }
      return "resumed"
    }()

    updateCoordinator?.noteSparkleShowingUpdate(userInitiated: userInitiated)
    TelemetryService.shared.updateSparkleDefaultShown(
      version: versionString,
      isCritical: isCriticalUpdate,
      reason: reason
    )

    if approvedTwoVersionsBehind {
      DispatchQueue.main.async { [weak self] in
        MainActor.assumeIsolated {
          self?.completeApprovedScheduledPromptFocusIfSafe(version: versionString)
        }
      }
    }
  }

  func completeApprovedScheduledPromptFocusIfSafe(version: String) {
    guard let coordinator = updateCoordinator else { return }
    let sessionInProgress = updaterController?.updater.sessionInProgress ?? false
    guard
      coordinator.confirmApprovedPromptPresentationIfSafe(
        version: version,
        sessionInProgress: sessionInProgress
      )
    else {
      return
    }
    updateDialogPresenter.updateDialogWillShow()
    updaterController?.userDriver.showUpdateInFocus()
  }

  /// Issue #739: Sparkle fires this on alert focus AND user choice; it is NOT
  /// a dismissal signal. Widget visibility is governed solely by bundle
  /// version on disk. User engagement with the Sparkle alert does not hide
  /// the widget. Method retained as no-op so Sparkle's delegate conformance
  /// continues to register interest in the callback (needsToObserveUserAttention
  /// gates other Sparkle internals; see SPUStandardUserDriver.m:370).
  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
  }
}

// MARK: - SPUUpdaterDelegate

extension SparkleUpdateController: SPUUpdaterDelegate {
  /// Issue #343: fires when the user has accepted an update and Sparkle is
  /// about to begin install. Persists the install attempt for cross-launch
  /// correlation, fires `update.install_started`, flushes telemetry so the
  /// event survives Sparkle's relaunch.
  func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
    let source = updateCoordinator?.lastInstallSource ?? "unknown"
    updateCoordinator?.recordInstallAttempt(version: item.versionString, source: source)
    TelemetryService.shared.updateInstallStarted(
      version: item.versionString,
      isCritical: item.isCriticalUpdate,
      source: source
    )
    TelemetryService.shared.flushTelemetry(reason: .updateInstall)
  }

  /// #3194: Sparkle's last question before it relaunches into the new version. When a relaunch
  /// now would lose work (`UpdateCoordinator.installRefusedNow`: a dictation, a file transcription
  /// or speaker retry, a recovery replay, a recording starting, a pending clipboard restore), hold
  /// it and relaunch the moment that work ends. Nothing refusing: relaunch as before.
  func updater(
    _ updater: SPUUpdater,
    shouldPostponeRelaunchForUpdate item: SUAppcastItem,
    untilInvokingBlock installHandler: @escaping () -> Void
  ) -> Bool {
    guard let coordinator = updateCoordinator, coordinator.installRefusedNow else { return false }
    Task { @MainActor in
      await AppLogger.shared.log(
        "update relaunch held: work in flight (\(item.versionString))", category: "Update")
      // The last check and the relaunch share one main-actor stretch with no `await` between
      // them, so work cannot start after the check and still be cut off (local Codex, r2).
      while true {
        await coordinator.waitUntilRelaunchIsSafe()
        if !coordinator.installRefusedNow {
          installHandler()
          break
        }
      }
      await AppLogger.shared.log("update relaunch released", category: "Update")
    }
    return true
  }

  func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
    let eligible = appcast.items.compactMap { item -> String? in
      guard
        item.channel == nil,
        !item.isInformationOnlyUpdate,
        item.minimumOperatingSystemVersionIsOK,
        item.maximumOperatingSystemVersionIsOK,
        item.arm64HardwareRequirementIsOK
      else {
        return nil
      }
      return item.versionString
    }
    recordLoadedAppcastVersions(eligible)
  }

  func recordLoadedAppcastVersions(_ versions: [String]) {
    loadedAppcastVersions = versions
  }

  func updater(
    _ updater: SPUUpdater,
    shouldProceedWithUpdate updateItem: SUAppcastItem,
    updateCheck: SPUUpdateCheck
  ) throws {
    try evaluateShouldProceedWithUpdate(
      updateCheck: updateCheck,
      automaticallyDownloadsUpdates: updater.automaticallyDownloadsUpdates,
      versionString: updateItem.versionString,
      displayVersion: updateItem.displayVersionString,
      isCriticalUpdate: updateItem.isCriticalUpdate
    )
  }

  func evaluateShouldProceedWithUpdate(
    updateCheck: SPUUpdateCheck,
    automaticallyDownloadsUpdates: Bool,
    versionString: String,
    displayVersion: String,
    isCriticalUpdate: Bool
  ) throws {
    guard updateCheck == .updatesInBackground else { return }
    guard !isCriticalUpdate else { return }
    guard !automaticallyDownloadsUpdates else { return }
    guard let coordinator = updateCoordinator else { return }

    let available = UpdateAvailabilityService.AvailableUpdate(
      versionString: versionString,
      displayVersion: displayVersion,
      isCriticalUpdate: isCriticalUpdate
    )
    coordinator.service.noteAvailable(available)

    let decision = coordinator.evaluateScheduledPrompt(
      version: versionString,
      isCritical: isCriticalUpdate,
      appcastVersions: loadedAppcastVersions
    )
    switch decision {
    case .showNow:
      return
    case .deferUntilIdle, .gentleOnly:
      throw Self.gentleDeferralError
    }
  }

  func updater(
    _ updater: SPUUpdater,
    userDidMake choice: SPUUserUpdateChoice,
    forUpdate updateItem: SUAppcastItem,
    state: SPUUserUpdateState
  ) {
    if choice == .skip {
      updateCoordinator?.handleUserSkippedVersion(updateItem.versionString)
    }
  }

  /// Issue #343 / #5480: silent install-on-quit hook. Parks non-critical automatic
  /// updates while automatic downloads are enabled so they can install silently on
  /// idle (with no `install_started` emitted at park time). Critical updates and
  /// updates whose auto-install preference was turned off mid-download proceed via
  /// Sparkle's normal install-on-quit fallback.
  func updater(
    _ updater: SPUUpdater,
    willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
  ) -> Bool {
    processWillInstallUpdateOnQuit(
      versionString: item.versionString,
      displayVersion: item.displayVersionString,
      isCriticalUpdate: item.isCriticalUpdate,
      automaticallyDownloadsUpdates: updater.automaticallyDownloadsUpdates
    ) {
      immediateInstallHandler()
    }
  }

  func processWillInstallUpdateOnQuit(
    versionString: String,
    displayVersion: String,
    isCriticalUpdate: Bool,
    automaticallyDownloadsUpdates: Bool,
    immediateInstallHandler: @escaping @MainActor @Sendable () -> Void
  ) -> Bool {
    if isCriticalUpdate {
      return false
    }

    if automaticallyDownloadsUpdates, let coordinator = updateCoordinator {
      coordinator.parkSilentInstall(
        versionString: versionString,
        displayVersion: displayVersion,
        isCriticalUpdate: isCriticalUpdate,
        immediateInstallHandler: immediateInstallHandler
      )
      return true
    }

    updateCoordinator?.service.noteAvailable(
      UpdateAvailabilityService.AvailableUpdate(
        versionString: versionString,
        displayVersion: displayVersion,
        isCriticalUpdate: isCriticalUpdate
      )
    )

    updateCoordinator?.lastInstallSource = "install_on_quit"
    updateCoordinator?.recordInstallAttempt(version: versionString, source: "install_on_quit")
    TelemetryService.shared.updateInstallStarted(
      version: versionString,
      isCritical: isCriticalUpdate,
      source: "install_on_quit"
    )
    TelemetryService.shared.flushTelemetry(reason: .updateInstall)
    return false
  }

  /// Issue #846: classifier for whether an error from `didFinishUpdateCycleFor`
  /// represents a real install failure (worth firing `update.install_failed`)
  /// or one of Sparkle's three benign terminal outcomes. Pure function — no
  /// instance state. Sparkle itself excludes these three codes from its own
  /// logging (`SPUUpdater.m:797-800`).
  ///
  /// Domain guard: a non-Sparkle error happening to carry one of the numeric
  /// codes (e.g. a CFNetwork error with code 1001) still emits. We only
  /// suppress when Sparkle's own domain emits one of its known benign codes.
  ///
  /// `internal` (not `private`) so `@testable import EnviousWispr` tests can
  /// call it without constructing a `SPUUpdater` (which Sparkle does not
  /// expose for tests per `SPUUpdater.h:62-69`).
  static func isReportableSparkleInstallFailure(_ error: NSError) -> Bool {
    if isGentleDeferralError(error) { return false }
    guard error.domain == "SUSparkleErrorDomain" else { return true }
    return ![1001, 4007, 4008].contains(error.code)
  }

  /// Issue #1447: coarse cycle-failure stage, one case per Sparkle's own
  /// phase grouping in `SUErrors.h`. `validation` covers Sparkle's
  /// "Extraction phase errors" (unarchiving, signature, validation).
  enum SparkleFailureStage: String, CaseIterable {
    case appcast
    case download
    case validation
    case install
    case unknown
  }

  /// Issue #1447: maps Sparkle's numeric error-code ranges to a coarse
  /// cycle-failure stage. Codes below 1000 (configuration/API-misuse setup
  /// errors), 5000+ (API misuse), and any non-Sparkle domain map to
  /// `.unknown` rather than guessing a bucket — matches the domain guard
  /// already used by `isReportableSparkleInstallFailure`. A future Sparkle
  /// code landing inside an already-classified range inherits that range's
  /// stage (accepted scope limit, not a gap).
  static func failureStage(_ error: NSError?) -> SparkleFailureStage {
    guard let error, error.domain == "SUSparkleErrorDomain" else { return .unknown }
    switch error.code {
    case 1000...1999: return .appcast
    case 2000...2999: return .download
    case 3000...3999: return .validation
    case 4000...4999: return .install
    default: return .unknown
    }
  }

  /// Issue #1447: preserve the legacy `update.install_failed` event for
  /// foreign-domain errors, because their stage cannot be determined and
  /// `isReportableSparkleInstallFailure` already treats them as reportable
  /// today — suppressing them here would be a new, unproven-safe
  /// regression. Suppress only when Sparkle-domain evidence positively
  /// says the failure was NOT install-stage.
  static func shouldEmitLegacyInstallFailure(
    error: NSError, stage: SparkleFailureStage
  ) -> Bool {
    error.domain != "SUSparkleErrorDomain" || stage == .install
  }

  /// Issue #847 Phase 1: extract Sparkle's no-update reason from the error
  /// userInfo. Guarded — returns nil unless the error is a Sparkle SUNoUpdateError
  /// (code 1001 with the `SUSparkleErrorDomain` domain). Sparkle attaches
  /// `SPUNoUpdateFoundReasonKey: NSNumber(rawValue)` ONLY on that specific
  /// error path per `SPUBasicUpdateDriver.m:244-261`. Pure function, no
  /// instance state, testable directly.
  ///
  /// Returns a stable lowercase-snake string. Unknown raw values map to the
  /// fixed string `"unrecognized"` (bounded cardinality — no rawValue
  /// interpolation, addresses Gemini council finding about unbounded
  /// PostHog property cardinality).
  static func noUpdateReason(from error: NSError?) -> String? {
    guard let error else { return nil }
    guard error.domain == "SUSparkleErrorDomain", error.code == 1001 else { return nil }
    // SPUNoUpdateFoundReason is declared as NS_ENUM(OSStatus, ...) per
    // SUErrors.h:80, so rawValue: takes OSStatus (Int32). Read NSNumber
    // and convert with int32Value to match the bridged enum's signature.
    guard
      let raw = (error.userInfo[SPUNoUpdateFoundReasonKey as String] as? NSNumber)?.int32Value
    else { return nil }
    // Prefer the Swift-bridged enum case-switch; rawValue init is
    // failable so unknown future cases fall through to "unrecognized".
    guard let reason = SPUNoUpdateFoundReason(rawValue: raw) else { return "unrecognized" }
    switch reason {
    case .unknown: return "unknown"
    case .onLatestVersion: return "on_latest_version"
    case .onNewerThanLatestVersion: return "on_newer_than_latest_version"
    case .systemIsTooOld: return "system_is_too_old"
    case .systemIsTooNew: return "system_is_too_new"
    case .hardwareDoesNotSupportARM64: return "hardware_does_not_support_arm64"
    @unknown default: return "unrecognized"
    }
  }

  /// Issue #847 Phase 1: discriminator string for Sparkle's update-check
  /// classification. The founder workaround (manual menu click works when
  /// background check returns no update) makes this the load-bearing
  /// signal for Phase 2 root-cause analysis.
  ///
  /// `@unknown default` forces a compile warning if Sparkle adds new cases
  /// at the next major bump — early signal at build time.
  static func checkKindString(_ check: SPUUpdateCheck) -> String {
    switch check {
    case .updates: return "user_initiated"
    case .updatesInBackground: return "background"
    case .updateInformation: return "informational"
    @unknown default: return "unrecognized"
    }
  }

  // MARK: - Update stage split (#1178 Phase 9, B2)

  /// Download/verify(extract) stage breadcrumbs. These 4 `SPUUpdaterDelegate` hooks are
  /// optional (Sparkle calls them via `respondsToSelector`), so adding them is purely
  /// additive — no control-flow change. `item.versionString` is the CFBundleVersion
  /// compare key (Codex r2: NOT `displayVersionString`, which is UI text). Observation
  /// only; never blocks Sparkle.
  func updater(
    _ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest
  ) {
    TelemetryService.shared.updateDownloadStarted(
      version: item.versionString, isCritical: item.isCriticalUpdate)
  }
  func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
    TelemetryService.shared.updateDownloadCompleted(
      version: item.versionString, isCritical: item.isCriticalUpdate)
  }
  func updater(_ updater: SPUUpdater, willExtractUpdate item: SUAppcastItem) {
    TelemetryService.shared.updateVerifyStarted(
      version: item.versionString, isCritical: item.isCriticalUpdate)
  }
  func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
    TelemetryService.shared.updateVerifyCompleted(
      version: item.versionString, isCritical: item.isCriticalUpdate)
  }

  /// Resolve the version-staleness bucket from plain fields (Codex r4: unit-testable
  /// without constructing `SUAppcastItem`/`SPUUpdater`, whose inits are unavailable).
  /// The latest is the pending `.available` version, else the latest item Sparkle
  /// attached to a no-update error; neither known → `on_latest` by policy (Codex r1).
  static func resolveStalenessBucket(
    current: String, availableVersion: String?, latestFromErrorVersion: String?
  ) -> String {
    guard let latest = availableVersion ?? latestFromErrorVersion else { return "on_latest" }
    return VersionStaleness.bucket(current: current, latest: latest)
  }

  /// Issue #343: terminal "the cycle ended" hook. Fires diagnostic event,
  /// resolves service state, clears install-source.
  func updater(
    _ updater: SPUUpdater,
    didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
    error: (any Error)?
  ) {
    let source = updateCoordinator?.lastInstallSource ?? "unknown"
    let pendingVersion: String? = {
      if case .available(let u) = updateCoordinator?.service.state ?? .none {
        return u.versionString
      }
      return nil
    }()
    let version = pendingVersion ?? "unknown"
    let isCritical: Bool = {
      if case .available(let u) = updateCoordinator?.service.state ?? .none {
        return u.isCriticalUpdate
      }
      return false
    }()
    let errorCode = (error as NSError?).map { "\($0.domain).\($0.code)" }
    // Issue #847 Phase 1: diagnostic enrichment. Extract Sparkle's
    // SPUNoUpdateFoundReasonKey (guarded to SUNoUpdateError + domain) and
    // map SPUUpdateCheck to a stable string. Pair with current app version
    // sourced from the existing bundleVersionProvider so Phase 2 can
    // pivot the fix on (current_app_version × check_kind × no_update_reason).
    let noUpdateReason = Self.noUpdateReason(from: error as NSError?)
    let checkKind = Self.checkKindString(updateCheck)
    let currentAppVersion = bundleVersionProvider()
    // #1178 (Phase 9, B3): how stale is this user? The latest version is whatever
    // Sparkle just resolved live — the pending `.available` update, else the latest
    // item Sparkle attaches to a no-update error (`SPULatestAppcastItemFoundKey`).
    // `pendingVersion == nil` is NOT proof of on-latest (Codex r1), so we check the
    // error too; nil-both → on_latest by policy. No cache, no cross-session persistence.
    let latestFromError =
      ((error as NSError?)?.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem)?
      .versionString
    let stalenessBucket = Self.resolveStalenessBucket(
      current: currentAppVersion, availableVersion: pendingVersion,
      latestFromErrorVersion: latestFromError)
    TelemetryService.shared.updateSparkleCycleFinished(
      version: version,
      isCritical: isCritical,
      source: source,
      errorCode: errorCode,
      noUpdateReason: noUpdateReason,
      checkKind: checkKind,
      currentAppVersion: currentAppVersion,
      versionStalenessBucket: stalenessBucket
    )
    // Issue #846: filter Sparkle's three benign terminal outcomes from
    // update.install_failed. Sparkle itself excludes them from its own logging
    // (SPUUpdater.m:797-800): SUNoUpdateError = 1001 (no update available),
    // SUInstallationCanceledError = 4007 (user cancelled authorization),
    // SUInstallationAuthorizeLaterError = 4008 (user chose install later).
    // All three reach this callback via SPUUpdater.m:810-812. Non-Sparkle
    // errors with the same numeric codes still emit (domain guard).
    //
    // Issue #1447: stage-classify every reportable abort into
    // update.cycle_failed, then narrow update.install_failed to fire only
    // when shouldEmitLegacyInstallFailure says the failure is genuinely
    // install-stage (or foreign-domain, where stage can't be proven and
    // legacy behavior is preserved rather than risking a false negative).
    if let nsError = error as NSError?, Self.isReportableSparkleInstallFailure(nsError) {
      let stage = Self.failureStage(nsError)
      let errorCodeString = "\(nsError.domain).\(nsError.code)"
      TelemetryService.shared.updateCycleFailed(
        version: version,
        isCritical: isCritical,
        source: source,
        errorCode: errorCodeString,
        stage: stage.rawValue,
        checkKind: checkKind,
        currentAppVersion: currentAppVersion
      )
      if Self.shouldEmitLegacyInstallFailure(error: nsError, stage: stage) {
        TelemetryService.shared.updateInstallFailed(
          version: version,
          isCritical: isCritical,
          source: source,
          errorCode: errorCodeString,
          noUpdateReason: noUpdateReason,
          checkKind: checkKind,
          currentAppVersion: currentAppVersion
        )
      }
    }
    // Issue #739: do NOT call noteResolved here. Sparkle's "cycle finished"
    // fires on cancel/skip/error/install-on-quit-scheduled alike. Widget state
    // is cleared only when bundle version catches up (rehydratePendingIfNewer
    // on next launch). In-session, the existing 5s resolvingWatchdog in
    // triggerInstall restores .available if the user clicked the widget but
    // did not complete an install.
    let suppressedGentleDeferral = (error as NSError?).map(Self.isGentleDeferralError) ?? false
    updateCoordinator?.lastInstallSource = nil
    let reachedFeed: Bool = {
      guard let nsError = error as NSError? else { return true }
      if Self.isGentleDeferralError(nsError) { return true }
      if nsError.domain == "SUSparkleErrorDomain", [1001, 4007, 4008].contains(nsError.code) {
        return true
      }
      return false
    }()
    updateCoordinator?.handleUpdateCycleDidFinish(
      suppressedGentleDeferral: suppressedGentleDeferral,
      reachedFeed: reachedFeed
    )
    updateCoordinator?.recordUpdateCheckOutcome(success: reachedFeed)
  }
}

@MainActor
private final class AlertButtonClickRelay: NSObject {
  private let onClick: @MainActor () -> Void
  private weak var originalTarget: AnyObject?
  private let originalAction: Selector?

  init(
    originalTarget: AnyObject?,
    originalAction: Selector?,
    onClick: @escaping @MainActor () -> Void
  ) {
    self.originalTarget = originalTarget
    self.originalAction = originalAction
    self.onClick = onClick
    super.init()
  }

  @objc func handleClick(_ sender: Any?) {
    onClick()
    if let originalAction {
      NSApp.sendAction(originalAction, to: originalTarget, from: sender)
    }
  }
}

@MainActor
private final class ConfirmationOutcome {
  var didConfirm = false
}

@MainActor
final class LiveParkedUpdateConfirmationPresenter: ParkedUpdateConfirmationPresenting {
  private let updateDialogPresenter: any UpdateDialogPresenting
  private var activeRelay: AlertButtonClickRelay?

  init(updateDialogPresenter: any UpdateDialogPresenting) {
    self.updateDialogPresenter = updateDialogPresenter
  }

  func confirmInstall(displayVersion: String) async -> Bool {
    let outcome = ConfirmationOutcome()
    updateDialogPresenter.updateDialogWillShow()
    defer {
      activeRelay = nil
      updateDialogPresenter.updateSessionDidEnd()
    }

    let presented = await MainRunLoopModal.runAlert(
      placement: .queued(reason: "parkedUpdateConfirmation")
    ) { [weak self] in
      let alert = NSAlert()
      alert.alertStyle = .informational
      alert.messageText = String(localized: "Version \(displayVersion) is ready to install.")
      let installButton = alert.addButton(withTitle: String(localized: "Install and Relaunch"))
      _ = alert.addButton(withTitle: String(localized: "Later"))
      let relay = AlertButtonClickRelay(
        originalTarget: installButton.target,
        originalAction: installButton.action
      ) {
        outcome.didConfirm = true
      }
      self?.activeRelay = relay
      installButton.target = relay
      installButton.action = #selector(AlertButtonClickRelay.handleClick(_:))
      return alert
    }
    return presented && outcome.didConfirm
  }
}
