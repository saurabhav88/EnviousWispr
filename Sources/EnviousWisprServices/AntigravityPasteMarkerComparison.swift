#if DEBUG
  import ApplicationServices
  import Foundation

  /// Local-only comparison for #3305. Its only output is a diagnostic line.
  @MainActor
  final class AntigravityPasteMarkerComparison {
    private var original: AXUIElement?
    private var baselineCount: Int?
    private var foundMs: Int?
    private var samples = 0
    private var lastReadUnstable = false
    private var lastSampleMs: Int?
    private var costMs = 0
    private var allowanceMs = PastedRegionTiming.arrivalPollMs
    private var stopped: String?

    init(
      context: PasteArrivalCapture.Context, baseline: PasteArrivalCapture.Baseline,
      active: NSHashTable<AntigravityPasteMarkerComparison>,
      registrationComplete: Bool, remainingPreparationMs: Int,
      ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
    ) {
      // A late occurrence could belong to either paste. Freeze the ambiguity at preparation,
      // even if the other paste finishes before this one commits. Non-dictation key pastes
      // participate in overlap detection but do not read markers or produce a diagnostic.
      let others = active.allObjects
      active.add(self)
      if !others.isEmpty {
        for other in others { other.stop("overlap") }
        stop("overlap")
        return
      }
      guard context.origin == nil, registrationComplete, case .field(let field, _, _, .complete, _) = baseline else {
        original = nil
        stopped = "no_baseline"
        return
      }
      original = field
      if let count = readCount(
        field, payload: context.payload, ax: ax, scheduler: scheduler,
        limitMs: min(remainingPreparationMs, allowanceMs), checkingRole: true)
      {
        baselineCount = count
      } else {
        stopped = stopped ?? "no_baseline"
      }
    }

    /// A transient read of the original field is retryable. A different or inaccessible
    /// destination must never provide evidence for this take, even if focus later returns.
    func checkContinuity(_ attempt: PastedRegionArrivalAttempt) {
      guard stopped == nil, let original else { return }
      switch attempt {
      case .readable(let field) where CFEqual(field.element, original): break
      case .unstable(let field, _) where CFEqual(field, original): lastReadUnstable = true
      default: stop("comparison_lost")
      }
    }

    func stop(_ reason: String) {
      if stopped == nil { stopped = reason }
    }

    func sample(
      _ attempt: PastedRegionArrivalAttempt, payload: String, committedAtMs: Int,
      ax: any PastedRegionAXOperations, scheduler: any PastedRegionScheduling
    ) {
      guard stopped == nil, let baselineCount, case .readable(let field) = attempt else { return }
      guard let count = readCount(
        field.element, payload: payload, ax: ax, scheduler: scheduler, limitMs: allowanceMs,
        checkingRole: false)
      else { return }
      lastReadUnstable = false
      samples += 1
      let elapsed = scheduler.nowMs - committedAtMs
      lastSampleMs = elapsed
      if count > baselineCount {
        foundMs = elapsed
        stop("found")
      }
    }

    private func readCount(
      _ field: AXUIElement, payload: String, ax: any PastedRegionAXOperations,
      scheduler: any PastedRegionScheduling, limitMs: Int, checkingRole: Bool
    ) -> Int? {
      guard limitMs > 0 else {
        stop("budget")
        return nil
      }
      let budget = PasteLandingPrepareBudget(totalMs: limitMs, scheduler: scheduler, ax: ax)
      defer {
        // The ordinary post-read path installs this bound. Prepare separately restores the
        // delivery handle to its caller-supplied value, after the diagnostic baseline.
        _ = ax.setMessagingTimeout(field, seconds: PasteService.axMessagingTimeoutSeconds)
        let elapsed = budget.elapsedMs
        costMs += elapsed
        allowanceMs -= max(1, elapsed)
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
      if case .unstable? = value {
        lastReadUnstable = true
        return nil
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
      return hits.count
    }

    func logLine(for observation: PasteArrivalObservation) -> String {
      let result: String
      if foundMs != nil {
        result = "found"
      } else if samples == 0 {
        result = "unavailable"
      } else if stopped != nil || lastReadUnstable {
        result = "censored"
      } else {
        result = "not_seen_in_samples"
      }
      let endReason = stopped ?? (lastReadUnstable ? "unstable" : "early_samples_ended")
      var line = "PASTE_MARKER_COMPARISON take=\(observation.takeID ?? "none")"
        + " primary=\(observation.landing.observed) late=\(observation.lateCheck.status)"
        + " marker=\(result) stop=\(endReason) samples=\(samples) cost_ms=\(costMs)"
      if let foundMs { line += " marker_found_ms=\(foundMs)" }
      if let lastSampleMs { line += " last_sample_ms=\(lastSampleMs)" }
      return line
    }
  }
#endif
