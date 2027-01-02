import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #5791: ensures reverted screen-applied spellings across all edit classes never teach
/// back-translations or consume shortcuts/holds, while keeping unrelated edits teachable.
@Suite("ScreenEditRevertGuard (#5791)", .tags(.productOutcome))
struct ScreenEditRevertGuardTests {
  private static func run(
    _ original: String, _ replacement: String, range: Range<Int>
  ) -> EditAlignment.Run {
    EditAlignment.Run(
      original: original, replacement: replacement, originalRange: range, editedRange: range,
      labels: [.substitute])
  }

  private static func edit(
    _ kind: ScreenEditKind, heard: String, shown: String, range: Range<Int>,
    learnable: Bool = true
  ) -> ScreenAppliedEdit {
    ScreenAppliedEdit(
      kind: kind, heard: heard, shown: shown, tokenRange: range,
      learnablePair: kind == .personName && learnable ? ScreenPair(heard: heard, shown: shown) : nil)
  }

  @Test("suppresses file, code, and person reverts including partial/3rd-spelling while keeping unrelated runs")
  func filtersScreenOverlappingRuns() {
    let edits = [
      Self.edit(.personName, heard: "Kerov", shown: "Kairav", range: 1..<2),
      Self.edit(.fileName, heard: "session store dot swift", shown: "SessionStore.swift", range: 4..<5),
      Self.edit(.codeName, heard: "retry count", shown: "retryCount", range: 6..<7),
      Self.edit(.personName, heard: "Miss Yuna", shown: "Miss Juna", range: 8..<10),
    ]
    let runs = [
      // Exact person revert, 3rd-spelling revert, file revert, code revert, partial multi-word revert, merged run.
      Self.run("Kairav", "Kerov", range: 1..<2),
      Self.run("Kairav", "Kyrov", range: 1..<2),
      Self.run("SessionStore.swift", "session store dot swift", range: 4..<5),
      Self.run("retryCount", "retry count", range: 6..<7),
      Self.run("Juna", "Yuna", range: 9..<10),
      Self.run("Kairav said", "Kerov asked", range: 1..<3),
      // Unrelated edit and duplicate name outside screen token span stay eligible.
      Self.run("getup", "GitHub", range: 12..<13),
      Self.run("Brian", "Bryan", range: 15..<16),
    ]

    let kept = ScreenEditRevertGuard.filterRuns(runs, screenEdits: edits)
    #expect(kept.map(\.coreOriginal) == ["getup", "Brian"])
    #expect(kept.map(\.coreReplacement) == ["GitHub", "Bryan"])
    #expect(ScreenEditRevertGuard.isSuppressedStep(pastedTokenIndex: 4, screenEdits: edits))
    #expect(ScreenEditRevertGuard.isSuppressedStep(pastedTokenIndex: 9, screenEdits: edits))
    #expect(ScreenEditRevertGuard.isSuppressedStep(pastedTokenIndex: 12, screenEdits: edits) == false)
  }

  @Test("survivingScreenPairs drops reverted, deleted, or partial multi-word names and keeps untouched/casing/punctuation")
  func survivingPairsTracking() {
    let edits = [
      Self.edit(.personName, heard: "Kerov", shown: "Kairav", range: 1..<2),
      Self.edit(.personName, heard: "Zorvick", shown: "Zorvik", range: 3..<4),
      Self.edit(.fileName, heard: "session store dot swift", shown: "SessionStore.swift", range: 5..<6),
      Self.edit(.personName, heard: "Miss Yuna", shown: "Miss Juna", range: 7..<9),
    ]
    let pasted = "Hi Kairav and Zorvik open SessionStore.swift for Miss Juna"

    // Kairav unchanged with period, Zorvik case-tweaked, Miss Juna -> Miss Yuna reverted.
    let editedKeepTwo = "Hi Kairav. and zorvik open session store dot swift for Miss Yuna"
    #expect(
      ScreenEditRevertGuard.survivingScreenPairs(
        in: edits, pastedText: pasted, latestRegion: editedKeepTwo) == [
          ScreenPair(heard: "Kerov", shown: "Kairav"),
          ScreenPair(heard: "Zorvick", shown: "Zorvik"),
        ])

    // Kairav deleted, Zorvik intact, Miss Juna 3rd spelling.
    let editedDeleteFirst = "Hi and Zorvik open SessionStore.swift for Miss Yuna"
    #expect(
      ScreenEditRevertGuard.survivingScreenPairs(
        in: edits, pastedText: pasted, latestRegion: editedDeleteFirst) == [
          ScreenPair(heard: "Zorvick", shown: "Zorvik")
        ])

    // Exceeding EditAlignment.maxAlignmentCells fails closed (returns empty).
    let huge = Array(repeating: "word", count: 510).joined(separator: " ")
    #expect(
      ScreenEditRevertGuard.survivingScreenPairs(
        in: edits, pastedText: huge, latestRegion: huge).isEmpty)
  }
}
