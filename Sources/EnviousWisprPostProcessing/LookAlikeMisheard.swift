import Foundation

// MARK: - Look-alike misheard words (#5281)
//
// Whether two DIFFERENT misheard spellings of one word look and sound alike
// ("Visparize" and "Vesperize" for "WisprEyes"), so that two fixes of them to
// the same word count as a repeat (`LearnMemory.lookAlikeWitness`). Everyday
// rewrites ("he" -> John, then "him" -> John) must not.
//
// Scoring reuses the dictionary's own scorer (`WordCorrector.score`: 0.40
// Levenshtein + 0.40 bigram Dice + 0.20 Soundex), on letters and digits only,
// casefolded. This normalisation is for scoring only; pair identity keeps
// `CorrectionPairKey.normalise`. The bars are measured, not borrowed from
// `WordCorrector.threshold`: the founder's own pair scores 0.711 there.
//
// Locked 2026-12-08 by founder decision 7 on #5281 (comment 7507335614): a
// replay of 9,082 ordered fix histories through the real filter, shape guard
// and lookup learns 3 of 71 should-not-learn targets (mostly half-typed
// names) and 39 of 138 multi-garble targets at these values. The founder
// accepted that rate; the release review's Undo regret for
// `repeat_look_alike` is the reopening condition. Raising `bar` above 0.71
// stops the founder's own case from learning.

package enum LookAlikeMisheard {

  /// The bar for words longer than `shortLength` on both sides.
  package static let bar: Double = 0.70
  /// The bar when either side is `shortLength` characters or fewer.
  package static let shortBar: Double = 0.80
  package static let shortLength = 4
  /// Longer misheard text never counts as a look-alike and goes to the judge
  /// as today. A misheard name or term is short; this bounds the edit-path
  /// cost of one lookup (Release, 12,000 fixes to one word: 200-character
  /// sides cost about 6-8 ms per settle). Below `CorrectionCandidateFilter.maxSimilarityChars`.
  package static let maxLength = 40

  /// One side, ready to score many times. Nil when the side can never be
  /// compared: empty after normalisation, not Latin, or longer than
  /// `maxLength` before or after normalisation.
  package struct Prepared: Sendable {
    let surface: WordCorrector.ScoringSurface
    var normalised: String { surface.text }

    package init?(_ text: String) {
      guard text.count <= LookAlikeMisheard.maxLength,
        CorrectionCandidateFilter.isLatin(text)
      else { return nil }
      let normalised = LookAlikeMisheard.normalise(text)
      // Casefolding can lengthen text ("ß" -> "ss"): the cap holds on what is scored.
      guard !normalised.isEmpty, normalised.count <= LookAlikeMisheard.maxLength else { return nil }
      surface = WordCorrector.ScoringSurface(normalised)
    }
  }

  /// Casefolded, letters and digits only (plan §3.1). Accents are kept:
  /// "Café" and "Cafe" are two spellings that score, not one word.
  package static func normalise(_ text: String) -> String {
    String(
      text.folding(options: [.caseInsensitive], locale: nil)
        .filter { $0.isLetter || $0.isNumber })
  }

  /// The scorer's value, or nil when the two are the same word after
  /// normalisation (that is the exact-repeat path's job, not this one).
  static func score(
    _ a: Prepared, _ b: Prepared, scratch: inout WordCorrector.LevenshteinScratch
  ) -> Double? {
    guard a.normalised != b.normalised else { return nil }
    return WordCorrector.score(a.surface, b.surface, scratch: &scratch)
  }

  static func isLookAlike(
    _ a: Prepared, _ b: Prepared, scratch: inout WordCorrector.LevenshteinScratch
  ) -> Bool {
    guard let value = score(a, b, scratch: &scratch) else { return false }
    let short = a.normalised.count <= shortLength || b.normalised.count <= shortLength
    return value >= (short ? shortBar : bar)
  }

  package static func isLookAlike(_ a: String, _ b: String) -> Bool {
    guard let pa = Prepared(a), let pb = Prepared(b) else { return false }
    var scratch = WordCorrector.LevenshteinScratch()
    return isLookAlike(pa, pb, scratch: &scratch)
  }
}
