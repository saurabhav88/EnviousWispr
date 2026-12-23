import Foundation

// MARK: - Stage-1 shape of an edited run (#996, plan §3.1 step 5)
//
// Alignment drops casing-only and punctuation-only runs before any judge is
// asked (frozen convention: casing-only is notCorrection). The check lives
// here, once, so `EditAlignment` (chunk 4c-i) and the eval runner apply the
// same rule: what the exam measures is the shipped path, alignment then
// judge, never the judge on rows the product would have dropped.
package enum EditRunShape {
  /// True when `original` and `replacement` differ only in letter case,
  /// punctuation or symbols: "monday" → "Monday", "its" → "it's", "hello" →
  /// "hello!", and a join or split made with punctuation ("e mail" → "e-mail",
  /// "node js" → "node.js"). A join or split made only with spaces ("post
  /// hog" → "PostHog") is NOT shape-dropped: the judge decides those.
  ///
  /// Not for two different email addresses: a dot in the mailbox is what the user fixed
  /// ("johnsmith@gmail.com" → "john.smith@gmail.com", #5632). Nor for an address whose sign the
  /// engine wrote as a dot or a hyphen ("lucia.verbena.com" → "lucia@verbena.com", #5643).
  package static func isCasingOrPunctuationOnly(original: String, replacement: String) -> Bool {
    if let new = SavedEmailAddress(WordCorrector.stripPunctuationStatic(replacement)) {
      let written = WordCorrector.stripPunctuationStatic(original)
      if let old = SavedEmailAddress(written), old != new { return false }
      if new.formsWithoutSign.contains(written.lowercased()) { return false }
    }
    if isPunctuatedJoinOrSplit(original: original, replacement: replacement) { return true }
    let o = words(original)
    let r = words(replacement)
    guard !o.isEmpty, o.count == r.count else { return false }
    guard
      original.precomposedStringWithCanonicalMapping
        != replacement.precomposedStringWithCanonicalMapping
    else { return false }
    return zip(o, r).allSatisfy { $0 == $1 }
  }

  /// #3258: a word-count-changing edit whose letters and digits are
  /// unchanged (casefolded) and which adds or removes punctuation or symbols,
  /// not only spaces ("Miami Illinois" → "Miami-Illinois"). Founder
  /// 2026-09-25: hyphen, apostrophe and punctuation-only edits never reach
  /// Judge 1; polish owns them. The shipped judge learned 40 of 367 such
  /// real-speech edits (night-0930 bench, tune half). Decoration the
  /// recogniser put at the ORIGINAL's token edges is ignored, so a compound
  /// joined across a recognised comma ("Satz, Bau" → "Satzbau") is a
  /// space-only join and still reaches the judge. The replacement loses only
  /// its outer decoration: punctuation the user typed between the words ("US"
  /// → "U. S.") is the edit.
  static func isPunctuatedJoinOrSplit(original: String, replacement: String) -> Bool {
    let o = original.precomposedStringWithCanonicalMapping.lowercased()
    let r = replacement.precomposedStringWithCanonicalMapping.lowercased()
    let oTokens = o.split(whereSeparator: \.isWhitespace).map(String.init)
    let rTokens = r.split(whereSeparator: \.isWhitespace).map(String.init)
    // Spaces and case alone ("hi, tail scale" → "Hi, Tailscale") are the judge's.
    guard oTokens.count != rTokens.count, oTokens.joined() != rTokens.joined() else { return false }
    let letters = { (s: String) in s.filter { $0.isLetter || $0.isNumber } }
    let originalMarks = oTokens.map(WordCorrector.stripPunctuationStatic).joined()
    let replacementMarks = WordCorrector.stripPunctuationStatic(rTokens.joined(separator: " "))
      .filter { !$0.isWhitespace }
    return !letters(o).isEmpty && letters(o) == letters(r) && originalMarks != replacementMarks
  }

  /// Words as letters-and-digits only, NFC, casefolded: everything the
  /// shape rule ignores is removed before comparison.
  private static func words(_ text: String) -> [String] {
    text.precomposedStringWithCanonicalMapping
      .split(whereSeparator: \.isWhitespace)
      .map { String($0.filter { $0.isLetter || $0.isNumber }).lowercased() }
      .filter { !$0.isEmpty }
  }
}
