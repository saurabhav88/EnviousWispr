import Foundation
import os

/// Every audio-unit lifecycle call, off the main actor (#4601 §3.1, #4934).
///
/// A third-party audio driver or `coreaudiod` can stop answering an AUHAL call
/// (`AudioOutputUnitStart`, `AudioOutputUnitStop`, `AudioComponentInstanceDispose`, a HAL
/// property read): the call blocks in `mach_msg` with no timeout and no way to cancel it.
///
/// Two serial queues share one `OSAllocatedUnfairLock<State>`:
/// - `queue` runs `.open` and `.read(_)` jobs.
/// - `retireQueue` runs `.retire` jobs independently so a stuck release (> 1.0 s) does not wedge
///   subsequent dictation starts or probes while healthy releases (<= 1.0 s) remain sequential via
///   an age-based 1.0 s grace window.
/// - Unit capacity is bounded across ALL unit states (allocating, in-transit, committed, retiring,
///   and permanently unretired) at `maxUnretiredUnits = 4` using a single `UnitSlotToken` per
///   allocating open. Tokenless test retire jobs consume 0 slots.
/// - `OpenLease` owns handoff claim and lease transfer atomically under `state.withLock`, so
///   MainActor abandonment and worker late disposal never race across split locks.
/// - `retireAndWait(deadline:)` is a cutoff barrier over all outstanding opens, in-transit leases,
///   and deferred/queued/running retires snapshotted under one lock.
package final class AudioUnitLane: Sendable {
  /// Why an admission was refused as `.wedged`.
  package enum WedgeReason: Sendable, Equatable {
    /// A running `.open` or `.read` on `queue` exceeded its operation limit.
    case openQueueWedged
    /// All `maxUnretiredUnits` unit slots are occupied; a new allocation cannot be admitted.
    case retireCapReached
  }

  /// What a caller gets. `.timedOut`, `.wedged` and `.abandoned` mean "no answer", never "nothing".
  package enum Outcome<Value: Sendable>: Sendable {
    case value(Value)
    /// The caller's deadline passed first.
    case timedOut
    /// Refused at admission: either `queue` is wedged or the unit safety cap was reached.
    case wedged(WedgeReason)
    /// The caller was cancelled or its attempt was abandoned.
    case abandoned
  }

  /// Which operation a job is, for the DEBUG stall and for hooks.
  package enum Operation: Equatable, Sendable {
    case open
    case retire
    case read(String)
  }

  /// #4934: open outcome recorded on slow `microphone_start` recoveries.
  package enum OpenOutcome: String, Sendable, Equatable {
    case opened
    case failed
  }

  /// #4934: native diagnostic details attached to slow-operation `recovered` telemetry.
  package struct RecoveryDetail: Sendable, Equatable {
    package var stopStatus: Int32?
    package var uninitializeStatus: Int32?
    package var disposeStatus: Int32?
    package var skippedDispose: Bool
    package var openOutcome: OpenOutcome?
    package var openStep: String?
    package var openStatus: Int32?

    package init(
      stopStatus: Int32? = nil,
      uninitializeStatus: Int32? = nil,
      disposeStatus: Int32? = nil,
      skippedDispose: Bool = false,
      openOutcome: OpenOutcome? = nil,
      openStep: String? = nil,
      openStatus: Int32? = nil
    ) {
      self.stopStatus = stopStatus
      self.uninitializeStatus = uninitializeStatus
      self.disposeStatus = disposeStatus
      self.skippedDispose = skippedDispose
      self.openOutcome = openOutcome
      self.openStep = openStep
      self.openStatus = openStatus
    }
  }

  /// Opaque token representing ONE reserved unit slot across open -> in-transit -> commit -> retire.
  /// Mutable `consumed` is touched ONLY under `AudioUnitLane.state.withLock`.
  package final class UnitSlotToken: @unchecked Sendable {
    fileprivate let laneID: ObjectIdentifier
    fileprivate var consumed = false

    fileprivate init(laneID: ObjectIdentifier) {
      self.laneID = laneID
    }
  }

  /// Lane-owned handoff & unit-slot lease for one `.open` job (#4934).
  /// All mutable fields are touched ONLY under `AudioUnitLane.state.withLock`, eliminating split
  /// handoff locks between MainActor abandonment and lane late disposal.
  package final class OpenLease: @unchecked Sendable {
    /// Retirement payload staged when a native open produced a unit.
    package struct StagedUnit: Sendable {
      package let deferVia: (@Sendable (@escaping @Sendable () -> Void) -> Void)?
      package let retireWork: @Sendable (ReleaseProgress) -> Void

      package init(
        deferVia: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        retireWork: @escaping @Sendable (ReleaseProgress) -> Void
      ) {
        self.deferVia = deferVia
        self.retireWork = retireWork
      }
    }

    fileprivate enum Phase {
      case openInProgress
      case inTransit(StagedUnit)
      case committed
      case retired
      case releasedNoAllocation
    }

    package let openJobID: UInt64
    fileprivate let laneID: ObjectIdentifier
    fileprivate var slotToken: UnitSlotToken?
    fileprivate var phase: Phase = .openInProgress
    fileprivate var abandonRequested = false

    fileprivate init(openJobID: UInt64, laneID: ObjectIdentifier, slotToken: UnitSlotToken) {
      self.openJobID = openJobID
      self.laneID = laneID
      self.slotToken = slotToken
    }
  }

  /// One caller's attempt (#4601 §5). Cancelling it works in every state: before admission
  /// (the open is refused `.abandoned` with no native work), queued (withdrawn), running (the
  /// caller resumes at once and a late value is disposed) and after the fact (no effect). The
  /// token is an object, so no table of cancelled ids is kept. `id` keys the one-outstanding-
  /// open-per-attempt rule.
  package final class Attempt: Sendable {
    package let id: UInt64
    private let state = OSAllocatedUnfairLock<
      (cancelled: Bool, onCancel: (@Sendable () -> Void)?, lease: OpenLease?)
    >(initialState: (false, nil, nil))

    package init(id: UInt64) { self.id = id }

    private static let counter = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// A token with a process-unique id, for any owner (a source's open, a manager's reads), so
    /// the one-outstanding-open-per-attempt rule never confuses two owners.
    package static func make() -> Attempt {
      Attempt(id: counter.withLock { value -> UInt64 in
        value &+= 1
        return value
      })
    }

    package func cancel() {
      let action = state.withLock { state -> (@Sendable () -> Void)? in
        if state.cancelled { return nil }
        state.cancelled = true
        defer { state.onCancel = nil }
        return state.onCancel
      }
      action?()
    }

    package var isCancelled: Bool { state.withLock { $0.cancelled } }

    /// The `OpenLease` attached atomically when an `.open` attempt was admitted (nil for reads or
    /// attempts rejected before admission).
    package var lease: OpenLease? { state.withLock { $0.lease } }

    /// Installs the lane's abandon action (and optional `OpenLease`); false if already cancelled.
    fileprivate func register(
      _ onCancel: @escaping @Sendable () -> Void, lease: OpenLease? = nil
    ) -> Bool {
      state.withLock { state -> Bool in
        if state.cancelled { return false }
        state.onCancel = onCancel
        if let lease { state.lease = lease }
        return true
      }
    }
  }

  /// Per-operation limits: past this, a running job emits `operationTimedOut` (§3.1, §3a, #4934).
  package static let readLimit: Duration = .seconds(1)
  package static let openLimit: Duration = .seconds(5)
  package static let retireLimit: Duration = .seconds(5)
  /// Healthy-path grace window: an `.open` waits up to 1.0 s from the head retire's start so
  /// healthy teardowns stay sequential while stuck releases (> 1.0 s) impose 0 ms wait.
  package static let retireGraceWindow: Duration = .seconds(1)
  /// Strict ceiling on total unretired AUHAL units across allocating, in-transit, committed,
  /// retiring, and permanently unretired states.
  package static let maxUnretiredUnits: Int = 4

  /// #4934: which native call of a microphone release is running. Observation only.
  package enum ReleaseStep: Sendable, Equatable {
    case notStarted, listenerRemoval, stop, uninitialize, dispose, cleanup
  }

  /// #4934: one release's step marker and final native recovery detail. Written on `retireQueue`
  /// before each native call (never the HAL render thread) and read by the limit timer / recovery
  /// hook. A lock, not `Atomic`, which needs macOS 15.
  package final class ReleaseProgress: Sendable {
    private struct Snapshot {
      var step: ReleaseStep = .notStarted
      var detail: RecoveryDetail?
      var unitDisposed = false
    }

    private let state = OSAllocatedUnfairLock<Snapshot>(initialState: Snapshot())

    package init() {}
    package func mark(_ step: ReleaseStep) { state.withLock { $0.step = step } }
    package var current: ReleaseStep { state.withLock { $0.step } }

    package func recordResult(detail: RecoveryDetail, unitDisposed: Bool) {
      state.withLock {
        $0.detail = detail
        $0.unitDisposed = unitDisposed
      }
    }

    package var recoveryDetail: RecoveryDetail? { state.withLock { $0.detail } }
    package var unitDisposed: Bool { state.withLock { $0.unitDisposed } }
  }

  /// Reported by the composition root (this module cannot reach telemetry). Hooks run outside the
  /// lane's lock and must not block. `id` identifies one job across its hooks.
  package struct Hooks: Sendable {
    /// A running job passed its own operation limit. Once per job.
    /// `step` is the release marker sampled at that decision; nil when the job carries none.
    package var operationTimedOut:
      @Sendable (_ id: UInt64, _ name: String, _ limit: Duration, _ step: ReleaseStep?) -> Void
    /// A job that had passed its operation limit finally returned. Once per such job. `step` is
    /// the same sample; `refusedWhileStuck` counts callers refused `.wedged` while the job was
    /// past its limit; `detail` carries native recovery statuses/outcome when available.
    package var operationRecovered:
      @Sendable (
        _ id: UInt64, _ name: String, _ after: Duration, _ limit: Duration, _ step: ReleaseStep?,
        _ refusedWhileStuck: Int, _ detail: RecoveryDetail?
      ) -> Void
    /// Every job that ran, with how long it ran (DEBUG logging).
    package var completed: @Sendable (_ id: UInt64, _ name: String, _ duration: Duration) -> Void
    /// DEBUG only: an armed stall is about to block this job.
    package var debugStallFired: @Sendable (_ id: UInt64, _ name: String, _ stall: Duration) -> Void

    package init(
      operationTimedOut: @escaping @Sendable (UInt64, String, Duration, ReleaseStep?) -> Void = {
        _, _, _, _ in
      },
      operationRecovered: @escaping @Sendable (
        UInt64, String, Duration, Duration, ReleaseStep?, Int, RecoveryDetail?
      ) -> Void = { _, _, _, _, _, _, _ in },
      completed: @escaping @Sendable (UInt64, String, Duration) -> Void = { _, _, _ in },
      debugStallFired: @escaping @Sendable (UInt64, String, Duration) -> Void = { _, _, _ in }
    ) {
      self.operationTimedOut = operationTimedOut
      self.operationRecovered = operationRecovered
      self.completed = completed
      self.debugStallFired = debugStallFired
    }
  }

  /// One `.open` or `.read` job on `queue`. Mutable fields are touched ONLY under `state.withLock`.
  private final class Job: @unchecked Sendable {
    enum Phase { case queued, inGrace, running, finished }
    let id: UInt64
    let name: String
    let operation: Operation
    let attempt: UInt64?
    var phase: Phase = .queued
    var lease: OpenLease?
    var refusedWhileStuck = 0
    var recoveryDetail: RecoveryDetail?
    /// Absolute caller deadline.
    var callerDeadline: ContinuousClock.Instant?
    /// The caller stopped waiting (deadline, cancellation, abandonment).
    var callerGone = false
    /// The running job passed its operation limit.
    var exceeded = false
    /// One-shot wake closure while parked in the 1.0 s grace window.
    var graceWake: (@Sendable () -> Void)?
    /// Resume the waiting caller; set when its continuation exists.
    var deliverTimedOut: (@Sendable () -> Void)?
    var deliverAbandoned: (@Sendable () -> Void)?
    var deliverWedged: (@Sendable (WedgeReason) -> Void)?
    /// Concrete single-lock prepare progress frozen once at the winning terminal decision under
    /// `state.withLock` (strict lock order: `AudioUnitLane.state` -> `HALUnitNative.Progress.state`;
    /// leaf lock, zero external call-outs, zero split-lock race with fact publication).
    var terminalProgress: HALUnitNative.Progress?
    private var claimed = false

    init(id: UInt64, name: String, operation: Operation, attempt: UInt64?) {
      self.id = id
      self.name = name
      self.operation = operation
      self.attempt = attempt
    }

    /// True for exactly one claimant. Called under the lane's lock.
    func claim() -> Bool {
      if claimed { return false }
      claimed = true
      return true
    }
  }

  /// Explicit lifecycle of a `.retire` job on `retireQueue`. Mutable fields are touched ONLY
  /// under `state.withLock`.
  private enum RetirePhase { case deferred, queued, running, finished }

  private final class RetireJob: @unchecked Sendable {
    let id: UInt64
    let name: String
    var phase: RetirePhase
    let progress: ReleaseProgress?
    var slotToken: UnitSlotToken?
    var exceeded = false
    var stuckStep: ReleaseStep?
    var refusedWhileStuck = 0

    init(
      id: UInt64,
      name: String,
      phase: RetirePhase,
      progress: ReleaseProgress?,
      slotToken: UnitSlotToken?
    ) {
      self.id = id
      self.name = name
      self.phase = phase
      self.progress = progress
      self.slotToken = slotToken
    }
  }

  /// Cutoff barrier owned by `retireAndWait(deadline:)`. Mutable fields are touched ONLY under
  /// `state.withLock`, which is why unchecked `Sendable` holds.
  private final class QuitBarrier: @unchecked Sendable {
    var remainingOpens: Set<UInt64>
    var remainingInTransit: Set<UInt64>
    var remainingRetires: Set<UInt64>
    let signal: @Sendable () -> Void

    init(
      remainingOpens: Set<UInt64>,
      remainingInTransit: Set<UInt64>,
      remainingRetires: Set<UInt64>,
      signal: @escaping @Sendable () -> Void
    ) {
      self.remainingOpens = remainingOpens
      self.remainingInTransit = remainingInTransit
      self.remainingRetires = remainingRetires
      self.signal = signal
    }

    var isComplete: Bool {
      remainingOpens.isEmpty && remainingInTransit.isEmpty && remainingRetires.isEmpty
    }
  }

  private struct SideEffects {
    var callbacks: [@Sendable () -> Void] = []

    mutating func append(_ callback: (@Sendable () -> Void)?) {
      if let callback { callbacks.append(callback) }
    }

    func run() {
      for callback in callbacks { callback() }
    }
  }

  private struct State {
    var nextID: UInt64 = 1
    var outstanding: [UInt64: Job] = [:]
    var running: Job?
    var inTransitLeases: Set<UInt64> = []
    var retireOutstanding: [UInt64: RetireJob] = [:]
    var retireRunning: RetireJob?
    var retireRunningStartedAt: ContinuousClock.Instant?
    /// #4934: When the current head of `retireOutstanding` became eligible to run — set when the
    /// first retire enters an empty `retireOutstanding`, refreshed to `now()` when a running retire
    /// finishes while another retire remains queued, and cleared when `retireOutstanding` empties.
    var retireHeadEligibleAt: ContinuousClock.Instant?
    var activeUnitSlots = 0
    var permanentlyUnretiredUnits = 0
    var retireIdleWaiters: [UInt64: @Sendable () -> Void] = [:]
    var quitBarriers: [QuitBarrier] = []
    var waiters: [@Sendable () -> Void] = []

    var isOpenQueueWedged: Bool { running?.exceeded == true }
    var usedSlots: Int { activeUnitSlots + permanentlyUnretiredUnits }
    var isWedged: Bool { isOpenQueueWedged || usedSlots >= AudioUnitLane.maxUnretiredUnits }
    var isIdle: Bool {
      outstanding.isEmpty && inTransitLeases.isEmpty && retireOutstanding.isEmpty
    }
  }

  /// The process-wide lane.
  package static let shared = AudioUnitLane()

  // One per physical lifecycle lane, shared with meeting opens. Inert until
  // AppLive supplies a real capability. Tests may install a fake on a local lane.
  package let bluetoothFormat = BluetoothFormatSession()

  private let queue: DispatchQueue
  private let retireQueue: DispatchQueue
  private let state = OSAllocatedUnfairLock(initialState: State())
  private let schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
  private let now: @Sendable () -> ContinuousClock.Instant
  /// Installable once the app's reporting exists (the process-wide lane is built before it).
  private let hookStore: OSAllocatedUnfairLock<Hooks>
  private var hooks: Hooks { hookStore.withLock { $0 } }
  #if DEBUG
    private let stallArm = OSAllocatedUnfairLock<(Operation, Duration)?>(initialState: nil)
    private let stallExecutor: @Sendable (Duration) -> Void
    private let debugObservers = OSAllocatedUnfairLock<
      (
        onQuitBarrierEnrolled: (@Sendable () -> Void)?,
        onQueuedOpenAdmitted: (@Sendable (UInt64) -> Void)?
      )
    >(initialState: (nil, nil))
  #endif

  package convenience init(
    label: String = "com.enviouswispr.audio.unit-lane", hooks: Hooks = Hooks()
  ) {
    self.init(
      label: label,
      schedule: { delay, fire in
        // A timer, not a task: it fires even when every worker thread is busy and never
        // depends on the main actor.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          deadline: .now() + Self.seconds(delay), execute: fire)
      },
      now: { ContinuousClock.now },
      hooks: hooks)
  }

  /// Test seam: timers and clock are injectable so tests fire deadlines themselves; the DEBUG
  /// `stallExecutor` lets a test gate an armed stall instead of sleeping.
  package init(
    label: String,
    schedule: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void,
    now: @escaping @Sendable () -> ContinuousClock.Instant,
    hooks: Hooks = Hooks(),
    stallExecutor: @escaping @Sendable (Duration) -> Void = { stall in
      Thread.sleep(forTimeInterval: AudioUnitLane.seconds(stall))
    }
  ) {
    self.queue = DispatchQueue(label: label, qos: .userInitiated)
    self.retireQueue = DispatchQueue(label: "\(label).retire", qos: .userInitiated)
    self.schedule = schedule
    self.now = now
    self.hookStore = OSAllocatedUnfairLock(initialState: hooks)
    #if DEBUG
      self.stallExecutor = stallExecutor
    #endif
  }

  /// Installs the hooks the composition root builds (#4601 §3.8: stuck-operation telemetry and
  /// DEBUG logging). Replaces any earlier set; later jobs report through the new hooks.
  package func installHooks(_ hooks: Hooks) {
    hookStore.withLock { $0 = hooks }
  }

  // MARK: - Caller operations

  /// The lane's current monotonic instant (injectable in tests so deadline-bounded reads stay deterministic).
  package func currentNow() -> ContinuousClock.Instant { now() }

  /// A pure read on `queue`. Consumes 0 unit slots; a late value is dropped.
  package func run<Value: Sendable>(
    _ name: String, deadline: ContinuousClock.Instant? = nil, attempt: Attempt? = nil,
    _ read: @escaping @Sendable () -> Value
  ) async -> Outcome<Value> {
    await submitAwaiting(
      name, operation: .read(name), attempt: attempt, deadline: deadline, limit: Self.readLimit,
      terminalProgress: nil, recoveryDetail: { _ in nil }, work: { _ in read() },
      disposeLate: { _, _ in })
  }

  /// An open whose value carries resources. Reserves ONE `UnitSlotToken` at admission under a
  /// lane-owned `OpenLease` passed to both `work(lease)` and `disposeLate(lease, value)`.
  package func open<Value: Sendable>(
    _ name: String, attempt: Attempt, deadline: ContinuousClock.Instant?,
    terminalProgress: HALUnitNative.Progress? = nil,
    recoveryDetail: @escaping @Sendable (Value) -> RecoveryDetail? = { _ in nil },
    _ work: @escaping @Sendable (OpenLease) -> Value,
    disposeLate: @escaping @Sendable (OpenLease, Value) -> Void
  ) async -> Outcome<Value> {
    await submitAwaiting(
      name, operation: .open, attempt: attempt, deadline: deadline, limit: Self.openLimit,
      terminalProgress: terminalProgress, recoveryDetail: recoveryDetail,
      work: { lease in
        guard let lease else { preconditionFailure("open job missing OpenLease") }
        return work(lease)
      },
      disposeLate: { lease, value in
        guard let lease else { return }
        disposeLate(lease, value)
      })
  }

  /// Records a freshly opened native unit inside `lease` under `state.withLock` so handoff claim
  /// and retirement inheritance are atomic across MainActor commit, abandonment, and late disposal.
  package func stageOpenedUnit(lease: OpenLease, unit: OpenLease.StagedUnit) {
    guard lease.laneID == ObjectIdentifier(self) else { return }
    state.withLock { state in
      guard case .openInProgress = lease.phase else { return }
      lease.phase = .inTransit(unit)
      state.inTransitLeases.insert(lease.openJobID)
      for barrier in state.quitBarriers where barrier.remainingOpens.contains(lease.openJobID) {
        barrier.remainingInTransit.insert(lease.openJobID)
      }
    }
  }

  /// Atomically commits an in-transit open lease on the caller's actor, returning the carried
  /// `UnitSlotToken` to attach onto the committed unit. Returns `nil` if abandonment/quit already
  /// claimed and transitioned the lease to `.retired`.
  package func commitOpenLease(_ lease: OpenLease) -> UnitSlotToken? {
    guard lease.laneID == ObjectIdentifier(self) else { return nil }
    let (token, effects) = state.withLock { state -> (UnitSlotToken?, SideEffects) in
      var effects = SideEffects()
      guard case .inTransit = lease.phase else { return (nil, effects) }
      lease.phase = .committed
      let token = lease.slotToken
      lease.slotToken = nil
      state.inTransitLeases.remove(lease.openJobID)
      for barrier in state.quitBarriers {
        barrier.remainingInTransit.remove(lease.openJobID)
      }
      Self.collectCompletedWaitersLocked(&state, into: &effects)
      return (token, effects)
    }
    effects.run()
    return token
  }

  /// Releases an `.openInProgress` lease's slot once the worker confirms no native unit was
  /// allocated (e.g., failed before `AudioComponentInstanceNew`). No-ops if `failedOpenError` or
  /// `stageOpenedUnit` already transitioned the lease.
  package func confirmNoAllocation(_ lease: OpenLease) {
    guard lease.laneID == ObjectIdentifier(self) else { return }
    let effects = state.withLock { state -> SideEffects in
      var effects = SideEffects()
      Self.releaseNoAllocationLocked(&state, lease: lease, into: &effects)
      return effects
    }
    effects.run()
  }

  /// Atomically transfers `lease` (either staged `.inTransit` or an explicit failed-open unit while
  /// `.openInProgress`) into a tracked retire job on `retireQueue`, inheriting all active
  /// `QuitBarrier`s tracking `lease.openJobID` BEFORE releasing the lease.
  ///
  /// When called on an `.openInProgress` lease with `explicitUnit == nil` (MainActor abandonment
  /// before the worker staged or confirmed no allocation), marks `lease.abandonRequested = true`
  /// and keeps the lease tracked until the worker resolves it.
  package func transitionOpenToRetire(
    lease: OpenLease,
    name: String = "microphone_release",
    progress: ReleaseProgress? = nil,
    explicitUnit: OpenLease.StagedUnit? = nil
  ) {
    guard lease.laneID == ObjectIdentifier(self) else { return }
    let (launch, effects) = state.withLock {
      state -> ((@Sendable () -> Void)?, SideEffects) in
      var effects = SideEffects()
      let unitToRetire: OpenLease.StagedUnit
      switch lease.phase {
      case .inTransit(let staged):
        unitToRetire = explicitUnit ?? staged
      case .openInProgress:
        guard let explicitUnit else {
          lease.abandonRequested = true
          return (nil, effects)
        }
        unitToRetire = explicitUnit
      case .committed, .retired, .releasedNoAllocation:
        return (nil, effects)
      }

      lease.phase = .retired
      let token = lease.slotToken
      lease.slotToken = nil
      let effectiveProgress = progress ?? ReleaseProgress()
      let initialPhase: RetirePhase = unitToRetire.deferVia == nil ? .queued : .deferred
      let (retireID, launchAction) = registerRetireLocked(
        &state,
        name: name,
        progress: effectiveProgress,
        slotToken: token,
        initialPhase: initialPhase,
        deferVia: unitToRetire.deferVia,
        work: { unitToRetire.retireWork(effectiveProgress) })

      // Publish successor retire ID into every tracking QuitBarrier BEFORE removing the lease.
      for barrier in state.quitBarriers
      where barrier.remainingOpens.contains(lease.openJobID)
        || barrier.remainingInTransit.contains(lease.openJobID)
      {
        barrier.remainingRetires.insert(retireID)
      }
      state.inTransitLeases.remove(lease.openJobID)
      for barrier in state.quitBarriers {
        barrier.remainingInTransit.remove(lease.openJobID)
      }
      Self.collectCompletedWaitersLocked(&state, into: &effects)
      return (launchAction, effects)
    }
    launch?()
    effects.run()
  }

  /// Registers and schedules a retirement on `retireQueue`, returning at once. Never refused.
  /// Tokenless calls (`slotToken == nil`, test/standalone jobs) consume 0 unit slots.
  package func retire(
    _ name: String = "microphone_release",
    progress: ReleaseProgress? = nil,
    slotToken: UnitSlotToken? = nil,
    deferVia: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
    _ work: @escaping @Sendable () -> Void
  ) {
    let ownedToken = slotToken.flatMap { $0.laneID == ObjectIdentifier(self) ? $0 : nil }
    let launch = state.withLock { state -> @Sendable () -> Void in
      let initialPhase: RetirePhase = deferVia == nil ? .queued : .deferred
      let (_, launchAction) = registerRetireLocked(
        &state,
        name: name,
        progress: progress,
        slotToken: ownedToken,
        initialPhase: initialPhase,
        deferVia: deferVia,
        work: work)
      return launchAction
    }
    launch()
  }

  /// Cutoff barrier (quit only): snapshots every outstanding open/read, in-transit lease, and
  /// deferred/queued/running retire under one lock (plus optional trailing `work`), and waits at
  /// most until `deadline`. Never waits on the main actor and never waits without a bound.
  @discardableResult
  package func retireAndWait(
    _ name: String = "microphone_release",
    deadline: ContinuousClock.Instant,
    _ work: (@Sendable () -> Void)? = nil
  ) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let (launch, barrier) = state.withLock {
      state -> ((@Sendable () -> Void)?, QuitBarrier?) in
      var remainingOpens = Set(state.outstanding.keys)
      let remainingInTransit = state.inTransitLeases
      var remainingRetires = Set(state.retireOutstanding.keys)
      var launchAction: (@Sendable () -> Void)?
      if let work {
        let (retireID, action) = registerRetireLocked(
          &state,
          name: name,
          progress: nil,
          slotToken: nil,
          initialPhase: .queued,
          deferVia: nil,
          work: work)
        remainingRetires.insert(retireID)
        launchAction = action
      }
      // Remove any already-finished jobs defensively (invariant keeps outstanding clean).
      remainingOpens = remainingOpens.filter { state.outstanding[$0]?.phase != .finished }
      if remainingOpens.isEmpty && remainingInTransit.isEmpty && remainingRetires.isEmpty {
        return (launchAction, nil)
      }
      let barrier = QuitBarrier(
        remainingOpens: remainingOpens,
        remainingInTransit: remainingInTransit,
        remainingRetires: remainingRetires,
        signal: { done.signal() })
      state.quitBarriers.append(barrier)
      return (launchAction, barrier)
    }
    launch?()
    guard let barrier else { return true }
    #if DEBUG
      let onEnrolled = debugObservers.withLock { $0.onQuitBarrierEnrolled }
      onEnrolled?()
    #endif
    let remaining = deadline - now()
    guard remaining > .zero else {
      state.withLock { state in
        state.quitBarriers.removeAll { $0 === barrier }
      }
      return false
    }
    let finished = done.wait(timeout: .now() + Self.seconds(remaining)) == .success
    if !finished {
      state.withLock { state in
        state.quitBarriers.removeAll { $0 === barrier }
      }
    }
    return finished
  }

  /// Calls `callback` once the lane has nothing outstanding (no opens/reads, no in-transit leases,
  /// and no deferred/queued/running retires): at once when idle now, otherwise right after the
  /// last work drains. Level-triggered.
  package func whenAvailable(_ callback: @escaping @Sendable () -> Void) {
    let runNow = state.withLock { state -> Bool in
      if state.isIdle { return true }
      state.waiters.append(callback)
      return false
    }
    if runNow { callback() }
  }

  /// True when `queue` is wedged by an overdue open/read OR when all `maxUnretiredUnits` unit
  /// slots are occupied.
  package var isWedged: Bool { state.withLock { $0.isWedged } }

  #if DEBUG
    /// UAT seam (DEBUG only, reported through `Hooks.debugStallFired`): the next job of
    /// `operation` that actually begins blocks for `stall` first. Refused or withdrawn jobs, and
    /// jobs of other operations, leave the arm in place.
    package func armStall(for operation: Operation, _ stall: Duration) {
      stallArm.withLock { $0 = (operation, stall) }
    }

    private func takeStallArm(matching operation: Operation) -> Duration? {
      stallArm.withLock { arm -> Duration? in
        guard let current = arm, current.0 == operation else { return nil }
        arm = nil
        return current.1
      }
    }

    /// Test seam: waits up to `timeout` until the lane is idle (opens, in-transit leases, and
    /// retires all empty). Returns `false` if the fail-fast deadline expires so a lease bookkeeping
    /// regression fails tests loudly instead of hanging (`test-timing.md`, #4934).
    package func drainForTesting(timeout: Duration = .seconds(5)) async -> Bool {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let resumeOnce: @Sendable (Bool) -> Void = { drained in
          let shouldResume = resumed.withLock { already -> Bool in
            if already { return false }
            already = true
            return true
          }
          if shouldResume { continuation.resume(returning: drained) }
        }
        whenAvailable { resumeOnce(true) }
        let (sec, atto) = timeout.components
        let clampedSec = max(0, min(sec, Int64.max / 1_000_000_000 - 1))
        let nanos = clampedSec * 1_000_000_000 + max(0, atto / 1_000_000_000)
        let interval: DispatchTimeInterval =
          nanos > Int64(Int.max) ? .seconds(Int.max) : .nanoseconds(Int(nanos))
        // deadline-fallback: fail fast instead of hanging if a lease/retire never drains.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval) {
          resumeOnce(false)
        }
      }
    }

    package var activeUnitSlotCountForTesting: Int { state.withLock { $0.activeUnitSlots } }
    package var permanentlyUnretiredUnitCountForTesting: Int {
      state.withLock { $0.permanentlyUnretiredUnits }
    }
    package var usedUnitSlotCountForTesting: Int { state.withLock { $0.usedSlots } }

    /// Test seam: fired outside lock right after `retireAndWait` enrolls a `QuitBarrier`.
    package func setOnQuitBarrierEnrolledForTesting(_ hook: (@Sendable () -> Void)?) {
      debugObservers.withLock { $0.onQuitBarrierEnrolled = hook }
    }

    /// Test seam: fired outside lock right after an `.open` job is admitted into `outstanding`.
    package func setOnQueuedOpenAdmittedForTesting(_ hook: (@Sendable (UInt64) -> Void)?) {
      debugObservers.withLock { $0.onQueuedOpenAdmitted = hook }
    }
  #endif

  // MARK: - Internals

  private func makeJob(_ name: String, _ operation: Operation, _ attempt: UInt64?) -> Job {
    state.withLock { state in
      defer { state.nextID += 1 }
      return Job(id: state.nextID, name: name, operation: operation, attempt: attempt)
    }
  }

  /// Collects any newly completed quit barriers, idle `whenAvailable` waiters, and empty-retire
  /// grace waiters. Called ONLY under `state.withLock`; caller runs `effects` strictly OUTSIDE lock.
  private static func collectCompletedWaitersLocked(
    _ state: inout State, into effects: inout SideEffects
  ) {
    if !state.quitBarriers.isEmpty {
      var remaining: [QuitBarrier] = []
      remaining.reserveCapacity(state.quitBarriers.count)
      for barrier in state.quitBarriers {
        if barrier.isComplete {
          effects.append(barrier.signal)
        } else {
          remaining.append(barrier)
        }
      }
      state.quitBarriers = remaining
    }
    if state.retireOutstanding.isEmpty && !state.retireIdleWaiters.isEmpty {
      for wake in state.retireIdleWaiters.values {
        effects.append(wake)
      }
      state.retireIdleWaiters = [:]
    }
    if state.isIdle && !state.waiters.isEmpty {
      for waiter in state.waiters {
        effects.append(waiter)
      }
      state.waiters = []
    }
  }

  /// Releases an `.openInProgress` lease's slot once confirmed that no unit was allocated.
  /// Called ONLY under `state.withLock`.
  private static func releaseNoAllocationLocked(
    _ state: inout State, lease: OpenLease, into effects: inout SideEffects
  ) {
    guard case .openInProgress = lease.phase else { return }
    lease.phase = .releasedNoAllocation
    if let token = lease.slotToken, !token.consumed {
      token.consumed = true
      state.activeUnitSlots = max(0, state.activeUnitSlots - 1)
    }
    lease.slotToken = nil
    state.inTransitLeases.remove(lease.openJobID)
    for barrier in state.quitBarriers {
      barrier.remainingInTransit.remove(lease.openJobID)
    }
    collectCompletedWaitersLocked(&state, into: &effects)
  }

  /// Under the lane's lock: claims `job`'s latch for a terminal outcome, marks the caller gone,
  /// withdraws queued jobs immediately (releasing their slot and updating quit barriers), wakes
  /// in-grace jobs immediately, and collects all callbacks to run OUTSIDE the lock.
  private static func terminateLocked(
    _ state: inout State, _ job: Job, with deliver: (@Sendable () -> Void)?,
    into effects: inout SideEffects
  ) {
    job.callerGone = true
    if let deliver, job.claim() {
      job.terminalProgress?.freeze()
      effects.append(deliver)
    }
    switch job.phase {
    case .queued:
      job.phase = .finished
      if let lease = job.lease {
        releaseNoAllocationLocked(&state, lease: lease, into: &effects)
      }
      state.outstanding[job.id] = nil
      for barrier in state.quitBarriers {
        barrier.remainingOpens.remove(job.id)
      }
      collectCompletedWaitersLocked(&state, into: &effects)
    case .inGrace:
      let wake = job.graceWake
      job.graceWake = nil
      state.retireIdleWaiters[job.id] = nil
      effects.append(wake)
    case .running, .finished:
      break
    }
  }

  /// THE deadline rule, used at every decision that can see a passed caller deadline before its
  /// timer fires (queued-to-running, post-grace, and worker hand-over): under the lane's lock, an
  /// unclaimed job whose absolute caller deadline has passed is terminated as timed out.
  private func expireIfPastDeadlineLocked(
    _ state: inout State, _ job: Job, at current: ContinuousClock.Instant? = nil,
    into effects: inout SideEffects
  ) -> Bool {
    guard let deadline = job.callerDeadline, (current ?? now()) >= deadline else { return false }
    Self.terminateLocked(&state, job, with: job.deliverTimedOut, into: &effects)
    return true
  }

  private enum Refusal { case wedged(WedgeReason), duplicate, abandoned }

  private func submitAwaiting<Value: Sendable>(
    _ name: String, operation: Operation, attempt: Attempt?, deadline: ContinuousClock.Instant?,
    limit: Duration, terminalProgress: HALUnitNative.Progress?,
    recoveryDetail: @escaping @Sendable (Value) -> RecoveryDetail?,
    work: @escaping @Sendable (OpenLease?) -> Value,
    disposeLate: @escaping @Sendable (OpenLease?, Value) -> Void
  ) async -> Outcome<Value> {
    let job = makeJob(name, operation, attempt?.id)
    job.terminalProgress = terminalProgress
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<Value>, Never>) in
        // Admission, capacity reservation, duplicate-attempt check and queue insertion are ONE
        // decision under the lane's lock, so admission order is execution order (§3.1, #4934).
        let refusal = state.withLock { state -> Refusal? in
          job.deliverTimedOut = { continuation.resume(returning: .timedOut) }
          job.deliverAbandoned = { continuation.resume(returning: .abandoned) }
          job.deliverWedged = { reason in continuation.resume(returning: .wedged(reason)) }
          if job.callerGone { return job.claim() ? .abandoned : nil }
          if state.isOpenQueueWedged {
            guard job.claim() else { return nil }
            state.running?.refusedWhileStuck += 1
            return .wedged(.openQueueWedged)
          }
          if operation == .open, state.usedSlots >= Self.maxUnretiredUnits {
            guard job.claim() else { return nil }
            if state.retireRunning?.exceeded == true {
              state.retireRunning?.refusedWhileStuck += 1
            }
            return .wedged(.retireCapReached)
          }
          if let attempt,
            state.outstanding.values.contains(where: { $0.attempt == attempt.id && !$0.callerGone })
          {
            return job.claim() ? .duplicate : nil
          }

          let lease: OpenLease? =
            operation == .open
            ? OpenLease(
              openJobID: job.id,
              laneID: ObjectIdentifier(self),
              slotToken: UnitSlotToken(laneID: ObjectIdentifier(self)))
            : nil

          // An attempt cancelled before admission runs nothing and reserves no slot; otherwise its
          // cancellation abandons this job from now on.
          if let attempt,
            !attempt.register(
              { [weak self] in
                guard let self else { return }
                let effects = self.state.withLock { state -> SideEffects in
                  var effects = SideEffects()
                  Self.terminateLocked(&state, job, with: job.deliverAbandoned, into: &effects)
                  return effects
                }
                effects.run()
              },
              lease: lease)
          {
            return job.claim() ? .abandoned : nil
          }

          if let lease {
            state.activeUnitSlots += 1
            job.lease = lease
          }
          // Queued, the caller waits within its own deadline only; the operation limit joins it
          // when the job starts running (`runJob`).
          job.callerDeadline = deadline
          state.outstanding[job.id] = job
          queue.async { [self] in
            runJob(job, limit: limit) {
              let value = work(lease)
              let detail = recoveryDetail(value)
              // Transfer point: the caller takes the value, or the lane disposes it now. A
              // passed caller deadline wins even when its timer has not fired yet.
              let (handOver, effects) = self.state.withLock { state -> (Bool, SideEffects) in
                job.recoveryDetail = detail
                var effects = SideEffects()
                if self.expireIfPastDeadlineLocked(&state, job, into: &effects) {
                  return (false, effects)
                }
                return (job.claim(), effects)
              }
              effects.run()
              if handOver {
                continuation.resume(returning: .value(value))
              } else {
                disposeLate(lease, value)
              }
            }
          }
          return nil
        }
        switch refusal {
        case .wedged(let reason)?: continuation.resume(returning: .wedged(reason))
        case .duplicate?, .abandoned?: continuation.resume(returning: .abandoned)
        case nil:
          #if DEBUG
            if operation == .open {
              let onAdmitted = debugObservers.withLock { $0.onQueuedOpenAdmitted }
              onAdmitted?(job.id)
            }
          #endif
          guard let callerDeadline = state.withLock({ _ in job.callerDeadline }) else { return }
          scheduleCallerDeadline(job, callerDeadline)
        }
      }
    } onCancel: {
      let effects = state.withLock { state -> SideEffects in
        var effects = SideEffects()
        Self.terminateLocked(&state, job, with: job.deliverAbandoned, into: &effects)
        return effects
      }
      effects.run()
    }
  }

  /// Times the caller out at `deadline` (remaining time from the current clock). The
  /// queued-to-running check, post-grace check, and hand-over also enforce it, so a late timer
  /// cannot let an expired job start or hand over.
  private func scheduleCallerDeadline(_ job: Job, _ deadline: ContinuousClock.Instant) {
    schedule(max(deadline - now(), .zero)) { [self] in
      let effects = state.withLock { state -> SideEffects in
        var effects = SideEffects()
        Self.terminateLocked(&state, job, with: job.deliverTimedOut, into: &effects)
        return effects
      }
      effects.run()
    }
  }

  /// Single lock-held registration helper for every retire path (zero lock re-entrancy, zero
  /// callbacks invoked under lock). Caller invokes the returned launch closure OUTSIDE lock.
  private func registerRetireLocked(
    _ state: inout State,
    name: String,
    progress: ReleaseProgress?,
    slotToken: UnitSlotToken?,
    initialPhase: RetirePhase,
    deferVia: (@Sendable (@escaping @Sendable () -> Void) -> Void)?,
    work: @escaping @Sendable () -> Void
  ) -> (jobID: UInt64, launch: @Sendable () -> Void) {
    let id = state.nextID
    state.nextID += 1
    let registeredAt = now()
    let wasEmpty = state.retireOutstanding.isEmpty
    let job = RetireJob(
      id: id,
      name: name,
      phase: initialPhase,
      progress: progress,
      slotToken: slotToken)
    state.retireOutstanding[id] = job
    if wasEmpty { state.retireHeadEligibleAt = registeredAt }
    if let deferVia {
      let dispatch: @Sendable () -> Void = { [self] in
        let shouldEnqueue = self.state.withLock { state -> Bool in
          guard state.retireOutstanding[job.id] === job, job.phase == .deferred else {
            return false
          }
          job.phase = .queued
          return true
        }
        if shouldEnqueue {
          self.retireQueue.async { [self] in self.runRetireJob(job, work) }
        }
      }
      return (id, { deferVia(dispatch) })
    }
    return (
      id,
      { [self] in
        self.retireQueue.async { [self] in self.runRetireJob(job, work) }
      }
    )
  }

  /// Runs one `.open` or `.read` job on `queue`.
  private func runJob(_ job: Job, limit: Duration, _ body: @Sendable () -> Void) {
    enum EntryAction {
      case withdrawn(SideEffects)
      case waitGrace(delay: Duration, semaphore: DispatchSemaphore, wakeOnce: @Sendable () -> Void)
      case run(limitDeadline: ContinuousClock.Instant?)
    }

    var limitDeadline: ContinuousClock.Instant?
    var openGraceCutoff: ContinuousClock.Instant?
    while true {
      let priorCutoff = openGraceCutoff
      let (entry, nextCutoff) = state.withLock { state -> (EntryAction, ContinuousClock.Instant?) in
        job.graceWake = nil
        state.retireIdleWaiters[job.id] = nil
        if job.phase == .finished {
          return (.withdrawn(SideEffects()), priorCutoff)
        }
        func withdrawLocked(_ state: inout State, into effects: inout SideEffects) -> EntryAction {
          job.phase = .finished
          if let lease = job.lease {
            Self.releaseNoAllocationLocked(&state, lease: lease, into: &effects)
          }
          state.outstanding[job.id] = nil
          for barrier in state.quitBarriers {
            barrier.remainingOpens.remove(job.id)
          }
          Self.collectCompletedWaitersLocked(&state, into: &effects)
          return .withdrawn(effects)
        }
        var effects = SideEffects()
        let current = now()
        if job.callerGone || expireIfPastDeadlineLocked(&state, job, at: current, into: &effects) {
          return (withdrawLocked(&state, into: &effects), priorCutoff)
        }

        if job.operation == .open, !state.retireOutstanding.isEmpty {
          let cutoff = priorCutoff ?? (current + Self.retireGraceWindow)
          let headStart = state.retireRunningStartedAt ?? state.retireHeadEligibleAt ?? current
          let graceEnd = min(headStart + Self.retireGraceWindow, cutoff)
          let graceLeft = graceEnd - current
          if graceLeft > .zero {
            let waitDelay: Duration
            if let callerDeadline = job.callerDeadline {
              let callerRemaining = callerDeadline - current
              if callerRemaining <= .zero {
                Self.terminateLocked(&state, job, with: job.deliverTimedOut, into: &effects)
                return (withdrawLocked(&state, into: &effects), cutoff)
              }
              waitDelay = min(graceLeft, callerRemaining)
            } else {
              waitDelay = graceLeft
            }
            if waitDelay > .zero {
              let semaphore = DispatchSemaphore(value: 0)
              let fired = OSAllocatedUnfairLock(initialState: false)
              let wakeOnce: @Sendable () -> Void = {
                let shouldSignal = fired.withLock { already -> Bool in
                  if already { return false }
                  already = true
                  return true
                }
                if shouldSignal { semaphore.signal() }
              }
              job.phase = .inGrace
              job.graceWake = wakeOnce
              state.retireIdleWaiters[job.id] = wakeOnce
              return (.waitGrace(delay: waitDelay, semaphore: semaphore, wakeOnce: wakeOnce), cutoff)
            }
          }
        }

        return (.run(limitDeadline: enterRunningLocked(&state, job: job, limit: limit)), priorCutoff)
      }
      openGraceCutoff = nextCutoff

      switch entry {
      case .withdrawn(let effects):
        effects.run()
        return
      case .waitGrace(let delay, let semaphore, let wakeOnce):
        schedule(delay) { wakeOnce() }
        semaphore.wait()
      case .run(let deadline):
        limitDeadline = deadline
      }
      if case .run = entry { break }
    }

    if let limitDeadline { scheduleCallerDeadline(job, limitDeadline) }
    let started = now()
    schedule(limit) { [self] in
      let (fired, effects) = self.state.withLock { state -> (Bool, SideEffects) in
        guard state.running === job, job.phase == .running, !job.exceeded else {
          return (false, SideEffects())
        }
        job.exceeded = true
        var effects = SideEffects()
        // `queue` is wedged: reads and opens queued behind this job get answered `.wedged` at
        // once. Retirements live on `retireQueue` and are unaffected.
        let queued = Array(state.outstanding.values.filter { $0.phase == .queued })
        for waiting in queued {
          let beforeCount = effects.callbacks.count
          var wedgedDelivery: (@Sendable () -> Void)?
          if let deliver = waiting.deliverWedged {
            wedgedDelivery = { deliver(.openQueueWedged) }
          }
          Self.terminateLocked(&state, waiting, with: wedgedDelivery, into: &effects)
          if effects.callbacks.count > beforeCount {
            job.refusedWhileStuck += 1
          }
        }
        return (true, effects)
      }
      if fired { self.hooks.operationTimedOut(job.id, job.name, limit, nil) }
      effects.run()
    }
    #if DEBUG
      if let stall = takeStallArm(matching: job.operation) {
        hooks.debugStallFired(job.id, job.name, stall)
        stallExecutor(stall)
      }
    #endif
    body()
    let elapsed = now() - started
    let (recovered, refused, detail, effects) = state.withLock {
      state -> (Bool, Int, RecoveryDetail?, SideEffects) in
      var effects = SideEffects()
      // If an open finished without staging a unit or retiring one (e.g., pre-allocation failure
      // or non-staging test work), release its reserved slot cleanly before leaving `outstanding`.
      if let lease = job.lease, case .openInProgress = lease.phase {
        Self.releaseNoAllocationLocked(&state, lease: lease, into: &effects)
      }
      job.phase = .finished
      if state.running === job { state.running = nil }
      state.outstanding[job.id] = nil
      for barrier in state.quitBarriers {
        barrier.remainingOpens.remove(job.id)
      }
      Self.collectCompletedWaitersLocked(&state, into: &effects)
      return (job.exceeded, job.refusedWhileStuck, job.recoveryDetail, effects)
    }
    hooks.completed(job.id, job.name, elapsed)
    if recovered {
      hooks.operationRecovered(job.id, job.name, elapsed, limit, nil, refused, detail)
    }
    effects.run()
  }

  /// Transitions `job` to `.running` under `state.withLock` and caps its caller deadline by
  /// `now() + limit`.
  private func enterRunningLocked(
    _ state: inout State, job: Job, limit: Duration
  ) -> ContinuousClock.Instant? {
    job.phase = .running
    state.running = job
    guard !job.callerGone else { return nil }
    let limitEnd = now() + limit
    if job.callerDeadline.map({ limitEnd < $0 }) ?? true {
      job.callerDeadline = limitEnd
      return limitEnd
    }
    return nil
  }

  /// Runs one `.retire` job on `retireQueue`.
  private func runRetireJob(_ job: RetireJob, _ work: @Sendable () -> Void) {
    let started = state.withLock { state -> ContinuousClock.Instant in
      let current = now()
      job.phase = .running
      state.retireRunning = job
      state.retireRunningStartedAt = current
      return current
    }
    schedule(Self.retireLimit) { [self] in
      let (fired, step) = state.withLock { state -> (Bool, ReleaseStep?) in
        guard state.retireRunning === job, job.phase == .running, !job.exceeded else {
          return (false, nil)
        }
        job.exceeded = true
        job.stuckStep = job.progress?.current
        return (true, job.stuckStep)
      }
      if fired { hooks.operationTimedOut(job.id, job.name, Self.retireLimit, step) }
    }
    #if DEBUG
      if let stall = takeStallArm(matching: .retire) {
        hooks.debugStallFired(job.id, job.name, stall)
        stallExecutor(stall)
      }
    #endif
    work()
    let finishedAt = now()
    let elapsed = finishedAt - started
    let detail = job.progress?.recoveryDetail
    let unitDisposed = job.progress?.unitDisposed ?? false
    let (recovered, stuckStep, refused, effects) = state.withLock {
      state -> (Bool, ReleaseStep?, Int, SideEffects) in
      var effects = SideEffects()
      job.phase = .finished
      if state.retireRunning === job {
        state.retireRunning = nil
        state.retireRunningStartedAt = nil
      }
      state.retireOutstanding[job.id] = nil
      state.retireHeadEligibleAt = state.retireOutstanding.isEmpty ? nil : finishedAt
      if let token = job.slotToken, !token.consumed {
        token.consumed = true
        state.activeUnitSlots = max(0, state.activeUnitSlots - 1)
        if !unitDisposed {
          state.permanentlyUnretiredUnits += 1
        }
      }
      job.slotToken = nil
      for barrier in state.quitBarriers {
        barrier.remainingRetires.remove(job.id)
      }
      Self.collectCompletedWaitersLocked(&state, into: &effects)
      return (job.exceeded, job.stuckStep, job.refusedWhileStuck, effects)
    }
    hooks.completed(job.id, job.name, elapsed)
    if recovered {
      hooks.operationRecovered(
        job.id, job.name, elapsed, Self.retireLimit, stuckStep, refused, detail)
    }
    effects.run()
  }

  package static func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }
}
