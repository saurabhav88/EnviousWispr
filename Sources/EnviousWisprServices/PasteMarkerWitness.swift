import ApplicationServices
import Foundation

/// A second witness for a key paste into an app whose primary accessibility value can hide pasted
/// text (#3305, `PasteLandingPolicy.markerWitnessApps`).
///
/// Why it exists: the Antigravity agent app's message box can report only a newline through
/// `AXValue` while its text markers hold the full dictation. The primary reader then calls a
/// landed paste `absent`, and the clipboard keeps the dictation and shows "Copied". This witness
/// counts occurrences through the text-marker reader in the ORIGINAL field. A valid count above
/// its pre-paste baseline lets the retention verdict treat the paste as landed. It never changes
/// the landing decision, the late check, patience learning or telemetry.
///
/// This class is the one owner of whether the witness may read and whether its evidence still
/// counts (`isUsable(_:)`). The capture owns only scheduling: the early poll cutoff and the
/// verdict's time budget.
///
/// Limits (#3305 plan, HYPOTHETICAL): a count increase cannot tell this paste from an untracked
/// writer (an AX-direct write or an edit-only session, which do not join the overlap table) that
/// inserts the identical text into the same box within patience, or from delayed text of a
/// previous identical take that appears after this baseline. The cost of either is a restored
/// clipboard and no "Copied" notice for that take; the dictation is still in History.
@MainActor
final class PasteMarkerWitness {

  /// The invalidation facts the capture has observed, passed in rather than re-read: deciding
  /// usability performs no Accessibility call.
  struct Invalidators {
    var cancelled = false
    var focusChanged = false
    var elementDestroyed = false
    /// The active destination changed (the deadline saw a switch or a quit).
    var destinationChanged = false
  }

  /// The witness's contribution, frozen once at the capture's first retention settlement.
  enum Outcome: String {
    /// A valid positive decided the retention verdict: no "Copied" for this take.
    case suppliedVerdict = "supplied_verdict"
    /// It was able to look and saw no new occurrence before the verdict.
    case noPositive = "no_positive"
    /// It saw a positive that observed loss or a tracked overlap then invalidated.
    case discarded
    /// It could not look: not eligible, no baseline, overlap, budget, or an unreadable count.
    case unavailable
    /// The verdict never needed it (the primary settled first).
    case notNeeded = "not_needed"
  }

  private let readsEnabled: Bool
  private var original: AXUIElement?
  private var baselineCount: Int?
  private(set) var initialMarkerSnapshot: (
    text: String, hits: [PastedRegionLocator.Located]
  )?
  private var foundMs: Int?
  private var samples = 0
  private var allowanceMs = PastedRegionTiming.arrivalPollMs
  /// Why the witness can no longer read or contribute. Nil while usable. A positive survives a
  /// later count drop; only an entry here can discard it.
  private var stopped: String?
  private var verdictSample: String?
  private var costNs: UInt64 = 0
  private(set) var frozen: (outcome: Outcome, reason: String)?

  /// Joins the overlap table, then (when reads are enabled) takes the marker baseline.
  ///
  /// Every key-paste attempt to a listed app joins, whatever its origin or window, so a recovery
  /// paste or a recorded-window paste still censors a concurrent dictation's witness. Only an
  /// ordinary dictation whose cleanup will judge the landing reads markers.
  init(
    context: PasteArrivalCapture.Context, baseline: PasteArrivalCapture.Baseline,
    active: NSHashTable<PasteMarkerWitness>,
    registrationComplete: Bool, remainingPreparationMs: Int,
    ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
  ) {
    readsEnabled = context.origin == nil && context.landingCheckExpected
    let start = DispatchTime.now().uptimeNanoseconds
    defer { costNs &+= DispatchTime.now().uptimeNanoseconds &- start }
    // A late occurrence could belong to either paste. Freeze the ambiguity at preparation, even
    // if the other paste finishes before this one commits.
    let others = active.allObjects
    active.add(self)
    if !others.isEmpty {
      for other in others { other.stop("overlap") }
      stop("overlap")
      return
    }
    guard readsEnabled else {
      stop("not_eligible")
      return
    }
    guard registrationComplete, case .field(let field, _, _, .complete, _) = baseline else {
      stop("no_baseline")
      return
    }
    original = field
    if let snapshot = readCount(
      field, payload: context.payload, ax: ax, scheduler: scheduler,
      limitMs: min(remainingPreparationMs, allowanceMs), checkingRole: true)
    {
      baselineCount = snapshot.hits.count
      initialMarkerSnapshot = snapshot
    } else {
      stop("no_baseline")
    }
  }

  /// The one owner: may this witness read now, and does its evidence still count? Records any
  /// observed loss as a stop, so a positive seen earlier is discarded. Every operation below asks
  /// it; callers only schedule.
  ///
  /// An observed change of active destination is a loss, as the approved plan requires: when the
  /// front app changes while the original app keeps keyboard focus, the primary reader still sees
  /// the field, so the witness checks the switch itself before a verdict (`confirmDestination`).
  /// A changed or lost field is caught by continuity (`checkContinuity`).
  func isUsable(_ invalidators: Invalidators) -> Bool {
    var usable = false
    timed { usable = admitted(invalidators) }
    return usable
  }

  private func admitted(_ invalidators: Invalidators) -> Bool {
    if invalidators.cancelled || invalidators.focusChanged || invalidators.elementDestroyed {
      stop("comparison_lost")
    }
    if invalidators.destinationChanged { stop("destination_changed") }
    return readsEnabled && stopped == nil && original != nil && baselineCount != nil
  }

  /// The original field, when the owner admits a read after `attempt` and another sample could
  /// still change anything.
  private func readableOriginal(
    after attempt: PastedRegionArrivalAttempt?, _ invalidators: Invalidators
  ) -> Bool {
    guard admitted(invalidators), foundMs == nil, let original, let attempt,
      case .readable(let field) = attempt
    else { return false }
    return CFEqual(field.element, original)
  }

  /// Every primary read of this session. A transient read of the original field is retryable; a
  /// different or inaccessible destination ends the witness, even if focus later returns. Runs
  /// after a positive too: loss before the verdict still discards it.
  func checkContinuity(_ attempt: PastedRegionArrivalAttempt) {
    timed {
      guard stopped == nil, let original else { return }
      switch attempt {
      case .readable(let field) where CFEqual(field.element, original): break
      case .unstable(let field, _) where CFEqual(field, original): break
      default: stop("comparison_lost")
      }
    }
  }

  func stop(_ reason: String) {
    if stopped == nil { stopped = reason }
  }

  /// One early sample of the original field after a readable primary poll on it.
  func sample(
    after attempt: PastedRegionArrivalAttempt, invalidators: Invalidators, payload: String,
    committedAtMs: Int, ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
  ) {
    timed {
      guard readableOriginal(after: attempt, invalidators) else { return }
      read(
        payload: payload, committedAtMs: committedAtMs, limitMs: allowanceMs, ax: ax,
        scheduler: scheduler)
    }
  }

  /// The one verdict-time sample, after the fresh primary read. `headroomMs` is the time left
  /// before the watch cap; nothing is read when it, or the allowance, is spent.
  func sampleAtVerdict(
    after attempt: PastedRegionArrivalAttempt?, invalidators: Invalidators, headroomMs: Int,
    payload: String, committedAtMs: Int, ax: any PastedRegionAXOperations,
    scheduler: any PastedRegionScheduling
  ) {
    timed {
      guard verdictSample == nil, readableOriginal(after: attempt, invalidators) else { return }
      let limit = min(allowanceMs, headroomMs)
      guard limit > 0 else {
        verdictSample = "skipped"
        return
      }
      let counted = read(
        payload: payload, committedAtMs: committedAtMs, limitMs: limit, ax: ax,
        scheduler: scheduler)
      // `no_new_match` only for a completed count; a failed read is not evidence of absence.
      verdictSample = !counted ? "unreadable" : (foundMs == nil ? "no_new_match" : "found")
    }
  }

  /// Before a verdict that could use this witness: the front app must still be the one recorded at
  /// preparation. `unchanged` compares it WITHOUT an Accessibility read (the front app is a local
  /// NSWorkspace answer; the keyboard-focus read is refused), so this costs nothing against the
  /// allowance and can run at the watch cap. That the destination still holds keyboard focus comes
  /// from the fresh primary read's continuity. A changed front app stops the witness.
  func confirmDestination(invalidators: Invalidators, unchanged: () -> Bool) {
    timed {
      guard admitted(invalidators) else { return }
      if !unchanged() { stop("destination_changed") }
    }
  }

  /// A positive that still counts.
  func hasValidPositive(_ invalidators: Invalidators) -> Bool {
    foundMs != nil && isUsable(invalidators)
  }

  /// Fixes the outcome at the capture's first retention settlement. No Accessibility call.
  func freeze(
    suppliedVerdict: Bool, pendingMiss: Bool, invalidators: Invalidators
  ) {
    guard frozen == nil else { return }
    timed {
      let usable = admitted(invalidators)
      let outcome: Outcome
      if suppliedVerdict {
        outcome = .suppliedVerdict
      } else if foundMs != nil {
        outcome = usable ? .notNeeded : .discarded
      } else if !readsEnabled || baselineCount == nil {
        outcome = .unavailable
      } else if pendingMiss {
        outcome = samples > 0 ? .noPositive : .unavailable
      } else {
        outcome = samples > 0 ? .noPositive : .notNeeded
      }
      let reason = stopped ?? (outcome == .suppliedVerdict ? "found" : "settled")
      frozen = (outcome, reason)
    }
  }

  /// Leaves the overlap table at the session's end.
  func leave(_ active: NSHashTable<PasteMarkerWitness>) {
    timed { active.remove(self) }
  }

  /// Content-free: no text, hash, title or field value.
  func logLine(for observation: PasteArrivalObservation) -> String {
    let (outcome, reason) = frozen ?? (.notNeeded, stopped ?? "unsettled")
    var line =
      "PASTE_MARKER_WITNESS take=\(observation.takeID ?? "none")"
      + " primary=\(observation.landing.observed) late=\(observation.lateCheck.status)"
      + " marker=\(outcome.rawValue) stop=\(reason) samples=\(samples)"
      + " cost_us=\(costNs / 1000)"
    if let foundMs { line += " marker_found_ms=\(foundMs)" }
    if let verdictSample { line += " verdict_sample=\(verdictSample)" }
    return line
  }

  // MARK: Reads

  /// One counted sample; false when the read could not complete a count.
  @discardableResult
  private func read(
    payload: String, committedAtMs: Int, limitMs: Int,
    ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
  ) -> Bool {
    guard let original, let baselineCount,
      let snapshot = readCount(
        original, payload: payload, ax: ax, scheduler: scheduler, limitMs: limitMs,
        checkingRole: false)
    else { return false }
    samples += 1
    if snapshot.hits.count > baselineCount { foundMs = scheduler.nowMs - committedAtMs }
    return true
  }

  private func readCount(
    _ field: AXUIElement, payload: String, ax: any PastedRegionAXOperations,
    scheduler: any PastedRegionScheduling, limitMs: Int, checkingRole: Bool
  ) -> (text: String, hits: [PastedRegionLocator.Located])? {
    guard limitMs > 0 else {
      stop("budget")
      return nil
    }
    let budget = PasteLandingPrepareBudget(totalMs: limitMs, scheduler: scheduler, ax: ax)
    defer {
      // The ordinary post-read path installs this bound. Prepare separately restores the
      // delivery handle to its caller-supplied value, after the baseline.
      _ = ax.setMessagingTimeout(field, seconds: PasteService.axMessagingTimeoutSeconds)
      allowanceMs -= max(1, budget.elapsedMs)
    }
    if checkingRole {
      guard budget.admit(field), ax.role(of: field) == kAXTextAreaRole as String else { return nil }
    }
    let value = PastedRegionObserver.readText(
      of: field, using: .textMarkers, ax: ax, admit: budget.admit)
    guard budget.refusal == nil, budget.elapsedMs < limitMs else {
      stop("budget")
      return nil
    }
    // An unstable read, or a transient Accessibility error, of the same field is retryable at a
    // later sample within the remaining allowance; only a definite non-answer stops the witness.
    switch value {
    case .unstable?, .failed?: return nil
    default: break
    }
    guard case .text(let text)? = value,
      case .complete(let hits) = PastedRegionLocator.occurrences(ofPasted: payload, in: text)
    else {
      stop("unavailable")
      return nil
    }
    guard budget.elapsedMs < limitMs else {
      stop("budget")
      return nil
    }
    return (text, hits)
  }

  /// Adds the monotonic wall time of `body` to `cost_us`. Diagnostic only: decisions use the
  /// scheduler clock.
  private func timed(_ body: () -> Void) {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    costNs &+= DispatchTime.now().uptimeNanoseconds &- start
  }
}
