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
      if resident != oldValue { admissionMirror.withLock { $0.state = .stopped } }
      mirrorAdmission()
    }
  }
  private var residentTarget: LocalPolishTarget?
  enum StartResult: Sendable {
    case probe(LocalPolishLifecycleEvent)
    case failed(repair: CacheRepairEvidence?)
    case deferred
  }

  enum CacheRepairEvidence: Sendable {
    case admittedLocationMissing
    case failedLaunch(order: Int)
  }

  private enum HandoffPhase {
    case start
    case probe(LocalPolishLifecycleEvent)
  }

  private struct PendingRun {
    let target: LocalPolishTarget
    let intent: Int
    let canRepair: Bool
    var phase: HandoffPhase = .start
  }
  private var pendingRun: PendingRun?
  /// A refresh that lands during physical startup can take over its result. Once displaced
  /// by another spec or deselection, this attempt can never rejoin a later A→B→A selection.
  private var refreshCanInheritStart = false
  // The original activation can still be waiting after the drain has taken its run.
  private struct ReplayReply {
    let model: LocalPolishModelID
    let intent: Int
    let continuation: AsyncStream<StartResult>.Continuation
    let onHold: @Sendable () -> Void
  }
  private var replayReply: ReplayReply?

  /// One validation pass for an overlapping chain of equivalent selections. A refresh may own
  /// the retry, but cannot renew the allowance while its predecessor's repair is still draining
  /// or its own retry is waiting. A later, independent activation can try again.
  private struct CacheRepair {
    let model: LocalPolishModelID
    let target: LocalPolishTarget?
    let startedBy: Int
    var selectionIntent: Int
    var readingFiles = true
    var selectionFinished = false
  }
  private var cacheRepair: CacheRepair?

  enum CacheRepairAdmission { case stale, spent, granted }

  func claimCacheRepair(
    _ model: LocalPolishModelID, intent: Int, evidence: CacheRepairEvidence
  ) async -> CacheRepairAdmission {
    if case .failedLaunch(let order) = evidence {
      let current = await manager.currentEvent()
      // A reserved summary can replace this launch without changing the selection stamp.
      // The exact failed launch has to survive until the claim, not just the startup reply.
      guard resident == model, !isChangingModel(model), current.order == order,
        case .failed = current.lifecycle.state,
        admissionMirror.withLock({ $0.order == order })
      else { return .stale }
    }
    guard ownsSelection(model, intent: intent) else { return .stale }
    guard cacheRepair == nil else { return .spent }
    cacheRepair = CacheRepair(
      model: model, target: resident == model ? residentTarget : nil,
      startedBy: intent, selectionIntent: intent)
    return .granted
  }

  func cacheRepairReadFinished(intent: Int, admitted: Bool?) async {
    guard let repair = cacheRepair, repair.startedBy == intent else { return }
    if admitted == nil {
      // A deselection beat the file read. No repair has been spent.
      cacheRepair = nil
    } else {
      cacheRepair?.readingFiles = false
      if admitted == false, pendingRun?.intent == repair.selectionIntent {
        pendingRun = nil
        finishReplay(.failed(repair: nil))
      }
      clearFinishedCacheRepair()
    }
    // A refresh that superseded the original waiter may now own the one repaired retry.
    await retryDeferredReconfiguration()
  }

  private func waitsForCacheRepair(_ intent: Int) -> Bool {
    cacheRepair?.selectionIntent == intent && cacheRepair?.readingFiles == true
  }

  func dictationSelectionFinished(intent: Int) {
    intentClock.withLock { $0.activations[intent] = nil }
    if cacheRepair?.selectionIntent == intent { cacheRepair?.selectionFinished = true }
    clearFinishedCacheRepair()
  }

  private func clearFinishedCacheRepair() {
    guard let repair = cacheRepair, !repair.readingFiles, repair.selectionFinished else { return }
    // A refresh enters before it checks installation or prepares a launch. Hold
    // the spent allowance until that caller either adopts it or exits preparation.
    let hasLaterRefresh = intentClock.withLock { clock in
      clock.activations.contains { $0.key > repair.selectionIntent && $0.value == repair.model }
    }
    if !hasLaterRefresh { cacheRepair = nil }
  }

  /// Run in the same turn that accepts the new selection, before retiring the older observer.
  private func transferCacheRepair(
    to model: LocalPolishModelID, target: LocalPolishTarget?, intent: Int
  ) {
    guard let repair = cacheRepair else { return }
    guard repair.model == model,
      target.map({ new in repair.target.map { sameModelFiles($0, new) } ?? true }) ?? true
    else {
      cacheRepair = nil
      return
    }
    cacheRepair?.selectionIntent = intent
    cacheRepair?.selectionFinished = false
  }

  private func sameModelFiles(_ lhs: LocalPolishTarget, _ rhs: LocalPolishTarget) -> Bool {
    let previous = lhs.configuration.spec
    let next = rhs.configuration.spec
    return previous.artifactIdentity == next.artifactIdentity && previous.modelURL == next.modelURL
      && previous.draftArtifactIdentity == next.draftArtifactIdentity
      && previous.draftModelURL == next.draftModelURL
  }

  private func finishReplay(_ result: StartResult) {
    replayReply?.continuation.yield(result)
    replayReply?.continuation.finish()
    replayReply = nil
  }

  private var residentIntent = 0
  private var residentStopIntent: Int?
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
  private var drainWaitWatchersForTesting:
    [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
  private enum TransitionInFlight {
    case process
    case removing(LocalPolishModelID)
  }

  private var transitionInFlight: TransitionInFlight? { didSet { mirrorAdmission() } }
  private var changing: Bool { transitionInFlight != nil }

  private func isChangingModel(_ model: LocalPolishModelID) -> Bool {
    switch transitionInFlight {
    case .process: return true
    case .removing(let removing): return removing == model
    case nil: return false
    }
  }

  /// #4845: a non-isolated copy of the three facts dictation admission decides on (resident,
  /// changing, summary reservation), written in the same actor turn as each change, so a
  /// synchronous main-actor check (the overlay's question just before a first render) reads the
  /// coordinator's own answer instead of a runtime's display copy.
  private nonisolated let admissionMirror = OSAllocatedUnfairLock<
    (
      resident: LocalPolishModelID?, changing: Bool, reserved: Bool,
      state: LocalPolishProcessManager.ServerState, order: Int, selection: Int?, latestIntent: Int
    )
  >(initialState: (nil, false, false, .stopped, -1, nil, 0))

  private func mirrorAdmission() {
    let (model, isChanging, reserved) = (resident, changing, summaryReservation != nil)
    let selection = model.flatMap {
      isCurrentSelection($0, intent: honouredIntent) ? honouredIntent : nil
    }
    let latest = honouredIntent
    admissionMirror.withLock {
      $0.latestIntent = latest
      $0.selection = selection
      $0.resident = model
      $0.changing = isChanging
      $0.reserved = reserved
    }
    wakeSelectionProbe()
  }

  /// The serving endpoint, from the manager's own lifecycle events in their emission order (the
  /// lifecycle owner), applied BEFORE any runtime hears the event. A late, older event never
  /// overwrites a newer one.
  private func mirrorLifecycle(_ event: LocalPolishLifecycleEvent, for model: LocalPolishModelID) {
    guard resident == model else { return }
    admissionMirror.withLock {
      guard event.order >= $0.order else { return }
      $0.order = event.order
      $0.state = event.lifecycle.state
    }
    wakeSelectionProbe()
  }

  /// The same endpoint update as `mirrorLifecycle`, applied from the manager's callback at
  /// emission. The mirror's own resident (written in the actor turn of every residency change)
  /// stands in for the actor's; emission order keeps the actor's later copy of the same event
  /// from undoing a newer one.
  private nonisolated func mirrorLifecycleAtEmission(
    _ event: LocalPolishLifecycleEvent, for model: LocalPolishModelID
  ) {
    admissionMirror.withLock {
      guard $0.resident == model, event.order >= $0.order else { return }
      $0.order = event.order
      $0.state = event.lifecycle.state
    }
  }

  /// #4845: whether a dictation polish for `model` would be admitted on `endpoint` right now
  /// (resident, not changing, no summary holding the server, and `endpoint` the one serving),
  /// readable without a hop.
  public nonisolated func dictationAdmissionOpenNow(
    for model: LocalPolishModelID, endpoint: LocalPolishEndpoint, intent: Int? = nil
  ) -> Bool {
    !closedForQuit.withLock({ $0 })
      && admissionMirror.withLock {
        $0.resident == model && $0.state == .ready(endpoint) && !$0.changing && !$0.reserved
          && (intent == nil || $0.selection == intent)
      }
  }
  enum ProbeAdmission {
    case open
    case held
    case unavailable
  }

  /// Decide whether the exact endpoint can still be checked using a single snapshot.
  /// A hold can postpone a probe. It cannot keep a vanished endpoint alive.
  /// Process changes close inference admission separately. A removal on another model
  /// leaves a completed verdict for this live endpoint valid.
  nonisolated func probeAdmission(
    for model: LocalPolishModelID, endpoint: LocalPolishEndpoint, intent: Int?
  ) -> ProbeAdmission {
    guard !closedForQuit.withLock({ $0 }) else { return .unavailable }
    return admissionMirror.withLock {
      guard $0.resident == model, $0.state == .ready(endpoint),
        intent == nil || $0.selection == intent
      else { return .unavailable }
      return $0.reserved ? .held : .open
    }
  }

  nonisolated func canPublishStartupFailure(for model: LocalPolishModelID, intent: Int) -> Bool {
    !closedForQuit.withLock({ $0 })
      && admissionMirror.withLock {
        guard $0.latestIntent <= intent else { return false }
        switch $0.state {
        case .ready, .starting: return $0.resident != model
        case .stopped, .failed, .pausedForMemoryPressure, .stoppedOutside: return true
        }
      }
  }

  private enum SelectedProbeTarget: Equatable {
    case waiting
    case serving(LocalPolishEndpoint)
    case unavailable
  }

  /// Only a live hold or an active recovery can postpone an owed check.
  /// A terminal stop ends the check, including intentional memory pressure relief.
  private func selectedProbeTarget(_ model: LocalPolishModelID, intent: Int) -> SelectedProbeTarget
  {
    guard ownsSelection(model, intent: intent), !Task.isCancelled else { return .unavailable }
    return admissionMirror.withLock {
      guard $0.resident == model else { return .unavailable }
      switch $0.state {
      case .ready(let endpoint): return $0.reserved || $0.changing ? .waiting : .serving(endpoint)
      case .starting: return .waiting
      case .stopped, .failed, .pausedForMemoryPressure, .stoppedOutside: return .unavailable
      }
    }
  }

  private struct WaitingSelectionProbe {
    let model: LocalPolishModelID
    let intent: Int
    let resume: CheckedContinuation<Void, Never>
  }
  private var waitingSelectionProbe: WaitingSelectionProbe?

  /// Used by the owned activation after a probe is refused by a newly arrived hold.
  /// Admission is tried again when release, supersession, or quit wakes the waiter.
  func waitForSelectionProbe(
    _ model: LocalPolishModelID, intent: Int, onWaiting: (@Sendable () -> Void)? = nil
  ) async {
    guard selectedProbeTarget(model, intent: intent) == .waiting else { return }
    await withCheckedContinuation { continuation in
      waitingSelectionProbe?.resume.resume()
      waitingSelectionProbe = WaitingSelectionProbe(
        model: model, intent: intent, resume: continuation)
      onWaiting?()
    }
  }

  private func wakeSelectionProbe() {
    guard let waiter = waitingSelectionProbe,
      selectedProbeTarget(waiter.model, intent: waiter.intent) != .waiting
    else { return }
    waitingSelectionProbe = nil
    waiter.resume.resume()
  }

  private var removalWaiters: [CheckedContinuation<Void, Never>] = []
  /// #3105: per engine, because each local engine boots its own checker adapter
  /// and one engine's fallback must not describe the other's.
  private var recordedCheckerFailures:
    [LocalPolishModelID: LocalPolishProcessManager.CheckerFailureReason] = [:]
  /// The resident process was asked for an adapter and runs the bare base.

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
  private struct IntentClock: Sendable {
    var stamp = 0
    var activations: [Int: LocalPolishModelID] = [:]
    var checkerAvailability: (model: LocalPolishModelID, intent: Int)?
  }
  private nonisolated let intentClock = OSAllocatedUnfairLock(initialState: IntentClock())
  private struct AcceptedSelection {
    let model: LocalPolishModelID
    let firstIntent: Int
    var adapterRetry: LocalPolishLaunchSpec?
  }
  private var acceptedSelection: AcceptedSelection?
  private var honouredIntent = 0 { didSet { mirrorAdmission() } }

  /// Claim the next intent stamp. Synchronous and callable from any isolation,
  /// so a main-actor caller can stamp its request in the order the user made
  /// it and hand that stamp to whatever task carries it out.
  public nonisolated func claimIntent() -> Int {
    intentClock.withLock {
      $0.stamp += 1
      return $0.stamp
    }
  }

  nonisolated func claimActivationIntent(
    for model: LocalPolishModelID, retriesAdapterFallback: Bool = false
  ) -> Int {
    intentClock.withLock {
      $0.stamp += 1
      $0.activations[$0.stamp] = model
      if retriesAdapterFallback {
        $0.checkerAvailability = (model, $0.stamp)
      } else if $0.checkerAvailability?.model != model {
        $0.checkerAvailability = nil
      }
      return $0.stamp
    }
  }

  /// One writer for both, so the mirror cannot drift from the field it mirrors.
  private func setResident(_ model: LocalPolishModelID?) {
    resident = model
    observedResident.withLock { $0 = model }
  }

  enum PendingStartPhase: Sendable { case queued, dequeued }
  private var pendingStartObserverForTesting: (@Sendable (PendingStartPhase) async -> Void)?
  func observePendingStartsForTesting(
    _ observe: @escaping @Sendable (PendingStartPhase) async -> Void
  ) {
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
  public func reserveForSummary(_ model: LocalPolishModelID) async -> LocalPolishReservationOutcome
  {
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
      // A second summary may have released while the first drain was still active.
      await self.retryDeferredReconfiguration()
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
    transitionInFlight = .removing(model)
    if resident == model { await stopResident() }
    return true
  }

  public func endRemoval() async {
    transitionInFlight = nil
    wakeRemovalWaiters()
    await retryDeferredReconfiguration()
    notifyReleased()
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
      _ = await run(target, intent: intent, reservation: reservation, canRepair: false, onHold: nil)
    }
  }

  func startForDictation(
    _ target: LocalPolishTarget, intent: Int, canRepair: Bool,
    onHold: @escaping @Sendable () -> Void
  ) async -> StartResult {
    await run(target, intent: intent, reservation: nil, canRepair: canRepair, onHold: onHold)
  }

  /// A current selection can reuse a live helper or ask for repair without a
  /// launch configuration if the files cannot supply one.
  func acceptSelectionWithoutLaunch(_ model: LocalPolishModelID, intent: Int) -> Bool {
    guard isCurrentSelection(model, intent: intent) else { return false }
    if intent > honouredIntent {
      refreshCanInheritStart = false
      transferCacheRepair(to: model, target: nil, intent: intent)
      discardPendingSelection()
      acceptSelection(model, intent: intent)
    }
    return true
  }

  /// Cache admission is needed to load weights. A refresh can still check the live
  /// helper when those files are no longer available for another launch.
  func reuseResidentSelection(_ model: LocalPolishModelID, intent: Int) async -> StartResult? {
    guard isCurrentSelection(model, intent: intent) else { return .deferred }
    guard resident == model else { return nil }
    let event = await manager.currentEvent()
    guard isCurrentSelection(model, intent: intent) else { return .deferred }
    guard resident == model else { return nil }
    switch event.lifecycle.state {
    case .starting where changing:
      // A selected startup already owns its failure and any repair. With no admitted
      // files, this refresh can wait for that operation without taking it over.
      return .deferred
    case .ready, .starting:
      guard acceptSelectionWithoutLaunch(model, intent: intent) else { return .deferred }
      residentIntent = intent
      return .probe(event)
    default:
      return nil
    }
  }

  func ownsSelection(_ model: LocalPolishModelID, intent: Int) -> Bool {
    intent == honouredIntent && isCurrentSelection(model, intent: intent)
  }

  private func isCurrentSelection(_ model: LocalPolishModelID, intent: Int) -> Bool {
    !closedForQuit.withLock { $0 } && intent >= honouredIntent
      && intent > (idleIntents[model] ?? -1)
  }

  /// Equivalent refreshes can share an inference only while the selection is continuous.
  private func acceptSelection(
    _ model: LocalPolishModelID, intent: Int, target: LocalPolishTarget? = nil
  ) {
    if acceptedSelection?.model != model {
      acceptedSelection = AcceptedSelection(model: model, firstIntent: intent)
    }
    let checkerBecameAvailable = intentClock.withLock { clock in
      guard let availability = clock.checkerAvailability, availability.intent <= intent,
        availability.model != model || target != nil
      else { return false }
      clock.checkerAvailability = nil
      return availability.model == model
    }
    if let target {
      let spec = target.configuration.spec
      if target.retriesAdapterFallback || checkerBecameAvailable, spec.learnedWordAdapterURL != nil
      {
        acceptedSelection?.adapterRetry = spec
      } else if acceptedSelection?.adapterRetry != spec {
        acceptedSelection?.adapterRetry = nil
      }
    }
    honouredIntent = intent
  }

  private func invalidate(_ model: LocalPolishModelID, through intent: Int) {
    idleIntents[model] = max(idleIntents[model] ?? -1, intent)
    intentClock.withLock { clock in
      if let availability = clock.checkerAvailability,
        availability.model == model, availability.intent <= intent
      {
        clock.checkerAvailability = nil
      }
    }
    if acceptedSelection?.model == model, intent >= honouredIntent { acceptedSelection = nil }
    if resident == model, intent >= residentIntent {
      // A stop belongs to this residency. The logical invalidation above also applies
      // to delayed activations, including ones that never obtained the helper.
      residentStopIntent = max(residentStopIntent ?? -1, intent)
      refreshCanInheritStart = false
    }
    if let cacheRepair, cacheRepair.model == model, cacheRepair.selectionIntent <= intent {
      self.cacheRepair = nil
    }
    if let pendingRun, pendingRun.target.modelID == model, pendingRun.intent <= intent {
      self.pendingRun = nil
    }
    if let replayReply, replayReply.model == model, replayReply.intent <= intent {
      finishReplay(.deferred)
    }
  }

  private func run(
    _ target: LocalPolishTarget, intent: Int, reservation: LocalPolishSummaryReservation?,
    canRepair: Bool, onHold: (@Sendable () -> Void)?
  ) async -> StartResult {
    let model = target.modelID
    if let reservation {
      guard summaryReservation == reservation, !changing, !closedForQuit.withLock({ $0 }) else {
        return .deferred
      }
    } else {
      guard !Task.isCancelled, isCurrentSelection(model, intent: intent) else { return .deferred }
      if intent > honouredIntent {
        if let current = residentTarget, !sameStart(current, target) {
          refreshCanInheritStart = false
        }
        transferCacheRepair(to: model, target: target, intent: intent)
        discardPendingSelection()
        acceptSelection(model, intent: intent, target: target)
      }
    }
    var changesProcess = residentTarget?.configuration.spec != target.configuration.spec
    var held: Bool { !leases.isEmpty || (summaryReservation != nil && reservation == nil) }
    var summaryNeedsTurn: Bool {
      reservation == nil && summaryReservation.map { $0.model != model } == true
    }
    let preparingRepair = reservation == nil && waitsForCacheRepair(intent)
    if changing || (held && changesProcess) || summaryNeedsTurn || preparingRepair {
      guard reservation == nil else { return .deferred }
      return await deferRun(
        target, intent: intent, canRepair: canRepair, held: held, onHold: onHold)
    }
    if !changesProcess {
      // The selection already owns this resident. An older idle can arrive during the
      // manager read, so record the selection first without closing admission.
      if reservation == nil { residentIntent = intent }
      let live = await manager.liveStartReport()
      if changing || summaryNeedsTurn
        || residentTarget?.configuration.spec != target.configuration.spec
      {
        return await run(
          target, intent: intent, reservation: reservation, canRepair: canRepair, onHold: onHold)
      }
      if let reservation, summaryReservation != reservation { return .deferred }
      guard reservation != nil || isCurrentSelection(model, intent: intent) else {
        return .deferred
      }
      recordCheckerState(live.checkerFailure, target: target)
      changesProcess =
        live.checkerFailure != nil
        && (reservation == nil
          ? acceptedSelection?.adapterRetry == target.configuration.spec
          : target.retriesAdapterFallback && target.configuration.spec.learnedWordAdapterURL != nil)
      if !changesProcess {
        switch live.event.lifecycle.state {
        case .ready, .starting:
          if reservation == nil { acceptedSelection?.adapterRetry = nil }
          return .probe(live.event)
        default: break
        }
      }
      if held {
        return await deferRun(
          target, intent: intent, canRepair: canRepair, held: true, onHold: onHold)
      }
    }

    // A summary may borrow a new model without changing the accepted dictation selection.
    // Older stop requests still precede that new residency.
    let summaryReusesResidency = reservation != nil && resident == model
    let selectionIntent = summaryReusesResidency ? residentIntent : intent
    transitionInFlight = .process
    let priorStop = changesProcess && resident != nil ? await stopResident() : nil
    var result = StartResult.deferred
    if !closedForQuit.withLock({ $0 })
      && (reservation != nil || isCurrentSelection(model, intent: intent))
    {
      if reservation == nil { acceptedSelection?.adapterRetry = nil }
      setResident(model)
      residentTarget = target
      residentIntent = selectionIntent
      if summaryReusesResidency, let priorStop { residentStopIntent = priorStop }
      var configuration = target.configuration
      configuration.owningProvider = target.provider
      configuration.owningModel = model
      refreshCanInheritStart = reservation == nil
      let boot = await manager.startAndReport(configuration: configuration)
      mirrorLifecycle(boot.event, for: model)
      recordCheckerState(boot.checkerFailure, target: target)
      switch boot.event.lifecycle.state {
      case .ready, .starting: result = .probe(boot.event)
      case .failed:
        result = .failed(
          repair: canRepair && boot.repairable ? .failedLaunch(order: boot.event.order) : nil)
      default: result = .deferred
      }
      if refreshCanInheritStart, let pendingRun, let replayReply,
        pendingRun.intent == replayReply.intent, sameStart(pendingRun.target, target),
        boot.checkerFailure == nil || acceptedSelection?.adapterRetry != target.configuration.spec,
        ownsSelection(model, intent: pendingRun.intent)
      {
        acceptedSelection?.adapterRetry = nil
        residentIntent = pendingRun.intent
        self.pendingRun = nil
        settleReplay(result, for: pendingRun)
      }
      refreshCanInheritStart = false
    }
    transitionInFlight = nil
    wakeRemovalWaiters()
    await retryDeferredReconfiguration()
    guard reservation != nil || isCurrentSelection(model, intent: intent) else { return .deferred }
    return result
  }

  private func recordCheckerState(
    _ failure: LocalPolishProcessManager.CheckerFailureReason?, target: LocalPolishTarget
  ) {
    if failure != nil || target.configuration.spec.learnedWordAdapterURL != nil {
      recordedCheckerFailures[target.modelID] = failure
    }
  }

  private func sameStart(_ lhs: LocalPolishTarget, _ rhs: LocalPolishTarget) -> Bool {
    lhs.configuration.spec == rhs.configuration.spec
      && lhs.retriesAdapterFallback == rhs.retriesAdapterFallback
  }

  private func deferRun(
    _ target: LocalPolishTarget, intent: Int, canRepair: Bool, held: Bool,
    onHold: (@Sendable () -> Void)?
  ) async -> StartResult {
    guard ownsSelection(target.modelID, intent: intent) else { return .deferred }
    pendingRun = PendingRun(target: target, intent: intent, canRepair: canRepair)
    guard let onHold else {
      if held, replayReply?.intent == intent { replayReply?.onHold() }
      return .deferred
    }
    let (results, reply) = AsyncStream<StartResult>.makeStream(bufferingPolicy: .bufferingOldest(1))
    replayReply = ReplayReply(
      model: target.modelID, intent: intent, continuation: reply, onHold: onHold)
    if held { onHold() }
    if let observe = pendingStartObserverForTesting { await observe(.queued) }
    for await result in results { return result }
    return .deferred
  }

  @discardableResult
  private func stopResident() async -> Int? {
    guard let resident else { return nil }
    let stopped = await manager.stop()
    observers[resident]?(stopped)
    setResident(nil)
    residentTarget = nil
    let retiredStop = residentStopIntent
    residentStopIntent = nil
    return retiredStop
  }

  private var residentNeedsStop: Bool {
    guard let residentStopIntent else { return false }
    return residentStopIntent >= residentIntent
  }

  public func retryDeferredReconfiguration() async {
    guard !changing else { return }
    guard summaryReservation == nil, leases.isEmpty else {
      if let pendingRun, pendingRun.intent == replayReply?.intent { replayReply?.onHold() }
      return
    }
    if let pendingRun {
      guard !waitsForCacheRepair(pendingRun.intent) else { return }
      self.pendingRun = nil
      if let observe = pendingStartObserverForTesting { await observe(.dequeued) }
      // The task releasing the resource may itself be cancelled. Its successor still owns its run.
      await Task {
        let result = await resume(pendingRun)
        // A new hold or change may have deferred this exact run again.
        if replayReply?.intent == pendingRun.intent, self.pendingRun?.intent != pendingRun.intent {
          settleReplay(result, for: pendingRun)
        }
      }.value
    } else if residentNeedsStop {
      transitionInFlight = .process
      await stopResident()
      transitionInFlight = nil
      wakeRemovalWaiters()
      await retryDeferredReconfiguration()
    }
  }

  /// Resume the next unfinished phase. A hold can take the helper without replacing it.
  /// If it did replace the helper, reconcile the requested model again. The adapter retry
  /// was already spent by the completed start and need not be requested again.
  private func resume(_ run: PendingRun) async -> StartResult {
    let target = run.target
    guard ownsSelection(target.modelID, intent: run.intent) else { return .deferred }
    if case .probe(let started) = run.phase {
      if admissionMirror.withLock({ $0.state == .pausedForMemoryPressure }) { return .deferred }
      if residentTarget?.configuration.spec == target.configuration.spec {
        // The holder never displaced this configuration. A probe may wait for its
        // recovery, but it cannot restart it after a terminal stop.
        return selectedProbeTarget(target.modelID, intent: run.intent) == .unavailable
          ? .deferred : .probe(started)
      }
      let restore = LocalPolishTarget(configuration: target.configuration)
      return await self.run(
        restore, intent: run.intent, reservation: nil,
        canRepair: run.canRepair, onHold: nil)
    }
    return await self.run(
      target, intent: run.intent, reservation: nil,
      canRepair: run.canRepair, onHold: nil)
  }

  /// Both a replayed startup and an inherited startup owe the same probe. Carry the
  /// completed phase across the hold so releasing it cannot repeat the launch.
  private func settleReplay(_ result: StartResult, for run: PendingRun) {
    if case .probe(let event) = result, summaryReservation != nil || !leases.isEmpty {
      var suspended = run
      suspended.phase = .probe(event)
      pendingRun = suspended
      replayReply?.onHold()
      return
    }
    finishReplay(result)
  }

  public func checkerFailureReason(for model: LocalPolishModelID) -> LocalPolishProcessManager
    .CheckerFailureReason?
  {
    recordedCheckerFailures[model]
  }

  enum SelectionProbeAttempt: Sendable {
    case waiting
    case retry
    case busy(LocalPolishEndpoint)
    case unavailable
    case measured(LocalPolishLifecycleEvent, EGOneHealth)
  }

  /// Admission and the holder's drain use the same inference count. The manager
  /// resolves the serving launch and stamps the verdict with the one it checked.
  func attemptSelectionProbe(
    _ model: LocalPolishModelID, intent: Int, engineBusy: Bool, epoch: Int? = nil,
    downloadID: UUID? = nil, operation: @escaping LocalPolishHealthProbe
  ) async -> SelectionProbeAttempt {
    switch selectedProbeTarget(model, intent: intent) {
    case .waiting: return .waiting
    case .unavailable: return .unavailable
    case .serving(let endpoint):
      if engineBusy { return .busy(endpoint) }
    }
    guard let selection = acceptedSelection?.firstIntent else { return .unavailable }

    probesInFlight += 1
    defer {
      probesInFlight -= 1
      wakeDrainWaitersIfIdle()
    }
    switch await manager.admitServingProbe(
      for: model, selection: selection, epoch: epoch, downloadID: downloadID,
      operation: operation)
    {
    case .unavailable: return .unavailable
    case .recovering:
      return resumeSelectionProbe(model, intent: intent)
    case .draining(let work):
      _ = await work.value
      return resumeSelectionProbe(model, intent: intent)
    case .admitted(let event, let work):
      let result = await work.value
      guard case .ready(let endpoint) = event.lifecycle.state else { return .unavailable }
      switch probeAdmission(for: model, endpoint: endpoint, intent: intent) {
      case .open: return .measured(event, result)
      case .held: return .waiting
      case .unavailable: return resumeSelectionProbe(model, intent: intent)
      }
    }
  }

  /// An ended launch cannot report health for its replacement. Keep the check
  /// owed only while the same selection has a serving or recovering helper.
  private func resumeSelectionProbe(
    _ model: LocalPolishModelID, intent: Int
  ) -> SelectionProbeAttempt {
    switch selectedProbeTarget(model, intent: intent) {
    case .waiting: return .waiting
    case .serving: return .retry
    case .unavailable: return .unavailable
    }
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
      intent.map({ isCurrentSelection(model, intent: $0) }) ?? true
    else { return nil }
    guard resident == model else { return .red(reason: "not_running") }
    probesInFlight += 1
    let result = await manager.probeHealth(expecting: endpoint, operation: operation)
    probesInFlight -= 1
    wakeDrainWaitersIfIdle()
    // A probe takes real time. If the user switched during it, this verdict
    // describes a process the asking model no longer owns, and reporting it
    // would put another model's health on this model's row.
    guard resident == model else { return .red(reason: "not_running") }
    if let endpoint, probeAdmission(for: model, endpoint: endpoint, intent: intent) != .open {
      return nil
    }
    if let intent, !isCurrentSelection(model, intent: intent) { return nil }
    return result
  }

  /// The live endpoint for `model`, or nil when another model holds the
  /// process. A polish request must never be answered by different weights.
  /// #3988: `model`'s lifecycle, including an outstanding outside stop, read
  /// in one manager turn. Another model's stop is never this model's news.
  public func lifecycle(for model: LocalPolishModelID) async -> LocalPolishProcessManager.Lifecycle
  {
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
  ) async -> (
    admission: LocalPolishLeaseAdmission, availability: LocalPolishProcessManager.Availability
  ) {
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
    Task { await finishQuit() }
  }

  private func finishQuit() {
    discardPendingSelection()
    wakeSelectionProbe()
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
    case .appleIntelligence, .ollama, .openAI, .gemini, .claude, .egM, .none: return nil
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
  /// Moves when an attempt earns the summary reservation. The earlier UI projection can
  /// be cancelled without ever running summary work, which leaves prior probes valid.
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
      summaryAdmissionEpoch &+= 1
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
