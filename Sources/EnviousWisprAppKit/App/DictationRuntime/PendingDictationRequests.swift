import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// #3973 C1 — the one owner of a dictation press that is WAITING for its engine turn.
///
/// Dictation has priority over EnviousMeet's after-meeting transcript (decision 11). A record
/// press that finds a meeting holding the shared engine does not get the "please wait"
/// refusal any more: it reserves the next turn on `EngineLease` and waits for the meeting to
/// give the engine back. That wait is a new lifetime the start path did not have — a press
/// that existed while no recording did — so every way a user ends a press has to reach it:
/// push-to-talk release, Stop, cancel, a second toggle, a newer press, and quit. They all come
/// here, because the starter, finalizer, hotkey callbacks and termination wiring each hold
/// this same instance (`DictationRuntime` builds one and hands it out).
///
/// **Why its own owner, not the starter.** The finalizer must cancel a waiting press, and the
/// finalizer does not (and should not) hold the starter; the starter, finalizer and quit path
/// already share no other object that lives across a press. The lease stays the only
/// ADMISSION authority: this type never grants, it only names the request, withdraws its
/// reservation and keeps the log honest.
///
/// **One terminal outcome per request.** Each request logs `admitted`, `cancelled`, `refused`
/// or `superseded` exactly once, with its id and monotonic start and end times; `admitted`
/// means the engine was granted to it, not that a recording followed (the start path's own
/// later gates can still decline). The admitted wait is reported apart from the others
/// (plan §3a).
@MainActor
final class PendingDictationRequests {
  enum Outcome: String {
    case admitted
    case cancelled
    case refused
    case superseded
  }

  private struct Pending {
    let id: UUID
    let startedAt: ContinuousClock.Instant
    var reservation: EngineLease.Reservation?
    let permission: RevocableStartPermission?
  }

  /// A granted turn, still owed to the press that waited for it. `ticket` keeps the press's
  /// identity alive through the start-up that follows the wait (prewarm, recovery arming), so a
  /// press ended there mints nothing (`isStillStarting`).
  struct Admission {
    let token: EngineLease.Token
    let ticket: UUID
    let permission: RevocableStartPermission?
  }

  private let access: EngineAdmissionAccess
  private let now: @MainActor () -> ContinuousClock.Instant
  /// The one monotonic reference every logged timestamp is measured from.
  private let reference: ContinuousClock.Instant
  private let log: @MainActor (String) -> Void
  private var pending: Pending? {
    didSet { reportActivity() }
  }

  /// Told true when a press starts waiting and false once no press is waiting or starting up
  /// after its wait any more, so the cancel shortcut can be armed for a press that has no
  /// recording yet (`HotkeyController`).
  var onWaitingChanged: (@MainActor (Bool) -> Void)?

  /// Told when a press that was GIVEN the engine turn gives it back without a recording (it
  /// ended during start-up, a fresh gate refused it, or the hand-off crossed its cancel). The
  /// meeting skips re-arming dictation's unload timers when it hands the engine straight to a
  /// waiting press (`MeetingParakeetRoute.releaseShared`), so the timers are re-armed here
  /// instead; a press that records leaves them to its own session, as every take does.
  var onTurnGivenBackUnused: (@MainActor () -> Void)?

  // A permission check for another key can run while a granted press is opening the mic.
  // Never let the check replace the only withdrawal handle for that open.
  weak var checkingPermission: RevocableStartPermission?
  weak var admittedPermission: RevocableStartPermission?

  func revokeStarts() {
    checkingPermission?.revoke()
    admittedPermission?.revoke()
  }

  private var reportedActive = false

  private func reportActivity() {
    let active = pending != nil || starting != nil
    guard active != reportedActive else { return }
    reportedActive = active
    onWaitingChanged?(active)
  }
  /// Quit closed dictation admission (`endForQuit()`): no press waits or starts from here on. Both
  /// start paths read this before their claim, so a free engine does not let one through.
  private(set) var isClosed = false
  /// The admitted press still starting up, until it mints or gives up (`finishStarting`).
  private var starting: UUID? {
    didSet { reportActivity() }
  }

  init(
    access: EngineAdmissionAccess,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
    log: @escaping @MainActor (String) -> Void = { line in
      Task { await AppLogger.shared.log(line, level: .info, category: "Pipeline") }
    }
  ) {
    self.access = access
    self.now = now
    self.log = log
    reference = now()
  }

  /// Waits for the engine turn, as one request. Returns the granted turn, or nil when the
  /// request ended without one (cancelled, superseded, the calling task cancelled, or admission
  /// closed for quit). The token belongs to the caller; the caller ends the ticket with
  /// `finishStarting` once its start-up mints or gives up.
  ///
  /// A newer request supersedes a waiting one: the older wait returns nil.
  func waitForTurn(permission: RevocableStartPermission?) async -> Admission? {
    let id = UUID()
    let startedAt = now()
    if isClosed {
      permission?.revoke()
      finish(id: id, startedAt: startedAt, outcome: .refused)
      return nil
    }
    if let older = pending {
      end(older, outcome: .superseded)
    }
    pending = Pending(id: id, startedAt: startedAt, reservation: nil, permission: permission)
    log(
      "dictation_turn request=\(id.uuidString) event=waiting startMs=\(Self.milliseconds(startedAt - reference))"
    )
    let token = await access.waitForReservedTurn { [weak self] reservation in
      guard let self, self.pending?.id == id else { return }
      self.pending?.reservation = reservation
    }
    // This request's outcome was already logged when it was superseded or cancelled; a token
    // that reached it anyway (the hand-off and the cancel crossed) goes straight back.
    guard let current = pending, current.id == id else {
      if let token { giveBackUnused(token) }
      return nil
    }
    guard let token, !Task.isCancelled else {
      permission?.revoke()
      pending = nil
      if let token { giveBackUnused(token) }
      finish(
        id: id, startedAt: startedAt, outcome: token == nil && isClosed ? .refused : .cancelled)
      return nil
    }
    // Starting before the wait ends, so the cancel shortcut stays armed across the change.
    admittedPermission = permission
    starting = id
    pending = nil
    finish(id: id, startedAt: startedAt, outcome: .admitted)
    return Admission(token: token, ticket: id, permission: permission)
  }

  /// Whether the admitted press `ticket` may still mint: nothing ended it since admission and
  /// its task was not cancelled (a newer push-to-talk press cancels the older press's task).
  func isStillStarting(_ ticket: UUID) -> Bool {
    starting == ticket && !Task.isCancelled
  }

  /// The admitted press minted its session (`minted`) or gave up; its ticket stops mattering. A
  /// press that gave up re-arms dictation's unload timers (`onTurnGivenBackUnused`).
  func finishStarting(_ ticket: UUID, minted: Bool) {
    if starting == ticket {
      if !minted { admittedPermission?.revoke() }
      starting = nil
    }
    if !minted { onTurnGivenBackUnused?() }
  }

  private func giveBackUnused(_ token: EngineLease.Token) {
    access.release(token)
    onTurnGivenBackUnused?()
  }

  /// Ends the waiting request, or the admitted one still starting up, if any: the press ended
  /// (release, Stop, cancel, a second toggle). Returns whether one was ended.
  @discardableResult
  func cancelPending() -> Bool {
    if let current = pending {
      end(current, outcome: .cancelled)
      return true
    }
    guard let ticket = starting else { return false }
    return endStarting(ticket)
  }

  /// Ends the admitted press `ticket` while it still starts up, and no other request: its next
  /// `isStillStarting` check reads false, so it gives the turn back. Returns whether it was still
  /// starting. #5005: a Record and translate press whose key changed during its start-up.
  @discardableResult
  func endStarting(_ ticket: UUID) -> Bool {
    guard starting == ticket else { return false }
    admittedPermission?.revoke()
    starting = nil
    log("dictation_turn request=\(ticket.uuidString) event=ended_during_start")
    return true
  }

  /// Quit: no request waits or starts from here on.
  func endForQuit() {
    isClosed = true
    revokeStarts()
    starting = nil
    if let current = pending { end(current, outcome: .cancelled) }
  }

  /// #4930 phase 2: Quit was denied after it had closed admission to wait for a History commit,
  /// so new presses start again. Never called once the app is terminating.
  func reopenAfterDeniedQuit() { isClosed = false }

  private func end(_ request: Pending, outcome: Outcome) {
    request.permission?.revoke()
    pending = nil
    if let reservation = request.reservation { access.cancelReservation(reservation) }
    finish(id: request.id, startedAt: request.startedAt, outcome: outcome)
  }

  private func finish(id: UUID, startedAt: ContinuousClock.Instant, outcome: Outcome) {
    let endedAt = now()
    let startMs = Self.milliseconds(startedAt - reference)
    let endMs = Self.milliseconds(endedAt - reference)
    let waitMs = Self.milliseconds(endedAt - startedAt)
    log(
      "dictation_turn request=\(id.uuidString) outcome=\(outcome.rawValue) waitMs=\(waitMs) startMs=\(startMs) endMs=\(endMs)"
    )
  }

  private static func milliseconds(_ duration: Duration) -> Int {
    let (seconds, attoseconds) = duration.components
    return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
  }
}
