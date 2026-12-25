import EnviousWisprCore
import EnviousWisprServices
import Testing

@testable import EnviousWisprAppKit

/// #3101: how strongly the observer knows an edit is finished, and what the
/// watcher demands of the judge for each. When this fails, a half-typed word
/// ("Tipu" -> "Tippecan") is learned on a pause or an app switch, or a
/// finished fix taught by a caret move or a send stops being learned.
@Suite(.tags(.productOutcome))
struct SettleEvidenceTests {

  @Test("only a caret that left the edit is strong settle evidence")
  func settleTriggers() {
    #expect(PastedRegionObserver.SettleTrigger.caretLeft.evidence == .strong)
    #expect(PastedRegionObserver.SettleTrigger.cap.evidence == .weak)
    #expect(PastedRegionObserver.SettleTrigger.fallbackQuiet.evidence == .weak)
  }

  @Test("send-shaped ends flush as strong, focus and ceiling as weak, the rest never flush")
  func endReasons() {
    // An independent table: every end reason, so a new one fails here until chosen.
    let expected: [PastedRegionEndReason: SettleEvidence?] = [
      .textboxEmptied: .strong, .elementDestroyed: .strong, .appTerminated: .strong,
      .regionRemoved: .strong, .anchorAmbiguous: .strong, .editDistanceExceeded: .strong,
      .nextDictationStarted: .strong,
      .focusChanged: .weak, .ceilingElapsed: .weak,
      .settled: nil, .dictatedTextNotFound: nil, .captureUnsupported: nil, .permissionLost: nil,
    ]
    #expect(Set(expected.keys) == Set(PastedRegionEndReason.allCases))
    for reason in PastedRegionEndReason.allCases {
      #expect(reason.pendingEvidence == expected[reason] ?? nil, "\(reason)")
      // A reason that flushes carries evidence; one that never flushes carries none.
      #expect((reason.pendingEvidence != nil) == reason.flushesPendingEdit, "\(reason)")
    }
  }

  @Test("weak evidence needs the higher judge score; strong evidence takes the verdict alone")
  func acceptance() {
    // P(correction) at the raw score 5.5 (plan §3.6), worked out outside the app.
    let cutoff = 0.9959298622841
    #expect(abs(ObservedCorrectionWatcher.weakEvidenceThreshold - cutoff) < 1e-9)
    func accepts(_ isCorrection: Bool, _ p: Double, _ e: SettleEvidence) -> Bool {
      ObservedCorrectionWatcher.accepts(
        CorrectionJudgeDecision(id: 1, isCorrection: isCorrection, probability: p), evidence: e)
    }
    // Strong: the verdict alone.
    #expect(accepts(true, 0.97, .strong))
    #expect(accepts(false, 0.96, .strong) == false)
    // Weak: the score must reach the threshold.
    #expect(accepts(true, 0.9960, .weak))
    #expect(accepts(true, 0.9959, .weak) == false)
    #expect(accepts(false, 0.9999, .weak) == false)
    // A malformed score never passes.
    #expect(accepts(true, .nan, .weak) == false)
    #expect(accepts(true, 1.5, .weak) == false)
  }
}
