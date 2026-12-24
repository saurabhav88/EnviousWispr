@preconcurrency import AVFoundation
import AppKit
import ApplicationServices
import EnviousWisprCore
import os

/// Bounded off-main permission query deadline (#4973 / #4974).
public typealias PermissionDeadline = ContinuousClock.Instant

/// Bounded off-main permission query outcome (#4973 / #4974).
public enum PermissionQueryOutcome<Value: Sendable>: Sendable {
  case value(Value)
  case unavailable
  case cancelled
}

extension PermissionQueryOutcome: Equatable where Value: Equatable {}

/// Single-flight off-main permission query lane (#4973 / #4974).
/// `@MainActor` owns admission (`inFlight`, `nextRequested`, `generation`), waiter scheduling,
/// deadline checks, and state publication; the dedicated serial `DispatchQueue` executes only
/// the `@Sendable` OS query closure and retains occupancy until the OS returns.
@MainActor
private final class PermissionQueryLane<Value: Sendable> {
  private enum WaiterDisposition {
    case activeCycle
    case nextCycle
  }

  private struct PendingWaiter {
    var deadline: ContinuousClock.Instant
    var minGeneration: UInt64
    var disposition: WaiterDisposition
    var publishes: Bool
    var timerWorkItem: DispatchWorkItem?
    var continuation: CheckedContinuation<PermissionQueryOutcome<Value>, Never>
  }

  private final class WaiterRegistry: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [UUID: PendingWaiter]())
    private let earlyCancelledLock = OSAllocatedUnfairLock(initialState: Set<UUID>())

    func markEarlyCancelled(_ id: UUID) {
      earlyCancelledLock.withLock { _ = $0.insert(id) }
    }

    func consumeEarlyCancelled(_ id: UUID) -> Bool {
      earlyCancelledLock.withLock { $0.remove(id) != nil }
    }

    func discardEarlyCancelled(_ id: UUID) {
      earlyCancelledLock.withLock { _ = $0.remove(id) }
    }

    func clearAllEarlyCancelled() {
      earlyCancelledLock.withLock { $0.removeAll() }
    }

    func insert(_ id: UUID, waiter: PendingWaiter) {
      lock.withLock { $0[id] = waiter }
    }

    func take(_ id: UUID) -> PendingWaiter? {
      lock.withLock { $0.removeValue(forKey: id) }
    }

    func snapshot() -> [(UUID, PendingWaiter)] {
      lock.withLock { Array($0) }
    }

    func promoteNextToActive() {
      lock.withLock { map in
        for key in map.keys {
          if map[key]?.disposition == .nextCycle {
            map[key]?.disposition = .activeCycle
          }
        }
      }
    }

    func promoteActiveToNext() {
      lock.withLock { map in
        for key in map.keys {
          if map[key]?.disposition == .activeCycle {
            map[key]?.disposition = .nextCycle
          }
        }
      }
    }

    func drainAll() -> [PendingWaiter] {
      lock.withLock { map in
        let values = Array(map.values)
        map.removeAll()
        return values
      }
    }
  }

  private let queue: DispatchQueue
  private let reader: @Sendable () -> Value
  var onPublish: (@MainActor (Value) -> Void)?
  private let registry = WaiterRegistry()

  private var inFlight = false
  private var nextRequested = false
  private var activeCyclePublishes = false
  private var nextCyclePublishes = false
  private var generation: UInt64 = 0

  init(
    label: String,
    reader: @escaping @Sendable () -> Value
  ) {
    self.queue = DispatchQueue(label: label, qos: .userInitiated)
    self.reader = reader
  }

  deinit {
    registry.clearAllEarlyCancelled()
    for waiter in registry.drainAll() {
      waiter.timerWorkItem?.cancel()
      waiter.continuation.resume(returning: .unavailable)
    }
  }

  func trigger() {
    if inFlight {
      nextRequested = true
      nextCyclePublishes = true
    } else {
      startCycle(publishes: true)
    }
  }

  func invalidate() {
    generation &+= 1
    if inFlight {
      // Waiters belonging to the invalidated active cycle must wait for a fresh trailing read
      // (as long as their deadline permits) rather than observing a stale OS answer.
      registry.promoteActiveToNext()
      if activeCyclePublishes
        || registry.snapshot().contains(where: { $0.1.disposition == .nextCycle && $0.1.publishes })
      {
        nextCyclePublishes = true
      }
      nextRequested = true
    }
  }

  private final class WeakBox<Object: AnyObject>: @unchecked Sendable {
    weak var value: Object?
    init(_ value: Object) { self.value = value }
  }

  nonisolated private static func makeExpireWorkItem(
    lane: WeakBox<PermissionQueryLane<Value>>,
    id: UUID
  ) -> DispatchWorkItem {
    DispatchWorkItem {
      Task { @MainActor in
        lane.value?.expireWaiter(id: id)
      }
    }
  }

  nonisolated private static func dispatchRead(
    on queue: DispatchQueue,
    reader: @escaping @Sendable () -> Value,
    lane: WeakBox<PermissionQueryLane<Value>>,
    cycleGeneration: UInt64
  ) {
    queue.async {
      let value = reader()
      Task { @MainActor in
        lane.value?.completeCycle(value: value, cycleGeneration: cycleGeneration)
      }
    }
  }

  func fetchLive(deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Value> {
    await fetch(deadline: deadline, publish: false)
  }

  func fetch(
    deadline: ContinuousClock.Instant,
    publish: Bool = true
  ) async -> PermissionQueryOutcome<Value> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }

    let id = UUID()
    let minGeneration = generation

    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<PermissionQueryOutcome<Value>, Never>) in
        if Task.isCancelled || registry.consumeEarlyCancelled(id) {
          registry.discardEarlyCancelled(id)
          continuation.resume(returning: .cancelled)
          return
        }
        let remaining = deadline - ContinuousClock.now
        guard let nanos = PermissionQueryLane.clampedNanoseconds(remaining) else {
          registry.discardEarlyCancelled(id)
          continuation.resume(returning: .unavailable)
          return
        }

        let workItem = Self.makeExpireWorkItem(lane: WeakBox(self), id: id)
        let disposition: WaiterDisposition = inFlight ? .nextCycle : .activeCycle
        registry.insert(
          id,
          waiter: PendingWaiter(
            deadline: deadline,
            minGeneration: minGeneration,
            disposition: disposition,
            publishes: publish,
            timerWorkItem: workItem,
            continuation: continuation))

        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          deadline: .now() + .nanoseconds(nanos),
          execute: workItem)

        if inFlight {
          if publish { nextCyclePublishes = true }
          nextRequested = true
        } else {
          startCycle(publishes: publish)
        }
      }
    } onCancel: {
      registry.markEarlyCancelled(id)
      Task { @MainActor [weak self] in
        self?.cancelWaiter(id: id)
      }
    }
  }

  private func startCycle(publishes: Bool) {
    inFlight = true
    nextRequested = false
    activeCyclePublishes = publishes
    nextCyclePublishes = false
    registry.promoteNextToActive()
    let cycleGeneration = generation
    Self.dispatchRead(
      on: queue,
      reader: reader,
      lane: WeakBox(self),
      cycleGeneration: cycleGeneration)
  }

  private func completeCycle(value: Value, cycleGeneration: UInt64) {
    // The lane stays in flight until this cycle's waiters are resolved: a `trigger()`, `fetch` or
    // `invalidate()` made from inside `onPublish` (a grant edge clearing a stuck state, #4532) then
    // queues the next read instead of starting it now, so its waiters never get this cycle's value.
    defer {
      inFlight = false
      let hasNextWaiter = registry.snapshot().contains(where: { $0.1.disposition == .nextCycle })
      if nextRequested || hasNextWaiter {
        let nextPublishes =
          nextCyclePublishes
          || registry.snapshot().contains(where: { $0.1.disposition == .nextCycle && $0.1.publishes })
        startCycle(publishes: nextPublishes)
      }
    }
    let wasRefreshCycle = activeCyclePublishes
    activeCyclePublishes = false
    let now = ContinuousClock.now

    // First expire any waiters whose deadline has already elapsed even if their timer hasn't run.
    for (id, waiter) in registry.snapshot() where now > waiter.deadline {
      resolveWaiter(id: id, outcome: .unavailable)
    }

    if cycleGeneration == generation {
      let hasPublishingWaiter = registry.snapshot().contains {
        $0.1.disposition == .activeCycle && $0.1.publishes && $0.1.minGeneration <= cycleGeneration
      }
      if wasRefreshCycle || hasPublishingWaiter {
        onPublish?(value)
      }
    }

    if cycleGeneration == generation {
      for (id, waiter) in registry.snapshot()
      where waiter.disposition == .activeCycle && waiter.minGeneration <= cycleGeneration
      {
        resolveWaiter(id: id, outcome: .value(value))
      }
    } else {
      // Stale cycle invalidated before or during onPublish: active waiters move to trailing cycle if still alive.
      registry.promoteActiveToNext()
      let remaining = registry.snapshot()
      if remaining.contains(where: { $0.1.disposition == .nextCycle }) {
        nextRequested = true
        if wasRefreshCycle
          || remaining.contains(where: { $0.1.disposition == .nextCycle && $0.1.publishes })
        {
          nextCyclePublishes = true
        }
      } else if wasRefreshCycle {
        nextCyclePublishes = true
        nextRequested = true
      }
    }
  }

  private func expireWaiter(id: UUID) {
    resolveWaiter(id: id, outcome: .unavailable)
  }

  private func cancelWaiter(id: UUID) {
    registry.discardEarlyCancelled(id)
    resolveWaiter(id: id, outcome: .cancelled)
  }

  private func resolveWaiter(id: UUID, outcome: PermissionQueryOutcome<Value>) {
    registry.discardEarlyCancelled(id)
    guard let waiter = registry.take(id) else { return }
    waiter.timerWorkItem?.cancel()
    waiter.continuation.resume(returning: outcome)
  }

  static func clampedNanoseconds(_ remaining: Duration) -> Int? {
    guard remaining > .zero else { return nil }
    let secs = min(remaining.components.seconds, 86_400)
    let subNanos = max(0, Int64(remaining.components.attoseconds / 1_000_000_000))
    return Int(max(1, secs * 1_000_000_000 + subNanos))
  }
}

/// Manages microphone, accessibility, and calendar permission checks off `@MainActor`.
@MainActor
@Observable
public final class PermissionsService {
  /// Seeded initial permission state (primarily for synchronous unit tests and previews).
  public struct Snapshot: Sendable, Equatable {
    public var microphoneStatus: AVAuthorizationStatus
    public var calendarStatus: CalendarAccess.Status
    public var accessibilityGranted: Bool
    /// #4923: the event-posting answer paired with a trusted seed; nil = none yet. Read only when
    /// the service has a posting reader.
    public var accessibilityEventPosting: Bool?

    public init(
      microphoneStatus: AVAuthorizationStatus = .notDetermined,
      calendarStatus: CalendarAccess.Status = .notAsked,
      accessibilityGranted: Bool = false,
      accessibilityEventPosting: Bool? = nil
    ) {
      self.microphoneStatus = microphoneStatus
      self.calendarStatus = calendarStatus
      self.accessibilityGranted = accessibilityGranted
      self.accessibilityEventPosting = accessibilityEventPosting
    }
  }

  public enum Domain: Sendable {
    case microphone
    case accessibility
    case calendar
  }

  /// #4923: what Accessibility lets the app do. On macOS 27.3 "Choose Apps" leaves Accessibility
  /// trusted but blocks event posting, so the dictation key hears nothing (limited); only
  /// "Override System Protections" is full. Without a posting reader (older macOS, tests) a
  /// trusted read is full, as before.
  public enum AccessibilityAccess: Equatable, Sendable {
    /// Accessibility is not trusted.
    case denied
    /// Trusted, and the posting answer for this grant has not arrived yet: never treated as full.
    case pending
    /// Trusted, but event posting is blocked (Choose Apps on macOS 27.3).
    case limited
    /// Trusted and posting works, or no posting check runs on this Mac.
    case full
  }

  /// #4923: one background Accessibility read. `posting` is read only when trusted and a posting
  /// reader exists; nil otherwise, and nil for an Accessibility-only answer (a prompt, a click).
  struct AccessibilityReading: Equatable, Sendable {
    var trusted: Bool
    var posting: Bool?
  }

  public private(set) var microphoneStatus: AVAuthorizationStatus
  /// #4017: calendar access, stored so the EnviousMeet page's rows redraw when it changes.
  /// Refreshed after each request and when the app becomes active.
  public private(set) var calendarStatus: CalendarAccess.Status
  public private(set) var accessibilityGranted: Bool {
    didSet {
      // Every writer (lane result, Grant, Smart Grant, simulation) lands here, so this is the one
      // place a real grant is noticed. Simulated values never count.
      guard !isSimulated, accessibilityGranted else { return }
      // #4532 D2: remember that Accessibility worked for this build on this Mac.
      markAccessibilityEverGranted()
      // #4532 D3: a real false-to-true edge, once (never the first resolved read). #4923: not
      // during a limited repair episode; its paired re-add sample decides the one listener action.
      if !oldValue && !suppressGrantEdge && limitedRepair == nil { onAccessibilityGranted?() }
    }
  }

  /// #4923: the classified Accessibility state; nil before the first read resolves. Written only
  /// by `publishAccessibility()`, always before `accessibilityGranted`, so the grant callback and
  /// every observer see both. `accessibilityGranted` keeps meaning raw Accessibility trust.
  public private(set) var accessibilityAccess: AccessibilityAccess? = nil

  /// #4923: true while Accessibility is trusted but event posting is blocked (Choose Apps).
  public var accessibilityLimited: Bool { accessibilityAccess == .limited }

  /// #4923: whether this service pairs each trusted read with an event-posting read. Off by
  /// default; then a trusted read is full (the behavior before #4923).
  public let eventPostingCheckEnabled: Bool

  private var realMicrophoneStatus: AVAuthorizationStatus
  private var realCalendarStatus: CalendarAccess.Status
  private var realAccessibilityGranted: Bool
  /// #4923: the real posting answer paired with the current real grant. Cleared by a denied read,
  /// so a new grant never borrows an earlier grant's answer; nil while that grant has none.
  private var realEventPosting: Bool? = nil

  private var hasResolvedMicrophone: Bool
  private var hasResolvedCalendar: Bool
  private var hasResolvedAccessibility: Bool
  private var launchAXDismissalPending = false
  private var simulationGeneration: UInt64 = 0

  /// #4532 D3: called once on each real false-to-true Accessibility edge, from a refresh, a Grant
  /// press or a Smart Grant repair; never for the initial read or a simulation change. The
  /// keyboard listener retries at once instead of on its 5 s timer. A separate slot because
  /// `onPermissionChange` is MenuBarController's single slot.
  public var onAccessibilityGranted: (() -> Void)?
  /// True while ending a DEBUG simulation re-reads the real value, or while the first read
  /// resolves: neither is a grant edge.
  private var suppressGrantEdge = false

  /// #4532 D2: true once Accessibility has read granted for this build on this Mac (per-build key
  /// on `.standard`, like the warning dismissal, because TCC grants are per build). Never cleared.
  /// With `onboardingEverCompleted` it marks a returning user, the only kind Smart Grant resets.
  public private(set) var accessibilityEverGranted: Bool

  /// #4532: the Accessibility self-repair a Grant press may run. Pairs the app's own bundle id
  /// (allowlisted) with the resetter, so a test can never name a real id without also replacing
  /// the real reset.
  public struct AccessibilitySelfHeal: Sendable {
    /// tools-and-apps.md RULE: tccutil-bundle-id-scope: only our own two ids, never a bare reset.
    public static let allowedBundleIDs: Set<String> = [
      "com.enviouswispr.app", "com.enviouswispr.app.dev",
    ]
    /// What one reset did. `skippedTrusted`: Accessibility already worked again right before the
    /// launch, so nothing ran (a reset then would clear a working grant).
    /// `timedOut`: `tccutil` passed `resetDeadline` and was stopped; the repair makes no further
    /// Accessibility call then and opens the pane.
    public enum Outcome: Sendable { case reset, failed, skippedTrusted, timedOut }

    public let bundleID: String
    public let reset: @Sendable (String) async -> Outcome
    /// Sends `permission.status context=self_heal` with the outcome and the attempt's `heal_id`.
    /// Injected so a test captures its own repair without the process-wide telemetry hook.
    public let report: @MainActor @Sendable (_ status: String, _ healID: String) -> Void

    /// Nil unless `bundleID` is one of `allowedBundleIDs` (test runners and renamed copies get no
    /// repair).
    public init?(
      bundleID: String?, reset: @escaping @Sendable (String) async -> Outcome,
      report: @escaping @MainActor @Sendable (_ status: String, _ healID: String) -> Void = {
        TelemetryService.shared.permissionStatus(
          permission: "accessibility", status: $0, context: "self_heal", healID: $1)
      }
    ) {
      guard let bundleID, Self.allowedBundleIDs.contains(bundleID) else { return nil }
      self.bundleID = bundleID
      self.reset = reset
      self.report = report
    }

    /// `tccutil` answers in well under a second; a stalled one is ended after this.
    static let resetDeadline: Duration = .seconds(5)

    /// The repair stops waiting for `reset` after this, even when the reset's own trust check
    /// stalls before `resetDeadline` starts.
    static let resetWaitLimit: Duration = resetDeadline + .seconds(2)

    /// Runs `reset` in its own task and waits for it at most `limit`. The outcome is nil when the
    /// wait expired; the task is then cancelled, so a trust check that ends late launches no
    /// reset. The task is returned so the caller keeps repairs closed until it really ends.
    static func boundedReset(
      _ reset: @escaping @Sendable (String) async -> Outcome, _ bundleID: String, limit: Duration
    ) async -> (outcome: Outcome?, worker: Task<Outcome, Never>) {
      final class OneShot: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome?, Never>?
        init(_ continuation: CheckedContinuation<Outcome?, Never>) {
          self.continuation = continuation
        }
        func resume(_ outcome: Outcome?) {
          let pending: CheckedContinuation<Outcome?, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
          }
          pending?.resume(returning: outcome)
        }
      }
      let worker = Task { await reset(bundleID) }
      let outcome = await withCheckedContinuation { continuation in
        let once = OneShot(continuation)
        let timer = Task {
          do { try await Task.sleep(for: limit) } catch { return }  // cancelled: the worker won
          once.resume(nil)
        }
        Task {
          let outcome = await worker.value
          once.resume(outcome)  // recorded first, so a cancelled timer never wins
          timer.cancel()
        }
      }
      if outcome == nil { worker.cancel() }
      return (outcome, worker)
    }

    /// The running app's own id with the real reset.
    public static var live: AccessibilitySelfHeal? {
      AccessibilitySelfHeal(bundleID: Bundle.main.bundleIdentifier, reset: { await liveReset($0) })
    }

    /// Runs `/usr/bin/tccutil reset Accessibility <id>` off the main actor as the logged-in user
    /// (no admin). It clears only this app's Accessibility entry, so the switch shows off and
    /// the user turns it on once. `.reset` only for a clean exit 0. Trust is read once more
    /// right before the launch; what remains is the OS race between that read and the launch.
    /// A reset that has not exited after `resetDeadline` is ended and counts as `.failed`, so a
    /// stalled `tccutil` still reaches the failure path (the pane opens) and frees the repair.
    @concurrent static func liveReset(
      _ bundleID: String, isTrusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
    ) async -> Outcome {
      // Off the main actor, in the caller's task, so a cancelled (expired) repair launches no
      // reset. The trust check is injected like the service's readers (#5236 off-main guard).
      if isTrusted() { return .skippedTrusted }
      if Task.isCancelled { return .failed }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
      process.arguments = ["reset", "Accessibility", bundleID]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      do { try process.run() } catch { return .failed }
      let deadline = ContinuousClock.now + resetDeadline
      while process.isRunning {
        guard ContinuousClock.now < deadline else {
          process.terminate()
          // Wait briefly for the stopped tool to exit, so a next repair does not overlap it.
          let exitDeadline = ContinuousClock.now + .seconds(1)
          while process.isRunning, ContinuousClock.now < exitDeadline {
            try? await Task.sleep(for: .milliseconds(50))
          }
          return .timedOut
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
      return process.terminationReason == .exit && process.terminationStatus == 0
        ? .reset : .failed
    }
  }

  private let selfHeal: AccessibilitySelfHeal?
  private let onboardingEverCompleted: @MainActor () -> Bool
  private let flagStore: UserDefaults
  /// #5625: this app build. A saved repair from another build is ignored.
  private let appBuild: String
  private let now: () -> Date
  static let accessibilityEverGrantedKey = "ew.accessibility.everGranted"
  /// One reset at a time; a press while one runs takes today's prompt path.
  private var selfHealInFlight = false
  /// #4532 §16: after a reset the app can be missing from the Accessibility list until a later
  /// prompt re-adds it. Set after a repair; the next monitor tick prompts once more if still
  /// untrusted, then clears.
  private var promptRetryPending = false

  /// Called when either permission's status changes — set by AppDelegate/MenuBarController for
  /// icon and menu updates. #2549: renamed from `onAccessibilityChange`; the monitor below now
  /// observes both permissions, so a single accessibility-only name would be misleading.
  public var onPermissionChange: (() -> Void)?

  /// #4532 W1'': Accessibility reads granted, but the shortcut listener cannot make a tap (two
  /// trusted tap-creation failures in a row, from `HotkeyService`). In memory only.
  public private(set) var accessibilityStuck = false

  public func setAccessibilityStuck(_ stuck: Bool) {
    guard stuck != accessibilityStuck else { return }
    accessibilityStuck = stuck
    if stuck { stuckEpisode += 1 }
    if stuck, !isSimulated, let selfHeal {
      // A new repair episode, unless this launch is settling a repair restart: then the restart
      // did not fix it (stuck is the confirmed failure) and the episode keeps its id.
      // While the launch read is pending, only the first listener result belongs to the restart.
      let lendsMarkerID = pendingMarkerHealID != nil && firstListenerResult == nil
      let healID =
        awaitingRelaunchOutcome ?? (lendsMarkerID ? pendingMarkerHealID : nil) ?? UUID().uuidString
      if lendsMarkerID { firstListenerResult = false }
      stuckHealID = healID
      selfHeal.report("stuck", healID)
      resolveRelaunchOutcome(fixed: false)
    }
    if stuck {
      restartMonitoringIfNeeded()  // keeps the cached read live while stuck
    } else {
      stuckHealID = nil  // the episode ended; a later one gets its own id
      // Stuck also clears when a retry finds Accessibility switched off; read it now (polling may
      // be stopped) so the not-allowed warning takes over and monitoring watches for the grant.
      refreshAccessibilityStatus()
      restartMonitoringIfNeeded()
    }
    invalidateIneligibleRepairRelaunch()  // #4923: an ended stuck episode never restarts later
    onPermissionChange?()
  }

  /// #4532 W2'' / #4923: why a repair restart is asked for. AppKit's busy check differs only in
  /// the Setup window, which a limited restart may close (Setup reopens on its saved step).
  public enum RepairRelaunchKind: Sendable, Equatable {
    /// The shortcut listener cannot make a tap (#4532); Grant asked.
    case stuck
    /// A confirmed re-add still reads limited (#4923); the app asks once by itself.
    case limited
  }

  /// #4532 W2'': restarts the app once to repair a stuck listener; wired by AppKit, nil = none.
  /// `commit` runs inside AppKit's termination callback; `notRelaunched` when no quit happened.
  public var requestRepairRelaunch:
    (
      @MainActor (
        _ kind: RepairRelaunchKind,
        _ commit: @escaping @MainActor () -> Void,
        _ notRelaunched: @escaping @MainActor (_ cancelled: Bool) -> Void,
        _ stillWanted: @escaping @MainActor () -> Bool
      ) -> Void
    )?

  /// One repair restart request: its kind and the episode (stuck) or edge (limited) id.
  private struct RepairRelaunchRequest: Equatable {
    let kind: RepairRelaunchKind
    let id: String
  }
  /// One hand-off to AppKit: a request plus its own submission id, so a callback from an earlier
  /// submission of the same episode (a manual retry after a refusal) is told apart.
  private struct RepairRelaunchSubmission {
    let request: RepairRelaunchRequest
    let token = UUID()
    /// Latched once the request is no longer eligible: it never becomes wanted again, even if the
    /// state comes back before AppKit checks. The slot stays owned until its own callback.
    var invalidated = false
  }
  /// #4923: the one submission handed to AppKit (waiting or quitting), across both kinds. Only its
  /// own callbacks release it or commit.
  private var relaunchOwner: RepairRelaunchSubmission?
  /// A request that arrived while another owned the slot; handed over, if still wanted, when the
  /// owner is cancelled or refused.
  private var relaunchWaiting: RepairRelaunchRequest?
  /// A repair restart ran this episode: Grant opens the pane until a real install succeeds.
  private var repairRestartSpent = false
  /// The current stuck episode's id: set on the stuck transition, ended when stuck clears or a
  /// real install succeeds.
  private var stuckHealID: String?
  /// Set at launch by a valid marker while trusted: the restart's id, until a real install
  /// (fixed) or the stuck confirmation (still stuck) settles it.
  private var awaitingRelaunchOutcome: String?
  /// A real listener install happened this launch (it can come before the marker is read).
  private var listenerInstalledThisLaunch = false
  public static let healAfterRelaunchKey = "ew.accessibility.healAfterRelaunch"
  /// A marker older than this (or from the future) is discarded, never acted on.
  static let healMarkerLifetime: TimeInterval = 120

  private var accessibilityMonitorTask: Task<Void, Never>?
  private var microphoneMonitorTask: Task<Void, Never>?

  private final class SnapshotTimerBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [UUID: DispatchWorkItem]())

    func insert(_ id: UUID, workItem: DispatchWorkItem) {
      lock.withLock { $0[id] = workItem }
    }

    func remove(_ id: UUID) {
      let item = lock.withLock { $0.removeValue(forKey: id) }
      item?.cancel()
    }

    func cancelAll() {
      let items = lock.withLock { map -> [DispatchWorkItem] in
        let values = Array(map.values)
        map.removeAll()
        return values
      }
      for item in items { item.cancel() }
    }
  }

  private struct SnapshotWaiter {
    let deadline: ContinuousClock.Instant
    let emit: @MainActor () -> Void
  }
  private var initialSnapshotWaiters: [UUID: SnapshotWaiter] = [:]
  private let initialSnapshotTimers = SnapshotTimerBox()
  private var pendingPromptMicGrant = false
  private var pendingPromptCalendarGrant = false

  /// Whether the user has explicitly dismissed the accessibility warning banner.
  /// Stored property so @Observable tracks changes and SwiftUI re-renders.
  /// Synced to UserDefaults in didSet so it survives restarts.
  public private(set) var accessibilityWarningDismissed: Bool = UserDefaults.standard.bool(
    forKey: "accessibilityWarningDismissed")
  {
    didSet {
      UserDefaults.standard.set(
        accessibilityWarningDismissed, forKey: "accessibilityWarningDismissed")
    }
  }

  /// Resolved microphone authorization, or `nil` while the initial off-main read is still pending
  /// (and no DEBUG override is active).
  public var resolvedMicrophoneStatus: AVAuthorizationStatus? {
    #if DEBUG
      if let microphone = simulated?.microphone { return microphone }
    #endif
    return hasResolvedMicrophone ? realMicrophoneStatus : nil
  }

  /// Resolved Accessibility grant, or `nil` while the initial off-main read is still pending
  /// (and no DEBUG override is active).
  public var resolvedAccessibilityGranted: Bool? {
    #if DEBUG
      if let accessibility = simulated?.accessibility { return accessibility }
    #endif
    return hasResolvedAccessibility ? realAccessibilityGranted : nil
  }

  /// #4923: the one Accessibility classification Setup reads, cached. Pending (a trusted answer
  /// still waiting for its posting answer, or with the posting check on no answer at all yet) is
  /// never ready. With the check off it is nil until the first read and a trusted read is full,
  /// so Setup keeps its old behavior.
  public var resolvedAccessibilityAccess: AccessibilityAccess? {
    #if DEBUG
      if let simAX = simulated?.accessibility {
        return simAX ? (simulated?.accessibilityLimited == true ? .limited : .full) : .denied
      }
    #endif
    guard hasResolvedAccessibility else { return eventPostingCheckEnabled ? .pending : nil }
    return accessibilityAccess
  }

  /// #4532 W1'': which Accessibility warning the menu, the History banner and the Permissions row
  /// show. The stuck kinds name what Grant does now.
  public enum AccessibilityWarning: Equatable, Sendable {
    /// Accessibility is not allowed: paste needs it.
    case notAllowed
    /// Allowed, but the shortcut listener cannot start: Grant restarts the app once.
    case stuckWillRestart
    /// Stuck after the repair restart (or no restart is available): Grant opens the pane.
    case stuckOpensSettings
    /// #4923: allowed with Choose Apps, so the dictation key is blocked; Fix Now opens the
    /// Permissions settings page, where the user switches to Override.
    case limited
  }

  /// The one warning projection, ignoring dismissal; nil when nothing is wrong. Stuck wins over
  /// not allowed because `requestAccessibilityAccess()` repairs the stuck state first, under the
  /// same eligibility as here (not simulated, a repair available, Accessibility still read
  /// allowed); otherwise Grant takes the ordinary path and no stuck wording is shown.
  public var accessibilityProblem: AccessibilityWarning? {
    // Nothing shows before the first Accessibility read resolves (#4973).
    guard resolvedAccessibilityGranted != nil else { return nil }
    // #4923: limited wins over stuck. A Choose Apps grant also leaves the listener deaf, and a
    // repair restart or Smart Grant cannot fix it; only switching to Override can.
    if accessibilityAccess == .limited { return .limited }
    if accessibilityStuck, !isSimulated, selfHeal != nil, accessibilityGranted {
      let restarts = selfHeal != nil && !repairRestartSpent && requestRepairRelaunch != nil
      return restarts ? .stuckWillRestart : .stuckOpensSettings
    }
    return accessibilityGranted ? nil : .notAllowed
  }

  /// The warning to show now: `accessibilityProblem` minus a dismissal. A not-allowed dismissal
  /// is remembered until the next revocation; a stuck dismissal hides the History banner for that
  /// stuck episode only (the menu ignores it: `menuAccessibilityWarning`).
  public var accessibilityWarning: AccessibilityWarning? {
    guard let problem = accessibilityProblem else { return nil }
    switch problem {
    case .notAllowed:
      return accessibilityWarningDismissed ? nil : problem
    case .limited:
      // #4923: a limited dismissal hides the History banner for that limited episode only.
      return dismissedLimitedEpisode == limitedEpisode ? nil : problem
    case .stuckWillRestart, .stuckOpensSettings:
      return dismissedStuckEpisode == stuckEpisode ? nil : problem
    }
  }

  /// The menu bar's warning: a stuck shortcut stays in the menu after the History banner is
  /// dismissed (that dismissal is History's only); a not-allowed warning keeps today's dismissal.
  public var menuAccessibilityWarning: AccessibilityWarning? {
    guard let problem = accessibilityProblem else { return nil }
    return problem == .notAllowed ? accessibilityWarning : problem
  }

  /// True when the accessibility warning should be shown in the UI.
  /// Remains `false` before the first Accessibility check has resolved.
  public var shouldShowAccessibilityWarning: Bool {
    accessibilityWarning != nil
  }

  /// Counts stuck transitions this launch; a History dismissal names the episode it hid.
  private var stuckEpisode = 0
  private var dismissedStuckEpisode: Int?
  /// #4923: counts entries into limited this launch; a History dismissal names the one it hid.
  private var limitedEpisode = 0
  private var dismissedLimitedEpisode: Int?

  /// #4923: everything an observer reads about Accessibility. A change in any part notifies
  /// `onPermissionChange`, also when raw trust and warning visibility stay the same.
  private struct AccessibilityPublication: Equatable {
    var granted: Bool
    var access: AccessibilityAccess?
    var warning: AccessibilityWarning?
    var menuWarning: AccessibilityWarning?
  }

  private var accessibilityPublication: AccessibilityPublication {
    AccessibilityPublication(
      granted: accessibilityGranted, access: accessibilityAccess, warning: accessibilityWarning,
      menuWarning: menuAccessibilityWarning)
  }

  private let accessibilityReader: @Sendable () -> Bool
  private let microphoneRequester: @MainActor () async -> Bool
  private let openMicrophoneSettings: @MainActor (URL) -> Void
  private let accessibilityPrompter: @MainActor () -> Bool
  private let calendarRequester: @Sendable () async -> Bool
  private let emitTelemetry: @MainActor (String, String, String) -> Void
  private let emitLimitedRelaunchOutcome: @MainActor (String, String, Bool) -> Void
  private let permissionPollIntervalNanoseconds: UInt64
  private let limitedRepairPollIntervalNanoseconds: UInt64

  private let accessibilityLane: PermissionQueryLane<AccessibilityReading>
  /// #4923: trust alone, for `liveAccessibilityGranted` (History paste and other trust-only
  /// callers), so a slow posting read never delays a trust answer that does not use it.
  private let accessibilityTrustLane: PermissionQueryLane<Bool>
  private let microphoneLane: PermissionQueryLane<AVAuthorizationStatus>
  private let calendarLane: PermissionQueryLane<CalendarAccess.Status>

  public init(
    accessibilityReader: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
    eventPostingReader: (@Sendable () -> Bool)? = nil,
    microphoneReader: @escaping @Sendable () -> AVAuthorizationStatus = {
      AVCaptureDevice.authorizationStatus(for: .audio)
    },
    microphoneRequester: @escaping @MainActor () async -> Bool = {
      await AVCaptureDevice.requestAccess(for: .audio)
    },
    openMicrophoneSettings: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
    accessibilityPrompter: @escaping @MainActor () -> Bool = {
      AXIsProcessTrustedWithOptions(
        ["AXTrustedCheckOptionPrompt" as CFString: true as CFBoolean] as CFDictionary)
    },
    calendarReader: @escaping @Sendable () -> CalendarAccess.Status = { CalendarAccess.status() },
    calendarRequester: @escaping @Sendable () async -> Bool = { await CalendarAccess.request() },
    emitTelemetry: @escaping @MainActor (String, String, String) -> Void = {
      TelemetryService.shared.permissionStatus(permission: $0, status: $1, context: $2)
    },
    emitLimitedRelaunchOutcome: @escaping @MainActor (
      _ status: String, _ id: String, _ resolved: Bool
    ) -> Void = {
      TelemetryService.shared.permissionStatus(
        permission: "accessibility", status: $0, context: "limited_relaunch", healID: $1,
        resolvedAfterRelaunch: $2)
    },
    permissionPollIntervalNanoseconds: UInt64 = UInt64(
      TimingConstants.accessibilityPollIntervalSec * 1_000_000_000),
    limitedRepairPollIntervalNanoseconds: UInt64 = UInt64(
      TimingConstants.accessibilityLimitedRepairPollIntervalSec * 1_000_000_000),
    initialSnapshot: Snapshot? = nil,
    selfHeal: AccessibilitySelfHeal? = .live,
    onboardingEverCompleted: @escaping @MainActor () -> Bool = { false },
    flagStore: UserDefaults = .standard,
    now: @escaping () -> Date = Date.init,
    appBuild: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
      ?? ""
  ) {
    self.accessibilityReader = accessibilityReader
    self.eventPostingCheckEnabled = eventPostingReader != nil
    self.microphoneRequester = microphoneRequester
    self.openMicrophoneSettings = openMicrophoneSettings
    self.accessibilityPrompter = accessibilityPrompter
    self.calendarRequester = calendarRequester
    self.emitTelemetry = emitTelemetry
    self.emitLimitedRelaunchOutcome = emitLimitedRelaunchOutcome
    self.permissionPollIntervalNanoseconds = permissionPollIntervalNanoseconds
    self.limitedRepairPollIntervalNanoseconds = limitedRepairPollIntervalNanoseconds
    self.selfHeal = selfHeal
    self.onboardingEverCompleted = onboardingEverCompleted
    self.flagStore = flagStore
    self.now = now
    self.appBuild = appBuild
    accessibilityEverGranted = flagStore.bool(forKey: Self.accessibilityEverGrantedKey)
    repairCandidate =
      eventPostingReader != nil
      && Self.isCurrentSavedRepair(
        flagStore.object(forKey: Self.limitedRepairKey), build: appBuild, now: now())

    if let initialSnapshot {
      self.realMicrophoneStatus = initialSnapshot.microphoneStatus
      self.realCalendarStatus = initialSnapshot.calendarStatus
      self.realAccessibilityGranted = initialSnapshot.accessibilityGranted
      let seededPosting =
        initialSnapshot.accessibilityGranted ? initialSnapshot.accessibilityEventPosting : nil
      self.realEventPosting = seededPosting
      self.microphoneStatus = initialSnapshot.microphoneStatus
      self.calendarStatus = initialSnapshot.calendarStatus
      self.accessibilityGranted = initialSnapshot.accessibilityGranted
      self.hasResolvedMicrophone = true
      self.hasResolvedCalendar = true
      self.hasResolvedAccessibility = true
      self.accessibilityAccess = Self.classify(
        trusted: initialSnapshot.accessibilityGranted, posting: seededPosting,
        checked: eventPostingReader != nil)
    } else {
      self.realMicrophoneStatus = .notDetermined
      self.realCalendarStatus = .notAsked
      self.realAccessibilityGranted = false
      self.microphoneStatus = .notDetermined
      self.calendarStatus = .notAsked
      self.accessibilityGranted = false
      self.hasResolvedMicrophone = false
      self.hasResolvedCalendar = false
      self.hasResolvedAccessibility = false
    }

    // #4923: Accessibility first; posting only when trusted, in the same background read, so a
    // trusted answer always arrives with its own posting answer.
    self.accessibilityLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.accessibility",
      reader: {
        let trusted = accessibilityReader()
        guard trusted, let eventPostingReader else {
          return AccessibilityReading(trusted: trusted, posting: nil)
        }
        return AccessibilityReading(trusted: true, posting: eventPostingReader())
      })
    self.accessibilityTrustLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.accessibility-trust",
      reader: accessibilityReader)
    self.microphoneLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.microphone",
      reader: microphoneReader)
    self.calendarLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.calendar",
      reader: calendarReader)

    self.accessibilityLane.onPublish = { [weak self] reading in
      self?.applyAccessibilityResult(reading, confirmed: true)
    }
    self.microphoneLane.onPublish = { [weak self] status in
      self?.applyMicrophoneResult(status)
    }
    self.calendarLane.onPublish = { [weak self] status in
      self?.applyCalendarResult(status)
    }

    // Property observers do not run in init; record a seeded trusted read here.
    if accessibilityGranted { markAccessibilityEverGranted() }

    if initialSnapshot == nil {
      refreshAllStatuses()
    }
  }

  private func markAccessibilityEverGranted() {
    guard !accessibilityEverGranted else { return }
    accessibilityEverGranted = true
    flagStore.set(true, forKey: Self.accessibilityEverGrantedKey)
  }

  deinit {
    initialSnapshotTimers.cancelAll()
  }

  #if DEBUG
    /// #4528 M5: simulated permissions for CLI UAT (the door's `onboarding permissions`). While
    /// set, every read answers the simulated value, requests show no system prompt and open no
    /// System Settings pane, and no permission telemetry is sent. A nil field reads the real
    /// value. Switchable on the already-built service; clearing it re-reads the real values.
    public struct SimulatedPermissions: Equatable, Sendable {
      public var microphone: AVAuthorizationStatus?
      public var accessibility: Bool?
      /// #4923: with `accessibility: true`, simulates a Choose Apps grant (limited). Ignored
      /// unless `accessibility` is true.
      public var accessibilityLimited: Bool
      /// #5647: with a simulated limited grant, pretends the limited restart is on its way.
      public var accessibilityRestartPending: Bool

      public init(
        microphone: AVAuthorizationStatus? = nil, accessibility: Bool? = nil,
        accessibilityLimited: Bool = false, accessibilityRestartPending: Bool = false
      ) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.accessibilityLimited = accessibilityLimited
        self.accessibilityRestartPending = accessibilityRestartPending
      }
    }

    /// #5625: pretend permissions never touch the saved repair; they keep their own
    /// "mid-repair" bit so the screens can be pictured. Limited sets it, full clears it,
    /// off keeps it.
    private var simulatedRepair = false

    public var simulated: SimulatedPermissions? {
      didSet {
        simulationGeneration &+= 1
        if let simAX = simulated?.accessibility {
          if simAX { simulatedRepair = simulated?.accessibilityLimited == true }
        } else {
          simulatedRepair = false
        }
        microphoneStatus = simulated?.microphone ?? realMicrophoneStatus
        suppressGrantEdge = true
        publishAccessibility()
        suppressGrantEdge = false
        restartMonitoringIfNeeded()  // #4923: a simulated limited grant is watched like a real one
        invalidateIneligibleRepairRelaunch()  // a simulation ends any waiting restart for good
        if simulated?.microphone == nil {
          microphoneLane.invalidate()
          microphoneLane.trigger()
        }
        if simulated?.accessibility == nil {
          invalidateAccessibilityReads()
          accessibilityLane.trigger()
        }
        resolveInitialSnapshotGatesIfReady()
        onPermissionChange?()
      }
    }
  #endif

  /// True while DEBUG simulation is on: no prompt, no settings pane, no telemetry.
  private var isSimulated: Bool {
    #if DEBUG
      return simulated != nil
    #else
      return false
    #endif
  }

  private func effectiveMicrophone(_ realStatus: AVAuthorizationStatus) -> AVAuthorizationStatus {
    #if DEBUG
      if let microphone = simulated?.microphone { return microphone }
    #endif
    return realStatus
  }

  /// #4923: the classification for one trusted answer and its posting answer.
  /// #4923: the production posting reader. Choose Apps exists from macOS 27.3; older systems get
  /// no reader, so the check is off and Accessibility stays AX-only there. The lane calls the
  /// reader only after AX reads trusted.
  public static func liveEventPostingReader(
    os: OperatingSystemVersion,
    preflight: @escaping @Sendable () -> Bool = { CGPreflightPostEventAccess() }
  ) -> (@Sendable () -> Bool)? {
    os.majorVersion > 27 || (os.majorVersion == 27 && os.minorVersion >= 3) ? preflight : nil
  }

  /// `permission.status` value for a committed classification (#4923); pending is never one.
  private static func statusName(_ access: AccessibilityAccess) -> String? {
    switch access {
    case .full: "granted"
    case .denied: "denied"
    case .limited: "limited"
    case .pending: nil
    }
  }

  /// The last committed real classification `permission.status` accounted for (#4923).
  private var reportedAccess: AccessibilityAccess?

  /// #4923, posting check on: one `permission.status` per committed classification change, from
  /// the real values (never a DEBUG simulation, never pending). The first committed value is the
  /// launch state: only a limited one is sent, as `launch`. Later changes are `changed`. This
  /// replaces the raw-trust `changed` row while the check is on, so a Choose Apps grant is never
  /// reported as granted.
  private func reportClassification(emit: Bool) {
    guard eventPostingCheckEnabled, hasResolvedAccessibility, !isSimulated else { return }
    let access = Self.classify(
      trusted: realAccessibilityGranted, posting: realEventPosting, checked: true)
    guard let status = Self.statusName(access), access != reportedAccess else { return }
    let first = reportedAccess == nil
    reportedAccess = access
    guard emit else { return }
    if first {
      if access == .limited { emitTelemetry("accessibility", status, "launch") }
    } else {
      emitTelemetry("accessibility", status, "changed")
    }
  }

  private static func classify(trusted: Bool, posting: Bool?, checked: Bool) -> AccessibilityAccess {
    guard trusted else { return .denied }
    guard checked else { return .full }
    switch posting {
    case true?: return .full
    case false?: return .limited
    case nil: return .pending
    }
  }

  /// #4923: the one writer of the published Accessibility state (raw trust and classification),
  /// from the real values or a DEBUG simulation. The classification is published first, so the
  /// grant callback in `accessibilityGranted`'s observer already sees it. Callers compare
  /// `accessibilityPublication` around it to notify.
  private func publishAccessibility() {
    var granted = realAccessibilityGranted
    var access: AccessibilityAccess? =
      hasResolvedAccessibility
      ? Self.classify(
        trusted: realAccessibilityGranted, posting: realEventPosting,
        checked: eventPostingCheckEnabled)
      : nil
    #if DEBUG
      if let simAX = simulated?.accessibility {
        granted = simAX
        access = simAX ? (simulated?.accessibilityLimited == true ? .limited : .full) : .denied
      }
    #endif
    if access == .limited, accessibilityAccess != .limited { limitedEpisode += 1 }
    if accessibilityAccess != access || accessibilityGranted != granted {
      accessibilityDecisionSerial &+= 1
    }
    if accessibilityAccess != access { accessibilityAccess = access }
    accessibilityGranted = granted
  }

  /// #4923: bumped by every published change of the Accessibility state (raw trust or
  /// classification). A nonpublishing fresh read, and Setup's Skip ahead at acceptance, use it to
  /// notice a newer decision.
  public private(set) var accessibilityDecisionSerial: UInt64 = 0

  /// An Accessibility-only answer (a prompt or a click-time read): it carries no posting answer.
  private func applyAccessibilityResult(_ nowGranted: Bool, emitChangeTelemetry: Bool = true) {
    applyAccessibilityResult(
      AccessibilityReading(trusted: nowGranted, posting: nil),
      emitChangeTelemetry: emitChangeTelemetry)
  }

  /// `confirmed`: a published background read (the only source of repair edges, #4923).
  private func applyAccessibilityResult(
    _ reading: AccessibilityReading,
    confirmed: Bool = false,
    emitChangeTelemetry: Bool = true
  ) {
    let nowGranted = reading.trusted
    let hadPriorResolved = hasResolvedAccessibility
    let wasRealGranted = realAccessibilityGranted
    let previous = accessibilityPublication

    realAccessibilityGranted = nowGranted
    // #4923: a paired answer replaces the posting answer. An Accessibility-only trusted answer
    // keeps the current grant's answer, but a new grant (no prior trusted read) has none yet:
    // pending, never full, until a paired read arrives. A denial ends the grant's answer.
    if !nowGranted {
      realEventPosting = nil
    } else if let posting = reading.posting {
      realEventPosting = posting
    } else if !(hadPriorResolved && wasRealGranted) {
      realEventPosting = nil
    }
    hasResolvedAccessibility = true
    // A repair's one retry prompt is for that repair's denial only: real trust ends it.
    if nowGranted { promptRetryPending = false }
    // #4532 D3: the first resolved read is the launch state, not a grant edge.
    let suppressed = suppressGrantEdge
    suppressGrantEdge = suppressed || !hadPriorResolved
    publishAccessibility()
    suppressGrantEdge = suppressed

    if launchAXDismissalPending {
      launchAXDismissalPending = false
      if !nowGranted {
        resetAccessibilityWarningDismissal()
      }
    }

    if hadPriorResolved && wasRealGranted != nowGranted {
      if wasRealGranted && !nowGranted {
        resetAccessibilityWarningDismissal()
        // #4532: a restart still waiting for its outcome did not fix the shortcut on its own; any
        // later recovery needs a new grant, so it is not credited to that restart. Polling resumes
        // below (`restartMonitoringIfNeeded`), whoever observed the denial.
        resolveRelaunchOutcome(fixed: false)
      }
      if emitChangeTelemetry && !isSimulated && !eventPostingCheckEnabled {
        emitTelemetry("accessibility", nowGranted ? "granted" : "denied", "changed")
      }
    }
    reportClassification(emit: emitChangeTelemetry)

    if confirmed, eventPostingCheckEnabled, !isSimulated { noteLimitedRepairSample(reading) }
    invalidateIneligibleRepairRelaunch()
    resolveLimitedRelaunchMarker()
    if previous != accessibilityPublication {
      onPermissionChange?()
    }
    restartMonitoringIfNeeded()
    resolveInitialSnapshotGatesIfReady()
  }

  private func publishMicrophoneState(_ effectiveReal: AVAuthorizationStatus) {
    let previousPublished = microphoneStatus
    realMicrophoneStatus = effectiveReal
    hasResolvedMicrophone = true
    let publishedNow = effectiveMicrophone(effectiveReal)
    microphoneStatus = publishedNow

    if previousPublished != publishedNow {
      onPermissionChange?()
    }
    restartMonitoringIfNeeded()
    resolveInitialSnapshotGatesIfReady()
  }

  private func applyMicrophoneResult(_ nowStatus: AVAuthorizationStatus) {
    var effectiveReal = nowStatus
    if pendingPromptMicGrant {
      if nowStatus == .notDetermined {
        effectiveReal = .authorized
      } else {
        pendingPromptMicGrant = false
      }
    }
    publishMicrophoneState(effectiveReal)
  }

  private func applyCalendarResult(_ nowStatus: CalendarAccess.Status) {
    var effective = nowStatus
    if pendingPromptCalendarGrant {
      if nowStatus == .notAsked {
        effective = .granted
      } else {
        pendingPromptCalendarGrant = false
      }
    }
    publishCalendarState(effective)
  }

  private func publishCalendarState(_ nowStatus: CalendarAccess.Status) {
    realCalendarStatus = nowStatus
    hasResolvedCalendar = true
    if calendarStatus != nowStatus {
      calendarStatus = nowStatus
    }
  }

  /// #4973 / #4974: schedules coalesced non-blocking off-main refreshes for the given domains.
  public func refreshAllStatuses(
    domains: Set<Domain> = [.microphone, .accessibility, .calendar]
  ) {
    if domains.contains(.accessibility) {
      #if DEBUG
        if simulated?.accessibility != nil {
          let previous = accessibilityPublication
          publishAccessibility()
          if previous != accessibilityPublication {
            onPermissionChange?()
          }
        } else {
          accessibilityLane.trigger()
        }
      #else
        accessibilityLane.trigger()
      #endif
    }
    if domains.contains(.microphone) {
      #if DEBUG
        if let simMic = simulated?.microphone {
          let prev = microphoneStatus
          microphoneStatus = simMic
          if prev != simMic {
            onPermissionChange?()
          }
        } else {
          microphoneLane.trigger()
        }
      #else
        microphoneLane.trigger()
      #endif
    }
    if domains.contains(.calendar) {
      calendarLane.trigger()
    }
  }

  /// #4017: reads calendar access off-main (after a request, or back from System Settings).
  public func refreshCalendarStatus() {
    calendarLane.trigger()
  }

  /// Coalesced non-blocking microphone status refresh off `@MainActor`.
  @discardableResult
  public func refreshMicrophoneStatusAsync(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<AVAuthorizationStatus> {
    await queryMicrophoneStatus(deadline: deadline, publish: true)
  }

  /// Bounded off-main calendar status refresh.
  @discardableResult
  public func refreshCalendarStatusAsync(bound: Duration = .seconds(2)) async -> PermissionQueryOutcome<
    CalendarAccess.Status
  > {
    await calendarLane.fetch(deadline: .now + bound)
  }

  /// Prompt for calendar access, honoring a confirmed `true` grant immediately even if the
  /// follow-up OS status read stalls; otherwise runs one bounded off-main clarification read.
  public func requestCalendarAccess(bound: Duration = .seconds(2)) async -> PermissionQueryOutcome<
    CalendarAccess.Status
  > {
    let simGen = simulationGeneration
    let granted = await calendarRequester()
    guard !Task.isCancelled else { return .cancelled }
    guard simulationGeneration == simGen else { return .unavailable }
    if granted {
      pendingPromptCalendarGrant = true
      publishCalendarState(.granted)
      calendarLane.invalidate()
      calendarLane.trigger()
      return .value(.granted)
    }
    calendarLane.invalidate()
    return await calendarLane.fetch(deadline: .now + bound)
  }

  /// Cached microphone-denied posture for menu bar and non-blocking `@MainActor` readers (#4974).
  public var cachedMicrophonePermissionIsDenied: Bool {
    switch microphoneStatus {
    case .denied, .restricted: return true
    default: return false
    }
  }

  /// Cached unasked microphone posture without invoking synchronous OS permission checks (#4973).
  public var cachedMicrophoneNeedsAsking: Bool {
    resolvedMicrophoneStatus == .notDetermined
  }

  /// Cached authorized microphone posture without invoking synchronous OS permission checks (#4973).
  public var cachedMicrophoneAuthorized: Bool {
    microphoneStatus == .authorized
  }

  /// Bounded off-main live microphone status query without mutating refresh caches/telemetry.
  public func liveMicrophoneStatus(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<AVAuthorizationStatus> {
    await queryMicrophoneStatus(deadline: deadline, publish: false)
  }

  private func queryMicrophoneStatus(
    deadline: ContinuousClock.Instant,
    publish: Bool
  ) async -> PermissionQueryOutcome<AVAuthorizationStatus> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }
    #if DEBUG
      if let simMic = simulated?.microphone {
        if publish { microphoneStatus = simMic }
        return .value(simMic)
      }
    #endif

    let simGen = simulationGeneration
    let outcome =
      publish
      ? await microphoneLane.fetch(deadline: deadline)
      : await microphoneLane.fetchLive(deadline: deadline)
    if Task.isCancelled { return .cancelled }
    if case .cancelled = outcome { return .cancelled }
    if case .unavailable = outcome { return .unavailable }
    guard ContinuousClock.now <= deadline else { return .unavailable }
    if simulationGeneration != simGen {
      #if DEBUG
        if let simMic = simulated?.microphone {
          if publish { microphoneStatus = simMic }
          return .value(simMic)
        }
      #endif
      return .unavailable
    }
    guard case .value(let rawStatus) = outcome else { return .unavailable }
    let status = (pendingPromptMicGrant && rawStatus == .notDetermined) ? .authorized : rawStatus
    return .value(status)
  }

  /// Bounded off-main live microphone denial query (`.denied` or `.restricted`).
  public func liveMicrophonePermissionIsDenied(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<Bool> {
    switch await liveMicrophoneStatus(deadline: deadline) {
    case .value(let status):
      return .value(status == .denied || status == .restricted)
    case .unavailable:
      return .unavailable
    case .cancelled:
      return .cancelled
    }
  }

  /// Bounded off-main live microphone `.notDetermined` query.
  public func liveMicrophoneNeedsAsking(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<Bool> {
    switch await liveMicrophoneStatus(deadline: deadline) {
    case .value(let status):
      return .value(status == .notDetermined)
    case .unavailable:
      return .unavailable
    case .cancelled:
      return .cancelled
    }
  }

  /// Bounded off-main live Accessibility trust query without mutating refresh caches/telemetry.
  public func liveAccessibilityGranted(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<Bool> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }
    #if DEBUG
      if let simAX = simulated?.accessibility {
        return .value(simAX)
      }
    #endif

    let simGen = simulationGeneration
    let outcome = await accessibilityTrustLane.fetchLive(deadline: deadline)
    if Task.isCancelled { return .cancelled }
    if case .cancelled = outcome { return .cancelled }
    if case .unavailable = outcome { return .unavailable }
    guard ContinuousClock.now <= deadline else { return .unavailable }
    if simulationGeneration != simGen {
      #if DEBUG
        if let simAX = simulated?.accessibility { return .value(simAX) }
      #endif
      return .unavailable
    }
    guard case .value(let trusted) = outcome else { return .unavailable }
    return .value(trusted)
  }

  /// #4923: a bounded, nonpublishing fresh Accessibility classification for Setup's Skip ahead.
  /// It publishes nothing and confirms no repair edge. A timeout or cancellation is never an
  /// answer. A newer published decision that blocks (denied, pending or limited) wins over this
  /// read's answer, which is then unavailable.
  public func liveSetupAccessibility(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<AccessibilityAccess> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }
    #if DEBUG
      if simulated?.accessibility != nil, let access = resolvedAccessibilityAccess {
        return .value(access)
      }
    #endif

    let simGen = simulationGeneration
    let serial = accessibilityDecisionSerial
    let outcome = await accessibilityLane.fetchLive(deadline: deadline)
    if Task.isCancelled { return .cancelled }
    if case .cancelled = outcome { return .cancelled }
    if case .unavailable = outcome { return .unavailable }
    guard ContinuousClock.now <= deadline, simulationGeneration == simGen else {
      return .unavailable
    }
    guard case .value(let reading) = outcome else { return .unavailable }
    if accessibilityDecisionSerial != serial, resolvedAccessibilityAccess != .full {
      return .unavailable
    }
    return .value(
      Self.classify(
        trusted: reading.trusted, posting: reading.posting, checked: eventPostingCheckEnabled))
  }

  /// Request microphone access. Returns true if granted.
  public func requestMicrophoneAccess() async -> Bool {
    if isSimulated {
      #if DEBUG
        if let microphone = simulated?.microphone {
          microphoneStatus = microphone
          return microphone == .authorized
        }
      #endif
      // Partial simulation (`simulated?.microphone == nil`): return current non-prompting posture.
      return microphoneStatus == .authorized
    }
    let simGen = simulationGeneration
    let granted = await microphoneRequester()
    guard !Task.isCancelled, simulationGeneration == simGen, !isSimulated else {
      microphoneLane.invalidate()
      microphoneLane.trigger()
      return microphoneStatus == .authorized
    }
    let fallbackStatus: AVAuthorizationStatus = granted ? .authorized : .denied
    pendingPromptMicGrant = granted
    publishMicrophoneState(fallbackStatus)
    microphoneLane.invalidate()
    microphoneLane.trigger()
    emitTelemetry("microphone", granted ? "granted" : "denied", "request")
    return granted
  }

  /// #2549: request microphone access when not yet asked, or send the user to
  /// System Settings when access is already denied, using a bounded off-main check.
  public func requestMicrophoneAccessOrOpenSettings(bound: Duration = .seconds(1)) async {
    #if DEBUG
      if let simMic = simulated?.microphone {
        microphoneStatus = simMic
        return
      }
      if isSimulated { return }
    #endif

    let simGen = simulationGeneration
    let outcome = await microphoneLane.fetch(deadline: .now + bound)
    guard !Task.isCancelled, simulationGeneration == simGen, !isSimulated else { return }

    switch outcome {
    case .cancelled:
      return
    case .unavailable:
      openMicrophoneSettingsPane()
    case .value(let status):
      if status == .denied || status == .restricted {
        openMicrophoneSettingsPane()
      } else {
        _ = await requestMicrophoneAccess()
      }
    }
  }

  /// Opens System Settings directly on Privacy & Security, Microphone without running a prompt
  /// or waiting on a stalled TCC read (e.g., while startup checks remain unresolved).
  public func openMicrophoneSettingsPane() {
    if isSimulated { return }
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    else { return }
    openMicrophoneSettings(url)
  }

  /// #3972: opens System Settings on Privacy & Security, Screen & System Audio Recording, where
  /// EnviousMeet's call-sound capture is allowed. Only on an explicit user action; it grants
  /// nothing by itself. Through the same injected opener as the microphone pane.
  public func openSystemAudioRecordingSettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    else { return }
    openMicrophoneSettings(url)
  }

  /// #4528 M81: opens System Settings on Privacy & Security, Accessibility, where the switch for
  /// EnviousWispr lives. Opens nothing while simulated.
  public func openAccessibilitySettings() {
    if isSimulated { return }
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    else { return }
    openMicrophoneSettings(url)
  }

  /// #4017: opens System Settings on Privacy & Security, Calendars, where EnviousMeet's calendar
  /// access is allowed. Only on an explicit user action.
  public func openCalendarSettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
    else { return }
    openMicrophoneSettings(url)
  }

  /// Microphone authorization as a stable, content-free telemetry string.
  /// Telemetry Bible Phase 3 (#1172): fed into the launch `settings.snapshot`.
  public var microphoneStatusString: String {
    switch microphoneStatus {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "not_determined"
    @unknown default: return "unknown"
    }
  }

  /// Prompt the user to grant Accessibility permission in System Settings.
  /// Only called from explicit user action (e.g., Settings button). Never called automatically.
  /// Returns true if already granted; otherwise opens the System Settings prompt.
  ///
  /// #4532 Smart Grant: a returning user whose app is not trusted usually has a stale entry (the
  /// switch shows on, macOS no longer matches it, and the prompt does nothing). Then the press
  /// clears only this app's entry, prompts so the app is listed, and opens the Accessibility
  /// pane, where one switch turn fixes it. Returns false at once; the repair finishes async. A
  /// new user, a press while a repair runs, or a build without an allowlisted id takes today's
  /// prompt.
  ///
  /// #5501: on the new macOS permission pane the ordinary prompt may not appear. Setup
  /// asks to open the pane directly in that case. Repairs above the prompt own their own UI.
  public func requestAccessibilityAccess(openSettingsOnDenial: Bool = false) -> Bool {
    if isSimulated {
      #if DEBUG
        if let simAX = simulated?.accessibility {
          publishAccessibility()
          return simAX && !accessibilityLimited
        }
      #endif
      return accessibilityGranted
    }
    // #4532: read live at the click (like the prompt below, an explicit user action), then act on
    // the same projection the warnings show, so the click always does what the (now refreshed)
    // wording says. A denial first seen here is a real revocation: the read re-arms the warning
    // and reports the flip. A background read already running started before this one: drop it.
    // #4923: a press on a limited warning stays on the pane path even if the click-time read now
    // sees the grant removed (the user is mid-switch): a reset then would undo their work.
    let enteredLimited = accessibilityProblem == .limited
    applyAccessibilityResult(accessibilityReader())
    invalidateAccessibilityReads()
    // #4923: Choose Apps. A prompt, a reset or a repair restart cannot fix it: open the pane,
    // where the user switches to Override, and read again. No prompt and no telemetry here.
    // #5625: the same while that repair is open (removed, not yet re-added), and when a repair
    // saved by the last run is not yet checked and this click reads Accessibility off.
    if enteredLimited || accessibilityProblem == .limited || accessibilityRepairUnderway
      || (repairCandidate && !accessibilityGranted)
    {
      openAccessibilitySettings()
      accessibilityLane.trigger()
      return false
    }
    if selfHeal != nil, let problem = accessibilityProblem,
      problem == .stuckWillRestart || problem == .stuckOpensSettings
    {
      repairStuck()
      return false
    }
    if !selfHealInFlight, let selfHeal, !accessibilityGranted,
      accessibilityEverGranted || onboardingEverCompleted()
    {
      runSelfHeal(selfHeal)
      return false
    }
    let trusted = accessibilityPrompter()
    applyAccessibilityResult(trusted, emitChangeTelemetry: false)
    invalidateAccessibilityReads()
    accessibilityLane.trigger()
    // #4923: with the posting check on, a trusted answer is still pending (it may be Choose
    // Apps), so it sends no `granted` row; the lane's classified read reports the real state as
    // `changed`. A refusal is a real denial. Below 27.3 the row is unchanged.
    if !(trusted && eventPostingCheckEnabled) {
      emitTelemetry("accessibility", trusted ? "granted" : "denied", "request")
    }
    if openSettingsOnDenial && !trusted { openAccessibilitySettings() }
    return trusted
  }

  /// #4532 W2'': Grant while stuck. One restart per episode; after it, the pane only.
  private func repairStuck() {
    guard !repairRestartSpent, requestRepairRelaunch != nil else {
      openAccessibilitySettings()
      return
    }
    let healID = stuckHealID ?? UUID().uuidString
    stuckHealID = healID
    // One request per episode: a repeat click joins it. A request left by an ended episode
    // cancels itself on its id check and then hands the slot to this one.
    admitRepairRelaunch(RepairRelaunchRequest(kind: .stuck, id: healID))
  }

  /// #4923: one waiting or quitting restart across both kinds. A repeat of the owner or of the
  /// waiting request joins it; another request waits for the owner's cancellation or refusal.
  private func admitRepairRelaunch(_ request: RepairRelaunchRequest) {
    guard requestRepairRelaunch != nil else { return }
    if let owner = relaunchOwner {
      if owner.request == request, !owner.invalidated { return }
      relaunchWaiting = request
      return
    }
    submitRepairRelaunch(request)
  }

  private func submitRepairRelaunch(_ request: RepairRelaunchRequest) {
    guard let requestRepairRelaunch else { return }
    let submission = RepairRelaunchSubmission(request: request)
    let token = submission.token
    relaunchOwner = submission
    requestRepairRelaunch(
      request.kind,
      { [weak self] in self?.commitRepairRelaunch(token) },
      { [weak self] cancelled in self?.repairRelaunchEnded(token, cancelled: cancelled) },
      { [weak self] in self?.repairRelaunchStillWanted(token) ?? false })
  }

  /// Whether `request` may still restart, from cached state only (no side effects).
  private func repairRelaunchEligible(_ request: RepairRelaunchRequest) -> Bool {
    guard !isSimulated else { return false }  // a debug simulation never turns into a restart
    switch request.kind {
    case .stuck:
      // The episode that asked must still be stuck, Accessibility must still read allowed
      // (switched off, the ordinary repair applies instead), and not limited (#4923: a restart
      // cannot fix Choose Apps).
      return accessibilityStuck && stuckHealID == request.id && accessibilityAccess != .limited
        && accessibilityGranted
    case .limited:
      // #4923: the edge that asked must still be current and still read limited. Recovery,
      // a denial (even one only a click saw) or a newer edge ends it.
      return limitedRestartID == request.id && accessibilityAccess == .limited
    }
  }

  /// #4923: latches the owner, and drops the waiting request, once no longer eligible. Run after
  /// every state change that can end eligibility, so a quick change and change back between two
  /// AppKit checks cannot revive a request.
  /// A newer Accessibility answer supersedes every read in flight: the paired lane's and the
  /// trust-only lane's (#4923), so neither returns an answer older than it.
  private func invalidateAccessibilityReads() {
    accessibilityLane.invalidate()
    accessibilityTrustLane.invalidate()
  }

  private func invalidateIneligibleRepairRelaunch() {
    if let owner = relaunchOwner, !owner.invalidated, !repairRelaunchEligible(owner.request) {
      relaunchOwner?.invalidated = true
    }
    if let waiting = relaunchWaiting, !repairRelaunchEligible(waiting) { relaunchWaiting = nil }
  }

  /// Read every second while the restart waits and right before the quit. The cached read, never
  /// a live one; each check also asks for a fresh background read, so the cache a later check sees
  /// is about a second old at most.
  private func repairRelaunchStillWanted(_ token: UUID) -> Bool {
    invalidateIneligibleRepairRelaunch()
    guard let owner = relaunchOwner, owner.token == token, !owner.invalidated else { return false }
    refreshAccessibilityStatus()
    return true
  }

  /// No quit happened. Only the owner submission's own callback acts: it releases the slot, reports,
  /// and hands the slot to a waiting request that is still eligible.
  private func repairRelaunchEnded(_ token: UUID, cancelled: Bool) {
    guard let owner = relaunchOwner, owner.token == token else { return }
    relaunchOwner = nil
    let request = owner.request
    // #4923: a request no longer wanted ends as cancelled, whatever AppKit answered: no refusal
    // pane, no refusal hint.
    let cancelled = cancelled || owner.invalidated
    switch request.kind {
    case .stuck:
      // cancelled: no longer wanted while it waited (recovered, switched off, new episode).
      // Refused (the helper failed or the quit was refused): nothing restarted, so the restart
      // stays available to retry, and the Accessibility pane opens now as the other way out.
      if !isSimulated, let selfHeal {  // a debug simulation reports nothing
        if !cancelled { openAccessibilitySettings() }
        selfHeal.report(cancelled ? "relaunch_cancelled" : "relaunch_refused", request.id)
      }
    case .limited:
      // #4923: a refusal is not retried for the same edge; the episode remembers it so the
      // repair box can say to quit and reopen. A cancellation is not a refusal.
      if !cancelled, !isSimulated, limitedRestartID == request.id {
        limitedRestartID = nil
        limitedRelaunchRefused = true
      }
    }
    guard let waiting = relaunchWaiting else { return }
    relaunchWaiting = nil
    if repairRelaunchEligible(waiting) { submitRepairRelaunch(waiting) }
  }

  /// Inside AppKit's termination callback: synchronous, before teardown. Only a still-wanted owner
  /// commits.
  private func commitRepairRelaunch(_ token: UUID) {
    guard let owner = relaunchOwner, owner.token == token, !owner.invalidated else { return }
    let request = owner.request
    let marker: [String: Any] = ["t": now().timeIntervalSince1970, "id": request.id]
    switch request.kind {
    case .stuck:
      flagStore.set(marker, forKey: Self.healAfterRelaunchKey)
      selfHeal?.report("relaunch", request.id)
    case .limited:
      flagStore.set(marker, forKey: Self.limitedRelaunchKey)
    }
  }

  /// #4923: the limited repair episode, from the first confirmed limited sample until a full
  /// sample.
  private struct LimitedRepair {}
  private var limitedRepair: LimitedRepair?

  /// #5625: the repair is open and Accessibility does not read full: the user is between
  /// removing EnviousWispr from the list and re-adding it. The screens keep the repair box
  /// and a press opens the pane only. The real state (`accessibilityAccess`, telemetry,
  /// paste, recording) does not change.
  public var accessibilityRepairUnderway: Bool {
    #if DEBUG
      if simulated?.accessibility != nil { return simulatedRepair }
    #endif
    return limitedRepair != nil && resolvedAccessibilityAccess != .full
  }
  /// #5625: the open repair, saved so that quitting mid-repair does not offer a reset at the
  /// next launch. Written when a repair starts, written again when the removal is confirmed
  /// after a limited reading, deleted at a full reading.
  public static let limitedRepairKey = "ew.accessibility.limitedRepair"
  /// A saved repair older than this is ignored.
  static let limitedRepairLifetime: TimeInterval = 30 * 60
  /// A launch opens no repair from the saved one. It only holds it here until the first
  /// confirmed reading: off opens the repair, limited starts its own, full drops it.
  @ObservationIgnored private var repairCandidate = false

  private static func isCurrentSavedRepair(_ raw: Any?, build: String, now: Date) -> Bool {
    guard let saved = raw as? [String: Any], let stamp = saved["t"] as? Double,
      saved["build"] as? String == build
    else { return false }
    let age = now.timeIntervalSince1970 - stamp
    return age >= 0 && age <= limitedRepairLifetime
  }

  private func saveLimitedRepair() {
    flagStore.set(
      ["t": now().timeIntervalSince1970, "build": appBuild], forKey: Self.limitedRepairKey)
  }

  private func openLimitedRepair() {
    limitedRepair = LimitedRepair()
    limitedRelaunchRefused = false
    // A monitor asleep at the normal cadence would miss a quick change: replace it, so the
    // `restartMonitoringIfNeeded` at the end of this commit starts one at the repair cadence.
    accessibilityMonitorTask?.cancel()
    accessibilityMonitorTask = nil
  }
  /// #4923 / #5279: a confirmed denial followed by a confirmed trusted result with posting false
  /// permits one limited restart: a re-add inside a limited episode, or a first grant made while
  /// the app runs. The readings cannot identify who changed the grant or tell stale posting from
  /// Choose Apps: macOS keeps the posting answer this process read before the grant (measured on
  /// 27.3 26C5047e: trusted 1, posting 0 after an Override grant), and a fresh process reads it
  /// anew. A first confirmed limited sample without a prior confirmed denial (the launch state)
  /// does not restart.
  private var sawConfirmedOff = false
  /// #4923: the re-add edge whose limited restart may still run; nil when none may.
  private var limitedRestartID: String?
  /// #4923: this limited episode's restart was refused (nothing restarted). Cleared when the
  /// episode ends.
  public private(set) var limitedRelaunchRefused = false
  /// #5647: a limited restart is admitted and still wanted (submitted, or waiting behind another
  /// owner), so the repair box says the app restarts by itself. Read from the live request, never
  /// from `limitedRestartID`, which stays set with no restart hook or after an invalidated owner.
  public var limitedRestartPending: Bool {
    #if DEBUG
      if let simulated, let simAX = simulated.accessibility {
        return simAX && simulated.accessibilityLimited && simulated.accessibilityRestartPending
      }
    #endif
    if let owner = relaunchOwner, owner.request.kind == .limited, !owner.invalidated { return true }
    return relaunchWaiting?.kind == .limited
  }
  /// #4923: Accessibility went from limited to full (directly or through a re-add): the keyboard
  /// listener made under limited access is replaced once. Wired by AppKit.
  public var onAccessibilityLimitCleared: (() -> Void)?
  /// #4923: written at the limited restart's termination commit; observation only.
  public static let limitedRelaunchKey = "ew.accessibility.limitedRelaunch"
  /// #4923: what the first classified result after a limited restart showed: fixed when full,
  /// not fixed when denied or limited. Says nothing about key delivery. Read by telemetry later.
  public struct LimitedRelaunchResolution: Equatable, Sendable {
    public let id: String
    public let fixed: Bool
  }
  public private(set) var limitedRelaunchResolution: LimitedRelaunchResolution?
  /// The marker's id until the first classified launch result resolves it.
  private var pendingLimitedMarkerID: String?

  /// #4923: one confirmed (paired background) sample, never an Accessibility-only answer, a
  /// simulation or a nonpublishing read. Runs after the state is published.
  private func noteLimitedRepairSample(_ reading: AccessibilityReading) {
    guard reading.trusted else {
      // A denial ends any waiting limited restart; the episode waits for the re-add.
      limitedRestartID = nil
      if repairCandidate {
        repairCandidate = false
        openLimitedRepair()  // saved by the last run; its saved time stands
      } else if limitedRepair != nil && !sawConfirmedOff {
        saveLimitedRepair()  // the removal after a limited reading: the lifetime starts here
      }
      sawConfirmedOff = true
      return
    }
    guard let posting = reading.posting else { return }
    repairCandidate = false
    if posting {
      sawConfirmedOff = false
      flagStore.removeObject(forKey: Self.limitedRepairKey)
      guard limitedRepair != nil else { return }
      // Limited to full, directly or through a re-add: one listener replacement.
      limitedRepair = nil
      limitedRestartID = nil
      limitedRelaunchRefused = false
      onAccessibilityLimitCleared?()
    } else {
      if limitedRepair == nil {
        openLimitedRepair()  // a new episode
        saveLimitedRepair()
      }
      // The grant edge (a re-add, or #5279 a first grant), consumed once: still limited, so one
      // restart may read posting afresh. Without the edge (the launch state) nothing restarts.
      guard sawConfirmedOff else { return }
      sawConfirmedOff = false
      let edgeID = UUID().uuidString
      limitedRestartID = edgeID
      admitRepairRelaunch(RepairRelaunchRequest(kind: .limited, id: edgeID))
    }
  }

  /// #4923: at launch, read and delete the limited restart marker before acting on it.
  private func consumeLimitedRelaunchMarker() {
    let raw = flagStore.object(forKey: Self.limitedRelaunchKey)
    flagStore.removeObject(forKey: Self.limitedRelaunchKey)
    guard let marker = raw as? [String: Any], let stamp = marker["t"] as? Double,
      let id = marker["id"] as? String, UUID(uuidString: id) != nil
    else { return }
    let age = now().timeIntervalSince1970 - stamp
    guard age >= 0, age <= Self.healMarkerLifetime, !isSimulated else { return }
    pendingLimitedMarkerID = id
    resolveLimitedRelaunchMarker()
  }

  /// Resolves the marker once from the first real classified result; pending decides nothing.
  private func resolveLimitedRelaunchMarker() {
    guard let id = pendingLimitedMarkerID, !isSimulated, hasResolvedAccessibility else { return }
    let access = Self.classify(
      trusted: realAccessibilityGranted, posting: realEventPosting,
      checked: eventPostingCheckEnabled)
    guard let status = Self.statusName(access) else { return }  // pending decides nothing
    let fixed = access == .full
    pendingLimitedMarkerID = nil
    limitedRelaunchResolution = LimitedRelaunchResolution(id: id, fixed: fixed)
    // The one terminal outcome of a limited restart, from that same classification: the
    // permission result, not key delivery. Only where the posting check runs (27.3+).
    if eventPostingCheckEnabled { emitLimitedRelaunchOutcome(status, id, fixed) }
  }

  /// #4532 W3'': at launch, read and delete the marker before acting, so a crash cannot loop.
  private func consumeRepairMarker() {
    let raw = flagStore.object(forKey: Self.healAfterRelaunchKey)
    flagStore.removeObject(forKey: Self.healAfterRelaunchKey)
    guard let marker = raw as? [String: Any], let stamp = marker["t"] as? Double,
      let healID = marker["id"] as? String, UUID(uuidString: healID) != nil
    else { return }
    let age = now().timeIntervalSince1970 - stamp
    guard age >= 0, age <= Self.healMarkerLifetime, !isSimulated else { return }
    // Spent until a real install re-arms it; an install earlier this launch already did.
    repairRestartSpent = !listenerInstalledThisLaunch
    // A fresh background read decides (never a read on the launch thread, #4973). A read that
    // cannot finish in time decides nothing: the restart then reports no outcome. While it
    // reads, a stuck report keeps this repair's id and the first listener result is kept.
    pendingMarkerHealID = healID
    // A listener result from before this read counts as the first one.
    firstListenerResult = listenerInstalledThisLaunch ? true : (accessibilityStuck ? false : nil)
    repairMarkerDecision = Task { [weak self] in
      guard let self else { return }
      let outcome = await self.accessibilityLane.fetch(deadline: .now + .seconds(2))
      let firstResult = self.firstListenerResult
      self.pendingMarkerHealID = nil
      self.firstListenerResult = nil
      guard !self.isSimulated, case .value(let reading) = outcome else { return }
      if !reading.trusted {
        // Not listed or switched off after the restart: Smart Grant, under the same id.
        if let selfHeal = self.selfHeal, !self.selfHealInFlight {
          self.runSelfHeal(selfHeal, healID: healID)
        }
        return
      }
      self.awaitingRelaunchOutcome = healID
      // The first listener result settles it; with none yet, the next one will.
      if let fixed = firstResult { self.resolveRelaunchOutcome(fixed: fixed) }
    }
  }

  /// The repair id while a marker's launch read is pending, so a stuck report keeps it.
  private var pendingMarkerHealID: String?
  /// The first listener result (installed: true, stuck: false) seen while that read is pending.
  private var firstListenerResult: Bool?

  /// The launch decision for a repair marker, while it waits for its background read.
  private var repairMarkerDecision: Task<Void, Never>?

  #if DEBUG
    /// Tests only: returns once the launch decision for a repair marker (if any) is made.
    public func awaitRepairMarkerDecision() async {
      await repairMarkerDecision?.value
    }
  #endif

  /// #4532 W3'': a real keyboard listener install succeeded (from `HotkeyService`). Ends the stuck
  /// episode, re-arms the restart, and settles a pending restart as fixed.
  public func noteListenerInstalled() {
    if pendingMarkerHealID != nil, firstListenerResult == nil { firstListenerResult = true }
    listenerInstalledThisLaunch = true
    repairRestartSpent = false
    stuckHealID = nil
    invalidateIneligibleRepairRelaunch()
    resolveRelaunchOutcome(fixed: true)
  }

  private func resolveRelaunchOutcome(fixed: Bool) {
    guard let healID = awaitingRelaunchOutcome else { return }
    awaitingRelaunchOutcome = nil
    // Fixed: the restart is re-armed, whichever of the install and the marker read came first.
    if fixed { repairRestartSpent = false }
    selfHeal?.report(fixed ? "relaunch_fixed" : "relaunch_still_stuck", healID)
  }

  private func runSelfHeal(_ selfHeal: AccessibilitySelfHeal, healID: String = UUID().uuidString) {
    selfHealInFlight = true
    promptRetryPending = false  // a retry armed by an earlier repair is not this one's
    // A restart still waiting for its outcome did not fix the shortcut on its own: settle it now,
    // so a later install is not credited to that restart.
    resolveRelaunchOutcome(fixed: false)
    Task { [weak self] in
      guard let self else { return }
      // A reset that outlives its wait keeps repairs closed until it really ends.
      var stillRunning: Task<AccessibilitySelfHeal.Outcome, Never>?
      defer {
        if let stillRunning {
          Task { [weak self] in
            _ = await stillRunning.value
            self?.selfHealInFlight = false
          }
        } else {
          self.selfHealInFlight = false
        }
      }
      // The press set the cached grant to false. If the user turned the switch on since then, a
      // reset would clear a working grant: skip it, send no outcome, and show the real state.
      guard !self.isSimulated else { return }
      // A fresh background read (it publishes before it returns).
      let fresh = await self.accessibilityLane.fetch(deadline: .now + .seconds(2))
      guard !self.isSimulated else { return }
      guard case .value(let readingBeforeReset) = fresh else {
        // Accessibility did not answer in time: a reset would ask the same stalled call again.
        // Skip it and send the user to the pane, the repair's way out.
        self.openAccessibilitySettings()
        return
      }
      if readingBeforeReset.trusted { return }
      let (finished, worker) = await AccessibilitySelfHeal.boundedReset(
        selfHeal.reset, selfHeal.bundleID, limit: AccessibilitySelfHeal.resetWaitLimit)
      guard let outcome = finished, outcome != .timedOut else {
        // The reset did not answer in time: the pane only (no prompt, which is another trust call).
        if finished == nil { stillRunning = worker }
        guard !self.isSimulated else { return }
        selfHeal.report("reset_failed", healID)
        self.openAccessibilitySettings()
        return
      }
      // Simulation may have started while the reset ran: no prompt, pane or telemetry then.
      guard !self.isSimulated else { return }
      guard outcome != .skippedTrusted else { return self.refreshAccessibilityStatus() }
      selfHeal.report(outcome == .reset ? "reset" : "reset_failed", healID)
      // The prompt's answer is applied now, both ways, and decides the retry below. A background
      // read from before the reset may still be landing; it is dropped.
      let trusted = self.accessibilityPrompter()
      self.applyAccessibilityResult(trusted)
      self.invalidateAccessibilityReads()
      self.openAccessibilitySettings()
      self.refreshAccessibilityStatus()
      // One more prompt on the next poll, only while still untrusted; the monitor runs then.
      if !trusted {
        self.promptRetryPending = true
        self.restartMonitoringIfNeeded()
      }
    }
  }

  /// Coalesced non-blocking Accessibility status refresh off `@MainActor`.
  public func refreshAccessibilityStatus() {
    #if DEBUG
      if simulated?.accessibility != nil {
        publishAccessibility()
        return
      }
    #endif
    accessibilityLane.trigger()
  }

  #if DEBUG
    /// Tests only: one background Accessibility read, returning once its result is applied
    /// (the lane publishes before it resolves waiters), like `refreshMicrophoneStatusAsync`.
    @discardableResult
    public func refreshAccessibilityStatusAsync(
      deadline: ContinuousClock.Instant = .now + .seconds(2)
    ) async -> PermissionQueryOutcome<Bool> {
      if let simAX = simulated?.accessibility {
        publishAccessibility()
        return .value(simAX)
      }
      switch await accessibilityLane.fetch(deadline: deadline) {
      case .value(let reading): return .value(reading.trusted)
      case .unavailable: return .unavailable
      case .cancelled: return .cancelled
      }
    }
  #endif

  /// Mark the accessibility warning as dismissed by the user. While a stuck warning shows, only
  /// this stuck episode's History banner is dismissed (#4532 W1''): a later episode warns again.
  public func dismissAccessibilityWarning() {
    switch accessibilityProblem {
    case .limited:
      // #4923: History only, this limited episode only; the menu line stays.
      dismissedLimitedEpisode = limitedEpisode
    case .stuckWillRestart, .stuckOpensSettings:
      dismissedStuckEpisode = stuckEpisode
    case .notAllowed, nil:
      accessibilityWarningDismissed = true
    }
  }

  /// Re-arm the accessibility warning (e.g., after permission is revoked).
  public func resetAccessibilityWarningDismissal() {
    accessibilityWarningDismissed = false
  }

  /// Whether Accessibility permission has been granted.
  public var hasAccessibilityPermission: Bool {
    accessibilityGranted
  }

  /// Check Accessibility permission on launch (off-main, no prompt).
  /// When resolved denied, resets warning dismissal before releasing `afterInitialDictationSnapshot`.
  public func refreshOnLaunch() {
    defer {
      consumeRepairMarker()  // #4532 W3''
      consumeLimitedRelaunchMarker()  // #4923
    }
    if hasResolvedAccessibility {
      if !realAccessibilityGranted {
        resetAccessibilityWarningDismissal()
      }
      resolveInitialSnapshotGatesIfReady()
      return
    }
    launchAXDismissalPending = true
    refreshAccessibilityStatus()
  }

  private final class WeakServiceBox: @unchecked Sendable {
    weak var value: PermissionsService?
    init(_ value: PermissionsService) { self.value = value }
  }

  nonisolated private static func makeSnapshotExpireWorkItem(
    service: WeakServiceBox,
    id: UUID
  ) -> DispatchWorkItem {
    DispatchWorkItem {
      Task { @MainActor in
        service.value?.expireInitialSnapshotWaiter(id: id)
      }
    }
  }

  private func expireInitialSnapshotWaiter(id: UUID) {
    initialSnapshotTimers.remove(id)
    _ = initialSnapshotWaiters.removeValue(forKey: id)
  }

  /// Invokes `emit` once launch AX dismissal (if pending) and initial mic + AX resolution finish
  /// before `deadline`; if either remains unresolved past `deadline`, skips `emit()`.
  public func afterInitialDictationSnapshot(
    deadline: ContinuousClock.Instant = .now + .seconds(2),
    _ emit: @escaping @MainActor () -> Void
  ) {
    if !launchAXDismissalPending && resolvedMicrophoneStatus != nil
      && resolvedAccessibilityGranted != nil
    {
      emit()
      return
    }
    let remaining = deadline - ContinuousClock.now
    guard let nanos = PermissionQueryLane<AccessibilityReading>.clampedNanoseconds(remaining) else { return }

    let id = UUID()
    let workItem = Self.makeSnapshotExpireWorkItem(service: WeakServiceBox(self), id: id)
    initialSnapshotWaiters[id] = SnapshotWaiter(deadline: deadline, emit: emit)
    initialSnapshotTimers.insert(id, workItem: workItem)

    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + .nanoseconds(nanos),
      execute: workItem)
  }

  private func resolveInitialSnapshotGatesIfReady() {
    guard !launchAXDismissalPending,
      resolvedMicrophoneStatus != nil,
      resolvedAccessibilityGranted != nil,
      !initialSnapshotWaiters.isEmpty
    else { return }
    let now = ContinuousClock.now
    let waiters = initialSnapshotWaiters
    initialSnapshotWaiters.removeAll()
    initialSnapshotTimers.cancelAll()
    for waiter in waiters.values where now <= waiter.deadline {
      waiter.emit()
    }
  }

  /// #4532: also while the shortcut is stuck, so a switch-off is read within one poll.
  /// #4923: also while limited (to see the switch to Override) and while a trusted grant still
  /// waits for its posting answer.
  private var accessibilityMonitoringNeeded: Bool {
    !accessibilityGranted || accessibilityStuck || accessibilityAccess == .limited
      || accessibilityAccess == .pending
  }

  private var microphoneMonitoringNeeded: Bool {
    microphoneStatus != .authorized
  }

  /// Start smart polling for Accessibility AND Microphone permission on independent tasks so a
  /// stalled reader in one domain never delays monitoring of the other.
  public func startMonitoring() {
    let pollInterval = permissionPollIntervalNanoseconds

    if accessibilityMonitoringNeeded
      && (accessibilityMonitorTask == nil || accessibilityMonitorTask?.isCancelled == true)
    {
      let repairInterval = limitedRepairPollIntervalNanoseconds
      accessibilityMonitorTask = Task { [weak self] in
        while true {
          // #4923: faster while a Choose Apps repair runs (limited, then the removal and re-add),
          // so both edges are read at user speed. Everywhere else the normal cadence.
          let inRepair = self?.limitedRepair != nil
          try? await Task.sleep(nanoseconds: inRepair ? repairInterval : pollInterval)
          guard let self, !Task.isCancelled else { return }
          #if DEBUG
            if self.simulated?.accessibility != nil {
              self.publishAccessibility()
              // #4923: the same stop decision as a real read (limited and stuck keep polling).
              if !self.accessibilityMonitoringNeeded {
                self.accessibilityMonitorTask = nil
                return
              }
              continue
            }
          #endif
          let read = await self.accessibilityLane.fetch(deadline: .now + .seconds(2))
          guard !Task.isCancelled else { return }
          // The retry prompt runs only on a fresh denied read: never from a timed-out read, where
          // another trust call could stall too.
          if self.promptRetryPending, case .value(let reading) = read, !reading.trusted {
            self.promptRetryPending = false
            // #4532 §16: a retry prompt that answers trusted is applied like a lane read (one
            // `changed` flip), so the grant edge and the listener install happen on this tick.
            if !self.accessibilityGranted && !self.isSimulated && self.accessibilityPrompter() {
              self.applyAccessibilityResult(true)
              self.invalidateAccessibilityReads()
              // #4923: a new grant waits for its posting answer: read the pair now.
              if self.accessibilityAccess == .pending { self.accessibilityLane.trigger() }
            }
          }
          if !self.accessibilityMonitoringNeeded {
            self.promptRetryPending = false
            self.accessibilityMonitorTask = nil
            return
          }
        }
      }
    }

    if microphoneMonitoringNeeded
      && (microphoneMonitorTask == nil || microphoneMonitorTask?.isCancelled == true)
    {
      microphoneMonitorTask = Task { [weak self] in
        while true {
          try? await Task.sleep(nanoseconds: pollInterval)
          guard let self, !Task.isCancelled else { return }
          #if DEBUG
            if let simMic = self.simulated?.microphone {
              self.microphoneStatus = simMic
              if simMic == .authorized {
                self.microphoneMonitorTask = nil
                return
              }
              continue
            }
          #endif
          _ = await self.microphoneLane.fetch(deadline: .now + .seconds(2))
          guard !Task.isCancelled else { return }
          if self.microphoneStatus == .authorized {
            self.microphoneMonitorTask = nil
            return
          }
        }
      }
    }
  }

  /// Restart monitoring if not running and either permission is still missing.
  public func restartMonitoringIfNeeded() {
    let axNeeds =
      accessibilityMonitoringNeeded
      && (accessibilityMonitorTask == nil || accessibilityMonitorTask?.isCancelled == true)
    let micNeeds =
      microphoneMonitoringNeeded
      && (microphoneMonitorTask == nil || microphoneMonitorTask?.isCancelled == true)
    guard axNeeds || micNeeds else { return }
    startMonitoring()
  }
}
