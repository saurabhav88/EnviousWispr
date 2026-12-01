import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation
import os

/// The only code permitted to start, stop or swap the bundled polish server
/// (#2649, contract delta C6).
///
/// **The defect this closes is quiet and would not have shown up in any
/// single-model test.** `LocalPolishProcessManager.start(configuration:)` returns
/// early when the server is already `.ready` — deliberately, because
/// activation is called from launch, provider switch and settings-open and must
/// be idempotent. It compares STATE, not which model's configuration produced
/// that state. So with EG-1 resident, S1-mini's activation would no-op and
/// every S1-mini polish would be answered by EG-1's weights, at the right
/// endpoint, with a 200 and plausible text. Nothing would look broken.
///
/// **And two runtimes could not have enforced this between them.** Each
/// constructed its own `LocalPolishProcessManager`, so two managers meant two
/// processes and 3.4 GB resident. One-at-a-time is a property of the SET, and a
/// property of a set needs an owner that can see the whole set.
///
/// So residency is enforced two ways at once, and both are load-bearing:
/// containment, because this holds the single manager and hands it to nobody;
/// and identity, because it records WHICH model that manager is running and
/// stops the old one before starting a different one.
/// What the app wants running: a model and the configuration to run it with.
///
/// Nil-as-absence is the whole point — "stop" and "start" become one value, so
/// a caller states an intent rather than issuing two commands that can cross.
public struct LocalPolishTarget: Sendable {
  /// The provider of the model this target launches (#4473): read from the launch spec, so a
  /// target cannot name one provider and launch another's model.
  public var provider: LLMProvider { configuration.spec.modelID.provider }
  /// The exact model this target launches. Residency, leases and reservations are held for
  /// this, so one size of EG-1 never answers for another.
  public var modelID: LocalPolishModelID { configuration.spec.modelID }
  public let configuration: LocalPolishProcessManager.Configuration
  /// Set only by delivery's adapter-availability signal. A resident server that
  /// fell back to the bare base keeps the requested adapter URL, so an ordinary
  /// restatement (launch, provider switch, settings open) must not reboot it on
  /// every call; this request may, once, to load an adapter delivery replaced.
  public let retriesAdapterFallback: Bool

  public init(
    configuration: LocalPolishProcessManager.Configuration, retriesAdapterFallback: Bool = false
  ) {
    self.configuration = configuration
    self.retriesAdapterFallback = retriesAdapterFallback
  }
}

/// A physical hold on the resident bundled server. The coordinator alone
/// admits and releases these tokens; callers cannot infer safety from a frozen
/// configuration read on another actor.
public struct LocalPolishServerLease: Sendable {
  fileprivate let id: UUID
  fileprivate let model: LocalPolishModelID
  fileprivate let purpose: LocalPolishLeasePurpose

  fileprivate init(model: LocalPolishModelID, purpose: LocalPolishLeasePurpose) {
    id = UUID()
    self.model = model
    self.purpose = purpose
  }
}

/// What a lease holds the server for (#4319). Both kinds defer a process change; only inference
/// sends requests, so only inference is drained before an EnviousMeet summary takes the server.
public enum LocalPolishLeasePurpose: Sendable, Equatable {
  /// Requests in flight: a polish attempt (live, recovery or import part) or a learned-word
  /// check.
  case inference
  /// A whole file import's hold across its parts. It sends nothing itself, and its owner may
  /// be waiting on part inference a summary would refuse, so a summary never drains it: it
  /// waits for the import instead.
  case residency
}

/// An EnviousMeet summary's exclusive hold on the bundled server (#4319): taken once every
/// admitted request has finished, released by the token alone. While it exists no new
/// inference, probe, import hold or process change from anyone else is admitted.
public struct LocalPolishSummaryReservation: Sendable, Equatable {
  fileprivate let id: UUID
  /// The exact model the summary holds the server for (#4473).
  public let model: LocalPolishModelID
  public var provider: LLMProvider { model.provider }
}

/// The answer to a summary's reservation request (#4319).
public enum LocalPolishReservationOutcome: Sendable, Equatable {
  case granted(LocalPolishSummaryReservation)
  /// A file import holds the server, or another summary does: nothing was reserved; wait for
  /// a local turn and ask again.
  case retryLater
  /// The asking task was cancelled while earlier requests drained; nothing is reserved.
  case cancelled
}

public enum LocalPolishLeaseAdmission: Sendable {
  case granted(LocalPolishServerLease)
  /// The server is stopping, starting, or does not yet hold this provider.
  /// The optional polish limb uses its existing unchanged-text fallback.
  case changing
}

/// What a caller is asking the coordinator for.
///
/// **The two cases have different SCOPE, and collapsing them cost EG-1.** A
/// `run` speaks for the whole resource: it evicts whatever else holds the
/// process, because only one model may. A stop does NOT: an engine can say only
/// that IT should not be running, never that nothing should.
///
/// Modelling the stop as a bare `nil` target lost that distinction, and the
/// reconciler makes the difference matter on an ordinary switch. Selecting EG-1
/// deactivates every unselected engine TWICE — once in the stop-outgoing pass
/// and again in the main pass, which runs AFTER EG-1 has started. That second
/// deactivate carries the newest stamp, so a whole-resource stop obeyed it and
/// shut down the engine the user had just selected. Founder found it in UAT on
/// 2026-09-04: EG-1 sat on "Attention" after switching back, and only the
/// refresh button brought it up.
///
/// Both guards are load-bearing and neither is sufficient alone. Scope stops an
/// engine speaking for another; the stamp still orders two requests that BOTH
/// legitimately speak for the resource.
public enum LocalPolishIntent: Sendable {
  /// Run this model, evicting any other. Speaks for the whole resource.
  case run(LocalPolishTarget)
  /// This model should not be running. A no-op unless it is the resident.
  case idle(LocalPolishModelID)
}

/// A lifecycle as delivered to one engine (#3988), stamped by the manager with
/// the revision that produced it, in the same actor turn, so a receiver can
/// refuse a stale one that lands late after the unstructured hops.
public struct LocalPolishLifecycleEvent: Sendable, Equatable {
  public let lifecycle: LocalPolishProcessManager.Lifecycle
  public let order: Int
}

public actor LocalPolishServerCoordinator {
  /// The one manager. Deliberately not exposed: handing it out would restore
  /// exactly the two-owners situation this type exists to remove.
  private let manager = LocalPolishProcessManager()

  /// A passive memory sample. The helper can release its weights while staying ready.
  public nonisolated func modelFootprint() -> (model: LocalPolishModelID, bytes: UInt64)? {
    manager.modelFootprint()
  }

  /// Which model the manager is currently running, or nil when nothing is.
  /// This is the identity half of the rule; the manager's own state is the
  /// process half, and neither alone is sufficient.
  private var resident: LocalPolishModelID? {
    didSet {
      // Another model, or none: the endpoint it served is not this one's.
      if resident != oldValue { admissionMirror.withLock { $0.endpoint = nil } }
      mirrorAdmission()
    }
  }
  private var residentTarget: LocalPolishTarget?
  enum StartResult: Sendable {
    case serving(LocalPolishLifecycleEvent)
    case failed(repairable: Bool)
    case deferred
  }

  private var pendingRun: (target: LocalPolishTarget, intent: Int)?
  // The original activation can still be waiting after the drain has taken its run.
  private var replayReply: (model: LocalPolishModelID, intent: Int, continuation: AsyncStream<StartResult>.Continuation)?

  private func finishReplay(_ result: StartResult) {
    replayReply?.continuation.yield(result)
    replayReply?.continuation.finish()
    replayReply = nil
  }

  private var residentIntent = 0
  private var idleIntents: [LocalPolishModelID: Int] = [:] { didSet { mirrorAdmission() } }
  private var leases: [UUID: (model: LocalPolishModelID, purpose: LocalPolishLeasePurpose)] = [:]
  /// #4319: the summary holding the server, if any, and the waits for its drain.
  private var summaryReservation: LocalPolishSummaryReservation? { didSet { mirrorAdmission() } }
  /// #4319: the process change deferred behind a summary, run after its release returns, so
  /// the summary's cleanup never waits for dictation's engine to become ready.
  private var selectionAfterSummary: Task<Void, Never>?
  /// #4319: set synchronously at app quit. No server starts after it, so a summary ending
  /// during quit cannot replay a deferred start the quit kill would never see.
  private nonisolated let closedForQuit = OSAllocatedUnfairLock(initialState: false)
  private var probesInFlight = 0
  private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  private var drainWaitWatchersForTesting: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
  private var changing = false { didSet { mirrorAdmission() } }

  /// #4845: a non-isolated copy of the three facts dictation admission decides on (resident,
  /// changing, summary reservation), written in the same actor turn as each change, so a
  /// synchronous main-actor check (the overlay's question just before a first render) reads the
  /// coordinator's own answer instead of a runtime's display copy.
  private nonisolated let admissionMirror = OSAllocatedUnfairLock<
    (
      resident: LocalPolishModelID?, changing: Bool, reserved: Bool,
      endpoint: LocalPolishEndpoint?, order: Int, selection: Int?
    )
  >(initialState: (nil, false, false, nil, -1, nil))

  private func mirrorAdmission() {
    let (model, isChanging, reserved) = (resident, changing, summaryReservation != nil)
    let selection = model.flatMap { isCurrentSelection($0, intent: honouredIntent) ? honouredIntent : nil }
    admissionMirror.withLock {
      $0.selection = selection
      $0.resident = model
      $0.changing = isChanging
      $0.reserved = reserved
    }
  }

  /// The serving endpoint, from the manager's own lifecycle events in their emission order (the
  /// lifecycle owner), applied BEFORE any runtime hears the event. A late, older event never
  /// overwrites a newer one.
  private func mirrorLifecycle(_ event: LocalPolishLifecycleEvent, for model: LocalPolishModelID) {
    guard resident == model else { return }
    let endpoint: LocalPolishEndpoint?
    if case .ready(let live) = event.lifecycle.state { endpoint = live } else { endpoint = nil }
    admissionMirror.withLock {
      guard event.order >= $0.order else { return }
      $0.order = event.order
      $0.endpoint = endpoint
    }
  }

  /// The same endpoint update as `mirrorLifecycle`, applied from the manager's callback at
  /// emission. The mirror's own resident (written in the actor turn of every residency change)
  /// stands in for the actor's; emission order keeps the actor's later copy of the same event
  /// from undoing a newer one.
  private nonisolated func mirrorLifecycleAtEmission(
    _ event: LocalPolishLifecycleEvent, for model: LocalPolishModelID
  ) {
    let endpoint: LocalPolishEndpoint?
    if case .ready(let live) = event.lifecycle.state { endpoint = live } else { endpoint = nil }
    admissionMirror.withLock {
      guard $0.resident == model, event.order >= $0.order else { return }
      $0.order = event.order
      $0.endpoint = endpoint
    }
  }

  /// #4845: whether a dictation polish for `model` would be admitted on `endpoint` right now
  /// (resident, not changing, no summary holding the server, and `endpoint` the one serving),
  /// readable without a hop.
  public nonisolated func dictationAdmissionOpenNow(
    for model: LocalPolishModelID, endpoint: LocalPolishEndpoint, intent: Int? = nil
  ) -> Bool {
    !closedForQuit.withLock({ $0 }) && admissionMirror.withLock {
      $0.resident == model && !$0.changing && !$0.reserved && $0.endpoint == endpoint
        && (intent == nil || $0.selection == intent)
    }
  }
  private var removalWaiters: [CheckedContinuation<Void, Never>] = []
  /// #3105: per engine, because each local engine boots its own checker adapter
  /// and one engine's fallback must not describe the other's.
  private var recordedCheckerFailures: [LocalPolishModelID: LocalPolishProcessManager.CheckerFailureReason] = [:]
  /// The resident process was asked for an adapter and runs the bare base.
  private var residentAdapterFellBack = false

  /// One observer per model. See `setStateObserver(for:_:)` for why a single
  /// slot was a regression rather than merely a limitation.
  private var observers: [LocalPolishModelID: @Sendable (LocalPolishLifecycleEvent) -> Void] = [:]
  private var failureObservers: [LocalPolishModelID: @Sendable (ChildProcessFailure) -> Void] = [:]
  /// #4845 LIFE-5: every runtime hears that the shared server became free for dictation again
  /// (a summary's valid release, or the last lease's), whichever model held it, so the selected
  /// runtime can confirm a download that is waiting for a probe.
  private var releaseObservers: [LocalPolishModelID: @Sendable () -> Void] = [:]
  private var managerObserverInstalled = false

  /// A non-isolated mirror of `resident`, read from inside the manager's own
  /// callback so an event carries the identity it was emitted UNDER. The
  /// actor-isolated field cannot be read there without a hop, and the hop is
  /// exactly the window this closes.
  private let observedResident = OSAllocatedUnfairLock<LocalPolishModelID?>(initialState: nil)

  /// Monotonic intent stamp, CLAIMED BY THE CALLER before it spawns its task.
  ///
  /// **The earlier design derived order from execution and that is the wrong
  /// clock.** A counter bumped inside the transition records which task got
  /// here first, not which switch the user asked for last — and activate and
  /// deactivate reach this actor as separate unstructured tasks, which Swift
  /// does not order. So an ordinary EG-1 to S1-mini switch could run the stop
  /// after the start: the stop superseded the newer start, the start bailed at
  /// its own guard, and the user's selected engine never came up with nothing
  /// reporting it.
  ///
  /// The order that matters is the order the user's actions were OBSERVED, and
  /// that is known synchronously on the main actor. `claimIntent()` is taken
  /// there, before any task exists, and `transition` obeys only the newest
  /// stamp it has seen. Two methods guarded separately cannot express "latest
  /// intent wins" at all, which is why they are gone rather than tightened.
  private let intentCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
  private var honouredIntent = 0 { didSet { mirrorAdmission() } }

  /// Claim the next intent stamp. Synchronous and callable from any isolation,
  /// so a main-actor caller can stamp its request in the order the user made
  /// it and hand that stamp to whatever task carries it out.
  public nonisolated func claimIntent() -> Int {
    intentCounter.withLock { value in
      value += 1
      return value
    }
  }

  /// One writer for both, so the mirror cannot drift from the field it mirrors.
  private func setResident(_ model: LocalPolishModelID?) {
    resident = model
    observedResident.withLock { $0 = model }
  }

  enum PendingStartPhase: Sendable { case queued, dequeued }
  private var pendingStartObserverForTesting: (@Sendable (PendingStartPhase) async -> Void)?
  func observePendingStartsForTesting(_ observe: @escaping @Sendable (PendingStartPhase) async -> Void) {
    pendingStartObserverForTesting = observe
  }

  public init() {}

  #if DEBUG
    public func qualificationTrapOwnedReadyChild() async
      -> LocalPolishProcessManager.QualificationChildSignal?
    {
      await manager.qualificationTrapOwnedReadyChild()
    }
  #endif

  /// Admission and the eviction decision share this actor's non-suspending
  /// turn. A take either gets a hold before a transition decides to stop, or
  /// sees changing before it freezes its local-polish choice.
  /// #4319: no default purpose, so an import's whole-run hold can never be counted as
  /// inference by omission. While a summary holds the server every admission is refused, and
  /// each caller takes its existing changing fallback (polish unchanged, word check skipped,
  /// import cleanup refused).
  public func acquireLease(
    for model: LocalPolishModelID, purpose: LocalPolishLeasePurpose
  ) -> LocalPolishLeaseAdmission {
    guard !changing, resident == model, summaryReservation == nil else { return .changing }
    let lease = LocalPolishServerLease(model: model, purpose: purpose)
    leases[lease.id] = (model, purpose)
    return .granted(lease)
  }

  public func releaseLease(_ lease: LocalPolishServerLease) async {
    guard leases.removeValue(forKey: lease.id)?.model == lease.model else { return }
    wakeRemovalWaiters()
    if leases.isEmpty {
      await retryDeferredReconfiguration()
      notifyReleased()
    }
  }

  /// #4845: one handler per model, replaced on re-registration.
  public func setReleaseObserver(
    for model: LocalPolishModelID, _ observer: @escaping @Sendable () -> Void
  ) {
    releaseObservers[model] = observer
  }

  private func notifyReleased() {
    for observer in releaseObservers.values { observer() }
  }

  /// #4845: the exact artifact (revision) the process serving `endpoint` for `model` was launched
  /// with; nil when that model is not resident or the live endpoint is another one.
  public func residentArtifact(
    for model: LocalPolishModelID, endpoint: LocalPolishEndpoint
  ) async -> ModelIdentity? {
    guard resident == model, let artifact = residentTarget?.configuration.spec.artifactIdentity
    else { return nil }
    let live = await manager.activeEndpoint()
    guard live == endpoint, resident == model,
      residentTarget?.configuration.spec.artifactIdentity == artifact
    else { return nil }
    return artifact
  }

  /// #4845: whether a dictation polish for `model` would be admitted on `endpoint` right now:
  /// that model holds the process, nothing is changing it, no summary holds it, and the live
  /// endpoint is that one. Read in one actor turn around the manager's answer.
  public func dictationAdmissionOpen(
    for model: LocalPolishModelID, endpoint: LocalPolishEndpoint
  ) async -> Bool {
    guard !changing, resident == model, summaryReservation == nil else { return false }
    let live = await manager.activeEndpoint()
    return live == endpoint && !changing && resident == model && summaryReservation == nil
  }

  public func hasLease(for model: LocalPolishModelID) -> Bool {
    leases.values.contains { $0.model == model }
  }

  // MARK: - #4319: an EnviousMeet summary's exclusive hold

  /// Requests that must finish before a summary may use the server.
  private var inferenceInFlight: Int {
    leases.values.filter { $0.purpose == .inference }.count + probesInFlight
  }

  /// Closes admission at once, in this actor turn, then waits for admitted requests and any
  /// process change to finish. An import holding the server wins: nothing is reserved and the
  /// caller waits for a local turn (the import's own pin, read by the caller, covers its
  /// preparation before this hold exists). Cancelled while waiting: the reservation is
  /// removed and admission reopens.
  public func reserveForSummary(_ model: LocalPolishModelID) async -> LocalPolishReservationOutcome {
    guard Task.isCancelled == false, !closedForQuit.withLock({ $0 }) else { return .cancelled }
    guard summaryReservation == nil,
      !leases.values.contains(where: { $0.purpose == .residency })
    else { return .retryLater }
    let reservation = LocalPolishSummaryReservation(id: UUID(), model: model)
    summaryReservation = reservation
    while changing || inferenceInFlight > 0 {
      let wait = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if Task.isCancelled {
            continuation.resume()
          } else {
            drainWaiters[wait] = continuation
            let watchers = drainWaitWatchersForTesting
            drainWaitWatchersForTesting = []
            watchers.forEach { $0.continuation.resume() }
          }
        }
      } onCancel: {
        Task { await self.cancelDrainWait(wait) }
      }
      if Task.isCancelled {
        await releaseSummaryReservation(reservation)
        return .cancelled
      }
    }
    if Task.isCancelled {
      await releaseSummaryReservation(reservation)
      return .cancelled
    }
    return .granted(reservation)
  }

  /// A cancelled drain wait ends now. A wait not yet stored needs nothing: storing checks the
  /// task's cancellation in the same actor turn.
  private func cancelDrainWait(_ wait: UUID) {
    drainWaiters.removeValue(forKey: wait)?.resume()
  }

  private func wakeDrainWaitersIfIdle() {
    guard !changing, inferenceInFlight == 0 else { return }
    let waiters = drainWaiters
    drainWaiters = [:]
    waiters.values.forEach { $0.resume() }
  }

  /// Releases only the reservation it names; a stale or repeated release changes nothing.
  /// Admission reopens before this returns. A process change deferred behind the summary
  /// runs afterwards in its own task: the summary's cleanup must not wait for that engine's
  /// readiness (plan R9), and none runs once the app is quitting.
  public func releaseSummaryReservation(_ reservation: LocalPolishSummaryReservation) async {
    guard summaryReservation == reservation else { return }
    summaryReservation = nil
    wakeRemovalWaiters()
    // The same server may stay resident with nothing deferred; the selected runtime still hears.
    notifyReleased()
    guard leases.isEmpty, pendingRun != nil || residentNeedsStop, selectionAfterSummary == nil,
      !closedForQuit.withLock({ $0 })
    else { return }
    selectionAfterSummary = Task {
      await self.retryDeferredReconfiguration()
      self.selectionAfterSummary = nil
      // #4845: the selected model the summary deferred is up now; tell the runtimes again.
      self.notifyReleased()
    }
  }

  /// Tests: waits for the deferred change a summary release started, if any.
  func awaitSelectionAfterSummaryForTesting() async {
    await selectionAfterSummary?.value
  }

  /// Whether a summary holds the server now.
  public func isReservedForSummary() -> Bool { summaryReservation != nil }

  /// Reserve the server for Remove Model, including the artifact deletion that
  /// follows the stop. New takes see changing before they freeze. A live hold
  /// waits on its release signal instead of racing a separate MainActor read.
  ///
  /// `stillWanted` is asked after the wait, in the same turn that claims the
  /// server: a user who re-selected this model while the removal waited
  /// (Codex branch review r2) keeps the running server. False means nothing
  /// was claimed and `endRemoval` must not be called.
  public func beginRemoval(
    for model: LocalPolishModelID, intent: Int,
    stillWanted: @escaping @Sendable () async -> Bool
  ) async -> Bool {
    while true {
      while changing || leases.values.contains(where: { $0.model == model })
        || summaryReservation != nil
      {
        await withCheckedContinuation { removalWaiters.append($0) }
      }
      guard await stillWanted() else { return false }
      // Asking suspended this actor; claim only if nothing moved meanwhile.
      if !changing && !leases.values.contains(where: { $0.model == model })
        && summaryReservation == nil
      {
        break
      }
    }
    invalidate(model, through: intent)
    changing = true
    if resident == model { await stopResident() }
    return true
  }

  public func endRemoval() async {
    changing = false
    wakeRemovalWaiters()
    await retryDeferredReconfiguration()
  }

  private func wakeRemovalWaiters() {
    let waiters = removalWaiters
    removalWaiters = []
    waiters.forEach { $0.resume() }
    // #4319: every place a transition or a hold ends is also where a summary's drain may end.
    wakeDrainWaitersIfIdle()
  }

  /// Drive the server to `target`, or to nothing when `target` is nil.
  ///
  /// One entry point, because starting and stopping are not independent
  /// operations on a single-process resource — they are two values of one
  /// question, "what should be running now". Expressed as two methods, the
  /// answer depends on which task the runtime happens to schedule first.
  ///
  /// Re-stating the resident model stays idempotent, which is required:
  /// launch, model switch and settings-open all arrive here and must not
  /// restart a working server.
  /// #4319: `reservation` is passed only by the summary that holds the server, to load its
  /// model after the drain. Anyone else's request that would change the process, or start a
  /// different model, while a summary holds the server is deferred like one behind a lease,
  /// and runs when the summary releases it.
  public func transition(
    to request: LocalPolishIntent, intent: Int,
    reservation: LocalPolishSummaryReservation? = nil
  ) async {
    switch request {
    case .idle(let model):
      guard reservation == nil else { return }
      invalidate(model, through: intent)
      await retryDeferredReconfiguration()
    case .run(let target):
      _ = await run(target, intent: intent, reservation: reservation, waitForChange: false)
    }
  }

  func startForDictation(_ target: LocalPolishTarget, intent: Int) async -> StartResult {
    await run(target, intent: intent, reservation: nil, waitForChange: true)
  }

  func isCurrentSelection(_ model: LocalPolishModelID, intent: Int) -> Bool {
    !closedForQuit.withLock { $0 } && intent >= honouredIntent
      && intent > (idleIntents[model] ?? -1)
  }

  private func invalidate(_ model: LocalPolishModelID, through intent: Int) {
    idleIntents[model] = max(idleIntents[model] ?? -1, intent)
    if let pendingRun, pendingRun.target.modelID == model, pendingRun.intent <= intent { self.pendingRun = nil }
    if let replayReply, replayReply.model == model, replayReply.intent <= intent { finishReplay(.deferred) }
  }

  private func run(
    _ target: LocalPolishTarget, intent: Int, reservation: LocalPolishSummaryReservation?,
    waitForChange: Bool
  ) async -> StartResult {
    let model = target.modelID
    if let reservation {
      guard summaryReservation == reservation, !changing, !closedForQuit.withLock({ $0 }) else { return .deferred }
    } else {
      guard !Task.isCancelled, isCurrentSelection(model, intent: intent) else { return .deferred }
      if intent > honouredIntent { discardPendingSelection() }
      honouredIntent = intent
    }
    let changesSpec = residentTarget?.configuration.spec != target.configuration.spec
      || (residentAdapterFellBack && target.retriesAdapterFallback
        && target.configuration.spec.learnedWordAdapterURL != nil)
    var held: Bool { !leases.isEmpty || (summaryReservation != nil && reservation == nil) }
    var summaryNeedsTurn: Bool { reservation == nil && summaryReservation.map { $0.model != model } == true }
    if changing || (held && changesSpec) || summaryNeedsTurn {
      guard reservation == nil else { return .deferred }
      if changing, !held, waitForChange {
        let (results, reply) = AsyncStream<StartResult>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pendingRun = (target, intent)
        replayReply = (model, intent, reply)
        if let observe = pendingStartObserverForTesting { await observe(.queued) }
        for await result in results { return result }
      } else {
        pendingRun = (target, intent)
      }
      return .deferred
    }
    if !changesSpec {
      // Reading the manager can yield. Only a still-current restatement may proceed, and
      // a restatement of a ready process never closes admission or releases another change.
      let event = await manager.currentEvent()
      if changing || summaryNeedsTurn || residentTarget?.configuration.spec != target.configuration.spec {
        return await run(target, intent: intent, reservation: reservation, waitForChange: waitForChange)
      }
      if let reservation, summaryReservation != reservation { return .deferred }
      guard reservation != nil || isCurrentSelection(model, intent: intent) else { return .deferred }
      switch event.lifecycle.state {
      case .ready:
        if reservation == nil { residentIntent = intent }
        return .serving(event)
      case .starting: return .deferred
      default: break
      }
      if held {
        pendingRun = (target, intent)
        return .deferred
      }
    }

    let selectionIntent = reservation == nil ? intent : (resident == model ? residentIntent : -1)
    changing = true
    if changesSpec, resident != nil { await stopResident() }
    var result = StartResult.deferred
    if !closedForQuit.withLock({ $0 }) && (reservation != nil || isCurrentSelection(model, intent: intent)) {
      setResident(model)
      residentTarget = target
      residentIntent = selectionIntent
      var configuration = target.configuration
      configuration.owningProvider = target.provider
      configuration.owningModel = model
      let boot = await manager.startAndReport(configuration: configuration)
      mirrorLifecycle(boot.event, for: model)
      if boot.checkerFailure != nil || configuration.spec.learnedWordAdapterURL != nil {
        recordedCheckerFailures[model] = boot.checkerFailure
      }
      residentAdapterFellBack = boot.checkerFailure != nil && configuration.spec.learnedWordAdapterURL != nil
      switch boot.event.lifecycle.state {
      case .ready: result = .serving(boot.event)
      case .failed: result = .failed(repairable: boot.repairable)
      default: result = .deferred
      }
    }
    changing = false
    wakeRemovalWaiters()
    await retryDeferredReconfiguration()
    guard reservation != nil || isCurrentSelection(model, intent: intent) else { return .deferred }
    return result
  }

  private func stopResident() async {
    guard let resident else { return }
    let stopped = await manager.stop()
    observers[resident]?(stopped)
    setResident(nil)
    residentTarget = nil
    residentAdapterFellBack = false
  }

  private var residentNeedsStop: Bool {
    guard let resident, let idle = idleIntents[resident] else { return false }
    return idle >= residentIntent
  }

  public func retryDeferredReconfiguration() async {
    guard !changing else { return }
    guard summaryReservation == nil, leases.isEmpty else {
      if let pendingRun, pendingRun.intent == replayReply?.intent { finishReplay(.deferred) }
      return
    }
    if let pendingRun {
      self.pendingRun = nil
      if let observe = pendingStartObserverForTesting { await observe(.dequeued) }
      // The task releasing the resource may itself be cancelled. Its successor still owns its run.
      await Task {
        let result = await run(pendingRun.target, intent: pendingRun.intent, reservation: nil, waitForChange: false)
        if replayReply?.intent == pendingRun.intent { finishReplay(result) }
      }.value
    } else if residentNeedsStop {
      changing = true
      await stopResident()
      changing = false
      wakeRemovalWaiters()
      await retryDeferredReconfiguration()
    }
  }

  public func checkerFailureReason(for model: LocalPolishModelID) -> LocalPolishProcessManager
    .CheckerFailureReason?
  {
    recordedCheckerFailures[model]
  }

  /// Health for `model`. Returns red when a DIFFERENT model is resident,
  /// rather than the manager's state — which would describe the other model's
  /// process and read green about the wrong thing.
  /// #4319: nil when an EnviousMeet summary holds the server: the probe is an inference
  /// request and does not run, and there is no verdict to publish. An admitted probe counts as
  /// inference, so a summary's drain waits for it. The startup readiness check (`GET /health`
  /// inside the manager's start) is not a probe and is never held back.
  public func probeHealth(
    _ model: LocalPolishModelID, expecting endpoint: LocalPolishEndpoint? = nil,
    intent: Int? = nil, operation: LocalPolishHealthProbe
  ) async -> EGOneHealth? {
    guard summaryReservation == nil, !Task.isCancelled,
      intent.map({ isCurrentSelection(model, intent: $0) }) ?? true else { return nil }
    guard resident == model else { return .red(reason: "not_running") }
    probesInFlight += 1
    let result = await manager.probeHealth(expecting: endpoint, operation: operation)
    probesInFlight -= 1
    wakeDrainWaitersIfIdle()
    // A probe takes real time. If the user switched during it, this verdict
    // describes a process the asking model no longer owns, and reporting it
    // would put another model's health on this model's row.
    guard resident == model else { return .red(reason: "not_running") }
    if let endpoint, !dictationAdmissionOpenNow(for: model, endpoint: endpoint) { return nil }
    if let intent, !isCurrentSelection(model, intent: intent) { return nil }
    return result
  }

  /// The live endpoint for `model`, or nil when another model holds the
  /// process. A polish request must never be answered by different weights.
  /// #3988: `model`'s lifecycle, including an outstanding outside stop, read
  /// in one manager turn. Another model's stop is never this model's news.
  public func lifecycle(for model: LocalPolishModelID) async -> LocalPolishProcessManager.Lifecycle {
    guard resident == model else { return .stopped }
    let lifecycle = await manager.currentLifecycle()
    guard resident == model else { return .stopped }
    return lifecycle
  }

  /// #3988: a polish attempt's admission and what it meets, as ONE decision.
  /// The manager's snapshot is read first; admission is then decided in this
  /// actor's turn with no suspension in between, so a refusal can never be
  /// paired with evidence from a later moment. The manager checks the
  /// model itself, so another engine's request cannot use up attribution.
  ///
  /// The snapshot can go stale while it is awaited: a process change, an
  /// outside stop or a recovery to ready. Once granted, the lease defers every
  /// further process change, so a granted take always reads the snapshot again
  /// under it and talks to the server it holds. A refusal keeps the first
  /// snapshot. A stop after that second read fails the request like any other.
  public func admitPolish(
    for model: LocalPolishModelID, takeID: String?
  ) async -> (admission: LocalPolishLeaseAdmission, availability: LocalPolishProcessManager.Availability) {
    let availability = await manager.observeAvailability(for: model, claimingFor: takeID)
    let admission = acquireLease(for: model, purpose: .inference)
    guard case .granted = admission else { return (admission, availability) }
    // Endpoint and stop evidence are read again together: an outside stop can
    // still end the held server, and its skip must carry that stop. The same
    // take asking twice keeps its recovery claim.
    return (admission, await manager.observeAvailability(for: model, claimingFor: takeID))
  }

  public func endpoint(for model: LocalPolishModelID) async -> LocalPolishEndpoint? {
    guard resident == model else { return nil }
    let endpoint = await manager.activeEndpoint()
    // The most consequential of the five: handing back an endpoint the asking
    // model no longer owns is the wrong-model polish this whole type exists to
    // prevent, arriving through the door that was supposed to stop it.
    guard resident == model else { return nil }
    return endpoint
  }

  public func reapOrphansIfIdle(binaryPath: String, initiator: LLMProvider? = nil) async {
    await installManagerObserverIfNeeded()
    await manager.reapOrphansIfIdle(binaryPath: binaryPath, initiator: initiator)
  }

  public func setProcessFailureObserver(
    for model: LocalPolishModelID, _ observer: @escaping @Sendable (ChildProcessFailure) -> Void
  ) async {
    failureObservers[model] = observer
    await installManagerObserverIfNeeded()
  }

  func publishFailure(_ failure: ChildProcessFailure) {
    if let model = failure.modelID {
      failureObservers[model]?(failure)
    } else if let provider = failure.provider,
      let observer = failureObservers.first(where: { $0.key.provider == provider })?.value
    {
      // A cleanup sweep names the provider that started it, not a size.
      observer(failure)
    } else {
      // One observer forwards unknown attribution without inventing an owning provider.
      failureObservers.values.first?(failure)
    }
  }

  /// Server-state observation, KEYED BY MODEL.
  ///
  /// `LocalPolishProcessManager.setStateObserver` holds ONE closure, so two runtimes
  /// registering against it meant the second silently replaced the first. That
  /// is an EG-1 REGRESSION, not just a gap in the new model: depending on which
  /// unstructured registration task won, EG-1 could stop receiving state
  /// entirely and sit on "Starting", or receive S1-mini's state and report
  /// health about the wrong process.
  ///
  /// Keying by model fixes the replacement. Gating delivery on residency
  /// fixes the other half: a model that does not hold the process must not be
  /// told the process changed, because the change is not about it.
  public func setStateObserver(
    for model: LocalPolishModelID,
    _ observer: @escaping @Sendable (LocalPolishLifecycleEvent) -> Void
  ) async {
    observers[model] = observer
    // Seed with the caller's OWN truth rather than the manager's state: a model
    // that is not resident is stopped as far as it is concerned, whatever the
    // other one is doing.
    // State and revision come from ONE manager turn, so the seed sorts
    // correctly against any event emitted while this registration awaited.
    let current = await manager.currentEvent()
    // Re-checked after the await for the same reason as the readers above: a
    // switch during registration would seed this model with the other's state.
    observer(
      resident == model
        ? current : LocalPolishLifecycleEvent(lifecycle: .stopped, order: current.order))
    await installManagerObserverIfNeeded()
  }

  /// One closure on the manager, forever, fanning out to whoever is resident.
  /// Re-registering per model is what created the replacement in the first
  /// place, so this installs exactly once.
  private func installManagerObserverIfNeeded() async {
    guard !managerObserverInstalled else { return }
    managerObserverInstalled = true
    await manager.setProcessFailureObserver { [weak self] failure in
      // A fact belongs to the completed lifetime even after a model switch.
      Task { await self?.publishFailure(failure) }
    }
    await manager.setStateObserver { [weak self, observedResident] state in
      // Identity is captured AT EMISSION, not read when the task runs. Reading
      // it later is a real race and it delivers to the wrong model: during an
      // eviction the manager emits `.stopped` for the OUTGOING model, and
      // residency can flip to the incoming one before the queued task executes.
      // The outgoing model's stop would then arrive at the model that just
      // started, telling a live server it is stopped.
      let model = observedResident.withLock { $0 }
      // #4845 LIFE-5: the admission mirror learns a stop at emission, in the manager's own turn,
      // so the overlay's synchronous check before a first render never trusts an endpoint the
      // manager already reported gone while the hop below is still queued.
      if let model { self?.mirrorLifecycleAtEmission(state, for: model) }
      Task { await self?.publish(state, for: model) }
    }
  }

  private func publish(_ state: LocalPolishLifecycleEvent, for model: LocalPolishModelID?) {
    // Both halves matter: the event must belong to a model, and that model must
    // STILL be resident when it lands. A stale event for a model that has since
    // been evicted is not news it can act on.
    guard let model, resident == model else { return }
    mirrorLifecycle(state, for: model)
    guard let observer = observers[model] else { return }
    observer(state)
  }

  /// App quit. Synchronous by necessity: `applicationWillTerminate` cannot await
  /// into an actor, and a `Process` child is NOT killed when its parent exits.
  public nonisolated func terminateForAppQuit() {
    closedForQuit.withLock { $0 = true }
    manager.terminateImmediately()
    Task { await discardPendingSelection() }
  }

  private func discardPendingSelection() {
    finishReplay(.deferred)
    pendingRun = nil
  }

  #if DEBUG
    /// #4319 DEBUG: `model`'s server slots, through the manager's own endpoint. A control
    /// request: no lease, no reservation check, available while a summary holds the server.
    public func observeSlotsForDebug(
      for model: LocalPolishModelID, operation: LocalPolishSlotInspection
    ) async -> EGOneSlotObservation {
      guard resident == model else { return .unavailable }
      let observation = await manager.observeSlotsForDebug(operation: operation)
      guard resident == model else { return .replaced }
      return observation
    }
  #endif

  /// Test seam (#4319): true once a summary's reservation is waiting for earlier requests to
  /// drain, so a test can act inside that window; false at the deadline, so a broken setup
  /// fails by name instead of hanging.
  func awaitDrainWaitForTesting() async -> Bool {
    guard drainWaiters.isEmpty else { return true }
    let watch = UUID()
    await withCheckedContinuation { continuation in
      drainWaitWatchersForTesting.append((watch, continuation))
      Task {
        // deadline-fallback: give up so the test fails by name instead of hanging
        try? await Task.sleep(for: .seconds(20))
        await self.expireDrainWatchForTesting(watch)
      }
    }
    return !drainWaiters.isEmpty
  }

  private func expireDrainWatchForTesting(_ watch: UUID) {
    guard let index = drainWaitWatchersForTesting.firstIndex(where: { $0.id == watch }) else {
      return
    }
    drainWaitWatchersForTesting.remove(at: index).continuation.resume()
  }

  /// Test seam. Reading the resident identity is how a test proves the SWAP
  /// happened rather than proving the coordinator merely returned.
  var residentModelForTesting: LocalPolishModelID? { resident }
}

/// The set of local polish engines the app constructed, so a view can reach the
/// SECOND one (#2649).
///
/// SwiftUI keys `@Environment` by TYPE, and both engines are `LocalPolishRuntime`, so
/// injecting two of them would have the second silently replace the first. This
/// holder gives the settings screen an unambiguous way to ask for a specific
/// engine rather than "the" engine — which is the same mistake the server
/// coordinator exists to prevent, one layer up.
@MainActor
@Observable
public final class LocalPolishRuntimeSet {
  /// EG-1 at its full size: the one EG-1 the app serves until the other sizes have runtimes.
  public let egOne: LocalPolishRuntime
  public let s1Mini: LocalPolishRuntime
  /// Runtimes for further models (the other EG-1 sizes), each with its own identity.
  private let additional: [LocalPolishRuntime]

  /// Every runtime, each exactly once.
  public var all: [LocalPolishRuntime] { [egOne, s1Mini] + additional }

  public init(
    egOne: LocalPolishRuntime, s1Mini: LocalPolishRuntime, additional: [LocalPolishRuntime] = []
  ) {
    self.egOne = egOne
    self.s1Mini = s1Mini
    self.additional = additional
    let identities = ([egOne, s1Mini] + additional).map(\.modelID)
    precondition(
      Set(identities).count == identities.count, "two local polish runtimes serve one model")
  }

  /// The runtime a BUNDLED local provider owns, or `nil` for every provider that has no
  /// server on this Mac.
  ///
  /// #2772: added so a caller that already holds a provider — the file import's frozen run
  /// configuration — can reach its runtime without restating which providers are bundled.
  /// Exhaustive on purpose: a third bundled engine must fail to compile here rather than
  /// fall into a `default:` and silently never start, which is the shape #2649 fixed twice.
  ///
  /// #4473: keyed by model identity, not provider. A size of EG-1 that no runtime here serves
  /// gets `nil`, never another size's runtime.
  @MainActor
  public func runtime(for modelID: LocalPolishModelID) -> LocalPolishRuntime? {
    switch modelID.provider {
    case .egOne, .s1Mini: return all.first { $0.modelID == modelID }
    case .appleIntelligence, .ollama, .openAI, .gemini, .claude, .none: return nil
    }
  }

  // MARK: - #4319: one EnviousMeet summary attempt's hold on the bundled server

  /// The attempt's own token. Only the hold it names can be ended with it, so a stale,
  /// repeated or late release never touches a later attempt.
  public struct SummaryHold: Sendable, Equatable {
    fileprivate let id: UUID
    /// The exact model the attempt holds (#4473).
    public let model: LocalPolishModelID
    public var provider: LLMProvider { model.provider }
  }

  public enum SummaryHoldOutcome: Sendable, Equatable {
    case held(SummaryHold)
    /// A file import holds the server (or another summary does); nothing is held. Wait for a
    /// local turn and ask again.
    case retryLater
    /// The asking task was cancelled while earlier requests drained; nothing is held.
    case cancelled
  }

  private var summaryHold:
    (id: UUID, runtime: LocalPolishRuntime, reservation: LocalPolishSummaryReservation?)?

  /// The bundled model a summary attempt holds (or is draining the server for), or nil. The
  /// settings pin, the dictation clash and the health-probe busy check read this; the
  /// coordinator's reservation is what actually excludes other requests.
  public private(set) var summaryHeldModel: LocalPolishModelID?
  public var summaryHeldProvider: LLMProvider? { summaryHeldModel?.provider }
  /// Moves when an attempt starts holding the server, so a health probe measured across that
  /// moment is discarded (`LocalPolishRuntime.activateAndProbe` compares it before and after).
  public private(set) var summaryAdmissionEpoch = 0

  /// Starts this attempt's hold: the projection is published at once, so dictation sees the
  /// engine busy while earlier requests drain; it is withdrawn if nothing is held.
  public func beginSummaryHold(_ model: LocalPolishModelID) async -> SummaryHoldOutcome {
    guard summaryHold == nil, let runtime = runtime(for: model) else {
      return .retryLater
    }
    let id = UUID()
    summaryHold = (id, runtime, nil)
    summaryHeldModel = model
    summaryAdmissionEpoch &+= 1
    let outcome = await runtime.reserveServerForSummary()
    guard summaryHold?.id == id else {
      // Ended while waiting (cannot happen through this API, but never strand a reservation).
      if case .granted(let reservation) = outcome {
        await runtime.releaseServerReservation(reservation)
      }
      return .cancelled
    }
    switch outcome {
    case .granted(let reservation):
      summaryHold = (id, runtime, reservation)
      return .held(SummaryHold(id: id, model: model))
    case .retryLater:
      summaryHold = nil
      summaryHeldModel = nil
      return .retryLater
    case .cancelled:
      summaryHold = nil
      summaryHeldModel = nil
      return .cancelled
    }
  }

  /// The coordinator reservation behind `hold`, for loading its model; nil for a stale token.
  public func reservation(for hold: SummaryHold) -> LocalPolishSummaryReservation? {
    guard summaryHold?.id == hold.id else { return nil }
    return summaryHold?.reservation
  }

  /// Ends `hold`: the projection goes first (in this main-actor turn), then the server is
  /// released. Never waits for the summary chain or for dictation's engine; restoring the
  /// selected engine is the caller's next step. A stale or repeated call does nothing.
  public func endSummaryHold(_ hold: SummaryHold) async {
    guard let current = summaryHold, current.id == hold.id else { return }
    summaryHold = nil
    summaryHeldModel = nil
    if let reservation = current.reservation {
      await current.runtime.releaseServerReservation(reservation)
    }
  }

  /// #3105: the file import's whole-run hold on its bundled server. Each part
  /// also holds one through its own inference; this one covers the gaps
  /// between parts, so a provider switch or adapter change made mid-import
  /// waits for the run's end instead of landing between two parts.
  private var importHold: (runtime: LocalPolishRuntime, lease: LocalPolishServerLease)?

  /// Takes the import's hold once its server is ready. False when the server
  /// is changing; the caller refuses the local cleanup as for a missing
  /// endpoint.
  public func holdForImport(_ model: LocalPolishModelID) async -> Bool {
    await releaseImportHold()?.value
    guard let runtime = runtime(for: model) else { return false }
    switch await runtime.acquireLocalServerResidency() {
    case .granted(let lease):
      importHold = (runtime, lease)
      return true
    case .changing:
      return false
    }
  }

  /// Takes the current hold synchronously, so a later import's hold can never
  /// be the one this call releases, and returns the release for the caller
  /// to await before reconciling.
  @discardableResult
  public func releaseImportHold() -> Task<Void, Never>? {
    guard let hold = importHold else { return nil }
    importHold = nil
    return Task { await hold.runtime.releaseLocalServerLease(hold.lease) }
  }
}
