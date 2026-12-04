@preconcurrency import AVFoundation
import AppKit
import ApplicationServices
import EnviousWisprCore
import os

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
  private var generation: UInt64 = 0

  init(
    label: String,
    reader: @escaping @Sendable () -> Value
  ) {
    self.queue = DispatchQueue(label: label, qos: .userInitiated)
    self.reader = reader
  }

  deinit {
    for waiter in registry.drainAll() {
      waiter.timerWorkItem?.cancel()
      waiter.continuation.resume(returning: .unavailable)
    }
  }

  func trigger() {
    if inFlight {
      nextRequested = true
    } else {
      startCycle()
    }
  }

  func invalidate() {
    generation &+= 1
    if inFlight {
      // Waiters belonging to the invalidated active cycle must wait for a fresh trailing read
      // (as long as their deadline permits) rather than observing a stale OS answer.
      registry.promoteActiveToNext()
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

  func fetch(deadline: ContinuousClock.Instant) async -> PermissionQueryOutcome<Value> {
    if Task.isCancelled { return .cancelled }
    if ContinuousClock.now > deadline { return .unavailable }

    let id = UUID()
    let minGeneration = generation

    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<PermissionQueryOutcome<Value>, Never>) in
        if Task.isCancelled || registry.consumeEarlyCancelled(id) {
          continuation.resume(returning: .cancelled)
          return
        }
        let remaining = deadline - ContinuousClock.now
        guard let nanos = PermissionQueryLane.clampedNanoseconds(remaining) else {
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
            timerWorkItem: workItem,
            continuation: continuation))

        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          deadline: .now() + .nanoseconds(nanos),
          execute: workItem)

        if inFlight {
          nextRequested = true
        } else {
          startCycle()
        }
      }
    } onCancel: {
      registry.markEarlyCancelled(id)
      Task { @MainActor [weak self] in
        self?.cancelWaiter(id: id)
      }
    }
  }

  private func startCycle() {
    inFlight = true
    nextRequested = false
    registry.promoteNextToActive()
    let cycleGeneration = generation
    Self.dispatchRead(
      on: queue,
      reader: reader,
      lane: WeakBox(self),
      cycleGeneration: cycleGeneration)
  }

  private func completeCycle(value: Value, cycleGeneration: UInt64) {
    inFlight = false
    let now = ContinuousClock.now

    // First expire any waiters whose deadline has already elapsed even if their timer hasn't run.
    for (id, waiter) in registry.snapshot() where now > waiter.deadline {
      resolveWaiter(id: id, outcome: .unavailable)
    }

    if cycleGeneration == generation {
      onPublish?(value)
      for (id, waiter) in registry.snapshot()
      where waiter.disposition == .activeCycle && waiter.minGeneration <= cycleGeneration
      {
        resolveWaiter(id: id, outcome: .value(value))
      }
    } else {
      // Stale cycle invalidated while off-main: active waiters move to trailing cycle if still alive.
      registry.promoteActiveToNext()
      if registry.snapshot().contains(where: { $0.1.disposition == .nextCycle }) {
        nextRequested = true
      }
    }

    if nextRequested || registry.snapshot().contains(where: { $0.1.disposition == .nextCycle }) {
      startCycle()
    }
  }

  private func expireWaiter(id: UUID) {
    resolveWaiter(id: id, outcome: .unavailable)
  }

  private func cancelWaiter(id: UUID) {
    resolveWaiter(id: id, outcome: .cancelled)
  }

  private func resolveWaiter(id: UUID, outcome: PermissionQueryOutcome<Value>) {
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
  public private(set) var accessibilityGranted: Bool

  private var realMicrophoneStatus: AVAuthorizationStatus
  private var realCalendarStatus: CalendarAccess.Status
  private var realAccessibilityGranted: Bool

  private var hasResolvedMicrophone: Bool
  private var hasResolvedCalendar: Bool
  private var hasResolvedAccessibility: Bool
  private var launchAXDismissalPending = false
  private var simulationGeneration: UInt64 = 0

  /// Called when either permission's status changes — set by AppDelegate/MenuBarController for
  /// icon and menu updates. #2549: renamed from `onAccessibilityChange`; the monitor below now
  /// observes both permissions, so a single accessibility-only name would be misleading.
  public var onPermissionChange: (() -> Void)?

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

  /// True when the accessibility warning should be shown in the UI.
  /// Remains `false` before the first Accessibility check has resolved.
  public var shouldShowAccessibilityWarning: Bool {
    resolvedAccessibilityGranted == false && !accessibilityWarningDismissed
  }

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
    initialSnapshot: Snapshot? = nil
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

    if initialSnapshot == nil {
      refreshAllStatuses()
    }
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
        accessibilityGranted = simulated?.accessibility ?? realAccessibilityGranted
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
    let publishedNow = effectiveAccessibility(nowGranted)
    accessibilityGranted = publishedNow

    if launchAXDismissalPending {
      launchAXDismissalPending = false
      if !nowGranted {
        resetAccessibilityWarningDismissal()
      }
    }

    if hadPriorResolved && wasRealGranted != nowGranted {
      if wasRealGranted && !nowGranted {
        resetAccessibilityWarningDismissal()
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

  // MARK: Temporary sync bridges (removed in PR 2 once dictation/meeting/History/Onboarding migrate)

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
    let trusted = accessibilityPrompter()
    applyAccessibilityResult(trusted, emitChangeTelemetry: false)
    accessibilityLane.invalidate()
    accessibilityLane.trigger()
    emitTelemetry("accessibility", trusted ? "granted" : "denied", "request")
    return trusted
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

  /// Mark the accessibility warning as dismissed by the user.
  public func dismissAccessibilityWarning() {
    accessibilityWarningDismissed = true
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

  private var accessibilityMonitoringNeeded: Bool {
    !accessibilityGranted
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
          _ = await self.accessibilityLane.fetch(deadline: .now + .seconds(2))
          guard !Task.isCancelled else { return }
          if self.accessibilityGranted {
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
