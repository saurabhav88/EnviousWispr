import AppKit
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #5503: an automatic Accessibility repair restart that AppKit commits is not a Setup abandonment.
///
/// **Observability Contract.** When this fails, the founder's Setup exit count includes the app's
/// own repair restarts (people who come straight back), or drops a real close or quit.
@MainActor
@Suite(.tags(.observabilityContract), .serialized)
struct SetupRestartAbandonTests {
  init() { _ = NSApplication.shared }

  /// Fires once; `wait()` returns false if it never fires within the deadline.
  @MainActor
  final class Signal {
    private var fired = false
    private var waiter: CheckedContinuation<Bool, Never>?

    func fire() {
      guard !fired else { return }
      fired = true
      waiter?.resume(returning: true)
      waiter = nil
    }

    func wait(deadline: Duration = .seconds(5)) async -> Bool {
      if fired { return true }
      let timer = Task { @MainActor in
        try? await Task.sleep(for: deadline)  // deadline-fallback: fail fast if the signal never arrives
        self.waiter?.resume(returning: false)
        self.waiter = nil
      }
      let result = await withCheckedContinuation { self.waiter = $0 }
      timer.cancel()
      return result
    }
  }

  /// One Setup visit in flight with a committed language choice, and its abandonment rows.
  @MainActor
  final class Visit {
    let progress = OnboardingProgress()
    let recorder = OnboardingTelemetryObserverTests.Recorder()
    let world = OnboardingCoordinatorTests.World()
    var abandoned: [String] = []
    var session: SetupSession!

    init(permissions: PermissionsService? = nil) {
      progress.onAbandonEmit = { [unowned self] reason, _, _ in abandoned.append(reason) }
      session = SetupSession(progress: progress, permissions: permissions) {
        [progress, recorder, world] sessionRef in
        let coordinator = world.coordinator()
        var observerInputs = recorder.observerInputs()
        observerInputs.visitStart = { progress.isInFlight ? progress.sessionStart : nil }
        observerInputs.visitOwned = { [weak sessionRef] in sessionRef?.ownsVisit ?? false }
        let telemetry = OnboardingTelemetryObserver(inputs: observerInputs)
        var runtimeInputs = OnboardingRuntime.Inputs(
          readObservedFacts: { AnyHashable(0) }, downloadSnapshot: { nil },
          downloadsFinished: { false }, sampleAppleIntelligence: { .available },
          recheckAppleIntelligence: {}, now: { .now },
          // settle: keeps the runtime's poll asleep for the whole test; never asserted on
          sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
          pollInterval: .seconds(3600))
        runtimeInputs.observeTelemetry = telemetry.attach(to: coordinator)
        let runtime = OnboardingRuntime(
          coordinator: coordinator, facts: OnboardingLiveFacts(), inputs: runtimeInputs)
        return .init(coordinator: coordinator, runtime: runtime, telemetry: telemetry)
      }
      _ = session.begin()
      session.present()
      session.components?.coordinator.send(.next)
      session.components?.coordinator.send(.chooseLanguage(.locked("de")))
    }

    var choseGerman: Bool {
      recorder.choices.contains { $0.0.kind == .language && $0.0.value == "de" }
    }
  }

  /// The repair request the app installs, with the real final decision (`AppRelauncher.decide`)
  /// and fake OS effects: the helper always starts; a committing terminate runs AppKit's
  /// termination callback in the app's order (the restart commit first, then the Setup stop).
  func request(
    for visit: Visit, quits: Bool, permissionCommits: @escaping @MainActor () -> Void,
    relaunched: Signal
  ) {
    let effects = AppRelauncher.Effects(
      startHelper: { {} },
      terminate: {
        guard quits else { return }
        AppRelauncher.runTerminationCommit()
        visit.session.stop(reason: "app_quit")
      })
    let request = WisprBootstrapper.makeRepairRelaunchRequest(
      isBusy: { _, _ in false },
      noteRestartCommitted: { [weak session = visit.session] in
        session?.noteRepairRestartCommitted()
      },
      seams: .init(
        sharedBusy: { false },
        relaunch: { stillBusy, commit, _ in
          _ = AppRelauncher.decide(stillBusy: stillBusy, commit: commit, effects: effects)
          relaunched.fire()
        }))
    request(.limited, permissionCommits, { _ in }, { true })
  }

  @Test("A committed repair restart ends the visit with its choices and no abandonment row")
  func committedRestartSendsNoAbandonment() async {
    let visit = Visit()
    #expect(visit.progress.isInFlight)
    var commits = 0
    let relaunched = Signal()
    request(for: visit, quits: true, permissionCommits: { commits += 1 }, relaunched: relaunched)
    #expect(await relaunched.wait())
    #expect(commits == 1)  // the permission owner's own commit still runs
    #expect(visit.abandoned.isEmpty)
    #expect(!visit.progress.isInFlight)  // consumed: no second terminal
    #expect(visit.choseGerman)
    AppRelauncher.runTerminationCommit()  // nothing left armed
    #expect(commits == 1)

    // The next launch is a new process: an ordinary quit there is counted.
    let nextLaunch = Visit()
    AppRelauncher.runTerminationCommit()
    nextLaunch.session.stop(reason: "app_quit")
    #expect(nextLaunch.abandoned == ["app_quit"])
  }

  @Test("A refused repair restart leaves a later quit counted")
  func refusedRestartThenQuitIsCounted() async {
    let visit = Visit()
    var commits = 0
    let relaunched = Signal()
    request(for: visit, quits: false, permissionCommits: { commits += 1 }, relaunched: relaunched)
    #expect(await relaunched.wait())
    #expect(visit.abandoned.isEmpty && visit.progress.isInFlight)
    // The person quits later, in AppKit's order.
    AppRelauncher.runTerminationCommit()
    visit.session.stop(reason: "app_quit")
    #expect(commits == 0)
    #expect(visit.abandoned == ["app_quit"])
  }

  @Test("A close still waiting for its Accessibility read is sent when a repair restart commits")
  func pendingCloseSurvivesCommittedRestart() async {
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { gate.signal() } }
    let permissions = PermissionsService(
      accessibilityReader: {
        // deadline-fallback: the reader blocks until the test releases it, at most 5 s
        _ = gate.wait(timeout: .now() + .seconds(5))
        return true
      },
      microphoneReader: { .authorized },
      initialSnapshot: PermissionsService.Snapshot(
        microphoneStatus: .authorized, accessibilityGranted: false))
    let visit = Visit(permissions: permissions)
    visit.session.stop(reason: "window_closed")  // waits for a live Accessibility read
    #expect(visit.abandoned.isEmpty)
    let relaunched = Signal()
    request(for: visit, quits: true, permissionCommits: {}, relaunched: relaunched)
    #expect(await relaunched.wait())
    #expect(visit.abandoned == ["window_closed"])
    gate.signal()
    await visit.session.settleAbandonTelemetry()
    #expect(visit.abandoned == ["window_closed"])
  }

  @Test("The test signal gives up when nothing fires")
  func signalDeadlineGivesUp() async {
    #expect(await Signal().wait(deadline: .milliseconds(50)) == false)
  }
}
