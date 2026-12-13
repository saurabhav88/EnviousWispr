import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import EnviousWisprServices
import Foundation
import os

/// The keyboard listener: one active session event tap on its own thread (#3544 P2).
///
/// **Why its own thread.** An active tap holds each event until the callback returns, system-wide.
/// On the main thread a busy app would delay every modifier key on the Mac, and our own key
/// handling would wait behind recording start (#3534). Here the callback runs on a dedicated
/// `userInteractive` thread whose run loop does nothing else.
///
/// **What the callback may do.** Decode primitive fields, call the sink synchronously, return the
/// event. Nothing that can wait: no main hop, no `Task`, no logging, no formatting. The event is
/// returned unchanged, with one exception: a keyDown or keyUp the sink answers `.consume` is
/// deleted (#3517, the Space that locked a held take). Carbon owns registered chords (#3544 P5
/// D5). Mask: `flagsChanged`, plus `keyDown` and `keyUp` from P4 (plan §3.1) for the
/// other-key rule; an ordinary key's code and flags reach the sink and go no further than the
/// ingress's local key state.
///
/// **Recovery.** The OS disables a tap whose callback runs too long, or on some user input. The
/// callback and a 2 s watchdog both notice; the listener re-enables and reports `.tapReenabled`
/// only once the tap is confirmed enabled again. Five disable episodes within 60 s is a storm: the
/// installation stops for good, reports why (`terminalReason`) and tells the sink once
/// (`.stormStopped`), with no key event needed; the replacement and its cooldown belong to the
/// owner (`HotkeyService`, #3544 P3). Both numbers are the plan's provisional baselines (§14).
///
/// **Removed Accessibility entry** (#4532 §17.6). If the entry is removed while this tap runs, the
/// process keeps reading Accessibility as granted, the tap stays enabled, and key input freezes
/// until the OS disables the tap. Before any re-enable, while the process reads granted, the
/// worker tries one fresh test tap. If that fails, the installation stops for good without a
/// re-enable and reports `.accessRevoked`. The check runs on this thread, after the callback
/// returns, never inside it.
///
/// **Secure Input** (#3544 P3, plan A2). The worker samples `IsSecureEventInputEnabled` when the
/// installation becomes active and every 5 s on its run loop (no key input needed), and reports
/// each change as `.secureInputChanged`, with the owner's pid when the session names one. Never
/// inferred from a tap disable (#3544 P0). `isOurs` is read from the shared
/// `SyntheticKeyboardEventMarker`.
///
/// **`@unchecked Sendable`, and why that is true.** Everything shared between threads lives in
/// `state`, behind one lock. The tap, run loop source, watchdog timer and callback context are
/// created, used and released only on the worker thread; `start` and `stop` touch them through
/// `state` (the run loop handle, whose stop and wake-up calls are thread-safe) and never directly.
final class LiveKeyboardListener: @unchecked Sendable {

  enum TerminalReason: Equatable {
    case removed
    case startFailed
    case disableStorm
    case accessRevoked
  }

  /// #4532: what one noticed disable leads to, before any re-enable.
  enum DisableVerdict: Equatable {
    case reenable
    case accessRevoked
  }

  /// Untrusted: today's re-enable (the permission monitor owns that state). Trusted: a fresh test
  /// tap tells a removed entry (no tap can be made) from an ordinary OS disable.
  static func disableVerdict(
    isTrusted: () -> Bool, canCreateTap: () -> Bool
  ) -> DisableVerdict {
    guard isTrusted() else { return .reenable }
    return canCreateTap() ? .reenable : .accessRevoked
  }

  /// One active test tap, created and invalidated at once; never added to a run loop.
  static func liveCanCreateTap() -> Bool {
    guard
      let probe = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
        callback: { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: nil)
    else { return false }
    CFMachPortInvalidate(probe)
    return true
  }

  /// Provisional baselines from the plan (§14): storm = this many disable episodes ...
  static let stormEpisodes = 5
  /// ... within this window.
  static let stormWindow: TimeInterval = 60
  static let watchdogInterval: TimeInterval = 2
  /// How often the worker samples Secure Input, idle or not (plan A2).
  static let secureInputInterval: TimeInterval = 5
  /// Bound on waiting for the worker to acknowledge start or stop. An administrative hang guard,
  /// not a keyboard latency budget; same shape as the bounded waits in `LiveMediaRemoteAdapter`.
  /// Adequacy NOT VERIFIED until P2 live measurement.
  static let lifecycleWait: TimeInterval = 1

  private struct State {
    var stopRequested = false
    /// False once cleanup begins, so no event reaches the sink after removal starts.
    var delivering = false
    var startupResult: Result<Void, KeyboardListenerStartFailure>?
    var cleanedUp = false
    var terminalReason: TerminalReason?
    var runLoop: CFRunLoop?
    /// Start times of disable episodes inside the storm window, oldest first, at most
    /// `stormEpisodes` long.
    var episodeStarts: [TimeInterval] = []
    var inDisabledEpisode = false
    /// A disable notice from the callback is queued to run after the callback returns; one at a time.
    var disableCheckQueued = false
    var disableEpisodes = 0
    var reenables = 0
    #if DEBUG
      var cost = CostHistogram()
    #endif
  }

  private let stickyKeysTap: Bool
  private let sink: @Sendable (KeyEventValue) -> KeyboardEventDisposition
  private let isTrusted: @Sendable () -> Bool
  private let canCreateTap: @Sendable () -> Bool
  private let state = OSAllocatedUnfairLock(uncheckedState: State())
  private let startedSignal = DispatchSemaphore(value: 0)
  private let finishedSignal = DispatchSemaphore(value: 0)

  // Worker-thread only (see the type comment).
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var watchdog: CFRunLoopTimer?
  private var secureInputTimer: CFRunLoopTimer?
  private var secureInput = SecureInputChangeDetector()
  private var context: Unmanaged<CallbackContext>?

  init(
    stickyKeysTap: Bool = false,
    sink: @escaping @Sendable (KeyEventValue) -> KeyboardEventDisposition,
    isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() },
    canCreateTap: @escaping @Sendable () -> Bool = { LiveKeyboardListener.liveCanCreateTap() }
  ) {
    self.stickyKeysTap = stickyKeysTap
    self.sink = sink
    self.isTrusted = isTrusted
    self.canCreateTap = canCreateTap
  }

  private static func eventBit(_ type: CGEventType) -> CGEventMask {
    CGEventMask(1) << UInt64(type.rawValue)
  }

  /// `NX_SYSDEFINED` (`IOLLEvent.h`), which carries macOS Sticky Keys transitions; `CGEventType`
  /// has no case for it.
  static let systemDefinedEventType: UInt32 = 14

  /// Event mask for an installation (#3544, #5060). Discrete mouse clicks and macOS Sticky Keys
  /// transitions are tapped only when `stickyKeysTap` is true (Sticky Keys Toggle tap active
  /// on bare Option or Control); pointer movement, drags, and scroll events are never tapped.
  static func eventMask(stickyKeysTap: Bool) -> CGEventMask {
    var mask = eventBit(.flagsChanged) | eventBit(.keyDown) | eventBit(.keyUp)
    if stickyKeysTap {
      mask |=
        eventBit(.leftMouseDown) | eventBit(.leftMouseUp)
        | eventBit(.rightMouseDown) | eventBit(.rightMouseUp)
        | eventBit(.otherMouseDown) | eventBit(.otherMouseUp)
        | CGEventMask(1) << UInt64(systemDefinedEventType)
    }
    return mask
  }

  var terminalReason: TerminalReason? { state.withLock { $0.terminalReason } }

  // MARK: - Lifecycle

  /// Wait for the worker to install, enable and publish the tap. If the wait expires, latch stop so
  /// a late worker cleans up instead of activating.
  func start() -> Result<Void, KeyboardListenerStartFailure> {
    #if DEBUG
      // Calibrate the recording cost now, not lazily during a report.
      _ = Self.recordingNanoseconds
    #endif
    let thread = Thread { [self] in run() }
    thread.name = "EnviousWispr.KeyboardListener"
    thread.qualityOfService = .userInteractive
    thread.start()
    if startedSignal.wait(timeout: .now() + Self.lifecycleWait) == .timedOut {
      state.withLock { s in
        s.stopRequested = true
        s.terminalReason = s.terminalReason ?? .startFailed
      }
      // Wake a worker that published after the wait gave up, so it does not run unowned.
      _ = stop()
      return .failure(.startupTimedOut)
    }
    return state.withLock { $0.startupResult ?? .failure(.unclassified) }
  }

  /// Stop for good and wait for the worker to finish cleanup. False when cleanup did not finish in
  /// time: the caller keeps its token and may call again; the callback context stays alive until
  /// the worker releases it. Safe to call twice.
  func stop() -> Bool {
    // `withLockUnchecked`: `CFRunLoop` is not `Sendable`, and the only calls made on it off the
    // worker are `CFRunLoopStop` and `CFRunLoopWakeUp`, which are thread-safe.
    let runLoop: CFRunLoop? = state.withLockUnchecked { s in
      if s.terminalReason == nil { s.terminalReason = .removed }
      s.stopRequested = true
      s.delivering = false
      return s.cleanedUp ? nil : s.runLoop
    }
    if state.withLock({ $0.cleanedUp }) { return true }
    if let runLoop {
      // `CFRunLoopStop` only stops a run that is in progress, so a stop sent between the worker's
      // latch check and its next run would be lost. A queued block runs inside the next run and
      // stops that one.
      CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) {
        CFRunLoopStop(CFRunLoopGetCurrent())
      }
      CFRunLoopWakeUp(runLoop)
    }
    if finishedSignal.wait(timeout: .now() + Self.lifecycleWait) == .timedOut {
      return state.withLock { $0.cleanedUp }
    }
    return true
  }

  // MARK: - Worker

  private func run() {
    let context = Unmanaged.passRetained(CallbackContext(listener: self))
    let mask = Self.eventMask(stickyKeysTap: stickyKeysTap)
    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask, callback: keyboardTapCallback, userInfo: context.toOpaque())
    else {
      context.release()
      state.withLock { s in
        s.startupResult = .failure(.tapCreationFailed)
        s.terminalReason = s.terminalReason ?? .startFailed
        s.cleanedUp = true
      }
      startedSignal.signal()
      finishedSignal.signal()
      return
    }
    self.tap = tap
    self.context = context
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    self.source = source
    let runLoop: CFRunLoop = CFRunLoopGetCurrent()
    CFRunLoopAddSource(runLoop, source, .commonModes)
    let watchdog = CFRunLoopTimerCreateWithHandler(
      kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.watchdogInterval,
      Self.watchdogInterval, 0, 0
    ) { [unowned self] _ in
      if let tap = self.tap, !CGEvent.tapIsEnabled(tap: tap) { self.noticeDisable() }
    }
    self.watchdog = watchdog
    CFRunLoopAddTimer(runLoop, watchdog, .commonModes)

    // Every explicit enable happens under the lifecycle lock with the stop latch checked in the
    // same critical section, so a removal or start timeout can never be followed by an enable.
    // `withLockUnchecked`: `CFMachPort` is not `Sendable`; it is used only on this thread.
    let enableFailure = state.withLockUnchecked { s -> KeyboardListenerStartFailure? in
      guard !s.stopRequested else { return .unclassified }
      CGEvent.tapEnable(tap: tap, enable: true)
      return CGEvent.tapIsEnabled(tap: tap) ? nil : .enableConfirmationFailed
    }
    if let enableFailure {
      state.withLock { s in
        s.startupResult = .failure(enableFailure)
        s.terminalReason = s.terminalReason ?? .startFailed
      }
      cleanUp(runLoop: runLoop)
      startedSignal.signal()
      return
    }

    // Publish, unless a start that timed out already latched the stop.
    let proceed = state.withLockUnchecked { s -> Bool in
      guard !s.stopRequested else { return false }
      s.runLoop = runLoop
      s.delivering = true
      s.startupResult = .success(())
      return true
    }
    startedSignal.signal()
    if proceed {
      // The first state, including Secure Input already on at launch, then every 5 s.
      sampleSecureInput()
      let secureInputTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.secureInputInterval,
        Self.secureInputInterval, 0, 0
      ) { [unowned self] _ in self.sampleSecureInput() }
      self.secureInputTimer = secureInputTimer
      CFRunLoopAddTimer(runLoop, secureInputTimer, .commonModes)
      // `stop()` sets the latch, then queues a block that stops the run from inside it, so every
      // exit re-reads the latch and a stop that lands between the check and the run still ends it.
      while !state.withLock({ $0.stopRequested }) {
        CFRunLoopRunInMode(.defaultMode, 3600, false)
      }
    }
    cleanUp(runLoop: runLoop)
  }

  /// Teardown on the worker, in an order where no callback can reach a released context.
  private func cleanUp(runLoop: CFRunLoop) {
    state.withLock { $0.delivering = false }
    if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
    if let watchdog { CFRunLoopTimerInvalidate(watchdog) }
    if let secureInputTimer { CFRunLoopTimerInvalidate(secureInputTimer) }
    if let source { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
    if let tap { CFMachPortInvalidate(tap) }
    // Callbacks run only on this thread's run loop, which is no longer running and no longer has
    // the source: nothing can read the context after this point.
    context?.release()
    context = nil
    watchdog = nil
    secureInputTimer = nil
    source = nil
    tap = nil
    state.withLock { s in
      s.runLoop = nil
      s.cleanedUp = true
    }
    finishedSignal.signal()
  }

  // MARK: - Callback paths (worker thread)

  fileprivate func deliver(
    _ event: CGEvent, kind: KeyEventValue.Kind, stickyKeysSubtype: Int? = nil
  ) -> KeyboardEventDisposition {
    // Removal closes admission under the lock. An event admitted just before removal may still
    // finish its sink call outside the lock; a successful removal waits for worker cleanup, which
    // runs only after this callback returns.
    guard state.withLock({ $0.delivering && !$0.stopRequested }) else { return .pass }
    let isKeyboard = kind == .flagsChanged || kind == .keyDown || kind == .keyUp
    let userData = event.getIntegerValueField(.eventSourceUserData)
    let value = KeyEventValue(
      kind: kind,
      keyCode: isKeyboard
        ? UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)) : 0,
      rawFlags: event.flags.rawValue,
      timestamp: TimeInterval(event.timestamp) / 1_000_000_000,
      isAutorepeat: isKeyboard && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
      isOurs: SyntheticKeyboardEventMarker.isOurs(userData),
      isHardwareHID: event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
      stickyKeysSubtype: stickyKeysSubtype,
      releaseNonce: SyntheticKeyboardEventMarker.releaseNonce(userData))
    return sink(value)
  }

  #if DEBUG
    /// Record one whole callback's duration (any event type, recovery and reconciliation
    /// included), excluding this increment itself.
    fileprivate func recordCallbackDuration(_ duration: UInt64) {
      state.withLock { $0.cost.record(duration) }
    }
  #endif

  /// The tap operations recovery needs. Live: the installed tap and this thread's run loop.
  struct TapOps {
    let enable: () -> Void
    let isEnabled: () -> Bool
    let stopRunLoop: () -> Void
  }

  private func liveTapOps() -> TapOps? {
    guard let tap else { return nil }
    return TapOps(
      enable: { CGEvent.tapEnable(tap: tap, enable: true) },
      isEnabled: { CGEvent.tapIsEnabled(tap: tap) },
      stopRunLoop: { CFRunLoopStop(CFRunLoopGetCurrent()) })
  }

  /// Queue a block on this (the worker's) run loop: it runs after the current callback returns.
  private static func onThisRunLoop(_ block: @escaping () -> Void) {
    let runLoop: CFRunLoop = CFRunLoopGetCurrent()
    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
    CFRunLoopWakeUp(runLoop)
  }

  /// A disable noticed by the tap callback (whatever `tapIsEnabled` reads) or by the watchdog.
  fileprivate func noticeDisable() {
    noticeDisable(schedule: Self.onThisRunLoop) { [unowned self] in self.liveTapOps() }
  }

  /// Both entry points share one queued recovery, which runs on the worker after the callback
  /// returns, so the trust read and the test tap never run inside the callback.
  func noticeDisable(
    schedule: (@escaping () -> Void) -> Void, ops: @escaping () -> TapOps?
  ) {
    let queue = state.withLock { s -> Bool in
      guard !s.stopRequested, !s.disableCheckQueued else { return false }
      s.disableCheckQueued = true
      return true
    }
    guard queue else { return }
    // #5331: the ingress retires record-chord proof where the gap starts, before recovery runs.
    _ = sink(
      KeyEventValue(
        kind: .tapDisabled, keyCode: 0, rawFlags: 0,
        timestamp: ProcessInfo.processInfo.systemUptime))
    schedule { [self] in
      state.withLock { $0.disableCheckQueued = false }
      if let ops = ops() { recoverFromDisable(using: ops) }
    }
  }

  /// One episode per disable, however many times it is noticed. A removed Accessibility entry is
  /// told apart first (#4532 §17.6): before the storm rule and before any re-enable.
  func recoverFromDisable(using ops: TapOps) {
    let now = ProcessInfo.processInfo.systemUptime
    let newEpisode = state.withLock { s -> Bool? in
      guard !s.stopRequested else { return nil }
      guard !s.inDisabledEpisode else { return false }
      s.inDisabledEpisode = true
      s.disableEpisodes += 1
      s.episodeStarts.removeAll { now - $0 > Self.stormWindow }
      s.episodeStarts.append(now)
      return true
    }
    guard let newEpisode else { return }
    if Self.disableVerdict(isTrusted: isTrusted, canCreateTap: canCreateTap) == .accessRevoked {
      // No re-enable: a re-enabled tap keeps key input frozen. The owner retries at its normal
      // cadence.
      stop(as: .accessRevoked, telling: .accessRevoked, ops: ops)
      return
    }
    if newEpisode, state.withLock({ $0.episodeStarts.count >= Self.stormEpisodes }) {
      // The owner replaces this installation after its cooldown.
      stop(as: .disableStorm, telling: .stormStopped, ops: ops)
      return
    }
    // Same rule as startup: enable only inside the lock, with the latch checked. A failed
    // re-enable leaves the episode open and the watchdog tries again.
    let report = state.withLockUnchecked { s -> Bool in
      guard !s.stopRequested else { return false }
      ops.enable()
      guard ops.isEnabled() else { return false }
      s.inDisabledEpisode = false
      s.reenables += 1
      return s.delivering
    }
    if report {
      _ = sink(
        KeyEventValue(
          kind: .tapReenabled, keyCode: 0, rawFlags: 0,
          timestamp: ProcessInfo.processInfo.systemUptime))
    }
  }

  /// Stop for good, told once before cleanup; cleanup disables and invalidates the tap.
  private func stop(as reason: TerminalReason, telling kind: KeyEventValue.Kind, ops: TapOps) {
    let first = state.withLock { s -> Bool in
      guard !s.stopRequested else { return false }
      s.terminalReason = reason
      s.stopRequested = true
      return true
    }
    guard first else { return }
    _ = sink(
      KeyEventValue(
        kind: kind, keyCode: 0, rawFlags: 0, timestamp: ProcessInfo.processInfo.systemUptime))
    ops.stopRunLoop()
  }

  /// Worker thread, never inside the tap callback. Reports a change only.
  private func sampleSecureInput() {
    let enabled = IsSecureEventInputEnabled()
    guard
      let observation = secureInput.sample(
        enabled: enabled, ownerPID: enabled ? Self.secureInputOwnerPID() : nil)
    else { return }
    guard state.withLock({ $0.delivering && !$0.stopRequested }) else { return }
    _ = sink(
      KeyEventValue(
        kind: .secureInputChanged, keyCode: 0, rawFlags: 0,
        timestamp: ProcessInfo.processInfo.systemUptime, secureInput: observation))
  }

  /// Best effort: the pid the current session's dictionary names as holding Secure Input. The key
  /// is not documented by Apple, so any missing or malformed value is an unknown owner, never
  /// "Secure Input is off". NOT VERIFIED on every supported macOS release.
  private static func secureInputOwnerPID() -> Int32? {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
      let number = session["kCGSSessionSecureInputPID"] as? NSNumber
    else { return nil }
    // Exact positive integers only: a Boolean, fraction or out-of-range value is unknown.
    guard CFGetTypeID(number) != CFBooleanGetTypeID(),
      let pid = Int32(exactly: number.doubleValue),
      pid > 0
    else { return nil }
    return pid
  }

  // MARK: - Health

  /// The listener's content-free state; the cost is DEBUG only.
  func health() -> KeyboardListenerHealth {
    let (terminal, episodes, reenables) = state.withLock {
      ($0.terminalReason, $0.disableEpisodes, $0.reenables)
    }
    let mapped: KeyboardListenerHealth.Terminal? =
      switch terminal {
      case .removed: .removed
      case .startFailed: .startFailed
      case .disableStorm: .disableStorm
      case .accessRevoked: .accessRevoked
      case nil: nil
      }
    #if DEBUG
      let cost = costReport()
    #else
      let cost: KeyboardListenerCost? = nil
    #endif
    return KeyboardListenerHealth(
      terminal: mapped, disableEpisodes: episodes, reenables: reenables, cost: cost)
  }

  // MARK: - Callback cost (DEBUG)

  #if DEBUG
    /// The uncontended mean cost of one histogram increment under the lock, measured once when
    /// the first listener starts, so the report can state what callback durations exclude. A mean
    /// without contention, not a bound on the excluded cost of any one callback.
    private static let recordingNanoseconds: UInt64 = {
      let lock = OSAllocatedUnfairLock(initialState: CostHistogram())
      let rounds: UInt64 = 10_000
      let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      for i in 0..<rounds { lock.withLock { $0.record(i & 1023) } }
      return (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- start) / rounds
    }()

    /// Every callback's duration so far; the copy is a fixed-size value taken under the lock.
    func costReport() -> KeyboardListenerCost? {
      // An independent copy of the counts: returning the stored value would share its storage,
      // and the next callback's write would then copy it (allocate) inside the callback.
      let histogram = state.withLock { s -> CostHistogram in
        var copy = CostHistogram()
        copy.counts = s.cost.counts.withUnsafeBufferPointer { Array($0) }
        copy.total = s.cost.total
        copy.maximum = s.cost.maximum
        return copy
      }
      guard histogram.total > 0 else { return nil }
      let (lower, upper) = histogram.percentileBounds(0.99)
      return KeyboardListenerCost(
        samples: Int(histogram.total), maxNanoseconds: histogram.maximum,
        p99LowerNanoseconds: lower, p99UpperNanoseconds: upper,
        recordingNanoseconds: Self.recordingNanoseconds)
    }
  #endif
}

#if DEBUG
  /// Callback durations in quarter-octave buckets: bucket `i` holds durations below
  /// 2^((i + 1) / 4) ns, the last bucket everything longer. Recording is one array increment
  /// into fixed storage; nothing is ever dropped.
  struct CostHistogram: Sendable {
    static let buckets = 112  // up to 2^28 ns, about 268 ms, then the overflow bucket
    var counts = [UInt64](repeating: 0, count: buckets)
    var total: UInt64 = 0
    var maximum: UInt64 = 0

    static func bucket(_ nanoseconds: UInt64) -> Int {
      guard nanoseconds > 0 else { return 0 }
      let index = Int((log2(Double(nanoseconds)) * 4).rounded(.down))
      return min(max(index, 0), buckets - 1)
    }

    static func lowerBound(_ bucket: Int) -> UInt64 {
      bucket == 0 ? 0 : UInt64(pow(2, Double(bucket) / 4))
    }

    static func upperBound(_ bucket: Int) -> UInt64 {
      bucket == buckets - 1 ? .max : UInt64(pow(2, Double(bucket + 1) / 4).rounded(.up))
    }

    mutating func record(_ nanoseconds: UInt64) {
      counts[Self.bucket(nanoseconds)] &+= 1
      total &+= 1
      if nanoseconds > maximum { maximum = nanoseconds }
    }

    /// The bucket bounds holding the given percentile of all samples.
    func percentileBounds(_ p: Double) -> (lower: UInt64, upper: UInt64) {
      let target = UInt64((Double(total) * p).rounded(.up))
      var seen: UInt64 = 0
      for (i, count) in counts.enumerated() {
        seen += count
        if seen >= max(target, 1) { return (Self.lowerBound(i), Self.upperBound(i)) }
      }
      return (Self.lowerBound(Self.buckets - 1), .max)
    }
  }
#endif

/// What the C callback's user-data pointer addresses: retained by the worker from tap creation
/// until cleanup, never by the policy object (same contract as `CarbonHandlerBox`).
private final class CallbackContext {
  unowned let listener: LiveKeyboardListener
  init(listener: LiveKeyboardListener) { self.listener = listener }
}

private func keyboardTapCallback(
  proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
  #if DEBUG
    let entered = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
  #endif
  guard let userInfo else { return Unmanaged.passUnretained(event) }
  let listener = Unmanaged<CallbackContext>.fromOpaque(userInfo).takeUnretainedValue().listener
  #if DEBUG
    defer { listener.recordCallbackDuration(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- entered) }
  #endif
  switch type {
  case .flagsChanged:
    return applyDisposition(listener.deliver(event, kind: .flagsChanged), to: event)
  case .keyDown:
    return applyDisposition(listener.deliver(event, kind: .keyDown), to: event)
  case .keyUp:
    return applyDisposition(listener.deliver(event, kind: .keyUp), to: event)
  case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
    // Discrete clicks are never consumed (#5060); only stripped in place or passed unchanged.
    if case .passStrippingFlags(let bits) = listener.deliver(event, kind: .mouseClick), bits != 0 {
      event.flags = CGEventFlags(rawValue: event.flags.rawValue & ~bits)
    }
    return Unmanaged.passUnretained(event)
  case CGEventType(rawValue: LiveKeyboardListener.systemDefinedEventType):
    // A macOS Sticky Keys transition (#5060); other system-defined events (media keys) are not
    // ours. Never consumed. `NSEvent(cgEvent:)` reads the subtype; no CGEvent field carries it.
    if let subtype = NSEvent(cgEvent: event).map({ Int($0.subtype.rawValue) }),
      StickyKeysModifierPolicy.stickyKeysSubtypes.contains(subtype)
    {
      _ = listener.deliver(event, kind: .stickyKeysTransition, stickyKeysSubtype: subtype)
    }
  case .tapDisabledByTimeout, .tapDisabledByUserInput:
    listener.noticeDisable()
  default:
    break
  }
  // Pass the event through unless the policy consumed it above; Carbon owns registered chords
  // (#3544 P5 D5).
  return Unmanaged.passUnretained(event)
}

private func applyDisposition(
  _ disposition: KeyboardEventDisposition, to event: CGEvent
) -> Unmanaged<CGEvent>? {
  switch disposition {
  case .pass:
    return Unmanaged.passUnretained(event)
  case .consume:
    return nil
  case .passStrippingFlags(let bits):
    if bits != 0 {
      event.flags = CGEventFlags(rawValue: event.flags.rawValue & ~bits)
    }
    return Unmanaged.passUnretained(event)
  }
}
