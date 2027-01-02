import EnviousWisprCore
import Foundation

// MARK: - Edit alignment (#996 §3.1 step 5)
//
// Turns "what the app pasted" and "what the text became after the user
// edited it" into the bounded changed runs a judge may be asked about. Pure
// and deterministic: no store, no judge, no vocabulary. Tokens come from
// `InverseTextNormalizer.splitWords` (whitespace runs), the same tokenizer
// the rest of the text layer uses, so a run's words are the words the
// corrector would see.

package enum EditAlignment {

  /// One cell of the word alignment.
  package enum Label: Sendable, Equatable {
    /// Same token on both sides.
    case match
    /// A different token on both sides.
    case substitute
    /// The same letters in different case (compared casefolded).
    case casing
    /// A token only in the edited text.
    case insert
    /// A token only in the pasted text.
    case delete
  }

  /// One aligned step; `original`/`edited` are the SURFACE tokens exactly as
  /// split, so no comparison normalisation ever reaches the returned run.
  package struct Step: Sendable, Equatable {
    package let label: Label
    package let original: String?
    package let edited: String?
  }

  /// A maximal contiguous changed region with both sides present. `original`
  /// and `replacement` are the surface tokens joined by one space; the index
  /// ranges are token positions in the pasted and edited token arrays.
  package struct Run: Sendable, Equatable {
    /// Surface text of the changed region, tokens joined by one space.
    package let original: String
    package let replacement: String
    /// The word or phrase being corrected, with sentence decoration removed
    /// from each token's edges by the corrector's own boundary convention
    /// (`WordCorrector.stripPunctuationStatic`: leading/trailing punctuation
    /// runs; internal apostrophes, hyphens and identifier punctuation stay).
    /// Target resolution, ownership, the pair key and the judge read these; the judge
    /// also gets their place in the pasted text (`coreSpan`).
    /// A possessive ending both sides share is not part of the word either
    /// (`learnCores`, #3953): "Quentin's" -> "Qwen's" has the cores "Quentin" -> "Qwen".
    package let coreOriginal: String
    package let coreReplacement: String
    package let originalRange: Range<Int>
    package let editedRange: Range<Int>
    package let labels: [Label]

    package init(
      original: String, replacement: String, originalRange: Range<Int>, editedRange: Range<Int>,
      labels: [Label]
    ) {
      self.original = original
      self.replacement = replacement
      let cores = EditAlignment.learnCores(original: original, replacement: replacement)
      self.coreOriginal = cores.original
      self.coreReplacement = cores.replacement
      self.originalRange = originalRange
      self.editedRange = editedRange
      self.labels = labels
    }
  }

  /// Why a changed region was NOT returned as a run. Counted, never silent.
  package enum DropReason: String, Sendable, Equatable, CaseIterable {
    /// One side is empty: words were only added or only removed.
    case insertionOrDeletionOnly
    /// More than `maxWordsPerSide` words on a side.
    case tooLong
    /// Casing-, punctuation- or symbol-only change (`EditRunShape`, EC-BRAND-006).
    case casingOrPunctuationOnly
    /// A single CJK token on each side: whole clauses collapse to one
    /// "word" without spaces, so a one-token run is not an edited run.
    case cjkSingleToken
    /// Nothing but decoration on a side, or identical cores: the edit changed
    /// only quotes, brackets or terminal punctuation around the run.
    case decorationOnly
  }

  package struct Dropped: Sendable, Equatable {
    package let run: Run
    package let reason: DropReason
  }

  package struct Result: Sendable, Equatable {
    package let runs: [Run]
    package let dropped: [Dropped]
    package let steps: [Step]
    /// The token counts exceeded `maxAlignmentCells`: nothing was aligned.
    /// An explicit processing limit, distinct from "no changes found".
    package let limitExceeded: Bool
  }

  /// Plan §3.1 step 5: 1 to 4 words on each side of a run.
  package static let maxWordsPerSide = 4
  /// The distance matrix is `(m + 1) × (n + 1)` cells over the two token
  /// counts; above this it is not allocated (500 × 500 tokens, about 2 MB of
  /// `Int`). A settled paste is one dictation; the 20,000-unit AX read
  /// upstream does not bound TOKENS, so alignment bounds them itself.
  package static let maxAlignmentCells = 250_000

  /// Bounded token-level alignment enforcing `maxAlignmentCells`. Returns nil when exceeded.
  package static func alignTokenSteps(_ a: [String], _ b: [String]) -> [Step]? {
    guard (a.count + 1) * (b.count + 1) <= maxAlignmentCells else { return nil }
    return alignTokens(a, b)
  }

  /// Align and extract the eligible runs. Deterministic tie-breaking in the
  /// Levenshtein backtrace: prefer the diagonal (match or casing, then
  /// substitute), then consuming an original word (delete), then an edited
  /// word (insert), so equal-cost alignments always produce the same runs.
  package static func align(pasted: String, edited: String) -> Result {
    let a = InverseTextNormalizer.splitWords(pasted)
    let b = InverseTextNormalizer.splitWords(edited)
    guard let steps = alignTokenSteps(a, b) else {
      return Result(runs: [], dropped: [], steps: [], limitExceeded: true)
    }
    var runs: [Run] = []
    var dropped: [Dropped] = []
    var i = 0
    var ai = 0
    var bi = 0
    while i < steps.count {
      if steps[i].label == .match {
        ai += 1
        bi += 1
        i += 1
        continue
      }
      let aStart = ai
      let bStart = bi
      var labels: [Label] = []
      var originals: [String] = []
      var editeds: [String] = []
      while i < steps.count, steps[i].label != .match {
        let s = steps[i]
        labels.append(s.label)
        if let o = s.original {
          originals.append(o)
          ai += 1
        }
        if let e = s.edited {
          editeds.append(e)
          bi += 1
        }
        i += 1
      }
      let run = Run(
        original: originals.joined(separator: " "), replacement: editeds.joined(separator: " "),
        originalRange: aStart..<ai, editedRange: bStart..<bi, labels: labels)
      if let reason = dropReason(originals: originals, editeds: editeds) {
        dropped.append(Dropped(run: run, reason: reason))
      } else {
        runs.append(run)
      }
    }
    return Result(runs: runs, dropped: dropped, steps: steps, limitExceeded: false)
  }

  static func dropReason(originals: [String], editeds: [String]) -> DropReason? {
    if originals.isEmpty || editeds.isEmpty { return .insertionOrDeletionOnly }
    if originals.count > maxWordsPerSide || editeds.count > maxWordsPerSide { return .tooLong }
    let o = originals.joined(separator: " ")
    let r = editeds.joined(separator: " ")
    if EditRunShape.isCasingOrPunctuationOnly(original: o, replacement: r) {
      return .casingOrPunctuationOnly
    }
    if originals.count == 1, editeds.count == 1, containsCJK(o), containsCJK(r) {
      return .cjkSingleToken
    }
    // The judge request refuses a run whose trimmed text is empty or unchanged. Test the cores with
    // that same definition so such a run is dropped here, not sent and refused (#3470).
    let co = CorrectionJudgeRequest.runText(lexicalCore(o))
    let cr = CorrectionJudgeRequest.runText(lexicalCore(r))
    if co.isEmpty || cr.isEmpty || co == cr { return .decorationOnly }
    return nil
  }

  /// #3953: the pair a fix teaches. Each side's `lexicalCore`, and when both sides end in a
  /// possessive "'s"/"’s" on a name ("Quentin's" -> "Qwen's"), that ending is peeled off both,
  /// so the fix teaches "Quentin" -> "Qwen" and goes through every check an ordinary fix does.
  /// Peeled only when the corrected stem starts with a capital letter and neither stem is a
  /// word that takes an 's contraction ("he's" -> "she's", "That's" -> "What's" stay whole,
  /// so `CorrectionCandidateFilter` still refuses them as contractions). A fix whose original
  /// has no 's ("James" -> "James's", "dominoes" -> "Domino's") is not peeled.
  /// The one owner of this rule: `Run.init` and the watcher's held-fix lookup both call it, and
  /// `coreSpan` follows what it did to a run.
  package static func learnCores(original: String, replacement: String) -> (
    original: String, replacement: String
  ) {
    let o = lexicalCore(original)
    let r = lexicalCore(replacement)
    guard let oStem = possessiveStem(o), let rStem = possessiveStem(r),
      let first = lastToken(of: rStem).first, first.isUppercase,
      contractionHosts.contains(lastToken(of: oStem).lowercased()) == false,
      contractionHosts.contains(lastToken(of: rStem).lowercased()) == false
    else { return (o, r) }
    return (oStem, rStem)
  }

  /// English words that take an 's contraction ("he's", "that's", "let's"): a fix between two
  /// of them is grammar, never a misheard name. A closed word class, not tuned on our data.
  package static let contractionHosts: Set<String> = [
    "he", "she", "it", "that", "what", "who", "where", "there", "here", "let", "how", "when",
    "why", "this", "everyone", "everybody", "someone", "somebody", "nobody", "nothing",
    "something", "everything",
  ]

  /// The core without a final "'s"/"’s" (either case of s) on its last token, or nil when the
  /// last token has no such ending or nothing before it.
  static func possessiveStem(_ core: String) -> String? {
    for ending in ["'s", "'S", "\u{2019}s", "\u{2019}S"] where core.hasSuffix(ending) {
      let stem = String(core.dropLast(ending.count))
      guard let last = stem.last, last.isLetter || last.isNumber else { return nil }
      return stem
    }
    return nil
  }

  private static func lastToken(of core: String) -> Substring {
    core.split(separator: " ").last ?? Substring(core)
  }

  /// The run without sentence decoration: each token stripped of leading and
  /// trailing punctuation runs by the corrector's own convention, empty
  /// tokens dropped, joined by one space.
  package static func lexicalCore(_ text: String) -> String {
    InverseTextNormalizer.splitWords(text)
      .map { WordCorrector.stripPunctuationStatic($0) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }

  /// Where `run.coreOriginal` stands in `text`, the pasted text that the run was aligned from
  /// (#5673). Found by token index and not by a text search, so the second of two equal words
  /// gives the second place. The edges are cut the way the core is (`lexicalCore`, and the
  /// possessive ending when `learnCores` took it); punctuation between the words stays inside.
  /// `nil` when `text` does not hold the run's tokens there.
  package static func coreSpan(of run: Run, in text: String) -> Range<String.Index>? {
    let tokens = text.split(whereSeparator: { $0.isWhitespace })
    guard !run.originalRange.isEmpty, run.originalRange.upperBound <= tokens.count else {
      return nil
    }
    let original = tokens[run.originalRange]
    guard original.joined(separator: " ") == run.original else { return nil }
    let edge = WordCorrector.edgePunctuation
    let words = original.compactMap { token -> Substring? in
      let word = token.drop(while: edge.contains)
      return word.lastIndex(where: { !edge.contains($0) }).map { word[...$0] }
    }
    guard let first = words.first, let last = words.last else { return nil }
    let possessive = lexicalCore(run.original).count - run.coreOriginal.count
    return first.startIndex..<text.index(last.endIndex, offsetBy: -possessive)
  }

  /// Han, Hiragana, Katakana and Hangul blocks: scripts written without
  /// word spaces, where one "token" is a clause.
  static func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { s in
      switch s.value {
      case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF,
        0x20000...0x2FA1F:
        return true
      default:
        return false
      }
    }
  }

  /// Word-level Levenshtein with a casing-aware cost: match 0, casing 0
  /// (labelled separately), substitute/insert/delete 1.
  static func alignTokens(_ a: [String], _ b: [String]) -> [Step] {
    let m = a.count
    let n = b.count
    // Comparison forms once per token, never inside a cell: NFC for exact
    // equality (Swift `==` is canonical-equivalence aware, but the casefold
    // below is not), lowercased for the casing test. A quote that the app curled is no edit
    // (#5556, `PastedRegionLocator.foldUnit`): Slack shows a pasted "I'll" as "I’ll".
    func form(_ token: String) -> String {
      String(
        token.precomposedStringWithCanonicalMapping.map { letter -> Character in
          switch letter {
          case "\u{2018}", "\u{2019}": "'"
          case "\u{201C}", "\u{201D}": "\""
          default: letter
          }
        })
    }
    let na = a.map(form)
    let nb = b.map(form)
    let la = na.map { $0.lowercased() }
    let lb = nb.map { $0.lowercased() }
    func exact(_ i: Int, _ j: Int) -> Bool { na[i] == nb[j] }
    func same(_ i: Int, _ j: Int) -> Bool { exact(i, j) || la[i] == lb[j] }
    var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
    for i in 0...m { dp[i][0] = i }
    for j in 0...n { dp[0][j] = j }
    if m > 0 && n > 0 {
      for i in 1...m {
        for j in 1...n {
          let diag = dp[i - 1][j - 1] + (same(i - 1, j - 1) ? 0 : 1)
          dp[i][j] = min(diag, dp[i - 1][j] + 1, dp[i][j - 1] + 1)
        }
      }
    }
    // Backtrace with the documented tie order: diagonal, delete, insert.
    var steps: [Step] = []
    var i = m
    var j = n
    while i > 0 || j > 0 {
      if i > 0, j > 0 {
        let diagCost = dp[i - 1][j - 1] + (same(i - 1, j - 1) ? 0 : 1)
        if dp[i][j] == diagCost {
          let label: Label = exact(i - 1, j - 1) ? .match : (same(i - 1, j - 1) ? .casing : .substitute)
          steps.append(Step(label: label, original: a[i - 1], edited: b[j - 1]))
          i -= 1
          j -= 1
          continue
        }
      }
      if i > 0, dp[i][j] == dp[i - 1][j] + 1 {
        steps.append(Step(label: .delete, original: a[i - 1], edited: nil))
        i -= 1
        continue
      }
      steps.append(Step(label: .insert, original: nil, edited: b[j - 1]))
      j -= 1
    }
    steps.reverse()
    return steps
  }

}
