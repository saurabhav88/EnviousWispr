import Foundation
import Testing

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport

/// #1451 — App Translocation recovery. Pure-policy + flow tests with fakes for
/// every side-effecting seam. The detector is exercised through crafted bundle
/// URLs (a `/AppTranslocation/` path segment forces `.translocated` before
/// `statfs`; a writable existing dir is `.healthy`).
@MainActor
@Suite("ApplicationRelocationCoordinator")
struct ApplicationRelocationCoordinatorTests {

  // MARK: Fakes

  final class FakeSuppression: RelocationSuppressionStore, @unchecked Sendable {
    var stored: (at: Date, version: String)?
    var clearCount = 0
    func lastDecline() -> (at: Date, version: String)? { stored }
    func recordDecline(at: Date, version: String) { stored = (at, version) }
    func clear() {
      clearCount += 1
      stored = nil
    }
  }

  @MainActor final class FakePresenter: RelocationPresenting {
    var choice: RelocationChoice? = .move
    var progressShown = 0
    var progressDismissed = 0
    var presentations: [RelocationFailurePresentation] = []
    /// Convenience for the many existing assertions that only care about class.
    var failures: [RelocationFailure] { presentations.map(\.failure) }
    func present() async -> RelocationChoice? { choice }
    func showProgress() { progressShown += 1 }
    func dismissProgress() { progressDismissed += 1 }
    func showFailure(
      _ presentation: RelocationFailurePresentation,
      isEligible: @escaping @MainActor () -> Bool
    ) async {
      guard isEligible() else { return }
      presentations.append(presentation)
    }
  }

  final class FakeMover: ApplicationMoving, @unchecked Sendable {
    var result: Result<InstallResolution, RelocationFailure>
    private(set) var calls = 0
    init(_ result: Result<InstallResolution, RelocationFailure>) { self.result = result }
    func install(
      source: URL, destination: URL, expectedBundleIdentifier: String, currentVersion: String
    ) async -> Result<InstallResolution, RelocationFailure> {
      calls += 1
      return result
    }
  }

  final class FakeRelauncher: RelocationRelaunching, @unchecked Sendable {
    var success = true
    var activateSuccess = true
    private(set) var lastAttemptID: String?
    private(set) var relaunchCalls = 0
    private(set) var activatedURL: URL?
    private(set) var lastReason: String?
    private(set) var lastDestinationScope: String?
    private(set) var lastExpectedVersion: String?
    func relaunch(
      _ installedURL: URL, attemptID: String, reason: String, destinationScope: String,
      expectedBundleVersion: String
    ) async -> Bool {
      relaunchCalls += 1
      lastAttemptID = attemptID
      lastReason = reason
      lastDestinationScope = destinationScope
      lastExpectedVersion = expectedBundleVersion
      return success
    }
    func activateRunning(_ url: URL) async -> Bool {
      activatedURL = url
      return activateSuccess
    }
  }

  final class FakeHandshake: RelocationHandshaking, @unchecked Sendable {
    /// Existing tests set this; `true` means confirmed, `false` means the
    /// generic unhealthy-other outcome. New tests set `outcome` directly.
    var ackHealthy = true {
      didSet { outcome = ackHealthy ? .confirmed : .unhealthy(stateLabel: "read_only_volume") }
    }
    var outcome: RelocationAckOutcome = .confirmed
    private(set) var awaitCalls = 0
    private(set) var lastExpectedVersion: String?
    private(set) var writes:
      [(attemptID: String, path: String, healthy: Bool, stateLabel: String?, version: String?)] = []
    func awaitAck(
      attemptID: String, destination: URL, expectedBundleVersion: String, timeout: TimeInterval
    ) async -> RelocationAckOutcome {
      awaitCalls += 1
      lastExpectedVersion = expectedBundleVersion
      return outcome
    }
    /// Set false to model an unwritable Application Support or a full disk.
    var ackPublishes = true
    @discardableResult
    func writeAck(
      attemptID: String, resolvedPath: String, healthy: Bool, stateLabel: String?,
      bundleVersion: String?
    ) -> Bool {
      writes.append((attemptID, resolvedPath, healthy, stateLabel, bundleVersion))
      return ackPublishes
    }
  }

  @MainActor final class FakeTelemetry: RelocationTelemetrySink {
    var offeredEvents: [(String, String)] = []
    var acceptedEvents: [(String, String)] = []
    var declinedEvents: [String] = []
    var failedEvents: [(String, String)] = []
    var relaunchedEvents: [(String, String, Bool)] = []
    var completedEvents: [(reason: String, scope: String, attemptID: String, source: String)] = []
    var lastAcceptedAttemptID: String?
    var lastFailedAttemptID: String?
    var lastFailedInstallResolution: String?
    var lastRelaunchedInstallResolution: String?
    func offered(reason: String, destinationScope: String) {
      offeredEvents.append((reason, destinationScope))
    }
    func accepted(reason: String, destinationScope: String, attemptID: String) {
      acceptedEvents.append((reason, destinationScope))
      lastAcceptedAttemptID = attemptID
    }
    func declined(reason: String) { declinedEvents.append(reason) }
    func failed(
      reason: String, failureClass: String, attemptID: String, installResolution: String
    ) {
      failedEvents.append((reason, failureClass))
      lastFailedAttemptID = attemptID
      lastFailedInstallResolution = installResolution
    }
    func completed(
      reason: String, destinationScope: String, attemptID: String, completionSource: String
    ) {
      completedEvents.append((reason, destinationScope, attemptID, completionSource))
    }
    func relaunched(
      reason: String, destinationScope: String, relaunchConfirmed: Bool, attemptID: String,
      installResolution: String
    ) {
      relaunchedEvents.append((reason, destinationScope, relaunchConfirmed))
      lastRelaunchedInstallResolution = installResolution
    }
  }

  final class TerminateBox: @unchecked Sendable { var count = 0 }

  // MARK: Fixtures

  static let translocatedURL = URL(
    fileURLWithPath: "/private/var/folders/ab/AppTranslocation/XYZ/d/EnviousWispr.app")
  static var healthyURL: URL { URL(fileURLWithPath: TestTemporaryDirectory.path, isDirectory: true) }

  struct Harness {
    let coordinator: ApplicationRelocationCoordinator
    let suppression: FakeSuppression
    let presenter: FakePresenter
    let mover: FakeMover
    let relauncher: FakeRelauncher
    let handshake: FakeHandshake
    let telemetry: FakeTelemetry
    let terminate: TerminateBox
    let clock: PreflightWatchdogClock
  }

  static func makeHarness(
    bundleURL: URL,
    version: String = "2.3.0",
    relaunchAttemptID: String? = nil,
    relaunchReason: String? = nil,
    relaunchDestinationScope: String? = nil,
    relaunchExpectedPath: String? = nil,
    relaunchExpectedVersion: String? = nil,
    moverResult: Result<InstallResolution, RelocationFailure> = .success(
      .installed(URL(fileURLWithPath: "/Applications/EnviousWispr.app"), bundleVersion: "1.0")),
    now: Date = Date(timeIntervalSince1970: 1_000_000),
    suppression: FakeSuppression = FakeSuppression(),
    destinationIsRunning: @escaping @MainActor (String, URL) -> Bool = { _, _ in true }
  ) -> Harness {
    let presenter = FakePresenter()
    let mover = FakeMover(moverResult)
    let relauncher = FakeRelauncher()
    let handshake = FakeHandshake()
    let telemetry = FakeTelemetry()
    let terminate = TerminateBox()
    let clock = PreflightWatchdogClock()
    let coordinator = ApplicationRelocationCoordinator(
      env: RelocationEnvironment(
        bundleURL: bundleURL, bundleIdentifier: "com.enviouswispr.app",
        currentVersion: version, relaunchAttemptID: relaunchAttemptID,
        relaunchReason: relaunchReason, relaunchDestinationScope: relaunchDestinationScope,
        relaunchExpectedPath: relaunchExpectedPath,
        relaunchExpectedVersion: relaunchExpectedVersion),
      detector: ApplicationLocationDetector(),
      suppression: suppression,
      presenter: presenter,
      mover: mover,
      relauncher: relauncher,
      handshake: handshake,
      telemetry: telemetry,
      now: { now },
      terminate: { terminate.count += 1 },
      makeAttemptID: { "attempt-1" },
      watchdogSleep: { try await clock.parkUntilFired($0) },
      destinationIsRunning: destinationIsRunning)
    return Harness(
      coordinator: coordinator, suppression: suppression, presenter: presenter, mover: mover,
      relauncher: relauncher, handshake: handshake, telemetry: telemetry, terminate: terminate,
      clock: clock)
  }

  /// Routing adapter preserving the existing coordinator assertions. It does not start a target
  /// or verify startup/card ordering; `LaunchOfferDriverTests` cover that production owner.
  /// The launch decision, then the pre-flight run under a deadline, then the failure card.
  /// nil: no offer. Missing completion throws so dependent assertions never run.
  @discardableResult
  static func launchOffer(
    _ h: Harness, sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> PreflightOutcome? {
    guard case .offerFirst(let state) = h.coordinator.launchDecision() else { return nil }
    let run = Task { @MainActor in
      await h.coordinator.runPreflight(state: state)
    }
    let outcome = try #require(
      await preflightBoundedValue(of: run),
      "launchOffer: runPreflight never completed", sourceLocation: sourceLocation)
    if case .continueNormally(let card?) = outcome { await h.coordinator.presentFailure(card) }
    return outcome
  }

  // MARK: install_resolution keeps the existing-copy distinction

  @Test("a strip failure at the destination is recorded as existing_usable, not unresolved")
  func stripFailureAtDestinationKeepsTheRoute() async throws {
    // This failure can arise ONLY on the existing-copy route, which is the
    // repeat path that made every retry fail identically. Recording it as
    // `unresolved` would erase the one distinction the field exists to measure
    // (whole-diff review r4).
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .failure(.stripFailedAtDestination))
    try await Self.launchOffer(h)
    #expect(h.telemetry.failedEvents.map(\.1) == ["stripFailedAtDestination"])
    #expect(h.telemetry.lastFailedInstallResolution == "existing_usable")
    // A placed-but-suspect copy must never be offered for opening.
    let presentation = try #require(h.presenter.presentations.first)
    if case .nothingMoved = presentation {
    } else {
      Issue.record("a partially stripped destination must produce Message A")
    }
  }

  @Test("a post-placement verify failure reports installed, not existing_usable")
  func postPlacementStripFailureKeepsTheInstalledRoute() async throws {
    // We placed this copy ourselves. Reusing the existing-destination case
    // here reported a FRESH install as an existing copy, erasing the route
    // distinction in the opposite direction (cloud review, second round).
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .failure(.stripFailedAfterPlacement))
    try await Self.launchOffer(h)
    #expect(h.telemetry.lastFailedInstallResolution == "installed")
    // Still Message A: a copy that may be unclean is never offered for opening.
    let presentation = try #require(h.presenter.presentations.first)
    if case .nothingMoved = presentation {
    } else {
      Issue.record("a possibly-unclean placed copy must produce Message A")
    }
  }

  @Test("every failure case maps to exactly one install_resolution, exhaustively")
  func everyFailureHasAnImpliedResolution() {
    // CaseIterable + no default arm means a future case cannot silently
    // inherit `unresolved`; this asserts the three routes stay partitioned.
    let byResolution = Dictionary(
      grouping: RelocationFailure.allCases, by: { $0.impliedInstallResolution })
    #expect(byResolution["existing_usable"] == [.stripFailedAtDestination])
    #expect(byResolution["installed"] == [.stripFailedAfterPlacement])
    #expect(byResolution["unresolved"]?.count == RelocationFailure.allCases.count - 2)
  }

  @Test("a genuinely pre-placement failure still reports unresolved")
  func prePlacementFailureIsUnresolved() async throws {
    // The two-way control: without it, a mapping that returned existing_usable
    // for EVERYTHING would pass the test above.
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL, moverResult: .failure(.diskFull))
    try await Self.launchOffer(h)
    #expect(h.telemetry.lastFailedInstallResolution == "unresolved")
  }

  // MARK: Child completion is claimed ONLY by the copy we actually placed

  /// A real, existing, writable path so the detector reports `.healthy`. With
  /// a non-existent path the child is unhealthy and every "no completion"
  /// assertion would pass VACUOUSLY, proving nothing about the guard.
  private static var placedURL: URL { healthyURL }
  private static var placedPath: String { placedURL.standardizedFileURL.path }

  @Test("the expected child emits completed")
  func childCompletedWhenItIsTheExpectedCopy() {
    let h = Self.makeHarness(
      bundleURL: Self.placedURL, version: "2.3.0",
      relaunchAttemptID: "attempt-1", relaunchReason: "translocated",
      relaunchDestinationScope: "system_applications",
      relaunchExpectedPath: Self.placedPath, relaunchExpectedVersion: "2.3.0")
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.completedEvents.count == 1)
    #expect(h.telemetry.completedEvents.first?.source == "child_health")
    #expect(h.handshake.writes.first?.healthy == true)
  }

  @Test("a healthy child at ANOTHER path writes its ack but claims NO completion")
  func childAtWrongPathDoesNotClaimCompletion() {
    // Launch Services can route an open request to a different registered copy.
    // That copy is healthy, so without this guard it would report success for
    // an attempt the parent is about to fail as ackPathMismatch — one attempt
    // counted as BOTH, corrupting the success rate (whole-diff review P2).
    let h = Self.makeHarness(
      bundleURL: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
      version: "2.3.0", relaunchAttemptID: "attempt-1", relaunchReason: "translocated",
      relaunchDestinationScope: "system_applications",
      relaunchExpectedPath: Self.placedPath, relaunchExpectedVersion: "2.3.0")
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.completedEvents.isEmpty)
    // The health ack is safety-critical and must STILL be written.
    #expect(h.handshake.writes.count == 1)
  }

  @Test("a healthy child of the RIGHT path but wrong version claims no completion")
  func childWithWrongVersionDoesNotClaimCompletion() {
    let h = Self.makeHarness(
      bundleURL: Self.placedURL, version: "9.9.9",
      relaunchAttemptID: "attempt-1", relaunchReason: "translocated",
      relaunchDestinationScope: "system_applications",
      relaunchExpectedPath: Self.placedPath, relaunchExpectedVersion: "2.3.0")
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.completedEvents.isEmpty)
    #expect(h.handshake.writes.count == 1)
  }

  @Test("a child whose ack cannot be PUBLISHED claims no completion")
  func childWithUnpublishableAckDoesNotClaimCompletion() {
    // Unwritable Application Support or a full disk: the parent will never see
    // the ack and will fail this attempt on timeout, so a `completed` here
    // would make one attempt both a success and a failure (review r2 P2).
    let h = Self.makeHarness(
      bundleURL: Self.placedURL, version: "2.3.0", relaunchAttemptID: "attempt-1",
      relaunchReason: "translocated", relaunchDestinationScope: "system_applications",
      relaunchExpectedPath: Self.placedPath, relaunchExpectedVersion: "2.3.0")
    h.handshake.ackPublishes = false
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.completedEvents.isEmpty)
    // The attempt to publish still happened; only the CLAIM is withheld.
    #expect(h.handshake.writes.count == 1)
  }

  @Test("an OLD parent's child still acks, and simply emits nothing")
  func childFromOldParentStillAcks() {
    let h = Self.makeHarness(
      bundleURL: Self.placedURL, relaunchAttemptID: "attempt-1")
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.completedEvents.isEmpty)
    #expect(h.handshake.writes.count == 1)
    #expect(h.handshake.writes.first?.healthy == true)
  }

  // MARK: Detection

  @Test("detector: /AppTranslocation/ path segment is translocated")
  func detectTranslocated() {
    #expect(ApplicationLocationDetector().state(for: Self.translocatedURL) == .translocated)
  }

  @Test("detector: writable existing dir is healthy")
  func detectHealthy() {
    #expect(ApplicationLocationDetector().state(for: Self.healthyURL) == .healthy)
  }

  @Test("detector: non-existent path fails open, never blocking")
  func detectFailsOpen() {
    let missing = URL(fileURLWithPath: "/no/such/path/\(UUID().uuidString)/EnviousWispr.app")
    let state = ApplicationLocationDetector().state(for: missing)
    #expect(state == .detectionFailed)
    #expect(state.isUpdateBlocking == false)
  }

  // MARK: Destination

  @Test("destination: keeps app name and a bounded scope")
  func destinationScope() {
    let dest = ApplicationRelocationCoordinator.chooseDestination(appName: "EnviousWispr.app")
    #expect(dest.url.lastPathComponent == "EnviousWispr.app")
    #expect(["system_applications", "user_applications"].contains(dest.scope))
  }

  // MARK: Cadence

  @Test("cadence: never declined -> offer")
  func cadenceFresh() {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    #expect(h.coordinator.launchDecision() == .offerFirst(state: .translocated))
  }

  @Test("cadence: declined yesterday, same version -> suppress")
  func cadenceRecentDecline() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let h = Self.makeHarness(bundleURL: Self.translocatedURL, version: "2.3.0", now: now)
    h.suppression.stored = (at: now.addingTimeInterval(-24 * 60 * 60), version: "2.3.0")
    #expect(h.coordinator.launchDecision() == .proceed)
  }

  @Test("cadence: declined 8 days ago -> offer again")
  func cadenceStaleDecline() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let h = Self.makeHarness(bundleURL: Self.translocatedURL, version: "2.3.0", now: now)
    h.suppression.stored = (at: now.addingTimeInterval(-8 * 24 * 60 * 60), version: "2.3.0")
    #expect(h.coordinator.launchDecision() == .offerFirst(state: .translocated))
  }

  @Test("cadence: version changed -> offer even within 7 days")
  func cadenceVersionChanged() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let h = Self.makeHarness(bundleURL: Self.translocatedURL, version: "2.4.0", now: now)
    h.suppression.stored = (at: now.addingTimeInterval(-60 * 60), version: "2.3.0")
    #expect(h.coordinator.launchDecision() == .offerFirst(state: .translocated))
  }

  // MARK: Healthy launch

  @Test("healthy launch: no prompt, clears stale decline, no telemetry")
  func healthyLaunchClears() {
    let h = Self.makeHarness(bundleURL: Self.healthyURL)
    h.suppression.stored = (at: Date(timeIntervalSince1970: 1), version: "old")
    h.coordinator.reportLaunchState()
    #expect(h.suppression.clearCount == 1)
    #expect(h.telemetry.offeredEvents.isEmpty)
    #expect(h.presenter.progressShown == 0)
  }

  // MARK: Relaunched-child ack path (A2)

  @Test("relaunch child: healthy destination writes healthy ack, never prompts")
  func childAckHealthy() {
    let h = Self.makeHarness(bundleURL: Self.healthyURL, relaunchAttemptID: "attempt-1")
    h.coordinator.reportLaunchState()
    #expect(h.handshake.writes.count == 1)
    #expect(h.handshake.writes.first?.healthy == true)
    #expect(h.telemetry.offeredEvents.isEmpty)  // no prompt on the child path
    #expect(h.presenter.progressShown == 0)
    #expect(h.terminate.count == 0)  // healthy child lives on as the new app
  }

  @Test("relaunch child: still-blocked destination writes UNhealthy ack (A2 no masking)")
  func childAckStillBad() {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL, relaunchAttemptID: "attempt-1")
    h.coordinator.reportLaunchState()
    #expect(h.handshake.writes.count == 1)
    #expect(h.handshake.writes.first?.healthy == false)
    // Still-blocked child quits itself; the original stays the authoritative
    // copy (cloud #1490). Never two blocked instances.
    #expect(h.terminate.count == 1)
  }

  // MARK: Decline

  @Test("Not Now: records decline + declined telemetry, no move")
  func declineFlow() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.presenter.choice = .notNow
    try await Self.launchOffer(h)
    #expect(h.telemetry.offeredEvents.count == 1)
    #expect(h.telemetry.declinedEvents == ["translocated"])
    #expect(h.suppression.stored?.version == "2.3.0")
    #expect(h.mover.calls == 0)
    #expect(h.terminate.count == 0)
  }

  // MARK: Move success + handshake (A1)

  @Test("Move accepted -> install -> ack healthy -> relaunched telemetry + terminate")
  func moveSuccessConfirmed() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.presenter.choice = .move
    h.handshake.ackHealthy = true
    try await Self.launchOffer(h)
    #expect(h.telemetry.acceptedEvents.count == 1)
    #expect(h.mover.calls == 1)
    #expect(h.relauncher.lastAttemptID == "attempt-1")
    #expect(h.telemetry.relaunchedEvents.count == 1)
    #expect(h.telemetry.relaunchedEvents.first?.2 == true)  // relaunch_confirmed
    #expect(h.terminate.count == 1)
    #expect(h.presenter.failures.isEmpty)
  }

  // MARK: Handshake failure keeps the original alive (A1)

  @Test("ack unconfirmed -> original NEVER terminates, and reports the SPECIFIC reason")
  func moveAckTimeout() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    // A read-only-volume child: unhealthy for a reason that is NOT translocation.
    h.handshake.outcome = .unhealthy(stateLabel: "read_only_volume")
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)  // the only known-good copy stays alive
    #expect(h.telemetry.relaunchedEvents.isEmpty)
    // #2006: this used to be the single `relaunchUnconfirmed` bucket for four
    // distinct conditions. The class is now specific, and the user gets
    // Message A because an unhealthy child is NOT evidence of a good copy.
    #expect(h.telemetry.failedEvents.map(\.1) == ["ackUnhealthyOther"])
    #expect(h.presenter.presentations.count == 1)
    let presentation = try #require(h.presenter.presentations.first)
    if case .nothingMoved(let f) = presentation {
      #expect(f == .ackUnhealthyOther)
    } else {
      Issue.record("an unhealthy child must never produce Message B")
    }
  }

  @Test("a STILL-TRANSLOCATED child is classified apart, and never told to just open it")
  func moveAckStillTranslocated() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.handshake.outcome = .unhealthy(stateLabel: "translocated")
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)
    #expect(h.telemetry.failedEvents.map(\.1) == ["ackUnhealthyTranslocated"])
    // The loop person A repeated four times: "open it from Applications" when
    // the Applications copy is itself still trapped. Must be Message A.
    let presentation = try #require(h.presenter.presentations.first)
    if case .nothingMoved = presentation {
    } else {
      Issue.record("a still-translocated child must never produce Message B")
    }
  }

  @Test("a healthy ack that never arrives DOES offer the Applications copy")
  func moveAckTimedOutOffersDestination() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.handshake.outcome = .timedOut
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)
    #expect(h.telemetry.failedEvents.map(\.1) == ["ackTimeout"])
    // Placed and signature-verified, no evidence of breakage -> Message B,
    // carrying the destination so Show in Finder has a real target.
    let presentation = try #require(h.presenter.presentations.first)
    if case .installedNotConfirmed(_, let url) = presentation {
      #expect(url.path == "/Applications/EnviousWispr.app")
    } else {
      Issue.record("a timed-out ack on a verified copy should produce Message B")
    }
  }

  @Test("the expected version comes from the MOVER, not the running app")
  func expectedVersionComesFromMover() async throws {
    // A NEWER copy already at the destination is explicitly allowed. If the
    // parent compared against its own version, this would be reported as a
    // mismatch and the user told to quit every copy — a false failure.
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .success(
        .existingUsable(
          URL(fileURLWithPath: "/Applications/EnviousWispr.app"), bundleVersion: "9.9")))
    try await Self.launchOffer(h)
    #expect(h.handshake.lastExpectedVersion == "9.9")
  }

  @Test("relaunch rejected -> failure, no terminate")
  func relaunchRejected() async throws {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.relauncher.success = false
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)
    #expect(h.telemetry.failedEvents.map(\.1) == ["relaunchRejected"])
    #expect(h.presenter.failures == [.relaunchRejected])
  }

  // MARK: Move failure

  @Test("mover failure -> showFailure, dismiss progress, no terminate")
  func moveFailure() async throws {
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL, moverResult: .failure(.diskFull))
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)
    #expect(h.telemetry.failedEvents.map(\.1) == ["diskFull"])
    #expect(h.presenter.failures == [.diskFull])
    #expect(h.presenter.progressDismissed >= 1)
    #expect(h.telemetry.relaunchedEvents.isEmpty)
  }

  // MARK: Existing-destination conflict matrix (Codex r2 P1 regression guard)

  @Test("existing-destination: different bundle id -> conflict, never touched")
  func decideDifferentIdentity() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.someone.else",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "9.9.9", currentVersion: "2.3.0", isRunning: false, signatureValid: true)
    #expect(d == .conflict)
  }

  @Test("existing-destination: newer verified, NOT running -> open fresh (no downgrade)")
  func decideNewerVerified() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.4.0", currentVersion: "2.3.0", isRunning: false, signatureValid: true)
    #expect(d == .openExisting)
  }

  @Test(
    "existing-destination: newer verified + ALREADY running -> activate, never duplicate (cloud #1490)"
  )
  func decideNewerRunning() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.4.0", currentVersion: "2.3.0", isRunning: true, signatureValid: true)
    #expect(d == .activateRunning)
  }

  @Test("existing-destination: equal version verified -> open it")
  func decideEqualVerified() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.3.0", currentVersion: "2.3.0", isRunning: false, signatureValid: true)
    #expect(d == .openExisting)
  }

  @Test("existing-destination: same-or-newer but BAD signature -> conflict (never launch)")
  func decideNewerBadSignature() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.5.0", currentVersion: "2.3.0", isRunning: false, signatureValid: false)
    #expect(d == .conflict)
  }

  @Test("existing-destination: OLDER + running -> refuse, do NOT downgrade (Codex r2 P1)")
  func decideOlderRunning() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.2.0", currentVersion: "2.3.0", isRunning: true, signatureValid: true)
    #expect(d == .refuseRunningOlder)
  }

  @Test("existing-destination: OLDER + not running + verified -> replace")
  func decideOlderNotRunning() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.2.0", currentVersion: "2.3.0", isRunning: false, signatureValid: true)
    #expect(d == .replace)
  }

  @Test(
    "existing-destination: OLDER + not running + BAD signature -> conflict, never overwrite (Codex r3 P2)"
  )
  func decideOlderBadSignature() {
    let d = FileManagerApplicationMover.decideExistingDestination(
      existingBundleIdentifier: "com.enviouswispr.app",
      expectedBundleIdentifier: "com.enviouswispr.app",
      existingVersion: "2.2.0", currentVersion: "2.3.0", isRunning: false, signatureValid: false)
    #expect(d == .conflict)
  }

  // MARK: existingUsable still handshakes (never terminate blind)

  @Test("existingUsable: still relaunches + requires ack before terminate")
  func existingUsableHandshakes() async throws {
    let dest = URL(fileURLWithPath: "/Applications/EnviousWispr.app")
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .success(.existingUsable(dest, bundleVersion: "1.0")))
    h.handshake.ackHealthy = true
    try await Self.launchOffer(h)
    #expect(h.relauncher.lastAttemptID == "attempt-1")
    #expect(h.terminate.count == 1)
  }

  // MARK: existingRunning activates the live copy, never duplicates (cloud #1490)

  @Test(
    "existingRunning: activates the running copy, no fresh launch, no handshake, then terminates")
  func existingRunningActivates() async throws {
    let dest = URL(fileURLWithPath: "/Applications/EnviousWispr.app")
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .success(.existingRunning(dest, bundleVersion: "1.0")))
    try await Self.launchOffer(h)
    #expect(h.relauncher.activatedURL == dest)  // brought the live copy to front
    #expect(h.relauncher.relaunchCalls == 0)  // NO duplicate instance spawned
    #expect(h.handshake.awaitCalls == 0)  // no handshake needed for an already-live copy
    #expect(h.telemetry.relaunchedEvents.first?.2 == true)
    #expect(h.terminate.count == 1)  // this translocated duplicate quits
  }

  @Test("existingRunning: activate failure keeps the original alive")
  func existingRunningActivateFailure() async throws {
    let dest = URL(fileURLWithPath: "/Applications/EnviousWispr.app")
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL,
      moverResult: .success(.existingRunning(dest, bundleVersion: "1.0")))
    h.relauncher.activateSuccess = false
    try await Self.launchOffer(h)
    #expect(h.terminate.count == 0)
    #expect(h.telemetry.failedEvents.map(\.1) == ["relaunchRejected"])
  }

  // MARK: - Copy (#3142)

  /// The prompt and progress cards read exactly as they did before the catalog, typed out.
  @Test("The prompt and progress cards keep their English")
  func promptAndProgressCopy() {
    #expect(CenteredRelocationPresenter.promptTitle == "Finish setting up EnviousWispr")
    #expect(
      CenteredRelocationPresenter.promptMessage
        == "EnviousWispr is running from a temporary location, so it cannot receive updates. EnviousWispr can fix this and reopen automatically."
    )
    #expect(CenteredRelocationPresenter.progressTitle == "Moving EnviousWispr")
    #expect(
      CenteredRelocationPresenter.progressMessage
        == "Installing to your Applications folder. EnviousWispr will reopen automatically.")
  }

  /// Every failure, in both families, reads exactly as before. The three precondition overrides
  /// are typed out; every other failure must land on the generic Message A.
  @Test("Every failure message keeps its English")
  func failureCopyForEveryFailure() {
    let generic = (
      "We couldn't move EnviousWispr automatically.",
      "Drag EnviousWispr to your Applications folder in Finder. EnviousWispr keeps working in the meantime."
    )
    let overrides: [RelocationFailure: (String, String)] = [
      .diskFull: (
        "Not enough space to move EnviousWispr.",
        "Nothing was changed. Free up some space, then reopen EnviousWispr to try again."
      ),
      .destinationRunning: (
        "Another copy of EnviousWispr is already open.",
        "Nothing was changed. Quit the other copy, then reopen EnviousWispr to finish moving it."
      ),
      .destinationConflict: (
        "A different app is already in that Applications spot.",
        "Nothing was changed. EnviousWispr is still working. You can move it yourself in Finder anytime."
      ),
    ]
    let destination = URL(fileURLWithPath: "/Applications/EnviousWispr.app")
    for failure in RelocationFailure.allCases {
      let expected = overrides[failure] ?? generic
      let a = CenteredRelocationPresenter.failureCopy(.nothingMoved(failure))
      #expect(a.0 == expected.0 && a.1 == expected.1, "\(failure)")
      let b = CenteredRelocationPresenter.failureCopy(
        .installedNotConfirmed(failure, destination: destination))
      #expect(b.0 == "EnviousWispr is now in your Applications folder.", "\(failure)")
      #expect(b.1 == "You can quit this copy and use the one in Applications.", "\(failure)")
    }
  }

  // MARK: reportLaunchState (#3252, plan 3.6 / T8)

  @Test("T8: a decline, then a healthy launch clears it, then a blocked launch offers again")
  func declineHealthyThenBlockedOffersAgain() {
    let suppression = FakeSuppression()
    suppression.stored = (Date(timeIntervalSince1970: 1_000_000 - 60), "2.3.0")
    // Blocked inside the cooldown: proceeds and keeps the record.
    let blocked = Self.makeHarness(bundleURL: Self.translocatedURL, suppression: suppression)
    blocked.coordinator.reportLaunchState()
    #expect(suppression.clearCount == 0)
    #expect(suppression.stored != nil)
    #expect(blocked.coordinator.launchDecision() == .proceed)
    // A healthy launch clears it.
    let healthy = Self.makeHarness(bundleURL: Self.healthyURL, suppression: suppression)
    healthy.coordinator.reportLaunchState()
    #expect(suppression.clearCount == 1)
    #expect(suppression.stored == nil)
    // Blocked again: the offer is due.
    let again = Self.makeHarness(bundleURL: Self.translocatedURL, suppression: suppression)
    #expect(again.coordinator.launchDecision() == .offerFirst(state: .translocated))
  }

  @Test("T8: reporting launch state never shows an offer, schedules work or touches the mover")
  func reportLaunchStateNeverOffers() {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.coordinator.reportLaunchState()
    #expect(h.telemetry.offeredEvents.isEmpty)
    #expect(h.mover.calls == 0)
    #expect(h.coordinator.preflightWorker == nil && h.coordinator.preflightAuthority == nil)
    #expect(h.terminate.count == 0)
  }

  @Test("T8: a healthy relaunched child acknowledges, reports completed and does not quit")
  func healthyChildAcknowledgesThroughReportLaunchState() {
    let path = Self.healthyURL.standardizedFileURL.path
    let h = Self.makeHarness(
      bundleURL: Self.healthyURL, relaunchAttemptID: "attempt-7", relaunchReason: "translocated",
      relaunchDestinationScope: "system_applications", relaunchExpectedPath: path,
      relaunchExpectedVersion: "2.3.0")
    h.coordinator.reportLaunchState()
    #expect(h.handshake.writes.count == 1)
    #expect(h.handshake.writes.first?.attemptID == "attempt-7")
    #expect(h.handshake.writes.first?.healthy == true)
    #expect(h.handshake.writes.first?.path == path)
    #expect(h.telemetry.completedEvents.count == 1)
    #expect(h.telemetry.completedEvents.first?.source == "child_health")
    #expect(h.terminate.count == 0)
  }

  @Test("T8: an unhealthy relaunched child acknowledges unhealthy, reports no completed, and quits")
  func unhealthyChildQuitsThroughReportLaunchState() {
    let h = Self.makeHarness(
      bundleURL: Self.translocatedURL, relaunchAttemptID: "attempt-8",
      relaunchReason: "translocated", relaunchDestinationScope: "system_applications",
      relaunchExpectedPath: Self.translocatedURL.standardizedFileURL.path,
      relaunchExpectedVersion: "2.3.0")
    h.coordinator.reportLaunchState()
    #expect(h.handshake.writes.count == 1)
    #expect(h.handshake.writes.first?.healthy == false)
    #expect(h.handshake.writes.first?.stateLabel == "translocated")
    #expect(h.telemetry.completedEvents.isEmpty)
    #expect(h.terminate.count == 1)
  }

  @Test("skipped or cancelled prompt records neither decline cooldown nor declined telemetry")
  func cancelledPromptDoesNotRecordDecline() async {
    let h = Self.makeHarness(bundleURL: Self.translocatedURL)
    h.presenter.choice = nil
    let outcome = await h.coordinator.runPreflight(state: .translocated)
    #expect(outcome == .continueNormally(failure: nil))
    #expect(h.suppression.lastDecline() == nil)
    #expect(h.telemetry.declinedEvents.isEmpty)
  }
}
