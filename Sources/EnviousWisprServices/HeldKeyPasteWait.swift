import CoreGraphics
import Foundation

/// #5331 Phase B: an ordinary dictation's automatic key paste waits for held user modifier keys to
/// come up instead of ending "Copied". No give-up timer in shipping builds (founder 2026-12-11,
/// 2026-12-20). The wait ends early only on a reason the user or the system gave: Escape, a new
/// record press, the destination or clipboard changing, lock, sleep or quit.
///
/// One take delivers at a time, so one attempt is active at most. The held-key truth stays
/// `PasteService.userModifiersHeld()` (HID table plus the Sticky Keys allowance); this type adds no
/// second reader of flags. It polls: the keyboard listener has no modifier observer, and a tick of
/// one flags read costs less than a listener subscriber on the tap thread.
@MainActor
package final class HeldKeyPasteWait {
  package static let shared = HeldKeyPasteWait()

  package enum EndReason: String, Sendable, Equatable {
    case escape
    case newPress = "new_press"
    case focusChanged = "focus"
    case clipboardChanged = "clipboard"
    case lock
    case quit
    /// DEBUG only: the UAT cutoff (`EW_UAT_KEY_WAIT_CUTOFF_MS`) for the local A/C comparison.
    case cutoff
    /// A second attempt started while one was active (not expected: one take delivers at a time).
    case superseded
    /// The delivering task was cancelled.
    case cancelled
  }

  package enum Outcome: Sendable, Equatable {
    /// Clear on the first read: no wait, no delay.
    case notHeld
    case released(waitedMs: Int)
    case ended(EndReason, waitedMs: Int)

    package var waitedMs: Int? {
      switch self {
      case .notHeld: nil
      case .released(let ms), .ended(_, let ms): ms
      }
    }
  }

  package struct Environment {
    package var isHeld: @MainActor () -> Bool
    /// The cancel key reads down on the physical keyboard (so Escape ends the wait while a
    /// modifier is held, when the bare Carbon hotkey cannot fire).
    package var cancelKeyDown: @MainActor () -> Bool
    /// A destination or clipboard change the caller watches; checked every tick.
    package var invalidation: @MainActor () -> EndReason?
    package var tick: Duration
    package var cutoff: Duration?
    package var now: @MainActor () -> ContinuousClock.Instant
    package var sleep: @MainActor (Duration) async -> Void

    package init(
      isHeld: @escaping @MainActor () -> Bool = { PasteService.userModifiersHeld() },
      cancelKeyDown: @escaping @MainActor () -> Bool = { false },
      invalidation: @escaping @MainActor () -> EndReason? = { nil },
      tick: Duration = .milliseconds(15),
      cutoff: Duration? = HeldKeyPasteWait.uatCutoff,
      now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
      sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
      self.isHeld = isHeld
      self.cancelKeyDown = cancelKeyDown
      self.invalidation = invalidation
      self.tick = tick
      self.cutoff = cutoff
      self.now = now
      self.sleep = sleep
    }
  }

  /// The DEBUG UAT cutoff, nil in Release and when the variable is unset.
  package nonisolated static var uatCutoff: Duration? {
    #if DEBUG
      guard let raw = ProcessInfo.processInfo.environment["EW_UAT_KEY_WAIT_CUTOFF_MS"],
        let ms = Int(raw), ms >= 0
      else { return nil }
      return .milliseconds(ms)
    #else
      return nil
    #endif
  }

  private var activeAttempt: UInt64?
  private var nextAttempt: UInt64 = 0
  /// The end reason for `activeAttempt`, set by `end(_:)`; read only by that attempt.
  private var pendingEnd: (attempt: UInt64, reason: EndReason)?

  /// Called with true when a wait starts and false when it ends, on MainActor. AppKit arms the
  /// cancel shortcut for the wait's lifetime.
  package var onActiveChanged: (@MainActor (Bool) -> Void)?

  /// Whether quit closed dictation admission (AppKit's pending-request owner). Read at entry and
  /// every tick, so a quit that closed admission before the wait existed still ends it.
  package var admissionClosed: (@MainActor () -> Bool)?

  /// Whether the cancel shortcut's key reads down on the physical keyboard (AppKit's hotkey owner
  /// knows the binding). Escape with a modifier held never fires the bare cancel hotkey.
  package var cancelKeyIsDown: (@MainActor () -> Bool)?

  package init() {}

  package var isActive: Bool { activeAttempt != nil }

  /// Ends the active wait. Returns whether one was active and not already ending.
  @discardableResult
  package func end(_ reason: EndReason) -> Bool {
    guard let attempt = activeAttempt, pendingEnd?.attempt != attempt else { return false }
    pendingEnd = (attempt, reason)
    return true
  }

  /// Waits until no user modifier reads held, or an end reason arrives. Clear on the first read
  /// returns `.notHeld` at once.
  package func wait(_ env: Environment = Environment()) async -> Outcome {
    if Task.isCancelled { return .ended(.cancelled, waitedMs: 0) }
    if admissionClosed?() == true { return .ended(.quit, waitedMs: 0) }
    guard env.isHeld() else { return .notHeld }
    // One take delivers at a time; a second attempt ends the first, which clears only its own
    // registration when it exits.
    if activeAttempt != nil { end(.superseded) }
    nextAttempt &+= 1
    let attempt = nextAttempt
    activeAttempt = attempt
    onActiveChanged?(true)
    let started = env.now()
    func elapsedMs() -> Int {
      let d = env.now() - started
      return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }
    defer {
      if activeAttempt == attempt {
        activeAttempt = nil
        pendingEnd = nil
        onActiveChanged?(false)
      }
    }
    while true {
      if Task.isCancelled { return .ended(.cancelled, waitedMs: elapsedMs()) }
      if activeAttempt != attempt { return .ended(.superseded, waitedMs: elapsedMs()) }
      if let ending = pendingEnd, ending.attempt == attempt {
        return .ended(ending.reason, waitedMs: elapsedMs())
      }
      if admissionClosed?() == true { return .ended(.quit, waitedMs: elapsedMs()) }
      if let reason = env.invalidation() { return .ended(reason, waitedMs: elapsedMs()) }
      if env.cancelKeyDown() { return .ended(.escape, waitedMs: elapsedMs()) }
      if let cutoff = env.cutoff, env.now() - started >= cutoff {
        return .ended(.cutoff, waitedMs: elapsedMs())
      }
      if !env.isHeld() { return .released(waitedMs: elapsedMs()) }
      await env.sleep(env.tick)
    }
  }

  /// The `paste_key_wait` telemetry value (#5331 Phase B), nil when the route never asked.
  package static func telemetryLabel(_ outcome: Outcome) -> String {
    switch outcome {
    case .notHeld: "none"
    case .released: "released"
    case .ended(let reason, _): "ended_\(reason.rawValue)"
    }
  }
}
