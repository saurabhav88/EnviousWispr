import Foundation
import Testing

@testable import EnviousWisprCore

/// #2773: the marked-up view's engine. What fails when these fail is a person told the
/// cleanup removed words it kept, or shown a mark on the wrong word.
@Suite("WordDiff (#2773)", .tags(.productOutcome, .localParallel))
struct WordDiffTests {

  // MARK: - The founder's two treatments

  @Test("a removed filler is struck through and counted as removed")
  func aRemovedWordIsRemoved() {
    let r = WordDiff.compare(
      original: "so um the numbers are up", cleaned: "So the numbers are up.")
    #expect(r.segments.map(\.kind) == [.same, .removed, .same, .same, .same, .same])
    #expect(r.segments[1].text == "um")
    #expect(r.removedWords == 1)
    #expect(r.changedWords == 0)
    // The ORIGINAL's spelling is what renders: "so", not the cleanup's "So".
    #expect(r.segments[0].text == "so")
  }

  @Test("a replaced word is struck, its new words are highlighted, and it counts as changed")
  func aReplacedWordIsChanged() {
    let r = WordDiff.compare(original: "we gonna ship it", cleaned: "We are going to ship it.")
    #expect(r.segments.first?.kind == .same)
    #expect(r.segments.filter { $0.kind == .removed }.map(\.text) == ["gonna"])
    #expect(r.segments.filter { $0.kind == .added }.map(\.text) == ["are", "going", "to"])
    #expect(r.removedWords == 0)
    #expect(r.changedWords >= 1)
    #expect(r.segments.filter { $0.kind == .same }.map(\.text) == ["we", "ship", "it"])
  }

  @Test("a word the cleanup added is shown highlighted in place and counted as changed")
  func anAddedWordIsShown() {
    let r = WordDiff.compare(
      original: "call the doctor tomorrow", cleaned: "Call the doctor tomorrow morning.")
    #expect(r.segments.map(\.kind) == [.same, .same, .same, .same, .added])
    #expect(r.segments.last?.text == "morning.")
    #expect(r.removedWords == 0)
    #expect(r.changedWords == 1)
  }

  // MARK: - A replaced word shows both sides (#5613)

  private static func strings(_ segment: WordDiff.Segment) -> String {
    switch segment.kind {
    case .same: segment.text
    case .added: "+\(segment.text)"
    case .removed: "-\(segment.text)"
    }
  }

  private static func written(_ r: WordDiff.Result) -> String {
    r.segments.map { $0.text + $0.trailing }.joined()
  }

  /// "EG1." alone, marked, told nobody what it became. Expected texts are written out by hand.
  @Test(
    "a replaced word is the old word, then the new one, with one space between them",
    arguments: [
      // At the start, in the middle and at the end.
      ("EG1 is ready", "EG-1 is ready", ["-EG1", "+EG-1", "is", "ready"], "EG1 EG-1 is ready"),
      (
        "how I trained EG1. Think of it", "how I trained EG-1. Think of it",
        ["how", "I", "trained", "-EG1.", "+EG-1.", "Think", "of", "it"],
        "how I trained EG1. EG-1. Think of it"
      ),
      ("we use ten", "we use 10", ["we", "use", "-ten", "+10"], "we use ten 10"),
      // Several words: every old one, then every new one.
      (
        "it has twenty five apps now", "it has 25 good new apps now",
        ["it", "has", "-twenty", "-five", "+25", "+good", "+new", "apps", "now"],
        "it has twenty five 25 good new apps now"
      ),
      ("we gonna ship", "we are going to ship", ["we", "-gonna", "+are", "+going", "+to", "ship"],
        "we gonna are going to ship"),
      // The original's line break comes after the pair, not between the two words.
      ("model is EG1.\n\nMany apps", "model is EG-1. Many apps",
        ["model", "is", "-EG1.", "+EG-1.", "Many", "apps"], "model is EG1. EG-1.\n\nMany apps"),
      ("  EG1\n", "EG-1", ["  ", "-EG1", "+EG-1"], "  EG1 EG-1\n"),
    ])
  func aReplacementShowsBothSides(
    original: String, cleaned: String, words: [String], text: String
  ) {
    let r = WordDiff.compare(original: original, cleaned: cleaned)
    #expect(r.segments.map(Self.strings) == words)
    #expect(Self.written(r) == text)
  }

  /// Showing the new words must not move the numbers above the text: a replacement counts its
  /// original words once, however many words took their place.
  @Test(
    "the counts do not count the new words of a replacement",
    arguments: [
      ("we gonna ship it", "We are going to ship it.", 0, 1),
      ("so um the numbers are up", "So the numbers are up.", 1, 0),
      ("it has twenty five apps now", "it has 25 good new apps now", 0, 2),
      ("um EG1 uses ten uh models", "EG-1 uses 10 models", 0, 4),
      ("um yes EG1 uh works", "yes EG-1 works today", 1, 3),
      ("one two three", "four", 0, 3),
      ("x", "a b c", 0, 1),
    ])
  func theCountsStay(original: String, cleaned: String, removed: Int, changed: Int) {
    let r = WordDiff.compare(original: original, cleaned: cleaned)
    #expect(r.removedWords == removed)
    #expect(r.changedWords == changed)
  }

  /// No word is lost on either side. The vocabulary has no two spellings that compare equal, so
  /// a kept word reads the same in both texts.
  @Test("without the added words it is the original, without the removed ones the cleaned text")
  func bothTextsCanBeReadBack() {
    var rng = SeededGenerator(seed: 5613)
    let vocabulary = ["the", "cat", "sat", "um", "on", "EG1", "EG-1", "ten", "10", "mat"]
    var replacements = 0
    for _ in 0..<300 {
      let a = (0..<Int.random(in: 0...12, using: &rng)).map { _ in
        vocabulary.randomElement(using: &rng)!
      }
      let b = (0..<Int.random(in: 0...12, using: &rng)).map { _ in
        vocabulary.randomElement(using: &rng)!
      }
      let r = WordDiff.compare(
        original: a.joined(separator: " "), cleaned: b.joined(separator: " "))
      #expect(r.segments.filter { $0.kind != .added }.map(\.text) == a, "a=\(a) b=\(b)")
      #expect(
        r.segments.filter { $0.kind == .same || $0.kind == .added }.map(\.text) == b,
        "a=\(a) b=\(b)")
      // Read as one text, no two words run together.
      #expect(
        Self.written(r).split(separator: " ").map(String.init) == r.segments.map(\.text),
        "a=\(a) b=\(b)")
      for (x, y) in zip(r.segments, r.segments.dropFirst())
      where x.kind == .removed && y.kind == .added { replacements += 1 }
    }
    #expect(replacements > 100, "the random cases must hold replacements: \(replacements)")
  }

  // MARK: - What is NOT a change

  @Test("capitalisation and punctuation are not changes; the count is about words")
  func punctuationIsNotAChange() {
    let r = WordDiff.compare(
      original: "hello there how are you", cleaned: "Hello there, how are you?")
    #expect(r.segments.allSatisfy { $0.kind == .same })
    #expect(r.removedWords == 0)
    #expect(r.changedWords == 0)
  }

  @Test("case folds the Unicode way, not the ASCII way")
  func caseFoldsUnicode() {
    // A Greek word in capitals against its lowercase form with the final sigma.
    let greek = WordDiff.compare(original: "ΟΣ", cleaned: "ος")
    #expect(greek.segments.map(\.kind) == [.same], "\(greek.segments)")
    // German sharp s against its capital spelling.
    let german = WordDiff.compare(original: "STRASSE", cleaned: "Straße")
    #expect(german.segments.map(\.kind) == [.same], "\(german.segments)")
    // Turkish capital dotted I, whose neutral case fold carries a combining dot no lowercase
    // has; collapsed even with no language.
    let turkish = WordDiff.compare(original: "İstanbul", cleaned: "istanbul")
    #expect(turkish.segments.map(\.kind) == [.same], "\(turkish.segments)")
    // Turkish capital dotless I needs the transcript's language, which the engine reports.
    let dotless = WordDiff.compare(original: "IŞIK", cleaned: "ışık", language: "tr")
    #expect(dotless.segments.map(\.kind) == [.same], "\(dotless.segments)")
    // And the stated limit: without the language it counts as a change.
    #expect(WordDiff.compare(original: "IŞIK", cleaned: "ışık").changedWords == 1)
    // A diacritic is a different word, and a cleanup that adds one changed the word.
    for (a, b) in [("si", "sí"), ("ou", "où"), ("cafe", "café")] {
      let r = WordDiff.compare(original: a, cleaned: b)
      #expect(r.segments.map(\.kind) == [.removed, .added], "\(a) → \(b): \(r.segments)")
      #expect(r.changedWords == 1)
    }
  }

  @Test("identical text is all the same, and an empty side is all one kind")
  func edges() {
    let same = WordDiff.compare(original: "one two three", cleaned: "one two three")
    #expect(same.segments.allSatisfy { $0.kind == .same })
    #expect(same.legend == "0 words removed · 0 changed")

    let gone = WordDiff.compare(original: "one two three", cleaned: "")
    #expect(gone.segments.map(\.kind) == [.removed, .removed, .removed])
    #expect(gone.removedWords == 3)

    let born = WordDiff.compare(original: "", cleaned: "one two")
    #expect(born.segments.map(\.kind) == [.added, .added])
    #expect(born.changedWords == 2)

    #expect(WordDiff.compare(original: "", cleaned: "").segments.isEmpty)
  }

  @Test("the original's layout survives: newlines ride on the word before them")
  func layoutSurvives() {
    let r = WordDiff.compare(
      original: "first line\nsecond line", cleaned: "First line.\nSecond line.")
    #expect(r.segments.map(\.text) == ["first", "line", "second", "line"])
    #expect(r.segments[1].trailing == "\n")
    #expect(r.segments.allSatisfy { $0.kind == .same })
    // Rebuilding the segments gives back the original byte for byte, leading run included.
    let spaced = "  two  spaces\tand a tab\n"
    let s = WordDiff.compare(original: spaced, cleaned: "Two spaces and a tab.")
    #expect(s.segments.map { $0.text + $0.trailing }.joined() == spaced)
    // An addition after the original's last word gets one separator; nothing else is added.
    let added = WordDiff.compare(original: "call the doctor", cleaned: "Call the doctor tomorrow")
    #expect(added.segments.map { $0.text + $0.trailing }.joined() == "call the doctor tomorrow")
  }

  /// The policy the doc comment states, pinned: internal punctuation counts, a lone
  /// punctuation token counts, and a mixed hunk counts its original tokens once.
  @Test("the count policy: internal punctuation and lone tokens count; a hunk counts once")
  func countPolicy() {
    #expect(WordDiff.compare(original: "dont go", cleaned: "don't go").changedWords == 1)
    #expect(WordDiff.compare(original: "wait ...", cleaned: "wait !").changedWords == 1)
    let hunk = WordDiff.compare(original: "x", cleaned: "a b c")
    #expect(hunk.changedWords == 1, "a replacement hunk counts its original tokens, not its inserts")
    #expect(hunk.segments.filter { $0.kind == .added }.map(\.text) == ["a", "b", "c"])
  }

  @Test("the legend reads like the founder's example, in the reader's number format")
  func legend() {
    let r = WordDiff.Result(segments: [], removedWords: 1204, changedWords: 318)
    #expect(r.legend(locale: Locale(identifier: "en_US")) == "1,204 words removed · 318 changed")
    #expect(r.legend(locale: Locale(identifier: "de_DE")) == "1.204 words removed · 318 changed")
    #expect(
      WordDiff.Result(segments: [], removedWords: 1, changedWords: 0)
        .legend(locale: Locale(identifier: "en_US")) == "1 word removed · 0 changed")
  }

  /// Passage by passage (#2773, second-pass review). A global alignment matched a finished
  /// part's few words against the START of the original and marked the untouched waiting
  /// passages as removed; and a passage the splitter cut inside a run with no spaces read as
  /// two words against one.
  @Test("passages are compared with their own originals; an unreached one is all the same")
  func passagesAreComparedSeparately() {
    let r = WordDiff.fold(WordDiff.comparePassages([
      .init(original: "alpha alpha alpha alpha\n\n", cleaned: "Alpha."),
      .init(original: "alpha alpha four five six", cleaned: nil),
    ]))
    #expect(r.removedWords == 3, "three of the first passage's four; none of the waiting one")
    #expect(r.changedWords == 0)
    let waiting = r.segments.suffix(5)
    #expect(waiting.allSatisfy { $0.kind == .same })
    #expect(waiting.map(\.text) == ["alpha", "alpha", "four", "five", "six"])
    // The original's whitespace between passages survives; nothing is inserted.
    #expect(r.segments.map { $0.text + $0.trailing }.joined().hasPrefix("alpha alpha alpha alpha\n\nalpha"))

    // A run with no spaces that the splitter cut in two, each half cleaned to itself.
    let noSpaces = WordDiff.fold(WordDiff.comparePassages([
      .init(original: String(repeating: "あ", count: 30), cleaned: String(repeating: "あ", count: 30)),
      .init(original: String(repeating: "あ", count: 30), cleaned: String(repeating: "あ", count: 30)),
    ]))
    #expect(noSpaces.removedWords == 0 && noSpaces.changedWords == 0)
  }

  /// #2817 item 5: the per-passage results ARE the aggregate, cut at the passage
  /// boundaries. The view draws one `Text` per passage from the array and the legend reads
  /// the fold; the two must never disagree.
  @Test("comparePassages returns one result per passage whose fold is the aggregate")
  func perPassageResultsFoldToTheAggregate() {
    let passages: [WordDiff.Passage] = [
      .init(original: "alpha beta gamma delta\n\n", cleaned: "Alpha, beta gamma."),
      .init(original: "one two three four five ", cleaned: "One two three four five."),
      .init(original: "six seven eight", cleaned: nil),
    ]
    let each = WordDiff.comparePassages(passages, language: "en")
    let whole = WordDiff.fold(each)
    #expect(each.count == 3)
    #expect(each.map(\.removedWords).reduce(0, +) == whole.removedWords)
    #expect(each.map(\.changedWords).reduce(0, +) == whole.changedWords)
    #expect(each.flatMap(\.segments) == whole.segments, "the segments concatenate in order")
    #expect(each[2].segments.allSatisfy { $0.kind == .same }, "an unreached passage is all the same")
    #expect(WordDiff.fold([]) == WordDiff.Result(segments: [], removedWords: 0, changedWords: 0))
    #expect(WordDiff.comparePassages([], language: nil).isEmpty)
  }

  // MARK: - The algorithm, against a reference

  /// Myers in linear space against a plain quadratic LCS, on random inputs: the edit
  /// script must rebuild both sides exactly and be as short as the reference says it can be.
  /// A wrong middle snake fails the length; a wrong split fails the rebuild.
  @Test("the edit script rebuilds both sides and is minimal, on 300 random cases")
  func agreesWithTheReference() {
    var rng = SeededGenerator(seed: 2773)
    let alphabet = ["a", "b", "c", "d", "e"]
    for _ in 0..<300 {
      let n = Int.random(in: 0...14, using: &rng)
      let m = Int.random(in: 0...14, using: &rng)
      let a = (0..<n).map { _ in alphabet.randomElement(using: &rng)! }
      let b = (0..<m).map { _ in alphabet.randomElement(using: &rng)! }
      let ops = WordDiff.edits(a, b)

      var rebuiltA: [String] = []
      var rebuiltB: [String] = []
      var nonEqual = 0
      for op in ops {
        switch op {
        case .equal(let i, let j):
          #expect(a[i] == b[j])
          rebuiltA.append(a[i])
          rebuiltB.append(b[j])
        case .delete(let i):
          rebuiltA.append(a[i])
          nonEqual += 1
        case .insert(let j):
          rebuiltB.append(b[j])
          nonEqual += 1
        }
      }
      #expect(rebuiltA == a, "a=\(a) b=\(b)")
      #expect(rebuiltB == b, "a=\(a) b=\(b)")
      #expect(nonEqual == n + m - 2 * Self.lcs(a, b), "not minimal for a=\(a) b=\(b)")
    }
  }

  /// A three-hour transcript's worth of words, with a fifth of them touched. What this binds
  /// is that the middle-snake recursion COMPLETES on a transcript this size and still reports
  /// the changes; the linear-space claim is about memory, and time is O(N·D) by construction,
  /// so a wall-clock bound is a measurement of the host, not of the code. The 5-second bound
  /// this test used to carry passed everywhere until the hosted Debug runner took 5.2 s on an
  /// unrelated PR (#2803, 2026-09-11). The measured figures live on #2773.
  @Test("27,000 words with a fifth touched completes and reports the changes")
  func scale() {
    var rng = SeededGenerator(seed: 27)
    let words = (0..<27_000).map { _ in "w\(Int.random(in: 0...3000, using: &rng))" }
    var cleaned: [String] = []
    for w in words {
      let roll = Int.random(in: 0..<10, using: &rng)
      if roll == 0 { continue }
      if roll == 1 {
        cleaned.append("x\(Int.random(in: 0...99, using: &rng))")
        continue
      }
      cleaned.append(w)
    }
    // The edit script must rebuild both sides exactly at this size, the same property the
    // 300 random cases check; minimality is not checked here because the quadratic reference
    // is what this size is too big for.
    let ops = WordDiff.edits(words, cleaned)
    var rebuiltA: [String] = []
    var rebuiltB: [String] = []
    rebuiltA.reserveCapacity(words.count)
    rebuiltB.reserveCapacity(cleaned.count)
    var mismatchedEquals = 0
    for op in ops {
      switch op {
      case .equal(let i, let j):
        // A pairing of two different words as equal would still rebuild both sides; the
        // random cases check this too, and at this size it is the check that matters.
        if words[i] != cleaned[j] { mismatchedEquals += 1 }
        rebuiltA.append(words[i])
        rebuiltB.append(cleaned[j])
      case .delete(let i): rebuiltA.append(words[i])
      case .insert(let j): rebuiltB.append(cleaned[j])
      }
    }
    #expect(mismatchedEquals == 0)
    #expect(rebuiltA == words)
    #expect(rebuiltB == cleaned)
    let r = WordDiff.compare(
      original: words.joined(separator: " "), cleaned: cleaned.joined(separator: " "))
    #expect(r.removedWords + r.changedWords > 0)
  }

  private static func lcs(_ a: [String], _ b: [String]) -> Int {
    var dp = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in 1...max(1, a.count) where i <= a.count {
      for j in 1...max(1, b.count) where j <= b.count {
        dp[i][j] = a[i - 1] == b[j - 1] ? dp[i - 1][j - 1] + 1 : max(dp[i - 1][j], dp[i][j - 1])
      }
    }
    return dp[a.count][b.count]
  }

  struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }
    mutating func next() -> UInt64 {
      state ^= state >> 12
      state ^= state << 25
      state ^= state >> 27
      return state &* 2_685_821_657_736_338_717
    }
  }
}

/// #3147: the History card's alignment. What fails when these fail is a time button that
/// seeks to the wrong words, or an edit drawn on a word the cleanup never touched.
@Suite("WordDiff alignment (#3147)", .tags(.productOutcome))
struct WordDiffAlignmentTests {

  private static func slice(_ s: String, _ r: Range<Int>) -> String {
    (s as NSString).substring(with: NSRange(location: r.lowerBound, length: r.count))
  }

  /// The promises every alignment keeps: an equal span reads identically on both sides,
  /// every word on each side sits in exactly one span or change, and both lists run in
  /// reading order without overlapping.
  private static func checkInvariants(
    _ al: WordDiff.Alignment, original: String, cleaned: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    for span in al.equalSpans {
      // UTF-16 units, not String ==, which calls canonically equivalent spellings equal.
      #expect(
        Array(slice(original, span.originalRange).utf16)
          == Array(slice(cleaned, span.cleanedRange).utf16),
        "span \(span) is not literal", sourceLocation: sourceLocation)
    }
    for (side, text) in [(0, original), (1, cleaned)] {
      let words = WordDiff.tokenize(text).map(\.range)
      let ranges =
        (al.equalSpans.map { side == 0 ? $0.originalRange : $0.cleanedRange }
        + al.changes.map { side == 0 ? $0.originalRange : $0.cleanedRange })
        .filter { !$0.isEmpty }
        .sorted { $0.lowerBound < $1.lowerBound }
      for (x, y) in zip(ranges, ranges.dropFirst()) {
        #expect(x.upperBound <= y.lowerBound, "overlap \(x) \(y)", sourceLocation: sourceLocation)
      }
      for word in words {
        let holders = ranges.filter { $0.contains(word.lowerBound) }
        #expect(holders.count == 1, "word \(word) held by \(holders)", sourceLocation: sourceLocation)
        if let holder = holders.first {
          #expect(holder.upperBound >= word.upperBound, sourceLocation: sourceLocation)
        }
      }
      let total = text.utf16.count
      for r in ranges { #expect(r.lowerBound >= 0 && r.upperBound <= total) }
    }
    let spanOrder = al.equalSpans.map(\.originalRange.lowerBound)
    #expect(spanOrder == spanOrder.sorted(), sourceLocation: sourceLocation)
    let changeOrder = al.changes.map(\.cleanedRange.lowerBound)
    #expect(changeOrder == changeOrder.sorted(), sourceLocation: sourceLocation)
  }

  @Test("text the cleanup never touched is one equal span and no change")
  func noPolishIsOneSpan() {
    let text = "  call the doctor\ntomorrow morning  "
    let al = WordDiff.alignment(original: text, cleaned: text)
    #expect(al.changes.isEmpty)
    #expect(al.equalSpans.count == 1)
    // Leading and trailing whitespace is layout, outside the span.
    #expect(Self.slice(text, al.equalSpans[0].originalRange) == "call the doctor\ntomorrow morning")
    #expect(al.equalSpans[0].originalRange == al.equalSpans[0].cleanedRange)
    Self.checkInvariants(al, original: text, cleaned: text)
  }

  @Test("empty text aligns to nothing; an empty side is one insertion or one removal")
  func emptySides() {
    #expect(WordDiff.alignment(original: "", cleaned: "") == .init(equalSpans: [], changes: []))
    let added = WordDiff.alignment(original: "", cleaned: "Hi there")
    #expect(added == .init(equalSpans: [], changes: [.init(originalRange: 0..<0, cleanedRange: 0..<8)]))
    let removed = WordDiff.alignment(original: "um uh", cleaned: "   ")
    #expect(
      removed == .init(equalSpans: [], changes: [.init(originalRange: 0..<5, cleanedRange: 0..<0)]))
  }

  @Test("a case or punctuation edit is a change here, though compare calls it the same word")
  func caseAndPunctuationAreChanges() {
    let original = "hello there how are you"
    let cleaned = "Hello there, how are you?"
    // compare's word count ignores them; the alignment must not.
    #expect(WordDiff.compare(original: original, cleaned: cleaned).segments.allSatisfy { $0.kind == .same })
    let al = WordDiff.alignment(original: original, cleaned: cleaned)
    #expect(
      al.equalSpans == [.init(originalRange: 12..<19, cleanedRange: 13..<20)],
      "\(al.equalSpans)")
    #expect(
      al.changes == [
        .init(originalRange: 0..<11, cleanedRange: 0..<12),
        .init(originalRange: 20..<23, cleanedRange: 21..<25),
      ], "\(al.changes)")
    #expect(Self.slice(original, al.changes[0].originalRange) == "hello there")
    #expect(Self.slice(cleaned, al.changes[0].cleanedRange) == "Hello there,")
    Self.checkInvariants(al, original: original, cleaned: cleaned)
  }

  @Test("a repeated word removed once leaves the other copies equal")
  func repeatedWords() {
    let original = "I I I want want it"
    let cleaned = "I want it."
    let al = WordDiff.alignment(original: original, cleaned: cleaned)
    Self.checkInvariants(al, original: original, cleaned: cleaned)
    let removedText = al.changes.filter { $0.cleanedRange.isEmpty }
      .map { Self.slice(original, $0.originalRange) }
    // Two extra "I" and one extra "want" are removed; exactly one of each survives.
    #expect(removedText.joined(separator: " ").split(separator: " ").sorted() == ["I", "I", "want"])
    let kept = al.equalSpans.map { Self.slice(cleaned, $0.cleanedRange) }
    #expect(kept.joined(separator: " ").split(separator: " ") == ["I", "want"])
    // "it" against "it." is a punctuation change.
    #expect(al.changes.last.map { Self.slice(cleaned, $0.cleanedRange) } == "it.")

    let stutter = WordDiff.alignment(original: "the the cat sat", cleaned: "the cat sat")
    #expect(stutter.changes.count == 1)
    #expect(stutter.changes[0].originalRange.count == 3)
    #expect(stutter.changes[0].cleanedRange.isEmpty)
    Self.checkInvariants(stutter, original: "the the cat sat", cleaned: "the cat sat")
  }

  @Test("ranges count UTF-16 units, so emoji and accents land on the right characters")
  func unicodeRanges() {
    let original = "café 👋🏽 naïve résumé"
    let cleaned = "Café 👋🏽 naïve résumé."
    let al = WordDiff.alignment(original: original, cleaned: cleaned)
    Self.checkInvariants(al, original: original, cleaned: cleaned)
    // The waving hand with a skin tone is four UTF-16 units; "naïve" ends at 15.
    #expect(al.equalSpans == [.init(originalRange: 5..<15, cleanedRange: 5..<15)])
    #expect(Self.slice(original, al.equalSpans[0].originalRange) == "👋🏽 naïve")
    #expect(al.changes.map { Self.slice(cleaned, $0.cleanedRange) } == ["Café", "résumé."])
    // A diacritic is a different word in compare too, so an accent edit is a change.
    let accent = WordDiff.alignment(original: "si claro", cleaned: "sí claro")
    #expect(accent.changes == [.init(originalRange: 0..<2, cleanedRange: 0..<2)])
    // The same accented word in two Unicode spellings has different UTF-16 lengths, so it can
    // never be an equal span, even though Swift's == calls the two strings equal.
    let composed = "caf\u{00E9} ok"
    let decomposed = "cafe\u{0301} ok"
    let spelled = WordDiff.alignment(original: composed, cleaned: decomposed)
    Self.checkInvariants(spelled, original: composed, cleaned: decomposed)
    #expect(spelled.equalSpans == [.init(originalRange: 5..<7, cleanedRange: 6..<8)])
    #expect(spelled.changes == [.init(originalRange: 0..<4, cleanedRange: 0..<5)])
  }

  @Test("an insertion sits after the word before it; a replacement covers both sides")
  func insertionAndReplacement() {
    let added = WordDiff.alignment(
      original: "call the doctor tomorrow", cleaned: "call the doctor tomorrow morning")
    #expect(added.equalSpans == [.init(originalRange: 0..<24, cleanedRange: 0..<24)])
    #expect(added.changes == [.init(originalRange: 24..<24, cleanedRange: 25..<32)])

    let original = "we gonna ship it"
    let cleaned = "we are going to ship it"
    let replaced = WordDiff.alignment(original: original, cleaned: cleaned)
    Self.checkInvariants(replaced, original: original, cleaned: cleaned)
    #expect(replaced.changes.count == 1)
    #expect(Self.slice(original, replaced.changes[0].originalRange) == "gonna")
    #expect(Self.slice(cleaned, replaced.changes[0].cleanedRange) == "are going to")
  }

  @Test("different whitespace between kept words breaks the span without inventing a change")
  func whitespaceBreaksSpan() {
    let al = WordDiff.alignment(original: "alpha  beta\ngamma", cleaned: "alpha beta gamma")
    #expect(al.changes.isEmpty)
    #expect(al.equalSpans.count == 3)
    Self.checkInvariants(al, original: "alpha  beta\ngamma", cleaned: "alpha beta gamma")
  }

  @Test("the invariants hold and agree with compare on 300 random cases")
  func randomCases() {
    var rng = WordDiffTests.SeededGenerator(seed: 3147)
    let vocabulary = ["the", "The", "cat", "cat,", "sat", "um", "é", "👋🏽", "on", "mat."]
    for _ in 0..<300 {
      let original = (0..<Int.random(in: 0...12, using: &rng)).map { _ in
        vocabulary.randomElement(using: &rng)!
      }.joined(separator: " ")
      let cleaned = (0..<Int.random(in: 0...12, using: &rng)).map { _ in
        vocabulary.randomElement(using: &rng)!
      }.joined(separator: Bool.random(using: &rng) ? " " : "  ")
      let al = WordDiff.alignment(original: original, cleaned: cleaned)
      Self.checkInvariants(al, original: original, cleaned: cleaned)
      // Every word inside an equal span is a word compare also calls the same.
      let spanWords = al.equalSpans.reduce(0) {
        $0 + WordDiff.tokenize(Self.slice(original, $1.originalRange)).count
      }
      let sameWords = WordDiff.compare(original: original, cleaned: cleaned).segments
        .filter { $0.kind == .same && !$0.text.allSatisfy(\.isWhitespace) }.count
      #expect(spanWords <= sameWords, "\(original) | \(cleaned)")
    }
  }
}
