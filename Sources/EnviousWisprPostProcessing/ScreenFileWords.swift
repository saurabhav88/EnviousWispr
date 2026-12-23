import Foundation
import NaturalLanguage
import os

/// Whether macOS knows a word of English, for `ScreenFileNames` (#5556 part 3).
enum ScreenFileWords {
  private static let words = OSAllocatedUnfairLock<NLEmbedding?>(
    uncheckedState: NLEmbedding.wordEmbedding(for: .english))
  /// The word list of macOS leaves them out.
  private static let months: Set<String> = [
    "january", "february", "march", "april", "may", "june", "july", "august", "september",
    "october", "november",
    "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
  ]

  /// True as well when macOS has no list: the words must then sound more alike.
  static func isKnown(_ word: String) -> Bool {
    months.contains(word) || words.withLockUnchecked { $0?.contains(word) ?? true }
  }
}
