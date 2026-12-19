import EnviousWisprCore
import EnviousWisprServices
import Foundation
@preconcurrency import Sparkle
import Testing

@testable import EnviousWisprAppKit

/// PR-B.1 of #763 — unit tests for `SparkleUpdateController`.
///
/// All tests use a fake `updaterFactory` returning `nil` so the real
/// `SPUStandardUpdaterController` never instantiates inside the test
/// process. The real one writes to `UserDefaults`, fetches the appcast
/// feed, and runs signing checks at init — none of that should boot
/// during `swift test`.
@MainActor
@Suite("SparkleUpdateController", .serialized)
struct SparkleUpdateControllerTests {

  @MainActor
  private final class NoOpUpdateNotifier: UpdateNotifying {
    var onInstallTapped: (() -> Void)?
    func post(displayVersion: String) {}
    func activateTapRouting() {}
  }

  // MARK: - Env-capture: synchronous publish into the holder

  @Test("startUpdater publishes coordinator into holder synchronously")
  func startUpdaterPublishesCoordinatorIntoHolderSynchronously() {
    let holder = UpdateCoordinatorHolder()
    let controller = SparkleUpdateController(
      holder: holder,
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "v-test-1.0" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil }
    )

    #expect(holder.coordinator == nil, "Precondition: holder starts empty.")

    controller.startUpdater()

    // The publish MUST be synchronous. Issue #739 env-capture invariant:
    // no await, no Task, no DispatchQueue hop between `startUpdater()` and
    // the assertion below. SwiftUI's first scene-body evaluation runs on
    // the same call stack right after `applicationWillFinishLaunching`.
    #expect(
      holder.coordinator != nil,
      "startUpdater() must publish UpdateCoordinator into the holder synchronously.")
  }

  // MARK: - Dock policy reporting (#2480)

  /// Sparkle reports its dialog and its session end to the Dock-policy owner and decides
  /// nothing itself. When this fails, an update dialog opens behind other windows, or the Dock
  /// icon vanishes after an update check for someone who chose to keep it.
  @MainActor
  @Test("the update dialog and session end are reported to the Dock-policy owner, in order")
  func reportsDialogAndSessionEnd() {
    let presenter = RecordingUpdateDialogPresenter()
    let controller = SparkleUpdateController(
      holder: UpdateCoordinatorHolder(),
      updateDialogPresenter: presenter,
      bundleVersionProvider: { "v-test-1.0" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil }
    )
    controller.standardUserDriverWillShowModalAlert()
    controller.standardUserDriverWillFinishUpdateSession()
    #expect(presenter.calls == [.dialogWillShow, .sessionDidEnd])
  }

  // MARK: - Idempotency contract

  @Test("startUpdater is idempotent (second call preserves first coordinator)")
  func startUpdaterIsIdempotent() {
    // Sendable storage box so the @Sendable assertionHandler closure can
    // ferry the captured message back onto the MainActor.
    @MainActor final class AssertionBox { var message: String? }
    let box = AssertionBox()

    // Neutralize the production `assertionFailure` so debug test runs do
    // not crash on the intentional second-call regression.
    let originalHandler = SparkleUpdateController.assertionHandler
    SparkleUpdateController.assertionHandler = { @Sendable message in
      Task { @MainActor in box.message = message }
    }
    defer { SparkleUpdateController.assertionHandler = originalHandler }

    let holder = UpdateCoordinatorHolder()
    let controller = SparkleUpdateController(
      holder: holder,
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "v-test-1.0" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil }
    )

    controller.startUpdater()
    let firstCoordinator = controller.updateCoordinator
    #expect(firstCoordinator != nil, "First startUpdater must construct a coordinator.")

    controller.startUpdater()
    #expect(
      controller.updateCoordinator === firstCoordinator,
      "Second startUpdater must NOT replace the existing coordinator.")
  }

  // MARK: - Bundle-version-aware install-attempt evaluation

  // The tests below rely on the DEBUG-only `testEventHook` seam (and the
  // `EventBox` Sendable storage), so they compile only in debug. CI also
  // builds tests in release; gating preserves both lanes.
  #if DEBUG

    /// Sendable storage box for the testEventHook closure. The hook is
    /// `@Sendable`; storage stays MainActor-isolated.
    @MainActor final class EventBox { var events: [CapturedTelemetryEvent] = [] }

    @Test("evaluateInstallAttemptOnLaunch uses provided bundleVersionProvider")
    func evaluateInstallAttemptOnLaunchUsesProvidedBundleVersion() async {
      // Prime UserDefaults.standard with a `completed`-shaped install attempt
      // marker. UpdateCoordinator owns the key names; we replicate them here
      // because UpdateCoordinator constructs its own UserDefaults reference
      // and we cannot inject a suite without expanding the controller's
      // public surface beyond the PR-B.1 ceiling budget.
      let attemptVersion = "v-test-pr-b1-attempt"
      let defaults = UserDefaults.standard
      let kVersion = "com.enviouswispr.updateBanner.lastAttemptVersion"
      let kTimestamp = "com.enviouswispr.updateBanner.lastAttemptTimestamp"
      let kSource = "com.enviouswispr.updateBanner.lastAttemptSource"
      let snapshotVersion = defaults.string(forKey: kVersion)
      let snapshotTimestamp = defaults.double(forKey: kTimestamp)
      let snapshotSource = defaults.string(forKey: kSource)
      defaults.set(attemptVersion, forKey: kVersion)
      defaults.set(Date().timeIntervalSince1970, forKey: kTimestamp)
      defaults.set("menu", forKey: kSource)
      defer {
        if let v = snapshotVersion {
          defaults.set(v, forKey: kVersion)
        } else {
          defaults.removeObject(forKey: kVersion)
        }
        if snapshotTimestamp == 0 {
          defaults.removeObject(forKey: kTimestamp)
        } else {
          defaults.set(snapshotTimestamp, forKey: kTimestamp)
        }
        if let s = snapshotSource {
          defaults.set(s, forKey: kSource)
        } else {
          defaults.removeObject(forKey: kSource)
        }
      }

      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      let holder = UpdateCoordinatorHolder()
      let controller = SparkleUpdateController(
        holder: holder,
        updateDialogPresenter: RecordingUpdateDialogPresenter(),
        // Provider returns the SAME version as the persisted attempt.
        // `evaluateLastInstallAttempt` should resolve to `.completed` and
        // fire `update.install_completed`.
        bundleVersionProvider: { attemptVersion },
        updaterFactory: SparkleUpdaterFactory { _, _ in nil }
      )

      controller.startUpdater()

      // Let the Task hop deliver the captured event onto MainActor storage.
      await Task.yield()

      let captured = box.events
      #expect(
        captured.contains(where: { $0.name == "update.install_completed" }),
        """
        Expected `update.install_completed` to fire because the persisted attempt \
        version matches the bundleVersionProvider's return. Captured: \
        \(captured.map(\.name)).
        """
      )
      if let completed = captured.first(where: { $0.name == "update.install_completed" }) {
        #expect(completed.stringProps["version"] == attemptVersion)
        #expect(completed.stringProps["source"] == "menu")
      }
    }

    // MARK: - Telemetry call-site parity

    @Test("Sparkle telemetry methods fire testEventHook with expected names and keys")
    func sparkleTelemetryCallSiteParity() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateSparkleDefaultShown(
        version: "v1", isCritical: false, reason: "immediate_focus")
      TelemetryService.shared.updateInstallStarted(
        version: "v1", isCritical: true, source: "menu")
      TelemetryService.shared.updateSparkleCycleFinished(
        version: "v1",
        isCritical: false,
        source: "menu",
        errorCode: nil,
        noUpdateReason: nil,
        checkKind: "background",
        currentAppVersion: "v-host",
        versionStalenessBucket: "on_latest"
      )
      TelemetryService.shared.updateInstallCompleted(
        version: "v1", isCritical: false, source: "menu")
      TelemetryService.shared.updateInstallCancelled(
        version: "v1", isCritical: false, source: "banner")
      TelemetryService.shared.updateInstallFailed(
        version: "v1",
        isCritical: false,
        source: "menu",
        errorCode: "NSURLErrorDomain.-1009",
        noUpdateReason: nil,
        checkKind: "background",
        currentAppVersion: "v-host"
      )
      TelemetryService.shared.updateCycleFailed(
        version: "v1",
        isCritical: false,
        source: "menu",
        errorCode: "SUSparkleErrorDomain.1005",
        stage: "appcast",
        checkKind: "background",
        currentAppVersion: "v-host"
      )

      // Drain the Task hops scheduled by each test hook firing.
      await Task.yield()
      await Task.yield()

      let captured = box.events
      let expectedNames: Set<String> = [
        "update.sparkle_default_shown",
        "update.install_started",
        "update.sparkle_cycle_finished",
        "update.install_completed",
        "update.install_cancelled",
        "update.install_failed",
        "update.cycle_failed",
      ]
      let actualNames = Set(captured.map(\.name))
      #expect(
        actualNames.isSuperset(of: expectedNames),
        """
        Telemetry hook missed names. Expected superset of \(expectedNames), \
        got \(actualNames).
        """)

      // Per-event key parity with what `PostHogSDK.capture` sees in production.
      if let evt = captured.first(where: { $0.name == "update.sparkle_default_shown" }) {
        #expect(evt.stringProps.keys.sorted() == ["reason", "version"])
        #expect(evt.boolProps.keys.sorted() == ["is_critical"])
      }
      if let evt = captured.first(where: { $0.name == "update.install_started" }) {
        #expect(evt.stringProps.keys.sorted() == ["source", "version"])
        #expect(evt.boolProps.keys.sorted() == ["is_critical"])
      }
      if let evt = captured.first(where: { $0.name == "update.install_failed" }) {
        #expect(
          evt.stringProps.keys.sorted() == [
            "check_kind", "current_app_version", "error_code", "source", "version",
          ])
        #expect(evt.boolProps.keys.sorted() == ["is_critical"])
      }
      if let evt = captured.first(where: { $0.name == "update.cycle_failed" }) {
        #expect(
          evt.stringProps.keys.sorted() == [
            "check_kind", "current_app_version", "error_code", "source", "stage", "version",
          ])
        #expect(evt.boolProps.keys.sorted() == ["is_critical"])
      }
    }

    // MARK: - #846: isReportableSparkleInstallFailure classifier (Layer A)
    //
    // Pure-function tests on the new classifier helper. Direct delegate
    // testing of `didFinishUpdateCycleFor` is infeasible (SPUUpdater.init
    // is unavailable per Sparkle/SPUUpdater.h:62-69), so we test the
    // classifier as a function and trust the integration call site by
    // inspection. The three benign Sparkle codes come from Sparkle's own
    // logging filter at SPUUpdater.m:797-800.

    @Test("Sparkle code 1001 (SUNoUpdateError) is suppressed")
    func classifier_sparkle1001_isFalse() {
      let error = NSError(domain: "SUSparkleErrorDomain", code: 1001)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == false)
    }

    @Test("Sparkle code 4007 (SUInstallationCanceledError) is suppressed")
    func classifier_sparkle4007_isFalse() {
      let error = NSError(domain: "SUSparkleErrorDomain", code: 4007)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == false)
    }

    @Test("Sparkle code 4008 (SUInstallationAuthorizeLaterError) is suppressed")
    func classifier_sparkle4008_isFalse() {
      let error = NSError(domain: "SUSparkleErrorDomain", code: 4008)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == false)
    }

    @Test("Sparkle code 4005 (SUInstallationError) is reported")
    func classifier_sparkle4005_isTrue() {
      let error = NSError(domain: "SUSparkleErrorDomain", code: 4005)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == true)
    }

    @Test("Non-Sparkle domain with code 1001 is reported (domain guard)")
    func classifier_nonSparkleDomain1001_isTrue() {
      let error = NSError(domain: "NSURLErrorDomain", code: 1001)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == true)
    }

    // MARK: - #1447: failureStage + shouldEmitLegacyInstallFailure classifiers (Layer A)
    //
    // Pure-function tests, same rationale as the #846 block above: the
    // delegate callback itself cannot be constructed/invoked in tests
    // (SPUUpdater.init unavailable). These prove the classify → route
    // DECISION; the callback's wiring of that decision is verified by
    // code-diff inspection, not a runtime test (see the plan doc for #1447).

    nonisolated static let failureStageCases:
      [(code: Int, domain: String, expected: SparkleUpdateController.SparkleFailureStage)] = [
        (1, "SUSparkleErrorDomain", .unknown),
        (7, "SUSparkleErrorDomain", .unknown),
        (1000, "SUSparkleErrorDomain", .appcast),
        (1001, "SUSparkleErrorDomain", .appcast),
        (1003, "SUSparkleErrorDomain", .appcast),
        (1005, "SUSparkleErrorDomain", .appcast),
        (1007, "SUSparkleErrorDomain", .appcast),
        (2000, "SUSparkleErrorDomain", .download),
        (2001, "SUSparkleErrorDomain", .download),
        (3000, "SUSparkleErrorDomain", .validation),
        (3001, "SUSparkleErrorDomain", .validation),
        (3002, "SUSparkleErrorDomain", .validation),
        (4000, "SUSparkleErrorDomain", .install),
        (4005, "SUSparkleErrorDomain", .install),
        (4007, "SUSparkleErrorDomain", .install),
        (4008, "SUSparkleErrorDomain", .install),
        (4012, "SUSparkleErrorDomain", .install),
        (5000, "SUSparkleErrorDomain", .unknown),
        (4005, "NSCocoaErrorDomain", .unknown),
      ]

    @Test(
      "failureStage maps every SUErrors.h range to its documented bucket",
      arguments: failureStageCases)
    func failureStageMapsCorrectly(
      _ c: (code: Int, domain: String, expected: SparkleUpdateController.SparkleFailureStage)
    ) {
      let error = NSError(domain: c.domain, code: c.code)
      #expect(SparkleUpdateController.failureStage(error) == c.expected)
    }

    @Test("failureStage: nil error returns .unknown")
    func failureStage_nilError_returnsUnknown() {
      #expect(SparkleUpdateController.failureStage(nil) == .unknown)
    }

    nonisolated static let legacyRoutingCases: [(domain: String, code: Int, expected: Bool)] = [
      ("NSCocoaErrorDomain", 512, true),  // foreign domain — legacy behavior preserved (#1447 fix)
      ("NSPOSIXErrorDomain", 28, true),  // foreign domain — legacy behavior preserved
      ("SUSparkleErrorDomain", 4005, true),  // genuinely install-stage
      ("SUSparkleErrorDomain", 1005, false),  // Sparkle-domain, positively NOT install-stage
      ("SUSparkleErrorDomain", 2001, false),  // Sparkle-domain, positively NOT install-stage
      ("SUSparkleErrorDomain", 5000, false),  // Sparkle-domain, unknown-but-not-install
    ]

    @Test(
      "shouldEmitLegacyInstallFailure preserves foreign domains, narrows known Sparkle non-install stages",
      arguments: legacyRoutingCases)
    func legacyInstallFailureRouting(_ c: (domain: String, code: Int, expected: Bool)) {
      let error = NSError(domain: c.domain, code: c.code)
      // Derive stage from the real classifier rather than hand-picking one,
      // so the test can't assert an impossible error/stage combination.
      let stage = SparkleUpdateController.failureStage(error)
      #expect(
        SparkleUpdateController.shouldEmitLegacyInstallFailure(error: error, stage: stage)
          == c.expected)
    }

    // MARK: - #1447: updateCycleFailed telemetry-hook (Layer B — emission shape only)

    @Test("updateCycleFailed propagates stage to hook")
    func updateCycleFailed_propagatesToHook() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateCycleFailed(
        version: "v1",
        isCritical: false,
        source: "menu",
        errorCode: "SUSparkleErrorDomain.1005",
        stage: "appcast",
        checkKind: "background",
        currentAppVersion: "v-host"
      )

      await Task.yield()
      await Task.yield()

      let captured = box.events
      let evt = captured.first(where: { $0.name == "update.cycle_failed" })
      #expect(evt != nil, "update.cycle_failed event should be captured")
      #expect(evt?.stringProps["stage"] == "appcast")
      #expect(evt?.stringProps["error_code"] == "SUSparkleErrorDomain.1005")
      #expect(
        evt?.stringProps.keys.sorted() == [
          "check_kind", "current_app_version", "error_code", "source", "stage", "version",
        ])
      #expect(evt?.boolProps.keys.sorted() == ["is_critical"])
    }

    // MARK: - #846: telemetry-hook smoke (Layer B)

    @Test("updateInstallFailed propagates error_code to testEventHook")
    func installFailedPropagatesErrorCodeToHook() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateInstallFailed(
        version: "v1",
        isCritical: false,
        source: "test",
        errorCode: "SUSparkleErrorDomain.4005",
        noUpdateReason: nil,
        checkKind: "background",
        currentAppVersion: "v-host"
      )

      await Task.yield()
      await Task.yield()

      let captured = box.events
      let evt = captured.first(where: { $0.name == "update.install_failed" })
      #expect(evt != nil, "update.install_failed event should be captured")
      #expect(evt?.stringProps["error_code"] == "SUSparkleErrorDomain.4005")
    }

    // MARK: - #847 Phase 1: noUpdateReason classifier (Layer A)
    //
    // Pure-function tests on the extraction helper. Sparkle attaches
    // SPUNoUpdateFoundReasonKey only to errors with the SUSparkleErrorDomain
    // domain AND code SUNoUpdateError (1001) per SPUBasicUpdateDriver.m:244-261.
    // The helper enforces that guard. Bridged enum init is failable so
    // unknown future raw values fall through to "unrecognized" (fixed string,
    // not interpolated — bounded PostHog cardinality).

    @Test("noUpdateReason: nil error returns nil")
    func noUpdateReason_nilError_returnsNil() {
      #expect(SparkleUpdateController.noUpdateReason(from: nil) == nil)
    }

    @Test("noUpdateReason: Sparkle 1001 with systemIsTooNew rawValue returns mapped string")
    func noUpdateReason_systemTooNew_returnsString() {
      let error = NSError(
        domain: "SUSparkleErrorDomain",
        code: 1001,
        userInfo: [SPUNoUpdateFoundReasonKey as String: NSNumber(value: Int32(4))]
      )
      #expect(SparkleUpdateController.noUpdateReason(from: error) == "system_is_too_new")
    }

    @Test("noUpdateReason: Sparkle 1001 with missing reason key returns nil")
    func noUpdateReason_missingReasonKey_returnsNil() {
      let error = NSError(domain: "SUSparkleErrorDomain", code: 1001)
      #expect(SparkleUpdateController.noUpdateReason(from: error) == nil)
    }

    @Test("noUpdateReason: non-Sparkle domain with reason key returns nil (domain guard)")
    func noUpdateReason_nonSparkleDomain_returnsNil() {
      let error = NSError(
        domain: "NSURLErrorDomain",
        code: 1001,
        userInfo: [SPUNoUpdateFoundReasonKey as String: NSNumber(value: Int32(4))]
      )
      #expect(SparkleUpdateController.noUpdateReason(from: error) == nil)
    }

    @Test("noUpdateReason: Sparkle non-1001 code with reason key returns nil (code guard)")
    func noUpdateReason_wrongCode_returnsNil() {
      let error = NSError(
        domain: "SUSparkleErrorDomain",
        code: 4005,
        userInfo: [SPUNoUpdateFoundReasonKey as String: NSNumber(value: Int32(4))]
      )
      #expect(SparkleUpdateController.noUpdateReason(from: error) == nil)
    }

    @Test("noUpdateReason: out-of-range rawValue returns fixed 'unrecognized' string")
    func noUpdateReason_unknownRawValue_returnsUnrecognized() {
      let error = NSError(
        domain: "SUSparkleErrorDomain",
        code: 1001,
        userInfo: [SPUNoUpdateFoundReasonKey as String: NSNumber(value: Int32(999))]
      )
      #expect(SparkleUpdateController.noUpdateReason(from: error) == "unrecognized")
    }

    @Test("checkKindString: maps all three documented SPUUpdateCheck cases")
    func checkKindString_mapsAllThreeCases() {
      #expect(SparkleUpdateController.checkKindString(.updates) == "user_initiated")
      #expect(SparkleUpdateController.checkKindString(.updatesInBackground) == "background")
      #expect(SparkleUpdateController.checkKindString(.updateInformation) == "informational")
    }

    // MARK: - #847 Phase 1: telemetry-hook propagation (Layer B)

    @Test("updateSparkleCycleFinished propagates all three new props to hook")
    func cycleFinished_propagatesAllThreeNewPropsToHook() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateSparkleCycleFinished(
        version: "v-pending",
        isCritical: false,
        source: "background",
        errorCode: "SUSparkleErrorDomain.1001",
        noUpdateReason: "on_latest_version",
        checkKind: "background",
        currentAppVersion: "v2.0.4",
        // #1979: `on_latest` here would make this the uninformative cycle, which is now
        // suppressed entirely. `patch_behind` keeps the propagation assertions meaningful
        // AND is the reason/bucket contradiction we most want to keep emitting.
        versionStalenessBucket: "patch_behind"
      )

      await Task.yield()
      await Task.yield()

      let captured = box.events
      let evt = captured.first(where: { $0.name == "update.sparkle_cycle_finished" })
      #expect(evt != nil, "update.sparkle_cycle_finished event should be captured")
      #expect(evt?.stringProps["no_update_reason"] == "on_latest_version")
      #expect(evt?.stringProps["check_kind"] == "background")
      #expect(evt?.stringProps["current_app_version"] == "v2.0.4")
    }

    @Test("updateSparkleCycleFinished with nil noUpdateReason omits the property entirely")
    func cycleFinished_withNilNoUpdateReason_omitsProperty() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateSparkleCycleFinished(
        version: "v-pending",
        isCritical: false,
        source: "background",
        errorCode: nil,
        noUpdateReason: nil,
        checkKind: "user_initiated",
        currentAppVersion: "v2.0.4",
        versionStalenessBucket: "on_latest"
      )

      await Task.yield()
      await Task.yield()

      let captured = box.events
      let evt = captured.first(where: { $0.name == "update.sparkle_cycle_finished" })
      #expect(evt != nil)
      #expect(
        evt?.stringProps["no_update_reason"] == nil,
        "no_update_reason key MUST be absent (not the literal 'nil' string).")
      #expect(evt?.stringProps["check_kind"] == "user_initiated")
      #expect(evt?.stringProps["current_app_version"] == "v2.0.4")
    }

    @Test("updateInstallFailed propagates all three new props to hook")
    func installFailed_propagatesAllThreeNewPropsToHook() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      // Note: production callers will not pair install_failed with a
      // non-nil no_update_reason after #846 lands (1001 events stop
      // routing through install_failed). The test still passes a non-nil
      // value to prove the signature handles all three new props
      // independently of the call-site policy.
      TelemetryService.shared.updateInstallFailed(
        version: "v-pending",
        isCritical: false,
        source: "menu",
        errorCode: "SUSparkleErrorDomain.4005",
        noUpdateReason: "on_latest_version",
        checkKind: "user_initiated",
        currentAppVersion: "v2.0.4"
      )

      await Task.yield()
      await Task.yield()

      let captured = box.events
      let evt = captured.first(where: { $0.name == "update.install_failed" })
      #expect(evt != nil)
      #expect(evt?.stringProps["error_code"] == "SUSparkleErrorDomain.4005")
      #expect(evt?.stringProps["check_kind"] == "user_initiated")
      #expect(evt?.stringProps["current_app_version"] == "v2.0.4")
      #expect(evt?.stringProps["no_update_reason"] == "on_latest_version")
    }

    // MARK: - #1178 Phase 9 (B2 stage split + B3 staleness)

    @Test("resolveStalenessBucket prefers .available, falls back to the error item, else on_latest")
    func resolveStalenessBucketSources() {
      // .available wins
      #expect(
        SparkleUpdateController.resolveStalenessBucket(
          current: "2.0.0", availableVersion: "2.1.0", latestFromErrorVersion: "9.9.9")
          == "minor_behind")
      // no .available → fall back to the latest item Sparkle attached to a no-update error
      #expect(
        SparkleUpdateController.resolveStalenessBucket(
          current: "1.0.0", availableVersion: nil, latestFromErrorVersion: "2.0.0")
          == "major_behind")
      // neither known → on_latest by policy (the common clean no-update cycle)
      #expect(
        SparkleUpdateController.resolveStalenessBucket(
          current: "2.1.4", availableVersion: nil, latestFromErrorVersion: nil) == "on_latest")
    }

    @Test("the 4 download/verify stage events fire with version + is_critical")
    func stageEventsFire() throws {
      let waiter = TelemetryEventWaiter()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        MainActor.assumeIsolated { waiter.record(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateDownloadStarted(version: "2.1.4", isCritical: true)
      TelemetryService.shared.updateDownloadCompleted(version: "2.1.4", isCritical: true)
      TelemetryService.shared.updateVerifyStarted(version: "2.1.4", isCritical: false)
      TelemetryService.shared.updateVerifyCompleted(version: "2.1.4", isCritical: false)

      let expected: [(name: String, version: String, isCritical: Bool)] = [
        ("update.download_started", "2.1.4", true),
        ("update.download_completed", "2.1.4", true),
        ("update.verify_started", "2.1.4", false),
        ("update.verify_completed", "2.1.4", false),
      ]

      for (name, version, isCritical) in expected {
        let event = try #require(
          waiter.events.first { $0.name == name },
          "Missing telemetry event \(name)."
        )
        #expect(
          event.stringProps["version"] == version,
          "\(name) should carry version \(version)."
        )
        #expect(
          event.boolProps["is_critical"] == isCritical,
          "\(name) should carry is_critical=\(isCritical)."
        )
      }
    }

    @Test("the cycle event carries version_staleness_bucket")
    func cycleCarriesStalenessBucket() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateSparkleCycleFinished(
        version: "2.1.4", isCritical: false, source: "background", errorCode: nil,
        noUpdateReason: nil, checkKind: "background", currentAppVersion: "2.0.0",
        versionStalenessBucket: "minor_behind")

      await Task.yield()
      await Task.yield()

      let evt = box.events.first { $0.name == "update.sparkle_cycle_finished" }
      #expect(evt?.stringProps["version_staleness_bucket"] == "minor_behind")
    }

    // MARK: - #1979: uninformative-cycle suppression

    /// Drives the REAL emit path and returns the cycle event if one was emitted.
    private func capturedCycle(
      errorCode: String?,
      noUpdateReason: String?,
      versionStalenessBucket: String,
      checkKind: String = "background"
    ) async -> CapturedTelemetryEvent? {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      TelemetryService.shared.updateSparkleCycleFinished(
        version: "2.4.5", isCritical: false, source: "background",
        errorCode: errorCode, noUpdateReason: noUpdateReason,
        checkKind: checkKind, currentAppVersion: "2.4.5",
        versionStalenessBucket: versionStalenessBucket)

      await Task.yield()
      await Task.yield()
      return box.events.first { $0.name == "update.sparkle_cycle_finished" }
    }

    @Test("the self-consistent 'you are already current' cycle is not emitted at all")
    func uninformativeCycleIsSuppressed() async {
      let evt = await capturedCycle(
        errorCode: TelemetryService.sparkleBenignNoUpdateErrorCode,
        noUpdateReason: "on_latest_version",
        versionStalenessBucket: "on_latest")
      #expect(
        evt == nil,
        """
        #1979: reason, staleness bucket and error code all agree that nothing happened, \
        so this cycle carries no information. It was 48,943 of 56,678 rows and 8.9% of \
        ALL production telemetry, emitted hourly per user forever.
        """)
    }

    struct CycleShape: Sendable {
      let errorCode: String?
      let reason: String?
      let bucket: String
      let why: String
      var checkKind: String = "background"
    }

    @Test(
      "every cycle shape that still carries information keeps emitting",
      arguments: [
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_latest_version",
          bucket: "patch_behind",
          why: "#847 recurrence: Sparkle claims current, staleness says behind"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_latest_version",
          bucket: "minor_behind", why: "#847 recurrence, a larger gap"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_newer_than_latest_version",
          bucket: "on_latest", why: "a different no-update reason"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1005", reason: nil, bucket: "on_latest",
          why: "SURunningTranslocated — the user can never update (#1919)"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.2001", reason: nil, bucket: "patch_behind",
          why: "SUDownloadError"),
        CycleShape(
          errorCode: nil, reason: nil, bucket: "on_latest",
          why: "a cycle with no error at all"),
        CycleShape(
          errorCode: nil, reason: nil, bucket: "major_behind",
          why: "an update was found for a badly stale user"),
        // The outcome tuple below is IDENTICAL to the suppressed one. Only the trigger
        // differs, and the trigger is what makes it worth keeping: the user asked.
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_latest_version",
          bucket: "on_latest",
          why: "the USER clicked Check for Updates and is owed the answer (#2037 r3764532583)",
          checkKind: "user_initiated"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_latest_version",
          bucket: "on_latest", why: "an informational check, not a background one",
          checkKind: "informational"),
        CycleShape(
          errorCode: "SUSparkleErrorDomain.1001", reason: "on_latest_version",
          bucket: "on_latest",
          why: "an UNMAPPED future SPUUpdateCheck case must fail OPEN, never vanish",
          checkKind: "unrecognized"),
      ])
    func informativeCyclesStillEmit(shape: CycleShape) async {
      let evt = await capturedCycle(
        errorCode: shape.errorCode, noUpdateReason: shape.reason,
        versionStalenessBucket: shape.bucket, checkKind: shape.checkKind)
      #expect(
        evt != nil,
        Comment(rawValue: "#1979 must KEEP emitting this shape: \(shape.why)"))
    }

    @Test("the benign no-update code constant still matches Sparkle's own enum")
    func benignNoUpdateCodeMatchesSparklesOwnEnum() {
      // `EnviousWisprServices` cannot import Sparkle, so the constant is a string there.
      // This is the freeze that catches Sparkle renaming or renumbering it.
      let rendered = "\(SUSparkleErrorDomain).\(SUError.noUpdateError.rawValue)"
      #expect(
        TelemetryService.sparkleBenignNoUpdateErrorCode == rendered,
        """
        Sparkle's SUNoUpdateError no longer renders as the constant #1979's suppression \
        keys on. The uninformative cycle would start emitting again (volume regression), \
        or worse, a DIFFERENT error would start being suppressed.
        """)
    }

    @Test("processWillHandleShowingUpdate emits bounded critical, two_versions_behind, and resumed reasons")
    func processWillHandleShowingUpdateTelemetryReasons() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      let holder = UpdateCoordinatorHolder()
      let controller = SparkleUpdateController(
        holder: holder,
        updateDialogPresenter: RecordingUpdateDialogPresenter(),
        bundleVersionProvider: { "100" },
        updaterFactory: SparkleUpdaterFactory { _, _ in nil },
        coordinatorNotifier: NoOpUpdateNotifier(),
        displayAsleepProvider: { false },
        screenLockedProvider: { false }
      )
      controller.startUpdater()
      defer {
        controller.updateCoordinator?.service.noteResolved(installedVersion: nil)
        UserDefaults.standard.removeObject(forKey: UpdateCoordinator.kLastPromptedVersion)
      }

      // 1. Critical -> "critical"
      controller.processWillHandleShowingUpdate(
        handleShowingUpdate: true,
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: true,
        userInitiated: false
      )

      // 2. Approved fresh 2+-versions-behind scheduled check -> "two_versions_behind"
      controller.recordLoadedAppcastVersions(["100", "101", "102"])
      try? controller.evaluateShouldProceedWithUpdate(
        updateCheck: .updatesInBackground,
        automaticallyDownloadsUpdates: false,
        versionString: "102",
        displayVersion: "2.2.0",
        isCriticalUpdate: false
      )
      controller.processWillHandleShowingUpdate(
        handleShowingUpdate: true,
        versionString: "102",
        displayVersion: "2.2.0",
        isCriticalUpdate: false,
        userInitiated: false
      )

      // 3. Resumed / unapproved non-critical UI -> "resumed"
      controller.processWillHandleShowingUpdate(
        handleShowingUpdate: true,
        versionString: "103",
        displayVersion: "2.3.0",
        isCriticalUpdate: false,
        userInitiated: false
      )

      for _ in 0..<20 {
        if box.events.filter({ $0.name == "update.sparkle_default_shown" }).count >= 3 { break }
        await Task.yield()
      }

      let reasons = box.events
        .filter { $0.name == "update.sparkle_default_shown" }
        .compactMap { $0.stringProps["reason"] }
      #expect(reasons == ["critical", "two_versions_behind", "resumed"])
    }

    @Test("silent idle and parked confirmation flows do not duplicate update.install_started")
    func silentAndParkedInstallDoNotDuplicateInstallStartedTelemetry() async {
      let box = EventBox()
      let originalHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        Task { @MainActor in box.events.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = originalHook }

      let defaults = TestDefaults.suite("sparkle-telemetry-\(UUID().uuidString)")!
      let coordinator = UpdateCoordinator(
        updaterController: nil,
        defaults: defaults,
        notifier: NoOpUpdateNotifier(),
        systemIdleProbe: AlwaysIdleProbe(),
        performOnMainRunLoop: { block in block() },
        workspaceNotificationCenter: NotificationCenter(),
        distributedNotificationCenter: NotificationCenter(),
        currentBundleVersion: "100",
        isDisplayAsleepProvider: { false },
        isScreenLockedProvider: { false }
      )
      coordinator.hasOpenUserWindowProvider = { false }
      coordinator.setAutomaticallyInstallsUpdates(true)

      var handlerCalls = 0
      coordinator.parkSilentInstall(
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: false
      ) {
        handlerCalls += 1
      }
      for _ in 0..<10 {
        if handlerCalls == 1 { break }
        await Task.yield()
      }

      #expect(handlerCalls == 1)
      #expect(box.events.contains { $0.name == "update.install_started" } == false)
    }

  #endif  // DEBUG

  @MainActor
  private final class AlwaysIdleProbe: SystemIdleProbing {
    func secondsSinceLastUserInput() -> TimeInterval? { 400 }
    func hasActiveDisplaySleepAssertion() -> Bool? { false }
  }

  // MARK: - #5480: Lever 1 & Lever 2 SparkleUpdateController integration

  @Test("willInstallUpdateOnQuit parks only non-critical auto-download updates without install_started")
  func willInstallUpdateOnQuitParkingMatrix() {
    let holder = UpdateCoordinatorHolder()
    let controller = SparkleUpdateController(
      holder: holder,
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "100" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil },
      coordinatorNotifier: NoOpUpdateNotifier()
    )
    controller.startUpdater()
    let coordinator = controller.updateCoordinator!
    defer {
      coordinator.service.noteResolved(installedVersion: nil)
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptVersion")
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptTimestamp")
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptSource")
    }

    // Non-critical + auto-downloads ON -> returns true and parks quietly
    let parked = controller.processWillInstallUpdateOnQuit(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false,
      automaticallyDownloadsUpdates: true
    ) {}
    #expect(parked == true)
    #expect(coordinator.hasParkedSilentInstall == true)
    #expect(coordinator.lastInstallSource == nil)

    // Critical + auto-downloads ON -> returns false immediately with zero install_on_quit telemetry
    let criticalParked = controller.processWillInstallUpdateOnQuit(
      versionString: "102",
      displayVersion: "2.2.0",
      isCriticalUpdate: true,
      automaticallyDownloadsUpdates: true
    ) {}
    #expect(criticalParked == false)
    #expect(coordinator.lastInstallSource == nil)

    // Non-critical + auto-downloads OFF mid-download -> returns false, notes .available, emits install_on_quit
    let optOutParked = controller.processWillInstallUpdateOnQuit(
      versionString: "103",
      displayVersion: "2.3.0",
      isCriticalUpdate: false,
      automaticallyDownloadsUpdates: false
    ) {}
    #expect(optOutParked == false)
    #expect(coordinator.lastInstallSource == "install_on_quit")
    if case .available(let update) = coordinator.service.state {
      #expect(update.versionString == "103")
    } else {
      Issue.record("Expected mid-download opt-out to surface .available")
    }
  }

  @Test("shouldProceedWithUpdate defers 1-version-behind manual scheduled checks cleanly")
  func shouldProceedWithUpdateDefersSingleVersionBehindManualCheck() throws {
    let holder = UpdateCoordinatorHolder()
    let controller = SparkleUpdateController(
      holder: holder,
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "100" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil },
      coordinatorNotifier: NoOpUpdateNotifier()
    )
    controller.startUpdater()
    defer { controller.updateCoordinator?.service.noteResolved(installedVersion: nil) }
    controller.recordLoadedAppcastVersions(["100", "101"])

    // User-initiated checks always proceed without throwing
    try controller.evaluateShouldProceedWithUpdate(
      updateCheck: .updates,
      automaticallyDownloadsUpdates: false,
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    )

    // Auto-download scheduled checks also proceed so silent download can finish
    try controller.evaluateShouldProceedWithUpdate(
      updateCheck: .updatesInBackground,
      automaticallyDownloadsUpdates: true,
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false
    )

    // Manual scheduled 1-version-behind throws gentleDeferralError and surfaces .available
    do {
      try controller.evaluateShouldProceedWithUpdate(
        updateCheck: .updatesInBackground,
        automaticallyDownloadsUpdates: false,
        versionString: "101",
        displayVersion: "2.1.0",
        isCriticalUpdate: false
      )
      Issue.record("Expected gentleDeferralError to be thrown for 1-behind manual scheduled check")
    } catch let error as NSError {
      #expect(SparkleUpdateController.isGentleDeferralError(error) == true)
      #expect(SparkleUpdateController.isReportableSparkleInstallFailure(error) == false)
    }

    if case .available(let update) = controller.updateCoordinator?.service.state {
      #expect(update.versionString == "101")
    } else {
      Issue.record("Expected gentle-deferred manual check to populate .available")
    }
  }

  @Test("openUpdateCheckFromMenu prompts confirmation when silent update is parked")
  func openUpdateCheckFromMenuShowsConfirmationWhenParked() async {
    @MainActor
    final class RecordingConfirmPresenter: ParkedUpdateConfirmationPresenting {
      var confirm = true
      private(set) var versions: [String] = []
      func confirmInstall(displayVersion: String) async -> Bool {
        versions.append(displayVersion)
        return confirm
      }
    }

    let holder = UpdateCoordinatorHolder()
    let controller = SparkleUpdateController(
      holder: holder,
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "100" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil },
      coordinatorNotifier: NoOpUpdateNotifier()
    )
    controller.startUpdater()
    defer {
      controller.updateCoordinator?.service.noteResolved(installedVersion: nil)
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptVersion")
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptTimestamp")
      UserDefaults.standard.removeObject(forKey: "com.enviouswispr.updateBanner.lastAttemptSource")
    }
    let confirmPresenter = RecordingConfirmPresenter()
    controller.updateCoordinator?.parkedConfirmationPresenter = confirmPresenter

    var handlerCalled = false
    let parked = controller.processWillInstallUpdateOnQuit(
      versionString: "101",
      displayVersion: "2.1.0",
      isCriticalUpdate: false,
      automaticallyDownloadsUpdates: true
    ) {
      handlerCalled = true
    }
    #expect(parked == true)

    controller.openUpdateCheckFromMenu(nil)
    for _ in 0..<50 {
      if handlerCalled { break }
      try? await Task.sleep(for: .milliseconds(10))
    }

    #expect(confirmPresenter.versions == ["2.1.0"])
    #expect(handlerCalled == true)
    #expect(controller.updateCoordinator?.silentInstallTriggered == true)
    controller.updateCoordinator?.handleUpdateCycleDidFinish()
    #expect(controller.updateCoordinator?.hasParkedSilentInstall == false)
  }
}
