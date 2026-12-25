import EnviousWisprLlamaEngine
import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

/// #4319: when these fail, an EnviousMeet summary on EG-1 shares the bundled server with a
/// dictation polish, a word check, an import or a health probe (and one of them is cut off or
/// answered by the wrong weights), a provider switch unloads EG-1 in the middle of a summary,
/// or the server stays closed to dictation after the summary ends.
@Suite(
  "EG-1 summary reservation on the shared server", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct LocalPolishSummaryReservationTests {
  static func run(_ provider: LLMProvider, _ name: String) -> LocalPolishIntent {
    LocalPolishServerCoordinatorTests.run(provider, name)
  }

  static func resident(_ provider: LLMProvider) async -> LocalPolishServerCoordinator {
    let coordinator = LocalPolishServerCoordinator()
    await coordinator.transition(
      to: run(provider, provider.rawValue), intent: coordinator.claimIntent())
    return coordinator
  }

  static func granted(_ outcome: LocalPolishReservationOutcome) -> LocalPolishSummaryReservation? {
    if case .granted(let reservation) = outcome { return reservation }
    return nil
  }

  @Test("a reservation refuses every other request and reopens on release")
  func refusesThenReopens() async throws {
    let coordinator = await Self.resident(.egOne)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    #expect(await coordinator.isReservedForSummary())

    guard case .changing = await coordinator.acquireLease(for: .egOne, purpose: .inference) else {
      Issue.record("a word check was admitted during a summary")
      return
    }
    guard case .changing = await coordinator.acquireLease(for: .egOne, purpose: .residency) else {
      Issue.record("an import hold was admitted during a summary")
      return
    }
    let polish = await coordinator.admitPolish(for: .egOne, takeID: nil)
    guard case .changing = polish.admission else {
      Issue.record("a polish was admitted during a summary")
      return
    }
    #expect(
      await coordinator.probeHealth(
        .egOne,
        operation: LlamaServerHealthProbe.operation(spec: .s1Mini, promptFamily: .s1ControlLine))
        == nil,
      "a health probe does not run during a summary")

    await coordinator.releaseSummaryReservation(reservation)
    #expect(await coordinator.isReservedForSummary() == false)
    guard
      case .granted(let lease) = await coordinator.acquireLease(for: .egOne, purpose: .inference)
    else {
      Issue.record("admission stayed closed after the summary")
      return
    }
    await coordinator.releaseLease(lease)
  }

  @Test("a hold at probe admission wakes the selection on release or supersession",
    arguments: [false, true])
  func heldSelectionProbeSettles(superseded: Bool) async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let intent = coordinator.claimIntent()
    await coordinator.transition(to: .run(target), intent: intent)
    let endpoint = try #require(await coordinator.endpoint(for: .egOne))
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    let probe: LocalPolishHealthProbe = { _ in .green }
    guard case .waiting = await coordinator.attemptSelectionProbe(
      .egOne, intent: intent, engineBusy: true, operation: probe)
    else {
      Issue.record("the hold was not identified before launching inference")
      return
    }
    let (registered, waiting) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let checking = Task {
      await coordinator.waitForSelectionProbe(.egOne, intent: intent) {
        waiting.yield(true)
        waiting.finish()
      }
      return await coordinator.attemptSelectionProbe(
        .egOne, intent: intent, engineBusy: false, operation: probe)
    }
    let installed = await withDeadline(seconds: 5) {
      for await didRegister in registered { return didRegister }
      return false
    }
    try #require(installed == true)
    if superseded {
      await coordinator.transition(to: .run(target), intent: coordinator.claimIntent())
      #expect(coordinator.canPublishStartupFailure(for: .s1Mini, intent: intent) == false)
    } else {
      await coordinator.releaseSummaryReservation(reservation)
    }
    let attempt = try #require(await withDeadline(seconds: 5) { await checking.value })
    switch (superseded, attempt) {
    case (false, .measured(let event, .green)): #expect(event.lifecycle.state == .ready(endpoint))
    case (true, .unavailable): break
    default: Issue.record("the probe did not follow the current selection and hold")
    }
    if superseded { await coordinator.releaseSummaryReservation(reservation) }
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
  }

  @Test("inference checks the replacement that is live when it is admitted",
    arguments: [false, true])
  func selectionProbeBindsToTheRecoveredHelper(whileStarting: Bool) async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let intent = coordinator.claimIntent()
    await coordinator.transition(to: .run(target), intent: intent)
    let original = try #require(await coordinator.endpoint(for: .egOne))
    let (ready, recovered) = AsyncStream<LocalPolishEndpoint>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let (starting, recovering) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    if whileStarting { try Data().write(to: fixture.root.appendingPathComponent("hold_ready")) }
    await coordinator.setStateObserver(for: .egOne) { event in
      if case .starting = event.lifecycle.state {
        recovering.yield(true)
        recovering.finish()
      }
      if case .ready(let endpoint) = event.lifecycle.state, endpoint != original {
        recovered.yield(endpoint)
        recovered.finish()
      }
    }
    try FileManager.default.removeItem(atPath: original.socketPath)
    let selection: Int
    if whileStarting {
      let started = await withDeadline(seconds: 5) {
        for await value in starting { return value }
        return false
      }
      try #require(started == true)
      selection = coordinator.claimIntent()
      guard case .probe(let event) = await coordinator.startForDictation(
        target, intent: selection, canRepair: true, onHold: {}), event.lifecycle.state == .starting
      else {
        Issue.record("refresh lost its probe while the selected helper was recovering")
        return
      }
      guard case .waiting = await coordinator.attemptSelectionProbe(
        .egOne, intent: selection, engineBusy: false, operation: { _ in .green })
      else {
        Issue.record("the ongoing recovery dropped its pending check")
        return
      }
      let (registered, waiting) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
      let check = Task {
        await coordinator.waitForSelectionProbe(.egOne, intent: selection) {
          waiting.yield(true)
          waiting.finish()
        }
        return true
      }
      let installed = await withDeadline(seconds: 5) {
        for await value in registered { return value }
        return false
      }
      try #require(installed == true)
      try Data().write(to: fixture.root.appendingPathComponent("release_ready"))
      #expect(await withDeadline(seconds: 5) { await check.value } == true)
    } else {
      selection = intent
    }
    let replacement = try #require(await withDeadline(seconds: 8) {
      for await endpoint in ready { return Optional(endpoint) }
      return nil
    } ?? nil)
    let attempt = await coordinator.attemptSelectionProbe(.egOne, intent: selection, engineBusy: false) {
      $0 == replacement ? .green : .red(reason: "wrong_endpoint")
    }
    if case .measured(let event, let health) = attempt {
      #expect(event.lifecycle.state == .ready(replacement))
      #expect(health == .green)
    } else {
      Issue.record("the serving replacement did not receive its check")
    }
    #expect(try fixture.launches().count == 2)
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
  }

  @Test("removing an unused model preserves the selected helper's admitted probe")
  func otherModelRemovalKeepsLiveVerdict() async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let intent = coordinator.claimIntent()
    await coordinator.transition(to: .run(target), intent: intent)
    let endpoint = try #require(await coordinator.endpoint(for: .egOne))
    let (starts, began) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let (finishes, finish) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    defer { finish.finish() }
    let checking = Task {
      await coordinator.attemptSelectionProbe(.egOne, intent: intent, engineBusy: false) { _ in
        began.yield(true)
        began.finish()
        for await _ in finishes {}
        return .green
      }
    }
    let started = await withDeadline(seconds: 5) {
      for await value in starts { return value }
      return false
    }
    try #require(started == true)
    try #require(await coordinator.beginRemoval(
      for: .s1Mini, intent: coordinator.claimIntent(), stillWanted: { true }))
    finish.finish()
    let result = await withDeadline(seconds: 5) { await checking.value }
    if case .measured(let event, .green)? = result {
      #expect(event.lifecycle.state == .ready(endpoint))
    } else {
      Issue.record("the selected helper's verdict was lost during another model's removal")
    }
    await coordinator.endRemoval()
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
  }

  @Test("recovery during a health check keeps a check owed to the selected helper")
  func selectedProbeRetriesAfterRecovery() async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let intent = coordinator.claimIntent()
    await coordinator.transition(to: .run(target), intent: intent)
    let endpoint = try #require(await coordinator.endpoint(for: .egOne))
    let (starts, began) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let (finishes, finish) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    defer { finish.finish() }
    let (launches, launched) = AsyncStream<LocalPolishEndpoint>.makeStream(
      bufferingPolicy: .bufferingOldest(1))
    await coordinator.setStateObserver(for: .egOne) { event in
      if case .ready(let next) = event.lifecycle.state, next != endpoint {
        launched.yield(next)
        launched.finish()
      }
    }
    let checking = Task {
      await coordinator.attemptSelectionProbe(.egOne, intent: intent, engineBusy: false) { _ in
        began.yield(true)
        began.finish()
        for await _ in finishes {}
        return .red(reason: "ended_launch")
      }
    }
    try #require(await withDeadline(seconds: 5) {
      for await value in starts { return value }
      return false
    } == true)
    try FileManager.default.removeItem(atPath: endpoint.socketPath)
    let replacement = try #require(await withDeadline(seconds: 8) {
      for await next in launches { return Optional(next) }
      return nil
    } ?? nil)
    finish.finish()
    guard case .retry? = await withDeadline(seconds: 5, operation: { await checking.value }) else {
      Issue.record("the replacement lost the selected model's pending check")
      return
    }
    if case .measured(let event, .green) = await coordinator.attemptSelectionProbe(
      .egOne, intent: intent, engineBusy: false, operation: { _ in .green })
    {
      #expect(event.lifecycle.state == .ready(replacement))
    } else {
      Issue.record("the check did not run on the replacement")
    }
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
  }

  @Test("a summary waits for an admitted request, which keeps running; new ones are refused")
  func drainsAdmittedInference() async throws {
    let coordinator = await Self.resident(.egOne)
    guard
      case .granted(let check) = await coordinator.acquireLease(for: .egOne, purpose: .inference)
    else {
      Issue.record("resident server refused its lease")
      return
    }
    let reserving = Task { await coordinator.reserveForSummary(.egOne) }
    guard await coordinator.awaitDrainWaitForTesting() else {
      Issue.record("the reservation never started waiting")
      return
    }
    // Closed while the earlier request drains.
    #expect(await coordinator.isReservedForSummary())
    guard case .changing = await coordinator.acquireLease(for: .egOne, purpose: .inference) else {
      Issue.record("a new request was admitted while a summary drained")
      return
    }
    await coordinator.releaseLease(check)
    let reservation = try #require(Self.granted(await reserving.value))
    await coordinator.releaseSummaryReservation(reservation)
  }

  @Test("cancelled summary drain leaves the selected model's check pending")
  func selectedProbeSurvivesCancelledDrain() async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let intent = coordinator.claimIntent()
    await coordinator.transition(to: .run(target), intent: intent)
    guard case .granted(let lease) = await coordinator.acquireLease(
      for: .egOne, purpose: .inference)
    else {
      Issue.record("the live helper refused the drain fixture's lease")
      return
    }
    let (starts, began) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let (finishes, finish) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    defer { finish.finish() }
    let checking = Task {
      await coordinator.attemptSelectionProbe(.egOne, intent: intent, engineBusy: false) { _ in
        began.yield(true)
        began.finish()
        for await _ in finishes {}
        return .green
      }
    }
    try #require(await withDeadline(seconds: 5) {
      for await value in starts { return value }
      return false
    } == true)
    let summary = Task { await coordinator.reserveForSummary(.egOne) }
    defer { summary.cancel() }
    try #require(await coordinator.awaitDrainWaitForTesting())
    finish.finish()
    let results = await withDeadline(seconds: 5) { await checking.value }
    summary.cancel()
    #expect(await summary.value == .cancelled)
    await coordinator.releaseLease(lease)
    guard case .waiting? = results else {
      Issue.record("the selected check ended while a summary was still draining")
      return
    }
    guard case .measured(_, .green) = await coordinator.attemptSelectionProbe(
      .egOne, intent: intent, engineBusy: false, operation: { _ in .green })
    else {
      Issue.record("the selected check did not resume after cancellation")
      return
    }
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
  }

  @Test("an old deselection cannot stop a helper later loaded by a summary", arguments: [false, true])
  func selectionReusesSummaryHelperAfterNonresidentStop(delayedStop: Bool) async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let model = LocalPolishModelID.egOne(.full)
    let target = LocalPolishTarget(configuration: fixture.configuration())
    let stop = coordinator.claimIntent()
    if !delayedStop { await coordinator.transition(to: .idle(model), intent: stop) }
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(model)))
    await coordinator.transition(
      to: .run(target), intent: coordinator.claimIntent(), reservation: reservation)
    let borrowed = try #require(await coordinator.endpoint(for: model))
    if delayedStop { await coordinator.transition(to: .idle(model), intent: stop) }
    let selection = coordinator.claimActivationIntent(for: model)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    guard case .probe(let event) = await coordinator.startForDictation(
      target, intent: selection, canRepair: true, onHold: {})
    else {
      Issue.record("the selected model did not start")
      return
    }
    #expect(event.lifecycle.state == .ready(borrowed))
    #expect(try fixture.launches().count == 1)
    await coordinator.dictationSelectionFinished(intent: selection)
    await coordinator.transition(to: .idle(model), intent: coordinator.claimIntent())
  }

  @Test("a summary cancelled while draining reserves nothing and reopens admission")
  func cancelledDrain() async {
    let coordinator = await Self.resident(.egOne)
    guard
      case .granted(let check) = await coordinator.acquireLease(for: .egOne, purpose: .inference)
    else {
      Issue.record("resident server refused its lease")
      return
    }
    let reserving = Task { await coordinator.reserveForSummary(.egOne) }
    guard await coordinator.awaitDrainWaitForTesting() else {
      Issue.record("the reservation never started waiting")
      return
    }
    reserving.cancel()
    #expect(await reserving.value == .cancelled)
    #expect(await coordinator.isReservedForSummary() == false)
    guard case .granted(let next) = await coordinator.acquireLease(for: .egOne, purpose: .inference)
    else {
      Issue.record("a cancelled summary left admission closed")
      return
    }
    await coordinator.releaseLease(next)
    await coordinator.releaseLease(check)
  }

  @Test("an import holding the server wins: nothing is reserved, the summary asks again later")
  func importWins() async {
    let coordinator = await Self.resident(.egOne)
    guard
      case .granted(let importHold) = await coordinator.acquireLease(
        for: .egOne, purpose: .residency)
    else {
      Issue.record("resident server refused the import hold")
      return
    }
    #expect(await coordinator.reserveForSummary(.egOne) == .retryLater)
    #expect(await coordinator.isReservedForSummary() == false)
    await coordinator.releaseLease(importHold)
    let after = await coordinator.reserveForSummary(.egOne)
    #expect(Self.granted(after) != nil, "the summary is granted once the import ends")
    if let reservation = Self.granted(after) {
      await coordinator.releaseSummaryReservation(reservation)
    }
  }

  @Test("one summary at a time; a stale or repeated release changes nothing")
  func oneAtATimeAndStaleRelease() async throws {
    let coordinator = await Self.resident(.egOne)
    let first = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    #expect(await coordinator.reserveForSummary(.egOne) == .retryLater)
    await coordinator.releaseSummaryReservation(first)
    let second = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.releaseSummaryReservation(first)
    #expect(await coordinator.isReservedForSummary(), "the old token cannot release the new hold")
    await coordinator.releaseSummaryReservation(second)
    #expect(await coordinator.isReservedForSummary() == false)
  }

  @Test("the summary loads EG-1 over S1-mini; a switch during it waits and runs at release")
  func ownerActivationAndDeferredSwitch() async throws {
    let coordinator = await Self.resident(.s1Mini)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.transition(
      to: Self.run(.egOne, "eg1"), intent: coordinator.claimIntent(), reservation: reservation)
    #expect(await coordinator.residentModelForTesting == .egOne)
    // The settings reconciler restating dictation's S1-mini during the summary.
    await coordinator.transition(to: Self.run(.s1Mini, "s1"), intent: coordinator.claimIntent())
    #expect(await coordinator.residentModelForTesting == .egOne, "the summary keeps its model")
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.residentModelForTesting == .s1Mini, "dictation's engine comes back")
  }

  @Test("a deactivation during the summary waits; EG-1 unloads at release")
  func deferredDeactivation() async throws {
    let coordinator = await Self.resident(.egOne)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
    #expect(await coordinator.residentModelForTesting == .egOne)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.residentModelForTesting == nil)
  }

  @Test("a start of another model from nothing waits for the summary")
  func noOtherStartFromEmpty() async throws {
    let coordinator = LocalPolishServerCoordinator()
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.transition(to: Self.run(.s1Mini, "s1"), intent: coordinator.claimIntent())
    #expect(await coordinator.residentModelForTesting == nil)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.residentModelForTesting == .s1Mini)
  }

  @Test("a summary that reloads the selected model still honors a deferred stop")
  func summaryReloadKeepsPendingStop() async throws {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    defer { fixture.cleanup() }
    let coordinator = LocalPolishServerCoordinator()
    let initial = LocalPolishTarget(configuration: fixture.configuration())
    await coordinator.transition(to: .run(initial), intent: coordinator.claimIntent())
    let original = try #require(await coordinator.endpoint(for: .egOne))
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.transition(to: .idle(.egOne), intent: coordinator.claimIntent())
    let changed = LocalPolishTarget(
      configuration: fixture.configuration(adapterURL: fixture.adapter))
    await coordinator.transition(
      to: .run(changed), intent: coordinator.claimIntent(), reservation: reservation)
    let replacement = try #require(await coordinator.endpoint(for: .egOne))
    #expect(replacement != original)
    #expect(replacement.hasLearnedWordAdapter)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.endpoint(for: .egOne) == nil)
  }

  @Test("Remove Model waits for the summary to release the server")
  func removalWaitsForReservation() async throws {
    let coordinator = await Self.resident(.egOne)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    let removing = Task {
      let claimed = await coordinator.beginRemoval(
        for: .egOne, intent: coordinator.claimIntent()
      ) { true }
      #expect(claimed)
      await coordinator.endRemoval()
    }
    #expect(await coordinator.residentModelForTesting == .egOne)
    await coordinator.releaseSummaryReservation(reservation)
    await removing.value
    #expect(await coordinator.residentModelForTesting == nil)
  }

  @Test("removing S1-mini waits while an EG-1 summary holds the server, and runs after it")
  func otherModelRemovalWaitsForReservation() async throws {
    let coordinator = await Self.resident(.s1Mini)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    let removing = Task {
      let claimed = await coordinator.beginRemoval(
        for: .s1Mini, intent: coordinator.claimIntent()) { true }
      if claimed { await coordinator.endRemoval() }
      return claimed
    }
    await coordinator.transition(
      to: Self.run(.egOne, "eg1"), intent: coordinator.claimIntent(), reservation: reservation)
    #expect(await coordinator.residentModelForTesting == .egOne, "the summary's load was not cut off")
    await coordinator.releaseSummaryReservation(reservation)
    #expect(await removing.value, "the removal ran after the summary")
    #expect(await coordinator.residentModelForTesting == .egOne, "removing S1-mini leaves EG-1")
  }

  @Test("a summary cancelled before it asks reserves nothing")
  func cancelledBeforeAsking() async {
    let coordinator = await Self.resident(.egOne)
    let outcome = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await coordinator.reserveForSummary(.egOne)
    }.value
    #expect(outcome == .cancelled)
    #expect(await coordinator.isReservedForSummary() == false)
  }

  @Test("the holder's load wins over a newer settings request, which runs at release")
  func ownerLoadIgnoresNewerSelectionStamp() async throws {
    let coordinator = await Self.resident(.s1Mini)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    let ownerIntent = coordinator.claimIntent()
    // A settings restatement claimed after the holder's stamp lands first.
    await coordinator.transition(to: Self.run(.s1Mini, "s1"), intent: coordinator.claimIntent())
    await coordinator.transition(
      to: Self.run(.egOne, "eg1"), intent: ownerIntent, reservation: reservation)
    #expect(await coordinator.residentModelForTesting == .egOne)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.residentModelForTesting == .s1Mini, "the newer selection ran at release")
  }

  @Test("a released token cannot load anything")
  func releasedTokenIsInert() async throws {
    let coordinator = await Self.resident(.s1Mini)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.transition(
      to: Self.run(.egOne, "eg1"), intent: coordinator.claimIntent(), reservation: reservation)
    #expect(await coordinator.residentModelForTesting == .s1Mini)
  }

  @Test("nobody but the holder starts even the reserved model from nothing")
  func noUnownedColdStartOfTheReservedModel() async throws {
    let coordinator = LocalPolishServerCoordinator()
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    await coordinator.transition(to: Self.run(.egOne, "eg1"), intent: coordinator.claimIntent())
    #expect(await coordinator.residentModelForTesting == nil)
    await coordinator.releaseSummaryReservation(reservation)
    await coordinator.awaitSelectionAfterSummaryForTesting()
    #expect(await coordinator.residentModelForTesting == .egOne, "the deferred start runs at release")
  }

  /// The lease seam `LocalPolishRuntime` provides, over a bare coordinator.
  @MainActor
  final class Server: EGOneLeaseProviding, Sendable {
    let coordinator: LocalPolishServerCoordinator
    init(_ coordinator: LocalPolishServerCoordinator) { self.coordinator = coordinator }
    func loadForTake() async {}
    func memoryPauseMiss() async -> OutsideStopContext? { nil }
    func activeEndpoint() async -> LocalPolishEndpoint? { await coordinator.endpoint(for: .egOne) }
    func acquireLocalServerLease() async -> LocalPolishLeaseAdmission {
      await coordinator.acquireLease(for: .egOne, purpose: .inference)
    }
    func releaseLocalServerLease(_ lease: LocalPolishServerLease) async {
      await coordinator.releaseLease(lease)
    }
    func beginPolishAttempt(takeID: String?) async -> LocalPolishAttempt {
      let (admission, availability) = await coordinator.admitPolish(for: .egOne, takeID: takeID)
      return LocalPolishAttempt(
        admission: admission, endpoint: availability.endpoint, missedOutsideStop: nil,
        recoveryOutsideStop: nil)
    }
  }

  @MainActor
  @Test("a word check during a summary is refused by the server and leaves the text unchanged")
  func composedCheckerRefusal() async throws {
    let coordinator = await Self.resident(.egOne)
    let reservation = try #require(Self.granted(await coordinator.reserveForSummary(.egOne)))
    let server = Server(coordinator)
    let checker = LlamaLearnedWordChecker(threshold: 0.5, style: .s1Mini(language: nil)) {
      await LlamaLearnedWordChecker.hold(on: server)
    }
    let step = LearnedWordCheckStep()
    step.correctorVocabulary = CorrectorVocabulary(
      terms: [
        CustomWord(
          canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"],
          learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
      ], generation: 1)
    step.checker = { checker }
    step.wordCorrectionEnabled = true
    let text = "The plot twist surprised me more than the day toast regenerated my project."
    let result = try await step.process(TextProcessingContext(text: text, language: "en"))
    #expect(result.text == text)
    #expect(step.lastOutcome?.fallbackReason == .checkerError)
    await coordinator.releaseSummaryReservation(reservation)
  }
}
