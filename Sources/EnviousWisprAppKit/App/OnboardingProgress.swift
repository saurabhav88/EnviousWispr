import EnviousWisprServices
import Foundation

/// Telemetry Bible Phase 7 (#1176): the in-flight onboarding session + its single
/// terminal emit.
///
/// The active Setup workflow updates its visit position and calls the terminal methods on close,
/// completion or quit. During the cutover, legacy onboarding and the shared Setup session use this
/// same guarded box under exclusive ownership.
///
/// Plain `@MainActor final class` (NOT `@Observable`) — nothing renders off it; it
/// is written by the view and read once at terminal, so reactive observation would
/// be pure overhead.
@MainActor
final class OnboardingProgress {
  private var sessionStartedAt: Date?
  private(set) var screen: String = "welcome"
  private(set) var step: String = "welcome"
  private var source: String = "first_run"
  private var terminalEmitted: Bool = false
  var onAbandonEmit: (@MainActor (_ reason: String, _ micStatus: String, _ accessibilityStatus: String) -> Void)?

  /// Consumed visit facts snapshotted at abandon time so off-main AX queries never race a later open.
  struct AbandonSnapshot: Equatable, Sendable {
    let screen: String
    let step: String
    let elapsedSeconds: TimeInterval
    let source: String
  }

  /// The current session's start (nil when no session is in flight). The view uses
  /// this as a FLOOR for per-step durations: a reused-window reopen keeps a stale
  /// `stepStartedAt`, so a step completed just after reopen would otherwise report a
  /// duration inflated by the time the window was closed. Flooring at the session
  /// start clamps any step duration to time-spent-in-THIS-session — the box's
  /// session is the single authority for session-scoped timing (cloud Codex r4).
  var sessionStart: Date? { sessionStartedAt }

  /// Called whenever onboarding is presented. Starts a FRESH session only when no
  /// session is in flight — i.e. on a first-run open or a genuine restart (every
  /// terminal, clean-finish or abandon, sets `terminalEmitted`, so the guard lets
  /// the next open reset). A refocus of an already-open window (the status-menu
  /// "Continue Setup…" item re-enters this on the single reused SwiftUI window)
  /// finds a live session and is a no-op — it must NOT rewind the clock (cloud
  /// Codex review PR #1210).
  ///
  /// Deliberately does NOT touch `screen`/`step`: the view owns the position and
  /// pushes it via `update(...)`. Resetting to "welcome" here mislabels the
  /// reused-window reopen-after-abandon case — that window keeps its `viewModel`
  /// and skips `.onAppear`, so no re-sync corrects an assumed "welcome" back to the
  /// real screen; carrying the last observed position is the honest value (cloud
  /// Codex review r2). `source` is supplied by the caller from
  /// `SettingsManager.onboardingEverCompleted` (the durable flag in the SHARED
  /// settings store — Codex code-diff r4: the box must not read the wrong defaults
  /// domain, and the durable completion flag belongs in the settings home).
  func begin(source: String) {
    guard sessionStartedAt == nil || terminalEmitted else { return }
    self.source = source
    sessionStartedAt = Date()
    terminalEmitted = false
  }

  /// Mirror the current screen/step as the user advances (read at terminal).
  func update(screen: String, step: String) {
    self.screen = screen
    self.step = step
  }

  /// Called on a clean finish BEFORE the window closes, so the unguarded
  /// window-close path sees `terminalEmitted` and no-ops (the completed/abandoned
  /// race fix). The durable everCompleted flag is owned by `SettingsManager`
  /// (set when `onboardingState` flips to `.completed`).
  func markCompleted() {
    terminalEmitted = true
  }

  /// True while this visit is still live — begun, and neither cleanly finished
  /// nor abandoned. Read by the warm gate before it completes setup (#2196,
  /// local Codex r3): the gate's warm-up deliberately outlives a window close,
  /// so a `.ready` landing afterwards would otherwise finish a visit the close
  /// path has already counted as ABANDONED, emitting both terminals for one
  /// visit and reopening a window only to close it again.
  var isInFlight: Bool { sessionStartedAt != nil && !terminalEmitted }

  func takeAbandonIfInFlight() -> AbandonSnapshot? {
    guard let started = sessionStartedAt, !terminalEmitted else { return nil }
    terminalEmitted = true
    return AbandonSnapshot(
      screen: screen, step: step,
      elapsedSeconds: Date().timeIntervalSince(started),
      source: source)
  }

  func emitAbandonSnapshot(
    _ snapshot: AbandonSnapshot,
    reason: String,
    micStatus: String,
    accessibilityStatus: String,
    skipAhead: OnboardingTelemetry.SkipAheadVisitSummary? = nil
  ) {
    if let onAbandonEmit {
      onAbandonEmit(reason, micStatus, accessibilityStatus)
      return
    }
    TelemetryService.shared.onboardingAbandoned(
      screen: snapshot.screen, step: snapshot.step,
      elapsedSeconds: snapshot.elapsedSeconds,
      micStatus: micStatus, accessibilityStatus: accessibilityStatus,
      abandonReason: reason, source: snapshot.source, skipAhead: skipAhead)
  }

  /// The single guarded abandon emit — both the window-close closure and the
  /// app-quit terminate path call this. Emits at most once per session; a clean
  /// finish (`markCompleted`) or a prior abandon suppresses it. Posture is passed
  /// in by the caller so this box does not depend on `PermissionsService`.
  func emitAbandonIfInFlight(
    reason: String, micStatus: String, accessibilityStatus: String,
    skipAhead: OnboardingTelemetry.SkipAheadVisitSummary? = nil
  ) {
    guard let snapshot = takeAbandonIfInFlight() else { return }
    emitAbandonSnapshot(
      snapshot, reason: reason, micStatus: micStatus, accessibilityStatus: accessibilityStatus,
      skipAhead: skipAhead)
  }
}
