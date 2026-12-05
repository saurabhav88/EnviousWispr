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

    public init(
      microphoneStatus: AVAuthorizationStatus = .notDetermined,
      calendarStatus: CalendarAccess.Status = .notAsked,
      accessibilityGranted: Bool = false
    ) {
      self.microphoneStatus = microphoneStatus
      self.calendarStatus = calendarStatus
      self.accessibilityGranted = accessibilityGranted
    }

    public static let authorized = Snapshot(
      microphoneStatus: .authorized,
      calendarStatus: .granted,
      accessibilityGranted: true)
  }

  public enum Domain: Sendable {
    case microphone
    case accessibility
    case calendar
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
      // #4532 D3: a real false-to-true edge, once (never the first resolved read).
      if !oldValue && !suppressGrantEdge { onAccessibilityGranted?() }
    }
  }

  private var realMicrophoneStatus: AVAuthorizationStatus
  private var realCalendarStatus: CalendarAccess.Status
  private var realAccessibilityGranted: Bool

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
    onPermissionChange?()
  }

  /// #4532 W2'': restarts the app once to repair a stuck listener; wired by AppKit, nil = none.
  /// `commit` runs inside AppKit's termination callback; `notRelaunched` when no quit happened.
  public var requestRepairRelaunch:
    (
      @MainActor (
        _ commit: @escaping @MainActor () -> Void,
        _ notRelaunched: @escaping @MainActor (_ cancelled: Bool) -> Void,
        _ stillWanted: @escaping @MainActor () -> Bool
      ) -> Void
    )?
  /// The episode whose restart request is pending; a repeat click shares its outcome.
  private var repairRelaunchPendingID: String?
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
    let id: UUID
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

  /// #4532 W1'': which Accessibility warning the menu, the History banner and the Permissions row
  /// show. The stuck kinds name what Grant does now.
  public enum AccessibilityWarning: Equatable, Sendable {
    /// Accessibility is not allowed: paste needs it.
    case notAllowed
    /// Allowed, but the shortcut listener cannot start: Grant restarts the app once.
    case stuckWillRestart
    /// Stuck after the repair restart (or no restart is available): Grant opens the pane.
    case stuckOpensSettings
  }

  /// The one warning projection, ignoring dismissal; nil when nothing is wrong. Stuck wins over
  /// not allowed because `requestAccessibilityAccess()` repairs the stuck state first, under the
  /// same eligibility as here (not simulated, a repair available, Accessibility still read
  /// allowed); otherwise Grant takes the ordinary path and no stuck wording is shown.
  public var accessibilityProblem: AccessibilityWarning? {
    // Nothing shows before the first Accessibility read resolves (#4973).
    guard resolvedAccessibilityGranted != nil else { return nil }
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
    if problem == .notAllowed {
      return accessibilityWarningDismissed ? nil : problem
    }
    return dismissedStuckEpisode == stuckEpisode ? nil : problem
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

  private let accessibilityReader: @Sendable () -> Bool
  private let microphoneReader: @Sendable () -> AVAuthorizationStatus
  private let microphoneRequester: @MainActor () async -> Bool
  private let openMicrophoneSettings: @MainActor (URL) -> Void
  private let accessibilityPrompter: @MainActor () -> Bool
  private let calendarReader: @Sendable () -> CalendarAccess.Status
  private let calendarRequester: @Sendable () async -> Bool
  private let emitTelemetry: @MainActor (String, String, String) -> Void
  private let permissionPollIntervalNanoseconds: UInt64

  private let accessibilityLane: PermissionQueryLane<Bool>
  private let microphoneLane: PermissionQueryLane<AVAuthorizationStatus>
  private let calendarLane: PermissionQueryLane<CalendarAccess.Status>

  public init(
    accessibilityReader: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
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
    permissionPollIntervalNanoseconds: UInt64 = UInt64(
      TimingConstants.accessibilityPollIntervalSec * 1_000_000_000),
    initialSnapshot: Snapshot? = nil,
    selfHeal: AccessibilitySelfHeal? = .live,
    onboardingEverCompleted: @escaping @MainActor () -> Bool = { false },
    flagStore: UserDefaults = .standard,
    now: @escaping () -> Date = Date.init
  ) {
    self.accessibilityReader = accessibilityReader
    self.microphoneReader = microphoneReader
    self.microphoneRequester = microphoneRequester
    self.openMicrophoneSettings = openMicrophoneSettings
    self.accessibilityPrompter = accessibilityPrompter
    self.calendarReader = calendarReader
    self.calendarRequester = calendarRequester
    self.emitTelemetry = emitTelemetry
    self.permissionPollIntervalNanoseconds = permissionPollIntervalNanoseconds
    self.selfHeal = selfHeal
    self.onboardingEverCompleted = onboardingEverCompleted
    self.flagStore = flagStore
    self.now = now
    accessibilityEverGranted = flagStore.bool(forKey: Self.accessibilityEverGrantedKey)

    if let initialSnapshot {
      self.realMicrophoneStatus = initialSnapshot.microphoneStatus
      self.realCalendarStatus = initialSnapshot.calendarStatus
      self.realAccessibilityGranted = initialSnapshot.accessibilityGranted
      self.microphoneStatus = initialSnapshot.microphoneStatus
      self.calendarStatus = initialSnapshot.calendarStatus
      self.accessibilityGranted = initialSnapshot.accessibilityGranted
      self.hasResolvedMicrophone = true
      self.hasResolvedCalendar = true
      self.hasResolvedAccessibility = true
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

    self.accessibilityLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.accessibility",
      reader: accessibilityReader)
    self.microphoneLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.microphone",
      reader: microphoneReader)
    self.calendarLane = PermissionQueryLane(
      label: "com.enviouswispr.permissions.calendar",
      reader: calendarReader)

    self.accessibilityLane.onPublish = { [weak self] granted in
      self?.applyAccessibilityResult(granted)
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

      public init(microphone: AVAuthorizationStatus? = nil, accessibility: Bool? = nil) {
        self.microphone = microphone
        self.accessibility = accessibility
      }
    }

    public var simulated: SimulatedPermissions? {
      didSet {
        simulationGeneration &+= 1
        microphoneStatus = simulated?.microphone ?? realMicrophoneStatus
        suppressGrantEdge = true
        accessibilityGranted = simulated?.accessibility ?? realAccessibilityGranted
        suppressGrantEdge = false
        if simulated?.microphone == nil {
          microphoneLane.invalidate()
          microphoneLane.trigger()
        }
        if simulated?.accessibility == nil {
          accessibilityLane.invalidate()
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

  private func effectiveAccessibility(_ realGranted: Bool) -> Bool {
    #if DEBUG
      if let accessibility = simulated?.accessibility { return accessibility }
    #endif
    return realGranted
  }

  private func applyAccessibilityResult(
    _ nowGranted: Bool,
    emitChangeTelemetry: Bool = true
  ) {
    let hadPriorResolved = hasResolvedAccessibility
    let wasRealGranted = realAccessibilityGranted
    let previousPublished = accessibilityGranted
    let previousShowWarning = shouldShowAccessibilityWarning

    realAccessibilityGranted = nowGranted
    hasResolvedAccessibility = true
    // A repair's one retry prompt is for that repair's denial only: real trust ends it.
    if nowGranted { promptRetryPending = false }
    let publishedNow = effectiveAccessibility(nowGranted)
    // #4532 D3: the first resolved read is the launch state, not a grant edge.
    let suppressed = suppressGrantEdge
    suppressGrantEdge = suppressed || !hadPriorResolved
    accessibilityGranted = publishedNow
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
      if emitChangeTelemetry && !isSimulated {
        emitTelemetry("accessibility", nowGranted ? "granted" : "denied", "changed")
      }
    }

    if previousPublished != publishedNow || previousShowWarning != shouldShowAccessibilityWarning {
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
        if let simAX = simulated?.accessibility {
          let prev = accessibilityGranted
          let prevShow = shouldShowAccessibilityWarning
          accessibilityGranted = simAX
          if prev != simAX || prevShow != shouldShowAccessibilityWarning {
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
  public func refreshMicrophoneStatusAsync(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async {
    #if DEBUG
      if let simMic = simulated?.microphone {
        microphoneStatus = simMic
        return
      }
    #endif
    _ = await microphoneLane.fetch(deadline: deadline)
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

  /// Bounded off-main live microphone status query without mutating refresh caches/telemetry.
  public func liveMicrophoneStatus(
    deadline: ContinuousClock.Instant = .now + .seconds(2)
  ) async -> PermissionQueryOutcome<AVAuthorizationStatus> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }
    #if DEBUG
      if let simMic = simulated?.microphone {
        return .value(simMic)
      }
    #endif

    let simGen = simulationGeneration
    let outcome = await microphoneLane.fetchLive(deadline: deadline)
    if Task.isCancelled { return .cancelled }
    if case .cancelled = outcome { return .cancelled }
    if case .unavailable = outcome { return .unavailable }
    guard ContinuousClock.now <= deadline else { return .unavailable }
    if simulationGeneration != simGen {
      #if DEBUG
        if let simMic = simulated?.microphone { return .value(simMic) }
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
    let outcome = await accessibilityLane.fetchLive(deadline: deadline)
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
    guard case .value(let granted) = outcome else { return .unavailable }
    return .value(granted)
  }

  // MARK: Temporary sync bridges (removed in PR 2B/2C once Onboarding/Meeting migrate)

  /// Live synchronous read kept temporarily for un-migrated PR 2 dictation/kernel callers.
  public var microphonePermissionIsDenied: Bool {
    switch microphoneStatusLive {
    case .denied, .restricted: return true
    default: return false
    }
  }

  /// Live synchronous read kept temporarily for un-migrated PR 2 callers.
  public var microphoneStatusLive: AVAuthorizationStatus {
    #if DEBUG
      if let microphone = simulated?.microphone { return microphone }
    #endif
    return microphoneReader()
  }

  /// Live synchronous read kept temporarily for un-migrated PR 2 callers.
  public var microphoneNeedsAsking: Bool {
    microphoneStatusLive == .notDetermined
  }

  /// Live synchronous read kept temporarily for un-migrated PR 2 callers.
  public var accessibilityGrantedLive: Bool {
    #if DEBUG
      if let accessibility = simulated?.accessibility { return accessibility }
    #endif
    return accessibilityReader()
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

  /// Whether microphone permission has been granted.
  public var hasMicrophonePermission: Bool {
    microphoneStatus == .authorized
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
  public func requestAccessibilityAccess() -> Bool {
    if isSimulated {
      #if DEBUG
        if let simAX = simulated?.accessibility {
          accessibilityGranted = simAX
          return simAX
        }
      #endif
      return accessibilityGranted
    }
    // #4532: read live at the click (like the prompt below, an explicit user action), then act on
    // the same projection the warnings show, so the click always does what the (now refreshed)
    // wording says. A denial first seen here is a real revocation: the read re-arms the warning
    // and reports the flip. A background read already running started before this one: drop it.
    applyAccessibilityResult(accessibilityReader())
    accessibilityLane.invalidate()
    if let selfHeal, let problem = accessibilityProblem, problem != .notAllowed {
      repairStuck(selfHeal)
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
    accessibilityLane.invalidate()
    accessibilityLane.trigger()
    emitTelemetry("accessibility", trusted ? "granted" : "denied", "request")
    return trusted
  }

  /// #4532 W2'': Grant while stuck. One restart per episode; after it, the pane only.
  private func repairStuck(_ selfHeal: AccessibilitySelfHeal) {
    guard !repairRestartSpent, let requestRepairRelaunch else {
      openAccessibilitySettings()
      return
    }
    let healID = stuckHealID ?? UUID().uuidString
    stuckHealID = healID
    // One request per episode: a repeat click joins it; a request left by an ended episode
    // cancels itself on its id check and never blocks this one.
    guard repairRelaunchPendingID != healID else { return }
    repairRelaunchPendingID = healID
    requestRepairRelaunch(
      { [weak self] in self?.commitRepairRelaunch(healID) },
      { [weak self] cancelled in
        if self?.repairRelaunchPendingID == healID { self?.repairRelaunchPendingID = nil }
        // cancelled: no longer wanted while it waited (recovered, switched off, new episode).
        // Refused (the helper failed or the quit was refused): nothing restarted, so the restart
        // stays available to retry, and the Accessibility pane opens now as the other way out.
        guard let self, !self.isSimulated else { return }  // a debug simulation reports nothing
        if !cancelled { self.openAccessibilitySettings() }
        selfHeal.report(cancelled ? "relaunch_cancelled" : "relaunch_refused", healID)
      },
      // Read right before the quit: the episode that asked must still be stuck, and Accessibility
      // must still read allowed (switched off, the ordinary repair applies instead).
      { [weak self] in
        guard let self else { return false }
        // A debug simulation that started while it waited never turns into a real restart.
        // The cached read, never a live one: this runs every second while the restart waits and
        // again right before the quit. Each check also asks for a fresh background read, so the
        // cache a later check sees is about a second old at most.
        guard !isSimulated, accessibilityStuck, stuckHealID == healID else { return false }
        refreshAccessibilityStatus()
        return accessibilityGranted
      })
  }

  /// Inside AppKit's termination callback: synchronous, before teardown.
  private func commitRepairRelaunch(_ healID: String) {
    flagStore.set(
      ["t": now().timeIntervalSince1970, "id": healID], forKey: Self.healAfterRelaunchKey)
    selfHeal?.report("relaunch", healID)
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
      guard !self.isSimulated, case .value(let trusted) = outcome else { return }
      if !trusted {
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
      guard case .value(let trustedBeforeReset) = fresh else {
        // Accessibility did not answer in time: a reset would ask the same stalled call again.
        // Skip it and send the user to the pane, the repair's way out.
        self.openAccessibilitySettings()
        return
      }
      if trustedBeforeReset { return }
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
      self.accessibilityLane.invalidate()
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
      if let simAX = simulated?.accessibility {
        accessibilityGranted = simAX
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
        accessibilityGranted = simAX
        return .value(simAX)
      }
      return await accessibilityLane.fetch(deadline: deadline)
    }
  #endif

  /// Mark the accessibility warning as dismissed by the user. While a stuck warning shows, only
  /// this stuck episode's History banner is dismissed (#4532 W1''): a later episode warns again.
  public func dismissAccessibilityWarning() {
    if let problem = accessibilityProblem, problem != .notAllowed {
      dismissedStuckEpisode = stuckEpisode
    } else {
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
    defer { consumeRepairMarker() }  // #4532 W3''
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
    guard let nanos = PermissionQueryLane<Bool>.clampedNanoseconds(remaining) else { return }

    let id = UUID()
    let workItem = Self.makeSnapshotExpireWorkItem(service: WeakServiceBox(self), id: id)
    initialSnapshotWaiters[id] = SnapshotWaiter(id: id, deadline: deadline, emit: emit)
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
  private var accessibilityMonitoringNeeded: Bool {
    !accessibilityGranted || accessibilityStuck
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
      accessibilityMonitorTask = Task { [weak self] in
        while true {
          try? await Task.sleep(nanoseconds: pollInterval)
          guard let self, !Task.isCancelled else { return }
          #if DEBUG
            if let simAX = self.simulated?.accessibility {
              self.accessibilityGranted = simAX
              if simAX {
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
          if self.promptRetryPending, read == .value(false) {
            self.promptRetryPending = false
            // #4532 §16: a retry prompt that answers trusted is applied like a lane read (one
            // `changed` flip), so the grant edge and the listener install happen on this tick.
            if !self.accessibilityGranted && !self.isSimulated && self.accessibilityPrompter() {
              self.applyAccessibilityResult(true)
              self.accessibilityLane.invalidate()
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
