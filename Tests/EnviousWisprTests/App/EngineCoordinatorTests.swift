import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprModelDelivery

/// #1171 — deterministic coverage for every race the duct-tape design lost six
/// review rounds to, expressed against the injectable `EngineCoordinator` (fake
/// want / active / busy / recovering / installed / readiness). The coordinator is
/// the single switcher, so each race is a tight unit test with no drivers booting.
///
/// `.serialized` — the telemetry tests install the process-wide
/// `TelemetryService.shared.testEventHook`; serial execution prevents one test
/// clearing the hook while another awaits (mirrors the prior #1171 suite).
@MainActor
@Suite("EngineCoordinator (#1171)", .serialized, .tags(.localParallel))
struct EngineCoordinatorTests {

  @Test("a late install read cannot confirm a stopped selection that was replaced")
  func retryNoticeRequiresCurrentInstalledSelection() async {
    let fake = FakeEngineDeps(
      selected: .parakeet, active: .parakeet, parakeetReadiness: .notReady)
    fake.unknownInstall = [.parakeet]
    var stopPoint: UInt64 = 1
    var dependencies = fake.makeDependencies()
    dependencies.automaticLoadStopPoint = { $0 == .parakeet ? stopPoint : nil }
    dependencies.awaitInstallation = { backend in
      fake.unknownInstall.remove(backend)
      stopPoint = 2
    }
    let coordinator = EngineCoordinator(dependencies: dependencies)

    #expect(coordinator.selectedEngineRequiresRetry(.parakeet) == false)
    #expect(await coordinator.confirmSelectedEngineRequiresRetry(.parakeet) == false)
    #expect(coordinator.selectedEngineRequiresRetry(.parakeet))

    fake.selected = .whisper
    #expect(coordinator.selectedEngineRequiresRetry(.parakeet) == false)
  }

  // MARK: - Latest-wins / single-flight

  @Test("idle switch applies and warms the now-active engine")
  func idleSwitchAppliesAndWarms() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let converged = await enginePoll { fake.active == .whisper }
    #expect(converged, "idle switch must apply")
    #expect(fake.switchCount == 1)
    let warmed = await enginePoll { fake.whisperReadiness == .ready }
    #expect(warmed, "the now-active engine must be warmed")

    // #2028 — wait for the SNAPSHOT, not for the fake.
    //
    // `c.status` is republished by the coordinator (`EngineCoordinator.swift`
    // `selectedReadiness: deps.readiness(sel)`); it is not a live read of the
    // fake. Polling `fake.whisperReadiness` above converges the moment the
    // FAKE flips, which is strictly before the coordinator has republished — so
    // asserting `c.status` on the next line raced, passed on a fast local
    // machine, and failed on a loaded hosted runner. It failed `build-debug`,
    // which feeds the required `build-check`, on PRs whose diff contained no
    // Swift at all.
    //
    // This is the less obvious form of the wait-for-a-signal rule: the test DID
    // wait for a signal rather than sleeping, but it waited for a DIFFERENT
    // signal than the one it asserts. Both published fields are polled, because
    // both were asserted straight off a fake-field poll and the issue named only
    // one of them.
    let publishedActive = await enginePoll { c.status.active == .whisper }
    #expect(publishedActive, "the coordinator must publish the now-active engine")
    let publishedReadiness = await enginePoll { c.status.selectedReadiness == .ready }
    #expect(publishedReadiness, "the coordinator must publish the warmed readiness")
  }

  @Test("rapid toggles converge to the latest selection, never the intermediate")
  func latestWins() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    // P -> W -> P -> W back-to-back (synchronous): the mailbox coalesces to the
    // latest (whisper), so the coordinator switches straight to it and never
    // to the intermediate parakeet.
    fake.selected = .whisper
    c.poke(.settingsChanged)
    fake.selected = .parakeet
    c.poke(.settingsChanged)
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let settled = await enginePoll { fake.active == .whisper && !c.isSwitching }
    #expect(settled, "the latest selection (whisper) must win")
    #expect(
      fake.switchHistory.allSatisfy { $0 == .whisper },
      "must only ever switch toward the latest, never the coalesced intermediate: \(fake.switchHistory)"
    )
  }

  @Test("a rapid A->B->A flurry that nets to the active engine is a no-op (no switch)")
  func coalescedNoOpFlurry() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    fake.selected = .parakeet
    c.poke(.settingsChanged)
    let settled = await enginePoll { fake.active == .parakeet && !c.isSwitching }
    #expect(settled, "stays converged on the active engine")
    #expect(fake.switchCount == 0, "a net no-op flurry must not switch the engine at all")
  }

  @Test("a switch superseded mid-flight converges to the latest and reports churn")
  func supersededMidSwitch() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let latch = AsyncLatch()
    // While switching to Whisper, the user flips back to Parakeet.
    fake.onSwitchAwait = { [weak fake] in
      fake?.selected = .parakeet
      await latch.wait()
    }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let switching = await enginePoll { c.isSwitching }
    #expect(switching)
    latch.release()
    // The first switch lands on Whisper but is detected superseded; the loop
    // then switches back to the latest (Parakeet).
    let settled = await enginePoll { fake.active == .parakeet && !c.isSwitching }
    #expect(settled, "must converge to the latest selection after supersession")
  }

  // MARK: - Deferral gates

  @Test("switch deferred while a pipeline is active, applies on the terminal poke")
  func deferredWhileRecording() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.parakeetActive = true  // recording in flight
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    // No swap while recording.
    let stayed = await enginePoll(.milliseconds(150)) { fake.active == .whisper }
    #expect(stayed == false, "must not swap mid-recording")
    #expect(c.status.blockedReason == .pipelineActive)
    // Recording ends → driver-state poke applies the deferred switch.
    fake.parakeetActive = false
    c.poke(.driverStateChanged)
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the deferred switch must apply once recording ends")
  }

  @Test("switch deferred while recovering, applies on recovery-complete poke")
  func deferredWhileRecovering() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.recovering = true
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let stayed = await enginePoll(.milliseconds(150)) { fake.active == .whisper }
    #expect(stayed == false, "must not swap during recovery")
    #expect(c.status.blockedReason == .recovery)
    fake.recovering = false
    c.poke(.recoveryComplete)
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the deferred switch must apply once recovery completes")
  }

  @Test(
    "a deferred switch applying on recovery-complete still wakes recovery (round-2 fix, PR #1732)"
  )
  func deferredSwitchAppliedOnRecoveryCompleteWakesRecovery() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.recovering = true
    let c = fake.makeStartedCoordinator()
    var wakeCount = 0
    c.onEngineStateChangedForRecovery = { wakeCount += 1 }
    fake.selected = .whisper
    c.poke(.settingsChanged)
    _ = await enginePoll(.milliseconds(150)) { fake.active == .whisper }
    fake.recovering = false
    c.poke(.recoveryComplete)
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the deferred switch must still apply once recovery completes")
    // >=1, not an exact count: the switch-completion path (pre-existing,
    // unconditional) AND the subsequent warm-completion path (pre-existing,
    // `.warmCompleted`-gated) both legitimately fire here — this test's point
    // is that the ROUND-2 gating change (only wake on a genuine
    // switching->idle transition) does not accidentally suppress the real
    // wake this scenario depends on, not to pin an incidental trigger count.
    #expect(wakeCount >= 1, "a genuine switching->idle transition must wake recovery")
  }

  @Test(
    "an already-converged recovery-complete poke never wakes recovery — GitHub cloud review round 1's fix, self-caught before shipping, was a closed loop for any RETAINED recovery outcome (PR #1732)"
  )
  func alreadyConvergedRecoveryCompletePokeNeverWakesRecovery() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    var wakeCount = 0
    c.onEngineStateChangedForRecovery = { wakeCount += 1 }
    // Mirrors `RecoveryCoordinator.onRecoveryComplete` firing after EVERY
    // replayed item, retained or not — repeated to prove this never becomes
    // a self-perpetuating loop when nothing was ever switching.
    for _ in 0..<5 {
      c.poke(.recoveryComplete)
      _ = await enginePoll(.milliseconds(50)) { false }  // let the mailbox drain
    }
    #expect(
      wakeCount == 0,
      "an ordinary already-converged poke must never wake recovery — no switch ever deferred")
  }

  /// #4578 (C2 r1 P1): when this fails, picking an engine in the first instants after launch
  /// (or during a delivery change) warms a Parakeet that is not on the Mac, which downloads it.
  @Test(
    "a selection whose installation fact is unknown neither switches nor warms until it settles")
  func unknownInstallationWaits() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.unknownInstall = [.whisper]
    let c = fake.makeStartedCoordinator()
    let warmsBefore = fake.warmCount
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let moved = await enginePoll(.milliseconds(150)) { fake.switchCount > 0 }
    #expect(moved == false, "no switch to an engine whose installation is unknown")
    #expect(fake.warmCount == warmsBefore, "and no warm")
    #expect(c.status.blockedReason == .loading)
    fake.unknownInstall = []
    c.poke(.setupStateChanged)
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the switch applies once the fact settles as installed")
  }

  /// #4578 (C2 r2 P1): production reads an unknown fact as "not installed" plus "not known".
  /// When this fails, a press (or Transcribe a File) in the first instants after launch is
  /// refused as "not downloaded" for an engine that is on the Mac.
  @Test("a press waits through an unknown installation fact instead of reporting it missing")
  func pressWaitsThroughUnknown() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .parakeet)
    fake.unknownInstall = [.whisper]
    fake.whisperInstalled = false  // what production reports while unknown
    let c = fake.makeStartedCoordinator()
    final class Done { var value = false }
    let done = Done()
    let press = Task { @MainActor in
      let readiness = await c.ensureSelectedReadyForPress()
      done.value = true
      return readiness
    }
    let answeredEarly = await enginePoll(.milliseconds(150)) { done.value }
    #expect(answeredEarly == false, "no answer while the fact is unknown")
    fake.unknownInstall = []
    fake.whisperInstalled = true
    c.poke(.setupStateChanged)
    #expect(await press.value != .notInstalled, "the settled fact, not the unknown one, decided")
  }

  @Test("not-installed selection never loads, applies once the model downloads")
  func notInstalledDefersUntilDownloaded() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.whisperInstalled = false
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let stayed = await enginePoll(.milliseconds(150)) { fake.switchCount > 0 }
    #expect(stayed == false, "must never attempt a switch to a missing model")
    #expect(c.status.blockedReason == .notInstalled)
    // Download completes (fires even though Fast is active — direct observation).
    fake.whisperInstalled = true
    c.poke(.setupStateChanged)
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the switch must apply once the model is installed")
  }

  @Test("switch deferred while the active engine is mid-load (gate 4b), re-armed when it settles")
  func deferredWhileActiveEngineWarming() async {
    let fake = FakeEngineDeps(
      selected: .parakeet, active: .parakeet,
      parakeetReadiness: .warming, whisperReadiness: .ready)
    // Hold the active engine's in-flight load open so the gate-4b defer is
    // observable; the coordinator joins this same (single-flight) warm.
    let latch = AsyncLatch()
    fake.onWarmAwait = { await latch.wait() }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let blocked = await enginePoll { c.status.blockedReason == .loading }
    #expect(blocked, "must defer with .loading while the active engine is mid-load")
    #expect(fake.switchCount == 0, "must not switch while the active engine is mid-load")
    // The in-flight load settles → the coordinator's join re-pokes → switch applies,
    // even though nothing external poked it (the gate-4b stranding Codex r1 flagged).
    latch.release()
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the switch must apply once the active engine's load settles")
  }

  @Test("a switch is deferred while a record-start is minting, applies when minting ends")
  func switchDeferredWhileMinting() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    // A record-start commits (state-gate held). The coordinator must NOT switch the
    // active engine out from under the starting recording — the SuperWhisper
    // "Cannot switch in <starting> state" gate.
    c.beginMinting()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let stayed = await enginePoll(.milliseconds(150)) { fake.switchCount > 0 }
    #expect(stayed == false, "must not switch the engine while a record-start is minting")
    #expect(c.status.blockedReason == .pipelineActive)
    // Minting ends → the deferred switch applies (endMinting re-pokes).
    c.endMinting()
    let applied = await enginePoll { fake.active == .whisper }
    #expect(applied, "the deferred switch applies once minting ends")
  }

  @Test(
    "isMintingAnySession tracks beginMinting/endMinting for BOTH backends (GitHub cloud review, PR #1732)"
  )
  func isMintingAnySessionTracksBothBackends() async {
    // `isMintingWhisperSession` is scoped to Whisper; `RecoveryCoordinator`'s
    // isDictationActive check needs a backend-agnostic signal so a record-press
    // still mid-start (beginMinting called, not yet an active kernel session)
    // is never mistaken for "engine free" regardless of which backend it targets.
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    #expect(!c.isMintingAnySession, "not minting before any press")
    c.beginMinting()
    #expect(c.isMintingAnySession, "true while a record-start is minting (Parakeet active)")
    c.endMinting()
    #expect(!c.isMintingAnySession, "false again once minting ends")
  }

  // MARK: - Failure model

  @Test("warm-after-switch failure honors the choice and never reverts")
  func warmAfterSwitchFails() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.warmOutcome[.whisper] = .failed(FakeWarmError.failed)
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let failed = await enginePoll {
      if case .failed = c.status.switchPhase { return true }
      return false
    }
    #expect(failed, "a failed warm must surface as switchPhase == .failed")
    #expect(
      fake.active == .whisper, "the choice is honored — active is the new engine, not reverted")
    #expect(c.status.selectedReadiness != .ready)
  }

  // MARK: - isSwitching gate

  // MARK: - #3849 Whisper release on switch

  typealias Gate = EngineCoordinatorUpgradeActivationTests.Gate

  @Test("a switch requested while the engine lease is held waits, and the release applies it")
  func heldLeaseDefersSwitchUntilRelease() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let lease = EngineLease()
    fake.engineHeld = { lease.isBusy }
    guard case .granted(let token) = lease.admit(.dictation) else {
      Issue.record("a fresh lease refused the first claim")
      return
    }
    let c = fake.makeStartedCoordinator()
    lease.onReleased = { c.poke(.parakeetUpgradeOwed) }
    fake.selected = .whisper
    c.poke(.settingsChanged)
    #expect(await enginePoll { c.status.blockedReason == .pipelineActive })
    #expect(fake.switchCount == 0, "no switch unloads the engine under the lease holder")
    #expect(fake.warmCount == 0)
    // No test-issued poke: the lease's own release must apply the pending choice.
    lease.release(token)
    #expect(await enginePoll { fake.active == .whisper })
    #expect(await enginePoll { fake.whisperReadiness == .ready })
    #expect(fake.switchCount == 1)
  }

  /// #4052: when this fails, switching dictation to Parakeet during a meeting transcript (made
  /// on the meeting's own Parakeet because dictation was on Whisper) loads a second copy.
  @Test(
    "a switch into Parakeet waits while the meeting's own Parakeet is loaded; the release applies it"
  )
  func meetingOwnParakeetDefersSwitchIntoParakeet() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .whisper)
    var resident = true
    fake.meetingOwnParakeetResident = { resident }
    let c = fake.makeStartedCoordinator()
    fake.selected = .parakeet
    c.poke(.settingsChanged)
    #expect(await enginePoll { c.status.blockedReason == .pipelineActive })
    #expect(fake.switchCount == 0, "no Parakeet loads beside the meeting's copy")
    // The meeting releases its copy and pokes, as its endModelUse does.
    resident = false
    c.poke(.parakeetUpgradeOwed)
    #expect(await enginePoll { fake.active == .parakeet })
    #expect(fake.switchCount == 1)
  }

  /// #5414: when this fails, the dictation shortcut waits for a whole meeting decode because the
  /// meeting runs the other Cohere size.
  @Test(
    "the meeting's own Cohere holds only a switch into the same size",
    arguments: [(SpeechModelID.cohereLarge, true), (.cohereSmall, false)])
  func meetingOwnCohereHoldsOnlyItsSize(meeting: SpeechModelID, held: Bool) async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.cohereInstalled = [.cohereLarge, .cohereSmall]
    fake.meetingOwnCohere = meeting
    let c = fake.makeStartedCoordinator()
    fake.selected = .cohereLarge
    c.poke(.settingsChanged)
    if held {
      #expect(await enginePoll { c.status.blockedReason == .pipelineActive })
      #expect(fake.switchCount == 0)
    } else {
      #expect(await enginePoll { fake.active == .cohereLarge })
    }
  }

  @Test("a switch into Whisper is not held by the meeting's own Parakeet")
  func meetingOwnParakeetDoesNotHoldSwitchIntoWhisper() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.meetingOwnParakeetResident = { true }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    #expect(await enginePoll { fake.active == .whisper })
    #expect(fake.switchCount == 1)
  }

  @Test("switching away from Whisper frees its model and logs the receipt before Parakeet warms")
  func switchAwayParksBeforeReplacementWarm() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .whisper)
    let probe = WhisperSwitchProbe()
    fake.whisperSwitch = probe
    let park = Gate()
    probe.onPark = { await park.wait() }
    let c = fake.makeStartedCoordinator()
    fake.selected = .parakeet
    c.poke(.settingsChanged)
    #expect(await enginePoll { probe.events.contains("park") })
    #expect(!probe.events.contains("switch parakeet"), "the manager waits for the park")
    #expect(!probe.events.contains("warm parakeet"))
    park.open()
    #expect(await enginePoll { probe.events.contains("warm parakeet") })
    #expect(
      probe.events == [
        "park", "parked", "Whisper model released for engine switch freed=1 remaining=0",
        "switch parakeet", "warm parakeet",
      ])
    #expect(await probe.backend.parkCount == 1)
  }

  @Test("switching to Whisper keeps it parked through the outgoing unload, then it warms")
  func switchTowardWhisperUnparksAfterOutgoingUnload() async throws {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let probe = WhisperSwitchProbe()
    fake.whisperSwitch = probe
    _ = await probe.backend.park()  // parked at launch: Parakeet was selected
    let outgoing = Gate()
    probe.onManagerSwitch = { await outgoing.wait() }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    #expect(await enginePoll { probe.events.contains("switch whisper") })
    // A delayed Whisper warm during Parakeet's unload is refused.
    await #expect(throws: (any Error).self) { try await probe.backend.prepare() }
    #expect(!probe.events.contains("unpark"))
    outgoing.open()
    // The fake starts both engines ready, so wait for the warm itself, then its result.
    #expect(await enginePoll { probe.events.contains("warm whisper") })
    #expect(await enginePoll { c.status.selectedReadiness == .ready })
    #expect(probe.events == ["switch whisper", "unpark", "warm whisper"])
    #expect(await probe.backend.parkCount == 1, "toward Whisper never parks it again")
  }

  @Test(
    "the stored selection decides at construction whether Whisper may load",
    arguments: [ASRBackendType.parakeet, .whisper])
  func initialSelectionControlsWhisperAdmission(selected: ASRBackendType) async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-3849-wiring-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = ModelDeliveryHome(
      engineMutationScope: .alwaysAllowedForTesting,
      manifestBundle: try #require(
        Bundle(url: RepoRoot.url.appendingPathComponent("Sources/EnviousWispr/Resources"))),
      appSupportOverride: root,
      deliveryFlagDefaults: try #require(TestDefaults.suite("ew-3849-flags-\(UUID().uuidString)")))
    let settings = SettingsManager(
      defaults: try #require(TestDefaults.suite("ew-3849-settings-\(UUID().uuidString)")))
    settings.selectedBackend = selected
    let wired = WhisperDeliveryWiring.make(
      modelDelivery: home, settings: settings, engineMutationScope: .alwaysAllowedForTesting,
      removeModel: { .failed })
    #expect(await wired.backend.isParkedForTesting == (selected != .whisper))
  }

  @Test("isSwitching is held across the whole switch await")
  func isSwitchingHeldAcrossAwait() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let latch = AsyncLatch()
    fake.onSwitchAwait = { await latch.wait() }
    let c = fake.makeStartedCoordinator()
    #expect(c.isSwitching == false)
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let entered = await enginePoll { c.isSwitching }
    #expect(entered, "isSwitching must be true while the switch await is suspended")
    latch.release()
    let cleared = await enginePoll { c.isSwitching == false }
    #expect(cleared, "isSwitching must clear after the switch lands")
  }

  // MARK: - Record-start convergence

  @Test("ensureSelectedReadyForPress awaits the switch+warm, then returns .ready")
  func ensureSelectedReadyForPressAwaitsConvergence() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    let outcome = await c.ensureSelectedReadyForPress()
    #expect(outcome == .ready)
    #expect(fake.active == .whisper, "the selected engine must be active on return")
    #expect(c.status.selectedReadiness == .ready, "and ready")
  }

  @Test("ensureSelectedReadyForPress returns .notInstalled (no hang) when the model is absent")
  func ensureSelectedReadyForPressReturnsOnNotInstalled() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .parakeet)
    fake.whisperInstalled = false
    let c = fake.makeStartedCoordinator()
    let outcome = await c.ensureSelectedReadyForPress()  // must not deadlock
    // The contract is the OUTCOME (read from live install state); a press on a
    // not-installed engine never attempts a switch. (The cached `blockedReason` is
    // set when the user SELECTS the engine, not on this press's fast-path return.)
    #expect(outcome == .notInstalled)
    #expect(fake.switchCount == 0)
  }

  /// #3546 Chunk 12 whole-PR review r6: a file import waits for readiness under its own claim.
  /// When this fails, a selection changed during that wait leaves the import (and the held
  /// engine) waiting forever for a switch the import itself blocks.
  @Test(
    "a switch blocked by a running file import ends the wait instead of hanging",
    .timeLimit(.minutes(1)))
  func pressWaitEndsWhenAnImportBlocksTheSwitch() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .parakeet)
    fake.fileImportRunning = true
    let c = fake.makeStartedCoordinator()
    let outcome = await c.ensureSelectedReadyForPress()  // must not deadlock
    #expect(outcome == .notReady)
    #expect(fake.switchCount == 0, "the import's engine is not switched underneath it")
    // The control: with the import gone, the same divergence converges.
    fake.fileImportRunning = false
    #expect(await c.ensureSelectedReadyForPress() == .ready)
    #expect(fake.active == .whisper)
  }

  @Test("ensureSelectedReadyForPress returns .notReady when the selected engine's warm fails")
  func ensureSelectedReadyForPressReturnsNotReadyOnWarmFail() async {
    let fake = FakeEngineDeps(selected: .whisper, active: .parakeet)
    fake.warmOutcome[.whisper] = .failed(FakeWarmError.failed)
    let c = fake.makeStartedCoordinator()
    let outcome = await c.ensureSelectedReadyForPress()
    #expect(outcome == .notReady, "a failed warm of the selected engine yields .notReady")
    #expect(fake.active == .whisper, "the switch still applied (choice honored)")
  }

  @Test(
    "ensureSelectedReadyForPress waits through a transient .loading defer (does not exit early)")
  func ensureSelectedReadyForPressWaitsThroughLoading() async {
    let fake = FakeEngineDeps(
      selected: .whisper, active: .parakeet,
      parakeetReadiness: .warming, whisperReadiness: .ready)
    let latch = AsyncLatch()
    fake.onWarmAwait = { await latch.wait() }
    let c = fake.makeStartedCoordinator()
    let done = MutableBox(false)
    let pressTask = Task { @MainActor in
      await c.ensureSelectedReadyForPress()
      done.value = true
    }
    // The active engine is mid-load → reconcile defers .loading + joins; the press
    // must NOT exit while .loading is transient (Codex r2 #2).
    let blocked = await enginePoll { c.status.blockedReason == .loading }
    #expect(blocked)
    #expect(done.value == false, "press wait must not exit during a transient .loading defer")
    // The load settles → join re-pokes → switch + warm the selected engine → return.
    latch.release()
    _ = await pressTask.value
    #expect(fake.active == .whisper, "the selected engine must be active on return")
    #expect(c.status.selectedReadiness == .ready, "and ready")
  }

  @Test("ensureSelectedReadyForPress refreshes live deps (no stale-status short-circuit)")
  func ensureSelectedReadyForPressRefreshesStaleStatus() async {
    // Start converged on parakeet; `status` seeds + reconciles to parakeet/ready.
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.selected == .parakeet && c.status.active == .parakeet }
    // The user changes the engine but the worker hasn't reconciled the poke yet
    // (simulated by mutating the fake WITHOUT poking). An immediate press must NOT
    // short-circuit on the stale converged snapshot — it must drive the live
    // selection to ready (Codex r3).
    fake.selected = .whisper
    await c.ensureSelectedReadyForPress()
    #expect(
      fake.active == .whisper, "press must honor the live selection, not the stale snapshot")
    #expect(c.status.selectedReadiness == .ready)
  }

  @Test("ensureSelectedReadyForPress does not report ready while a superseded switch is in flight")
  func ensureSelectedReadyForPressWaitsOutSupersededSwitch() async {
    // Converged + ready on parakeet.
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let latch = AsyncLatch()
    fake.onSwitchAwait = { await latch.wait() }
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    // Start a switch to Whisper (held mid-flight)...
    fake.selected = .whisper
    c.poke(.settingsChanged)
    let switching = await enginePoll { c.isSwitching }
    #expect(switching)
    // ...then flip back to the still-active+ready parakeet. A press must NOT report
    // .ready while the (now superseded) switch is still in flight (Codex r5).
    fake.selected = .parakeet
    let result = MutableBox<EngineCoordinator.PressReadiness?>(nil)
    let pressTask = Task { @MainActor in result.value = await c.ensureSelectedReadyForPress() }
    _ = await enginePoll(.milliseconds(80)) { false }
    #expect(result.value == nil, "press must keep waiting while a switch is in flight")
    // The switch settles → superseded → re-converge to parakeet → ready.
    latch.release()
    _ = await pressTask.value
    #expect(result.value == .ready)
    #expect(fake.active == .parakeet)
  }

  // MARK: - Trigger completeness (council #4)

  @Test(
    "every poke reason drives a safe divergence to convergence",
    arguments: [
      EngineCoordinator.PokeReason.settingsChanged,
      .driverStateChanged,
      .recoveryComplete,
      .warmCompleted,
      .setupStateChanged,
      .launch,
    ])
  func everyPokeReasonConverges(_ reason: EngineCoordinator.PokeReason) async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(reason)
    let converged = await enginePoll { fake.active == .whisper }
    #expect(converged, "poke(\(reason)) must drive a safe divergence to convergence")
  }

  // MARK: - Telemetry

  #if DEBUG
    @Test("idle apply emits change_applied with from/to + defer_ms/switch_ms")
    func telemetryChangeApplied() async throws {
      let waiter = TelemetryEventWaiter()
      TelemetryService.shared.testEventHook = { @Sendable e in
        MainActor.assumeIsolated { waiter.record(e) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
      let c = fake.makeStartedCoordinator()
      fake.selected = .whisper
      c.poke(.settingsChanged)

      // Wait on the telemetry EVENT, not the engine STATE: `fake.active` is set
      // inside the fake switch, but `settings.change_applied` is emitted only
      // after `performSwitch` returns — polling state then reading the box was
      // the signal mismatch (#1283).
      let applied = try await waiter.waitForEvent(named: "settings.change_applied")
      #expect(applied.stringProps["to"] == "whisper")
      #expect(applied.stringProps["from"] == "parakeet")
      #expect(applied.boolProps["deferred"] == false)
      #expect(applied.intProps["switch_ms"] != nil)
      #expect(applied.intProps["defer_ms"] != nil)
    }

    @Test("deferred apply emits change_blocked(pipeline_active) then change_applied(deferred)")
    func telemetryBlockedThenDeferredApplied() async throws {
      let waiter = TelemetryEventWaiter()
      TelemetryService.shared.testEventHook = { @Sendable e in
        MainActor.assumeIsolated { waiter.record(e) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
      fake.parakeetActive = true
      let c = fake.makeStartedCoordinator()
      fake.selected = .whisper
      c.poke(.settingsChanged)
      _ = await enginePoll { c.status.blockedReason == .pipelineActive }

      // `settings.change_blocked` is emitted synchronously with the blocked
      // state (Codex-confirmed not a mismatch), so the state poll is a valid
      // proxy; read it from the recorded history.
      let blocked = waiter.events.first { $0.name == "settings.change_blocked" }
      #expect(blocked?.stringProps["reason"] == "pipeline_active")
      #expect(blocked?.stringProps["requested"] == "whisper")

      fake.parakeetActive = false
      c.poke(.driverStateChanged)
      // Deferred apply: wait on the EVENT, not `fake.active` — the deferred
      // `settings.change_applied` is emitted after performSwitch returns (#1283).
      let applied = try await waiter.waitForEvent(
        matching: {
          $0.name == "settings.change_applied" && $0.stringProps["to"] == "whisper"
        }, describedAs: "settings.change_applied(to: whisper)")
      #expect(applied.boolProps["deferred"] == true)
    }

    @Test("change_blocked is emitted once per epoch per reason")
    func telemetryBlockedOncePerEpoch() async {
      let waiter = TelemetryEventWaiter()
      TelemetryService.shared.testEventHook = { @Sendable e in
        MainActor.assumeIsolated { waiter.record(e) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
      fake.parakeetActive = true
      let c = fake.makeStartedCoordinator()
      fake.selected = .whisper
      c.poke(.settingsChanged)
      _ = await enginePoll { c.status.blockedReason == .pipelineActive }
      // Repeated pokes while still blocked must NOT re-emit.
      c.poke(.driverStateChanged)
      c.poke(.driverStateChanged)
      _ = await enginePoll(.milliseconds(120)) { false }
      // Negative window: the first blocked event landed synchronously with the
      // blocked state above; the 120ms drain proves no SECOND emit. Count from
      // the recorded history.
      let blockedCount = waiter.events.filter {
        $0.name == "settings.change_blocked" && $0.stringProps["reason"] == "pipeline_active"
      }.count
      #expect(blockedCount == 1, "blocked telemetry must fire once per epoch, got \(blockedCount)")
    }

    @Test("a superseded switch emits engine.switch_superseded")
    func telemetrySuperseded() async throws {
      let waiter = TelemetryEventWaiter()
      TelemetryService.shared.testEventHook = { @Sendable e in
        MainActor.assumeIsolated { waiter.record(e) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
      let latch = AsyncLatch()
      fake.onSwitchAwait = { [weak fake] in
        fake?.selected = .parakeet
        await latch.wait()
      }
      let c = fake.makeStartedCoordinator()
      fake.selected = .whisper
      c.poke(.settingsChanged)
      _ = await enginePoll { c.isSwitching }
      latch.release()
      _ = await enginePoll { fake.active == .parakeet && !c.isSwitching }
      // #1599: the prior assertion only checked the event NAME occurred, so a
      // reversed or missing from/to payload would still pass. `want` was
      // whisper when the switch was superseded back to parakeet mid-await.
      let event = try #require(waiter.events.first { $0.name == "engine.switch_superseded" })
      #expect(event.stringProps["from"] == "whisper")
      #expect(event.stringProps["to"] == "parakeet")
    }

    @Test("a failed warm emits engine.warm(failed) + engine.switch_failed")
    func telemetryWarmFailed() async throws {
      let waiter = TelemetryEventWaiter()
      TelemetryService.shared.testEventHook = { @Sendable e in
        MainActor.assumeIsolated { waiter.record(e) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
      fake.warmOutcome[.whisper] = .failed(FakeWarmError.failed)
      let c = fake.makeStartedCoordinator()
      fake.selected = .whisper
      c.poke(.settingsChanged)
      // Wait on the EVENTS, not `switchPhase` state: `engine.warm(failed)` and
      // `engine.switch_failed` are emitted after the warm attempt returns, while
      // switchPhase flips inside it — the signal mismatch (#1283). History makes
      // the two waits order-independent.
      let failed = try await waiter.waitForEvent(named: "engine.switch_failed")
      #expect(
        failed.stringProps == [
          "engine": "whisper",
          "reason": "warm_failed",
        ])

      let warm = try await waiter.waitForEvent(
        matching: { $0.name == "engine.warm" && $0.stringProps["outcome"] == "failed" },
        describedAs: "engine.warm(outcome: failed)")
      #expect(
        warm.stringProps == [
          "engine": "whisper",
          "outcome": "failed",
        ])
      #expect(warm.intProps["duration_ms"] != nil)
    }
  #endif

  // MARK: - #1635 published warm-in-flight

  /// THE test the parked attempt lacked. It must fail if `startWarm` stops publishing.
  ///
  /// Every assertion reads `c.status`, the PUBLISHED snapshot, never a hand-built
  /// `EngineStatus` — four green copy-mapping tests over hand-supplied values are exactly
  /// how #1635 previously shipped a label that could never appear.
  ///
  /// Note what the fake does NOT do: `warm` leaves readiness at `.notReady` until the
  /// outcome resolves. So while the latch is held, adapter readiness is `.notReady`, and
  /// `warmInFlight == .whisper` can ONLY come from the coordinator's own field. That is
  /// the acceptance check "publication must work before adapter readiness becomes
  /// `.warming`", proved by construction rather than asserted.
  @Test("a coordinator-owned warm publishes warmInFlight while the load is still running")
  func warmInFlightIsPublishedDuringTheWarm() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let latch = AsyncLatch()
    fake.onWarmAwait = { await latch.wait() }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)

    // Signal, not a clock: resumes the instant the warm actually parks inside `deps.warm`.
    await latch.waitUntilWaiting()
    #expect(
      c.status.warmInFlight == .whisper,
      "the published snapshot must name the engine being warmed")
    #expect(
      c.status.activeReadiness != .warming,
      "published BEFORE readiness reports .warming — the race that killed the last attempt")

    // Completion signal from the SUBJECT, not from the stub: the coordinator fires this
    // after a warm settles and republishes.
    let warmCompleted = AsyncLatch()
    c.onEngineStateChangedForRecovery = { warmCompleted.release() }
    latch.release()
    await warmCompleted.wait()
    #expect(c.status.warmInFlight == nil, "a settled warm must clear the published field")
  }

  /// Two-way control: a healthy engine that never warms must never announce one.
  /// Without this, a field stuck at non-nil would pass the test above.
  @Test("a converged ready engine never publishes warmInFlight")
  func warmInFlightStaysNilWhenNothingWarms() async {
    let fake = FakeEngineDeps(
      selected: .whisper, active: .whisper, whisperReadiness: .ready)
    let c = fake.makeStartedCoordinator()
    // Signal, not a window: this returns once the coordinator has fully converged, which is
    // the exact point at which a spurious warm would already have announced itself.
    await c.ensureSelectedReadyForPress()
    #expect(c.status.warmInFlight == nil, "nothing is loading, so nothing may claim to be")
    #expect(fake.warmCount == 0, "and no warm was started at all")
  }

  /// A FAILED warm must not strand the field. Round 2 of the parked review killed a design
  /// that mapped every not-ready value to a progress label precisely because a failed warm
  /// settles into `.notReady` and then idles forever.
  @Test("a failed warm clears warmInFlight instead of stranding it")
  func warmInFlightClearsAfterAFailedWarm() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.warmOutcome[.whisper] = .failed(FakeWarmError.failed)
    let warm = AsyncLatch()
    let completed = AsyncLatch()
    fake.onWarmAwait = { await warm.wait() }
    let c = fake.makeStartedCoordinator()

    fake.selected = .whisper
    c.poke(.settingsChanged)
    await warm.waitUntilWaiting()
    // Arm the completion signal only NOW. The recovery hook also fires when the SWITCH
    // completes, which happens before the warm starts — arming earlier would resolve on
    // that first fire and assert while the warm is still running.
    c.onEngineStateChangedForRecovery = { completed.release() }
    #expect(c.status.warmInFlight == .whisper, "the failing warm announces itself first")
    warm.release()
    await completed.wait()
    #expect(fake.active == .whisper, "the user's choice is honored, not reverted")
    #expect(
      c.status.warmInFlight == nil,
      "a failed warm must not leave a progress label on screen forever")
  }

  /// Third of the four warm outcomes. `.cancelled` is a deliberate user choice (#1388's
  /// Cancel during an install), not a failure, and it must not strand the label either.
  @Test("a cancelled warm clears warmInFlight")
  func warmInFlightClearsAfterACancelledWarm() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.warmOutcome[.whisper] = .cancelled
    let warm = AsyncLatch()
    let completed = AsyncLatch()
    fake.onWarmAwait = { await warm.wait() }
    let c = fake.makeStartedCoordinator()

    fake.selected = .whisper
    c.poke(.settingsChanged)
    await warm.waitUntilWaiting()
    // Arm the completion signal only NOW. The recovery hook also fires when the SWITCH
    // completes, which happens before the warm starts — arming earlier would resolve on
    // that first fire and assert while the warm is still running.
    c.onEngineStateChangedForRecovery = { completed.release() }
    #expect(c.status.warmInFlight == .whisper, "the warm announces itself first")
    warm.release()
    await completed.wait()
    #expect(
      c.status.warmInFlight == nil,
      "a cancelled warm must not leave a progress label on screen forever")
  }

  /// Fourth outcome, and the one with no `.warmCompleted` poke behind it. A refused
  /// mutation claim (recovery holds the engine) returns without ever reaching the
  /// completion path, so this branch must publish its OWN clear — otherwise the row keeps
  /// showing "Getting the model ready" until some unrelated poke happens to republish.
  @Test("a refused warm claim clears and republishes warmInFlight")
  func warmInFlightClearsWhenTheClaimIsRefused() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.mutationScope = fake.makeRefusingScope()
    let refused = AsyncLatch()
    fake.onRefusedSignal = { refused.release() }
    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)

    // Signal from the subject's own refusal path, and the ORDERING IS SOUND rather than
    // lucky: `onRefused` runs inside `withClaim`, and the coordinator's clear-and-publish
    // runs immediately after `withClaim` returns, in the same MainActor turn. Resuming a
    // continuation SCHEDULES the waiter, it does not preempt the running turn, so this test
    // cannot resume until after the publish has landed.
    await refused.wait()
    #expect(fake.refusedSites == ["startWarm"], "the claim was actually refused")
    #expect(fake.warmCount == 0, "a refused claim never runs the warm itself")
    #expect(c.status.warmInFlight == nil, "the refusal branch must publish its own clear")
  }

  /// THE test the generation counter exists for. A superseded warm's cleanup must not clear
  /// the REPLACEMENT's marker, which would blank "Getting the model ready" mid-load.
  ///
  /// Reachable here because the fake leaves readiness at `.notReady` for the duration of a
  /// warm. In production, gate 4b (`readiness(actual) == .warming`) defers and JOINS
  /// instead, so the real window is only between the assignment and that readiness
  /// transition — narrow, but real.
  ///
  /// **ACCEPTED LIMIT, founder decision 2026-08-01 (#1635 chunk-1 review r2).** This test is
  /// SCHEDULING-DEPENDENT and is not a deterministic proof. `staleResumed` fires inside the
  /// fake's warm hook, one resumption before the coordinator's own generation check, so in
  /// principle the test can poke and inspect before the stale cleanup has executed. Making
  /// it deterministic would require a coordinator-owned signal fired after the generation
  /// check — production code existing solely to be observed by a test — and the founder
  /// declined that trade for a one-line guard against a narrow window.
  ///
  /// What it IS worth: run against the code with the generation check deleted, it fails
  /// (`Expectation failed: (clobbered → true) == false`); restored, it passes. So it does
  /// catch this defect, it simply cannot promise to catch it every time. Do not "fix" the
  /// flake by weakening the assertion; if it ever fails, the guard is genuinely gone.
  @Test("a superseded warm cannot clear the replacement warmInFlight")
  func supersededWarmCannotClearTheReplacementMarker() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let firstWarm = AsyncLatch()
    let secondWarm = AsyncLatch()
    // Signals the moment the STALE warm has resumed, so the test can force a publication
    // afterwards rather than guessing at a delay.
    let staleResumed = AsyncLatch()
    fake.onWarmAwait = {
      await firstWarm.wait()
      staleResumed.release()
    }

    let c = fake.makeStartedCoordinator()
    fake.selected = .whisper
    c.poke(.settingsChanged)
    await firstWarm.waitUntilWaiting()
    #expect(c.status.warmInFlight == .whisper, "generation 1 owns the marker")

    // Supersede it: swap the hook, then switch back. This reaches `startWarm` again,
    // bumping the generation and reassigning the marker while warm 1 is still parked.
    fake.onWarmAwait = { await secondWarm.wait() }
    fake.selected = .parakeet
    c.poke(.settingsChanged)
    await secondWarm.waitUntilWaiting()
    #expect(c.status.warmInFlight == .parakeet, "generation 2 now owns the marker")

    // Release the STALE warm. Its cleanup runs against a generation that has moved on.
    firstWarm.release()
    await staleResumed.wait()

    // THE PUBLICATION IS WHAT MAKES THE DEFECT VISIBLE, and omitting it is why the first
    // draft of this test passed with the guard REMOVED. A superseded task writes the
    // private field and then returns at the `Task.isCancelled` check without publishing,
    // so `status` still holds the pre-clobber value and asserting on it alone proves
    // nothing. An unrelated poke forces a republication, which is exactly how a real user
    // would see it: any settings or driver-state change during the warm re-reads the field
    // and would render "Model Ready" over a still-loading engine.
    c.poke(.driverStateChanged)
    let clobbered = await enginePoll(.milliseconds(250)) { c.status.warmInFlight == nil }
    #expect(
      clobbered == false,
      "the stale warm's cleanup must not clear generation 2's marker")

    let settled = AsyncLatch()
    c.onEngineStateChangedForRecovery = { settled.release() }
    secondWarm.release()
    await settled.wait()
    #expect(
      c.status.warmInFlight == nil,
      "and the current generation still clears normally afterwards")
  }
}

/// A one-shot MainActor latch so a test can hold a switch/warm `await` open and
/// assert mid-flight state, then release it.
@MainActor
final class AsyncLatch {
  private var cont: CheckedContinuation<Void, Never>?
  private var released = false
  /// #1635: fires the moment the subject actually PARKS on this latch, so a test can assert
  /// mid-flight state on a signal instead of polling a clock. Without it the key
  /// publication test would poll, which is the "wait for a signal, not a clock" violation
  /// the chunk-1 review flagged.
  private var arrival: CheckedContinuation<Void, Never>?
  private var hasArrived = false

  /// Await the subject reaching `wait()`. Returns immediately if it already has.
  func waitUntilWaiting() async {
    if hasArrived { return }
    await withCheckedContinuation { arrival = $0 }
  }

  func wait() async {
    hasArrived = true
    arrival?.resume()
    arrival = nil
    if released { return }
    await withCheckedContinuation { cont = $0 }
  }
  func release() {
    released = true
    cont?.resume()
    cont = nil
  }
}

/// MainActor-isolated mutable cell so a test can observe whether an awaited task
/// has completed without a data race.
@MainActor
final class MutableBox<T> {
  var value: T
  init(_ value: T) { self.value = value }
}

// MARK: - Cohere (#5414 §3.7)

extension EngineCoordinatorTests {
  /// A "Download & use" of `model` whose download succeeds at once.
  private func downloadAndUse(
    _ model: SpeechModelID, _ c: EngineCoordinator, _ fake: FakeEngineDeps
  ) async {
    await c.useAfterDownload(model) {
      fake.cohereInstalled.insert(model)
      return .ended(.admitted)
    }
  }

  @Test("a download-and-use pick is saved only after its first good load")
  func heldPickIsSavedAfterLoad() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let loading = AsyncLatch()
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    fake.onWarmAwait = { await loading.wait() }

    await downloadAndUse(.cohereLarge, c, fake)
    #expect(await enginePoll { fake.active == .cohereLarge && fake.warmCount == 1 })
    #expect(fake.savedSelections.isEmpty, "the old model stays saved while the new one loads")
    #expect(fake.selected == .parakeet)

    loading.release()
    #expect(await enginePoll { fake.savedSelections == [.cohereLarge] })
    #expect(c.heldPick == nil)
  }

  @Test("a download-and-use pick that does not load brings the old model back with one note")
  func heldPickFailureGoesBack() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.warmOutcome[.cohere] = .failed(FakeWarmError.failed)
    let c = fake.makeStartedCoordinator()

    await downloadAndUse(.cohereSmall, c, fake)
    #expect(
      await enginePoll {
        fake.switchHistory == [.cohereSmall, .parakeet] && fake.parakeetReadiness == .ready
      })
    #expect(fake.failedPicks == [.cohereSmall])
    #expect(fake.savedSelections.isEmpty)
    #expect(fake.selected == .parakeet)
    #expect(c.heldPick == nil)
  }

  @Test("a pick made during the download wins over the downloading model")
  func newerPickWinsOverDownload() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    await c.useAfterDownload(.cohereLarge) {
      fake.selected = .whisper
      c.personPickedModel()
      fake.cohereInstalled.insert(.cohereLarge)
      return .ended(.admitted)
    }
    #expect(await enginePoll { fake.active == .whisper && fake.whisperReadiness == .ready })
    #expect(!fake.switchHistory.contains(.cohereLarge))
    #expect(fake.savedSelections.isEmpty)
  }

  @Test("a model on disk that its download is still repairing is not switched to yet")
  func noSwitchWhileThePickIsRepaired() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.cohereInstalled = [.cohereSmall]
    let repairing = AsyncLatch()
    let c = fake.makeStartedCoordinator()
    let use = Task {
      await c.useAfterDownload(.cohereSmall) {
        await repairing.wait()
        return .ended(.admitted)
      }
    }
    #expect(await enginePoll { c.heldPick == .cohereSmall })
    c.poke(.setupStateChanged)
    #expect(await enginePoll(.milliseconds(250)) { fake.switchCount > 0 } == false)
    repairing.release()
    await use.value
    #expect(await enginePoll { fake.savedSelections == [.cohereSmall] })
  }

  @Test("Cancel, then the same model again: the cancelled press does not drop the new one")
  func sameModelPressedAgainAfterCancel() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let firstEnds = AsyncLatch()
    let secondEnds = AsyncLatch()
    let c = fake.makeStartedCoordinator()
    let first = Task {
      await c.useAfterDownload(.cohereLarge) {
        await firstEnds.wait()
        return .ended(.cancelled(resumable: true))
      }
    }
    #expect(await enginePoll { c.heldPick == .cohereLarge })
    var secondStarted = false
    let second = Task {
      await c.useAfterDownload(.cohereLarge) {
        secondStarted = true
        await secondEnds.wait()
        fake.cohereInstalled.insert(.cohereLarge)
        return .ended(.admitted)
      }
    }
    #expect(await enginePoll { secondStarted })

    firstEnds.release()
    await first.value
    #expect(c.heldPick == .cohereLarge)
    secondEnds.release()
    await second.value
    #expect(await enginePoll { fake.savedSelections == [.cohereLarge] })
    #expect(fake.active == .cohereLarge)
  }

  @Test("a download that ends without the model switches nothing")
  func failedDownloadSwitchesNothing() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let c = fake.makeStartedCoordinator()
    await c.useAfterDownload(.cohereLarge) { .ended(.cancelled(resumable: true)) }
    #expect(c.heldPick == nil)
    c.poke(.settingsChanged)
    #expect(await enginePoll(.milliseconds(250)) { fake.switchCount > 0 } == false)
  }

  @Test("a language chosen during the download that the model does not know keeps the old model")
  func unknownLanguageDropsHeldPick() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.knowsChosenLanguage = { $0.family != .cohere }
    let c = fake.makeStartedCoordinator()
    await downloadAndUse(.cohereLarge, c, fake)
    #expect(await enginePoll { c.heldPick == nil })
    #expect(await enginePoll(.milliseconds(250)) { fake.switchCount > 0 } == false)
    #expect(fake.savedSelections.isEmpty)
  }

  @Test("a language chosen while the picked model loads, which it does not know, goes back")
  func unknownLanguageDuringLoadGoesBack() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    let loading = AsyncLatch()
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    fake.onWarmAwait = { await loading.wait() }
    await downloadAndUse(.cohereLarge, c, fake)
    #expect(await enginePoll { fake.active == .cohereLarge && fake.warmCount == 1 })

    fake.knowsChosenLanguage = { $0.family != .cohere }
    fake.onWarmAwait = nil
    loading.release()
    #expect(await enginePoll { fake.switchHistory == [.cohereLarge, .parakeet] })
    #expect(fake.savedSelections.isEmpty)
    #expect(fake.selected == .parakeet)
    #expect(c.heldPick == nil)
  }

  @Test("Download & use anyway: saving the pick sets Automatic in the same step, after the load")
  func anywayPickSetsAutomaticWhenSaved() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.chosenLanguage = "hi"
    fake.knowsChosenLanguage = { $0.family != .cohere || fake.chosenLanguage == nil }
    let loading = AsyncLatch()
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    fake.onWarmAwait = { await loading.wait() }
    await c.useAfterDownload(.cohereLarge, anywayLanguage: "hi") {
      fake.cohereInstalled.insert(.cohereLarge)
      return .ended(.admitted)
    }
    #expect(await enginePoll { fake.active == .cohereLarge && fake.warmCount == 1 })
    #expect(fake.automaticSwitches.isEmpty, "nothing changes before the model loads")
    #expect(fake.chosenLanguage == "hi")

    loading.release()
    #expect(await enginePoll { fake.savedSelections == [.cohereLarge] })
    #expect(fake.automaticSwitches == [.parakeet], "Automatic is set just before the save")
    #expect(fake.chosenLanguage == nil)
    #expect(c.heldPick == nil && c.acceptedAnyway == nil)
  }

  @Test("Download & use anyway: a newer language choice cancels it and keeps the old model")
  func newerLanguageCancelsAnyway() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.chosenLanguage = "hi"
    fake.knowsChosenLanguage = { $0.family != .cohere }
    let c = fake.makeStartedCoordinator()
    await c.useAfterDownload(.cohereLarge, anywayLanguage: "hi") {
      fake.chosenLanguage = "th"
      fake.cohereInstalled.insert(.cohereLarge)
      return .ended(.admitted)
    }
    #expect(await enginePoll { c.heldPick == nil })
    #expect(await enginePoll(.milliseconds(250)) { fake.switchCount > 0 } == false)
    #expect(fake.automaticSwitches.isEmpty && fake.savedSelections.isEmpty)
    #expect(
      c.pickDroppedForLanguage == .cohereLarge, "the page says it is ready but does not know Thai")
    c.personPickedModel()
    #expect(c.pickDroppedForLanguage == nil)
  }

  @Test("Download & use anyway: choosing the same language again also cancels it")
  func sameLanguageAgainCancelsAnyway() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.chosenLanguage = "hi"
    fake.knowsChosenLanguage = { $0.family != .cohere }
    let c = fake.makeStartedCoordinator()
    await c.useAfterDownload(.cohereLarge, anywayLanguage: "hi") {
      c.personChoseLanguage()
      fake.cohereInstalled.insert(.cohereLarge)
      return .ended(.admitted)
    }
    #expect(await enginePoll { c.pickDroppedForLanguage == .cohereLarge })
    #expect(fake.automaticSwitches.isEmpty && fake.savedSelections.isEmpty)
  }

  @Test("a pause drops an accepted Whisper pick: a later install from elsewhere does not switch")
  func pauseDropsAcceptedPick() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.whisperInstalled = false
    let c = fake.makeStartedCoordinator()
    _ = await enginePoll { c.status.active == .parakeet && !c.isSwitching }
    await c.useAfterDownload(.whisper) { .accepted }
    #expect(c.heldPick == .whisper)

    c.personPausedDownload(.whisper)
    #expect(c.heldPick == nil)
    fake.whisperInstalled = true
    #expect(await enginePoll(.milliseconds(250)) { fake.switchCount > 0 } == false)
    #expect(fake.savedSelections.isEmpty && fake.selected == .parakeet)
  }

  @Test("Download & use anyway changes nothing when the download or the load fails")
  func anywayFailureChangesNothing() async {
    let fake = FakeEngineDeps(selected: .parakeet, active: .parakeet)
    fake.chosenLanguage = "hi"
    fake.knowsChosenLanguage = { $0.family != .cohere }
    let c = fake.makeStartedCoordinator()
    await c.useAfterDownload(.cohereSmall, anywayLanguage: "hi") {
      .ended(.cancelled(resumable: true))
    }
    #expect(c.heldPick == nil)
    #expect(
      c.acceptedAnyway == .init(model: .cohereSmall, language: "hi"), "Resume would lose the answer"
    )
    c.personRemovedModel(.cohereLarge)
    #expect(c.acceptedAnyway != nil)
    c.personRemovedModel(.cohereSmall)
    #expect(c.acceptedAnyway == nil, "a new download after Remove must ask again")

    fake.warmOutcome[.cohere] = .failed(FakeWarmError.failed)
    await c.useAfterDownload(.cohereSmall, anywayLanguage: "hi") {
      fake.cohereInstalled.insert(.cohereSmall)
      return .ended(.admitted)
    }
    #expect(await enginePoll { fake.switchHistory == [.cohereSmall, .parakeet] })
    #expect(fake.automaticSwitches.isEmpty && fake.savedSelections.isEmpty)
    #expect(fake.chosenLanguage == "hi")
    #expect(fake.failedPicks == [.cohereSmall])
  }

  @Test("Cohere Large to Cohere Small is a real switch, through park, size and unpark")
  func cohereSizeChangeSwitches() async {
    let fake = FakeEngineDeps(selected: .cohereLarge, active: .cohereLarge)
    fake.cohereInstalled = [.cohereLarge, .cohereSmall]
    fake.cohereReadiness = .ready
    let probe = WhisperSwitchProbe()
    fake.whisperSwitch = probe
    let c = fake.makeStartedCoordinator()
    fake.selected = .cohereSmall
    #expect(!c.isSelectedModelActive)
    c.personPickedModel()
    #expect(await enginePoll { fake.active == .cohereSmall && fake.cohereReadiness == .ready })
    #expect(
      probe.events.filter { !$0.contains("model release") } == [
        "park cohere", "switch cohere", "select cohere-small", "unpark cohere", "warm cohere",
      ])
    #expect(c.isSelectedModelActive)
  }
}
