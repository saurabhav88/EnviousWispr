import EnviousWisprCore
import Foundation

/// Suppresses learning from user reverts of screen-applied spellings across file names,
/// code identifiers, and person names (#5791), while letting unrelated edits in the same
/// paste teach normally.
package enum ScreenEditRevertGuard {

  /// Removes any run whose pasted token span overlaps a screen-applied edit.
  package static func filterRuns(
    _ runs: [EditAlignment.Run], screenEdits: [ScreenAppliedEdit]
  ) -> [EditAlignment.Run] {
    guard !screenEdits.isEmpty else { return runs }
    return runs.filter { run in
      !screenEdits.contains { $0.tokenRange.overlaps(run.originalRange) }
    }
  }

  /// True when a single-token alignment step falls inside a screen-applied edit's span.
  package static func isSuppressedStep(
    pastedTokenIndex: Int, screenEdits: [ScreenAppliedEdit]
  ) -> Bool {
    screenEdits.contains { $0.tokenRange.contains(pastedTokenIndex) }
  }

  /// Learnable person-name pairs whose tokens in `pastedText` remain intact in `latestRegion`
  /// (unchanged, case-changed, or differing only in outer edge punctuation).
  package static func survivingScreenPairs(
    in screenEdits: [ScreenAppliedEdit], pastedText: String, latestRegion: String
  ) -> [ScreenPair] {
    let candidates = screenEdits.compactMap { edit -> (range: Range<Int>, pair: ScreenPair)? in
      edit.learnablePair.map { (edit.tokenRange, $0) }
    }
    guard !candidates.isEmpty else { return [] }
    let alignment = EditAlignment.align(pasted: pastedText, edited: latestRegion)
    guard !alignment.limitExceeded else { return [] }
    var stepsByPastedIndex: [EditAlignment.Step] = []
    for step in alignment.steps where step.original != nil {
      stepsByPastedIndex.append(step)
    }
    return candidates.compactMap { candidate in
      guard !candidate.range.isEmpty, candidate.range.upperBound <= stepsByPastedIndex.count else {
        return nil
      }
      let untouched = candidate.range.allSatisfy { index in
        let step = stepsByPastedIndex[index]
        switch step.label {
        case .match, .casing:
          return true
        case .substitute:
          guard let o = step.original, let e = step.edited else { return false }
          let (oCore, eCore) = EditAlignment.learnCores(original: o, replacement: e)
          return !oCore.isEmpty && oCore.lowercased() == eCore.lowercased()
        case .delete, .insert:
          return false
        }
      }
      return untouched ? candidate.pair : nil
    }
  }
}
