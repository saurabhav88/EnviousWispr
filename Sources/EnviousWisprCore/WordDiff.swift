import Foundation

/// A word-level comparison of the raw transcript against the cleaned document (#2773).
///
/// **What it answers:** the founder's question, "how much cleanup actually happened". Two
/// blocks of prose side by side cannot say; this marks the ORIGINAL words with what the
/// cleanup did to them and counts it: words removed, words changed.
///
/// **Two treatments, founder-specified.** A word that is gone is struck through; a word that is
/// new is highlighted. A REPLACEMENT is both, the old words and then the new ones (#5613): the
/// old word alone, highlighted, never said what it had become. Removed and added are observable
/// in the diff; no category ("filler", "grammar") is inferred, because the polisher never says
/// why it changed anything.
///
/// **Tokens, and what counts as the same one.** Counts are over whitespace-separated tokens.
/// Two tokens compare equal after lowercasing and stripping LEADING and TRAILING punctuation
/// and symbols from an otherwise non-empty token, so "hello" and "Hello," are one word: a
/// comma or a capital is not the cleanup the count is about, and counting it would make every
/// sentence look rewritten. Internal punctuation stays significant ("don't" and "dont"
/// differ). A token that is only punctuation or only an emoji stays a token and can count.
/// A replacement hunk counts its ORIGINAL tokens once, never the new ones shown beside them; an
/// insert-only hunk counts what it inserted. A kept word renders in the original's exact
/// spelling and spacing.
///
/// **Myers' algorithm in linear space** (the middle-snake refinement). The quadratic-memory
/// form would need half a gigabyte at a three-hour transcript. Time is linear in the edit
/// distance as well as the length: the cleanup-shaped inputs measured on #2773 took 1.8 ms
/// at 2,000 words, 26 ms at 9,000 and 107 ms at 27,000 in Release, and two transcripts with
/// nothing in common at 27,000 took about three seconds (Codex, chunk review). The
/// coordinator therefore runs it off the main actor and the view shows a placeholder.
public enum WordDiff {

  public enum Kind: Equatable, Sendable {
    /// The cleanup kept this word.
    case same
    /// An original word the cleanup dropped or replaced.
    case removed
    /// A word the cleanup put in, on its own or in place of the removed words right before it.
    case added
  }

  /// One token of the marked-up text, in reading order, with the whitespace that followed
  /// it in the original so the original's layout survives. Leaving out the added words reads
  /// back the original's words; leaving out the removed ones reads back the cleaned text's.
  public struct Segment: Equatable, Sendable {
    public let kind: Kind
    public let text: String
    public let trailing: String

    public init(kind: Kind, text: String, trailing: String) {
      self.kind = kind
      self.text = text
      self.trailing = trailing
    }
  }

  public struct Result: Equatable, Sendable {
    public let segments: [Segment]
    /// Original words dropped with nothing in their place.
    public let removedWords: Int
    /// Original words replaced, plus words added with no original. Not the number of highlighted
    /// words: one word replaced by three is one change.
    public let changedWords: Int

    public init(segments: [Segment], removedWords: Int, changedWords: Int) {
      self.segments = segments
      self.removedWords = removedWords
      self.changedWords = changedWords
    }

    /// The legend above the text. Founder's example: "1,204 words removed · 318 changed".
    /// Numbers follow the locale: a German user reads "1.204".
    public var legend: String { legend(locale: .current) }

    /// #3142: one whole sentence for each singular or plural form, so a translation can reorder
    /// it. The numbers arrive already formatted for `locale`.
    public func legend(locale: Locale) -> String {
      let removed = removedWords.formatted(.number.locale(locale))
      let changed = changedWords.formatted(.number.locale(locale))
      return removedWords == 1
        ? String(
          localized: "\(removed) word removed · \(changed) changed",
          comment:
            "Transcribe a File, cleanup changes: the legend above the text. The first %@ is 1 (words removed), the second the number of words changed. Keep the middle dot."
        )
        : String(
          localized: "\(removed) words removed · \(changed) changed",
          comment:
            "Transcribe a File, cleanup changes: the legend above the text. The first %@ is the number of words removed (never 1), the second the number changed. Keep the middle dot."
        )
    }

    /// Two results in reading order, as one. Counts add; the segments concatenate.
    func appending(_ other: Result) -> Result {
      Result(
        segments: segments + other.segments, removedWords: removedWords + other.removedWords,
        changedWords: changedWords + other.changedWords)
    }
  }

  /// One passage of the original with what the cleanup made of it, or nil when the cleanup
  /// never reached it.
  public struct Passage: Equatable, Sendable {
    public let original: String
    public let cleaned: String?

    public init(original: String, cleaned: String?) {
      self.original = original
      self.cleaned = cleaned
    }
  }

  // MARK: - Tokens

  package struct Token: Equatable {
    package let text: String
    package let trailing: String
    package let key: String
    /// The word's UTF-16 range in the text it was tokenized from, following the ORIGINAL
    /// characters (never the folded `key`, whose length can differ). Read by
    /// the marked-up view (#2851) to map an edit back onto raw text; `compare`'s
    /// output does not depend on it.
    package let range: Range<Int>
  }

  /// Whitespace-separated runs, each carrying the whitespace that followed it, keyed by
  /// their letters for comparison.
  package static func tokenize(_ text: String, locale: Locale? = nil) -> [Token] {
    var tokens: [Token] = []
    var word = ""
    var space = ""
    var offset = 0
    var wordStart = 0
    func flush() {
      guard !word.isEmpty else { return }
      tokens.append(
        Token(
          text: word, trailing: space, key: key(for: word, locale: locale),
          range: wordStart..<(wordStart + word.utf16.count)))
      word = ""
      space = ""
    }
    for c in text {
      if c.isWhitespace || c.isNewline {
        if word.isEmpty {
          // Whitespace before any word: attach to the previous token's trailing run. At the
          // very start there is no token yet; `compare` keeps that run as its own segment.
          if var last = tokens.popLast() {
            last = Token(
              text: last.text, trailing: last.trailing + String(c), key: last.key,
              range: last.range)
            tokens.append(last)
          }
        } else {
          space.append(c)
          // A run of whitespace ends the word once the next non-space arrives; keep
          // accumulating until then.
          offset += c.utf16.count
          continue
        }
      } else {
        if !space.isEmpty { flush() }
        if word.isEmpty { wordStart = offset }
        word.append(c)
      }
      offset += c.utf16.count
    }
    flush()
    return tokens
  }

  package static func key(for word: String, locale: Locale?) -> String {
    let trimmed = word.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    // WHICH spelling differences are the same word, decided once (three cloud-review rounds
    // on PR #2799 each moved this a step; this is the closed rule, not the next step):
    //
    // - Case never counts, folded the Unicode way rather than with `lowercased()`, which
    //   leaves a Greek final sigma ("ΟΣ" against "ος") and "STRASSE" against "straße" unequal.
    // - A diacritic ALWAYS counts. "si" and "sí", "ou" and "où" are different words, and a
    //   cleanup that adds or drops an accent changed the word; folding marks away would
    //   report those as untouched.
    // - The fold is done in the TRANSCRIPT's language when the engine reported one, because
    //   Turkish has two I's and no locale-neutral fold gets both: neutral folding maps
    //   "IŞIK" to "işik" against the lowercase "ışık", and "İstanbul" to "i" plus a
    //   combining dot against "istanbul". With the Turkish locale both pairs fold equal.
    //   With no language, the locale-neutral fold applies and the one artifact it leaves,
    //   "i" plus combining dot above (U+0307), which no lowercase spelling carries, is
    //   collapsed to "i".
    //
    // The known limit, stated: a Turkish transcript whose language the engine did not report
    // compares its capital dotless I as a change.
    return (trimmed.isEmpty ? word : trimmed)
      .folding(options: .caseInsensitive, locale: locale)
      .replacingOccurrences(of: "i\u{0307}", with: "i")
  }

  // MARK: - The comparison

  /// Per-passage results in reading order, as one: counts add, segments concatenate. The
  /// app folds the per-passage results it keeps for the Marked up view into the aggregate
  /// the legend reads (#2817 item 5), from the same array, so the two cannot disagree.
  public static func fold(_ results: [Result]) -> Result {
    results.reduce(Result(segments: [], removedWords: 0, changedWords: 0)) { $0.appending($1) }
  }

  /// One result PER PASSAGE, in order (#2817 item 5): the Marked up view draws a document
  /// of passages as one `Text` per passage, the shape the turn view already has, instead of
  /// one `Text` over every segment of the document. `fold(_:)` of the array is the aggregate.
  ///
  /// Passage by passage, which is how the cleanup itself ran. Comparing the whole original
  /// against the whole output as one block lost the boundaries: after a Stop, a global
  /// alignment could match the finished part's few words against the START of the original
  /// and mark the untouched waiting passages as removed, and a passage the splitter cut
  /// inside a run with no spaces read as two words against one. Each passage is compared
  /// with its own original; a passage the cleanup never reached compares against itself,
  /// which yields only `.same` and keeps its leading whitespace like any other. The caller
  /// gives each passage's original WITH the whitespace that followed it in the source
  /// transcript; the splitter's pieces alone do not carry inter-passage whitespace, and
  /// concatenating them rendered "alphaalpha" across a cut (Codex, confirming round).
  /// `language` is the engine's code for the transcript ("tr", "en"); it decides the case
  /// fold, see `key(for:locale:)`. Nil folds locale-neutrally.
  public static func comparePassages(_ passages: [Passage], language: String? = nil) -> [Result] {
    let locale = language.map { Locale(identifier: $0) }
    return passages.map { passage in
      compare(
        original: passage.original, cleaned: passage.cleaned ?? passage.original,
        locale: locale)
    }
  }

  public static func compare(original: String, cleaned: String, language: String? = nil)
    -> Result
  {
    compare(original: original, cleaned: cleaned, locale: language.map { Locale(identifier: $0) })
  }

  static func compare(original: String, cleaned: String, locale: Locale?) -> Result {
    let a = tokenize(original, locale: locale)
    let b = tokenize(cleaned, locale: locale)
    let ops = edits(a.map(\.key), b.map(\.key))
    let result = assemble(ops, original: a, cleaned: b)
    // The original's leading whitespace is layout, not a word: kept as an unmarked segment
    // so the rendering starts where the original did.
    let leading = String(original.prefix { $0.isWhitespace })
    guard !leading.isEmpty else { return result }
    return Result(
      segments: [Segment(kind: .same, text: leading, trailing: "")] + result.segments,
      removedWords: result.removedWords, changedWords: result.changedWords)
  }

  enum Op: Equatable {
    case equal(Int, Int)  // a index, b index
    case delete(Int)  // a index
    case insert(Int)  // b index
  }

  /// Groups runs of deletes and inserts into hunks, which is where "removed" and "changed"
  /// are decided: a hunk with deletes and no inserts removed words; a hunk with both changed
  /// them; a hunk with inserts and no deletes added words, counted as changed.
  static func assemble(_ ops: [Op], original a: [Token], cleaned b: [Token]) -> Result {
    var segments: [Segment] = []
    var removed = 0
    var changed = 0
    var i = 0
    while i < ops.count {
      if case .equal(let ai, _) = ops[i] {
        segments.append(Segment(kind: .same, text: a[ai].text, trailing: a[ai].trailing))
        i += 1
        continue
      }
      // A hunk: consecutive deletes and inserts, in whatever order Myers emitted them.
      var deletes: [Int] = []
      var inserts: [Int] = []
      while i < ops.count {
        switch ops[i] {
        case .equal: break
        case .delete(let ai):
          deletes.append(ai)
          i += 1
          continue
        case .insert(let bi):
          inserts.append(bi)
          i += 1
          continue
        }
        break
      }
      for ai in deletes {
        segments.append(Segment(kind: .removed, text: a[ai].text, trailing: a[ai].trailing))
      }
      if deletes.isEmpty {
        for bi in inserts {
          // An addition after the original's last word needs a separator the original
          // never had; everywhere else the original's own whitespace does the job.
          if let previous = segments.last, previous.trailing.isEmpty {
            segments[segments.count - 1] = Segment(
              kind: previous.kind, text: previous.text, trailing: " ")
          }
          segments.append(Segment(kind: .added, text: b[bi].text, trailing: b[bi].trailing))
        }
        changed += inserts.count
      } else if inserts.isEmpty {
        removed += deletes.count
      } else {
        // A replacement: one space between the old words and the new, and what followed the old
        // words in the original (a space, a line break) follows the new ones instead.
        let old = segments.removeLast()
        segments.append(Segment(kind: old.kind, text: old.text, trailing: " "))
        for bi in inserts.dropLast() {
          segments.append(Segment(kind: .added, text: b[bi].text, trailing: b[bi].trailing))
        }
        segments.append(
          Segment(kind: .added, text: b[inserts[inserts.count - 1]].text, trailing: old.trailing))
        changed += deletes.count
      }
    }
    return Result(segments: segments, removedWords: removed, changedWords: changed)
  }

  // MARK: - Myers, linear space

  static func edits(_ a: [String], _ b: [String]) -> [Op] {
    var ops: [Op] = []
    ops.reserveCapacity(a.count + b.count)
    solve(a, b, 0, a.count, 0, b.count, &ops)
    return ops
  }

  private static func solve(
    _ a: [String], _ b: [String], _ a0: Int, _ a1: Int, _ b0: Int, _ b1: Int,
    _ ops: inout [Op]
  ) {
    var a0 = a0
    var b0 = b0
    var a1 = a1
    var b1 = b1
    // Strip the common prefix and suffix first: cheap, and it keeps the recursion shallow on
    // the shape a cleanup produces, which is long runs of untouched words.
    while a0 < a1, b0 < b1, a[a0] == b[b0] {
      ops.append(.equal(a0, b0))
      a0 += 1
      b0 += 1
    }
    var suffix: [Op] = []
    while a0 < a1, b0 < b1, a[a1 - 1] == b[b1 - 1] {
      suffix.append(.equal(a1 - 1, b1 - 1))
      a1 -= 1
      b1 -= 1
    }
    defer { ops.append(contentsOf: suffix.reversed()) }

    if a0 == a1 {
      for bi in b0..<b1 { ops.append(.insert(bi)) }
      return
    }
    if b0 == b1 {
      for ai in a0..<a1 { ops.append(.delete(ai)) }
      return
    }
    let (x, y, u, v) = middleSnake(a, b, a0, a1, b0, b1)
    // A snake that covers no ground would recurse on the same problem for ever. It cannot
    // happen for non-empty inputs, and the fallback that makes that claim checkable is a
    // plain replacement of the range, which is always a valid (if longer) edit.
    guard (x, y, u, v) != (a0, b0, a0, b0) || (a1 - a0) + (b1 - b0) == 0 else {
      for ai in a0..<a1 { ops.append(.delete(ai)) }
      for bi in b0..<b1 { ops.append(.insert(bi)) }
      return
    }
    solve(a, b, a0, x, b0, y, &ops)
    var ai = x
    var bi = y
    while ai < u {
      ops.append(.equal(ai, bi))
      ai += 1
      bi += 1
    }
    solve(a, b, u, a1, v, b1, &ops)
  }

  /// Myers 1986 §4b. Returns the middle snake's start and end in absolute indices.
  private static func middleSnake(
    _ a: [String], _ b: [String], _ a0: Int, _ a1: Int, _ b0: Int, _ b1: Int
  ) -> (Int, Int, Int, Int) {
    let n = a1 - a0
    let m = b1 - b0
    let max = (n + m + 1) / 2 + 1
    let delta = n - m
    let odd = delta & 1 == 1
    let size = 2 * max + 2
    var vf = [Int](repeating: 0, count: size)
    var vb = [Int](repeating: 0, count: size)
    @inline(__always) func idx(_ k: Int) -> Int { k + max + 1 }
    vf[idx(1)] = 0
    vb[idx(1)] = 0
    for d in 0...max {
      // Forward.
      var k = -d
      while k <= d {
        var x: Int
        if k == -d || (k != d && vf[idx(k - 1)] < vf[idx(k + 1)]) {
          x = vf[idx(k + 1)]
        } else {
          x = vf[idx(k - 1)] + 1
        }
        var y = x - k
        let sx = x
        let sy = y
        while x < n, y < m, a[a0 + x] == b[b0 + y] {
          x += 1
          y += 1
        }
        vf[idx(k)] = x
        if odd, k >= delta - (d - 1), k <= delta + (d - 1) {
          let c = delta - k
          if c >= -(d - 1), c <= d - 1, vf[idx(k)] + vb[idx(c)] >= n {
            return (a0 + sx, b0 + sy, a0 + x, b0 + y)
          }
        }
        k += 2
      }
      // Backward.
      k = -d
      while k <= d {
        var x: Int
        if k == -d || (k != d && vb[idx(k - 1)] < vb[idx(k + 1)]) {
          x = vb[idx(k + 1)]
        } else {
          x = vb[idx(k - 1)] + 1
        }
        var y = x - k
        let ex = x
        let ey = y
        while x < n, y < m, a[a1 - 1 - x] == b[b1 - 1 - y] {
          x += 1
          y += 1
        }
        vb[idx(k)] = x
        if !odd, k >= delta - d, k <= delta + d {
          let c = delta - k
          if c >= -d, c <= d, vf[idx(c)] + vb[idx(k)] >= n {
            return (a1 - x, b1 - y, a1 - ex, b1 - ey)
          }
        }
        k += 2
      }
    }
    // Unreachable for non-empty inputs: the loop always finds a snake by d = max.
    return (a0, b0, a0, b0)
  }
}

// MARK: - Range-aware alignment (#3147)

extension WordDiff {

  /// A stretch the cleanup left LITERALLY untouched: the UTF-16 slice `originalRange` of the
  /// original reads character for character the same as the slice `cleanedRange` of the
  /// cleaned text, so an offset inside one maps onto the same offset inside the other.
  public struct EqualSpan: Equatable, Sendable {
    public let originalRange: Range<Int>
    public let cleanedRange: Range<Int>

    public init(originalRange: Range<Int>, cleanedRange: Range<Int>) {
      self.originalRange = originalRange
      self.cleanedRange = cleanedRange
    }
  }

  /// A stretch the cleanup changed, in UTF-16 coordinates of each side. An empty
  /// `originalRange` is an insertion (the cleanup added words); an empty `cleanedRange` is a
  /// removal. The empty side sits at the point where the other side's words belong.
  public struct Change: Equatable, Sendable {
    public let originalRange: Range<Int>
    public let cleanedRange: Range<Int>

    public init(originalRange: Range<Int>, cleanedRange: Range<Int>) {
      self.originalRange = originalRange
      self.cleanedRange = cleanedRange
    }
  }

  /// Both lists are in reading order and never overlap on either side.
  public struct Alignment: Equatable, Sendable {
    public let equalSpans: [EqualSpan]
    public let changes: [Change]

    public init(equalSpans: [EqualSpan], changes: [Change]) {
      self.equalSpans = equalSpans
      self.changes = changes
    }
  }

  /// Where the original and the cleaned text agree and where they differ, as UTF-16 ranges
  /// on both sides (#3147). The History card reads it to draw edits on the displayed text and
  /// to carry recording times from the original onto the polished words.
  ///
  /// It runs the same tokenizer and the same Myers alignment as `compare`, so the two never
  /// disagree on which words line up. It is STRICTER about identity: `compare` folds case
  /// and edge punctuation because its count is about words, but a span is only "equal" here
  /// when the words, their spelling, case and punctuation, and the whitespace between them
  /// are identical. "hello" against "Hello," is a `Change`, never an `EqualSpan`, because
  /// an offset map across it would point at the wrong characters.
  ///
  /// Whitespace that differs between two otherwise identical words is in neither list: the
  /// equal span breaks there and no change is recorded, because no word changed. Leading and
  /// trailing whitespace is likewise outside every range. `language` decides the case fold
  /// used to line words up, exactly as in `compare`.
  ///
  /// Cost is that of `compare`: run it off the main actor for long text.
  public static func alignment(original: String, cleaned: String, language: String? = nil)
    -> Alignment
  {
    let locale = language.map { Locale(identifier: $0) }
    let a = tokenize(original, locale: locale)
    let b = tokenize(cleaned, locale: locale)
    let ops = edits(a.map(\.key), b.map(\.key))
    return align(ops, original: a, cleaned: b)
  }

  /// Same UTF-16 code units. Swift's `==` treats canonically equivalent strings as equal
  /// ("é" precomposed against "e" plus a combining accent), but their UTF-16 lengths differ,
  /// so an offset map across them would land on the wrong characters.
  private static func literal(_ x: String, _ y: String) -> Bool {
    x.utf16.elementsEqual(y.utf16)
  }

  static func align(_ ops: [Op], original a: [Token], cleaned b: [Token]) -> Alignment {
    var spans: [EqualSpan] = []
    var changes: [Change] = []
    // The open equal span: its first and last token index on each side.
    var span: (a0: Int, b0: Int, a1: Int, b1: Int)?
    // The open change: the token indices it holds on each side.
    var changeA: [Int] = []
    var changeB: [Int] = []
    // The end of the last original/cleaned token already consumed: where an empty side of a
    // change sits when nothing precedes it on that side, the next token's start is used.
    var lastA: Int?
    var lastB: Int?

    func closeSpan() {
      guard let s = span else { return }
      spans.append(
        EqualSpan(
          originalRange: a[s.a0].range.lowerBound..<a[s.a1].range.upperBound,
          cleanedRange: b[s.b0].range.lowerBound..<b[s.b1].range.upperBound))
      span = nil
    }

    func closeChange(nextA: Int?, nextB: Int?) {
      guard !changeA.isEmpty || !changeB.isEmpty else { return }
      func range(_ indices: [Int], _ tokens: [Token], last: Int?, next: Int?) -> Range<Int> {
        if let first = indices.first, let final = indices.last {
          return tokens[first].range.lowerBound..<tokens[final].range.upperBound
        }
        let point = last ?? next.map { tokens[$0].range.lowerBound } ?? 0
        return point..<point
      }
      changes.append(
        Change(
          originalRange: range(changeA, a, last: lastA, next: nextA),
          cleanedRange: range(changeB, b, last: lastB, next: nextB)))
      if let final = changeA.last { lastA = a[final].range.upperBound }
      if let final = changeB.last { lastB = b[final].range.upperBound }
      changeA = []
      changeB = []
    }

    for op in ops {
      switch op {
      case .equal(let ai, let bi) where literal(a[ai].text, b[bi].text):
        closeChange(nextA: ai, nextB: bi)
        if let s = span, literal(a[s.a1].trailing, b[s.b1].trailing) {
          span = (s.a0, s.b0, ai, bi)
        } else {
          closeSpan()
          span = (ai, bi, ai, bi)
        }
        lastA = a[ai].range.upperBound
        lastB = b[bi].range.upperBound
      case .equal(let ai, let bi):
        // Lined up by the folded key but spelled differently: a case or punctuation edit.
        closeSpan()
        changeA.append(ai)
        changeB.append(bi)
      case .delete(let ai):
        closeSpan()
        changeA.append(ai)
      case .insert(let bi):
        closeSpan()
        changeB.append(bi)
      }
    }
    closeSpan()
    closeChange(nextA: nil, nextB: nil)
    return Alignment(equalSpans: spans, changes: changes)
  }
}
