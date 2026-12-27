import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #996 chunk 5b: alignment decides WHICH edited runs the user can be asked
/// about. If it is wrong the user is asked about a rewording, a whole
/// sentence, or a casing fix, or never asked about a real name fix.
/// Class: `.productOutcome`.
@Suite(.tags(.productOutcome)) struct EditAlignmentTests {

  /// "original→replacement" per run, so lists compare as plain strings.
  private func runs(_ pasted: String, _ edited: String) -> [String] {
    EditAlignment.align(pasted: pasted, edited: edited).runs.map {
      "\($0.original)→\($0.replacement)"
    }
  }

  @Test("a single substituted word is one run with its surface text and positions")
  func substitution() throws {
    let result = EditAlignment.align(
      pasted: "Ask Sarah to review the draft.", edited: "Ask Saira to review the draft.")
    #expect(result.runs.count == 1 && result.dropped.isEmpty)
    let run = try #require(result.runs.first)
    #expect(run.original == "Sarah" && run.replacement == "Saira")
    #expect(run.originalRange == 1..<2 && run.editedRange == 1..<2)
    #expect(run.labels == [.substitute])
  }

  @Test("pure insertion and pure deletion produce no run; they are counted drops")
  func insertionAndDeletion() {
    let inserted = EditAlignment.align(pasted: "send the report", edited: "send the full report")
    #expect(inserted.runs.isEmpty)
    #expect(inserted.dropped.map(\.reason) == [.insertionOrDeletionOnly])
    #expect(inserted.dropped[0].run.replacement == "full" && inserted.dropped[0].run.original == "")
    let deleted = EditAlignment.align(pasted: "send the full report", edited: "send the report")
    #expect(deleted.runs.isEmpty)
    #expect(deleted.dropped.map(\.reason) == [.insertionOrDeletionOnly])
    #expect(deleted.dropped[0].run.original == "full")
  }

  @Test("casing-only and punctuation-only runs are dropped by the shared shape rule")
  func casingAndPunctuationOnly() {
    let casing = EditAlignment.align(pasted: "see you monday", edited: "see you Monday")
    #expect(casing.runs.isEmpty && casing.dropped.map(\.reason) == [.casingOrPunctuationOnly])
    #expect(casing.steps.map(\.label) == [.match, .match, .casing])
    let punct = EditAlignment.align(pasted: "thanks its done", edited: "thanks it's done")
    #expect(punct.runs.isEmpty && punct.dropped.map(\.reason) == [.casingOrPunctuationOnly])
    // A join made only with spaces is NOT shape-dropped (the judge decides);
    // one made with punctuation is (#3258, EditRunShapeTests).
    #expect(runs("we use post hog daily", "we use PostHog daily") == ["post hog→PostHog"])
  }

  @Test("a run longer than four words on either side is dropped as too long")
  func tooLong() {
    let long = EditAlignment.align(
      pasted: "please send the quarterly numbers to the board",
      edited: "kindly forward all of our final figures to them")
    #expect(long.runs.isEmpty)
    #expect(long.dropped.map(\.reason) == [.tooLong])
    // Exactly four on each side is still a run.
    let four = runs("a b c d e", "a w x y z")
    #expect(four == ["b c d e→w x y z"])
    // Five on each side is over the limit.
    #expect(runs("a b c d e f", "a v w x y z").isEmpty)
  }

  @Test("two separate edits are two runs in source order")
  func twoRuns() {
    #expect(
      runs("Ask Sarah to ping Preeanka today", "Ask Saira to ping Priyanka today")
        == ["Sarah→Saira", "Preeanka→Priyanka"])
  }

  @Test("a single CJK token on both sides is dropped; CJK inside a spaced sentence is not")
  func cjkSingleToken() {
    let single = EditAlignment.align(pasted: "東京に行きます", edited: "東亰に行きます")
    #expect(single.runs.isEmpty && single.dropped.map(\.reason) == [.cjkSingleToken])
    // A spaced CJK particle swap is still one CJK token each side: dropped too.
    #expect(runs("メール を 送る", "メール で 送る").isEmpty)
    #expect(runs("ping 田中 tomorrow", "ping 田中さん tomorrow").count == 0)  // one CJK token each side
    #expect(runs("ping 田中 tomorrow", "ping Tanaka tomorrow") == ["田中→Tanaka"])
  }

  @Test("NFD and NFC spellings of the same word align as a match, not an edit")
  func nfdInput() {
    let nfd = "Jose\u{0301}"
    let nfc = "Jos\u{00E9}"
    let result = EditAlignment.align(pasted: "ask \(nfd) tomorrow", edited: "ask \(nfc) tomorrow")
    #expect(result.runs.isEmpty && result.dropped.isEmpty)
    // A real change next to an NFD token is still found with its surface text intact.
    let changed = EditAlignment.align(pasted: "ask \(nfd) tomorow", edited: "ask \(nfc) tomorrow")
    #expect(changed.runs.map { "\($0.original)→\($0.replacement)" } == ["tomorow→tomorrow"])
  }

  @Test("a quote that the app curled is no edit and never joins the fix beside it (#5556)")
  func curledQuotes() {
    let curled = "I\u{2019}ll ask \u{201C}Kerov\u{201D} today"
    #expect(
      EditAlignment.align(pasted: "I'll ask \"Kerov\" today", edited: curled).steps.allSatisfy {
        $0.label == .match
      })
    #expect(runs("I'll Kerov today", "I\u{2019}ll Kairav today") == ["Kerov→Kairav"])
  }

  @Test("unchanged text, repeated tokens and Unicode whitespace behave deterministically")
  func unchangedRepeatedAndWhitespace() {
    #expect(EditAlignment.align(pasted: "same same same", edited: "same same same").runs.isEmpty)
    #expect(EditAlignment.align(pasted: "", edited: "").steps.isEmpty)
    // Repeated tokens: the changed one is found, not its twin.
    let rep = EditAlignment.align(pasted: "the the cat", edited: "the a cat")
    #expect(
      rep.runs.map { ($0.original, $0.replacement, $0.originalRange) }.map {
        "\($0.0)|\($0.1)|\($0.2)"
      } == ["the|a|1..<2"])
    // Unicode whitespace (no-break space, ideographic space) splits tokens too.
    #expect(runs("ask\u{00A0}Sarah\u{3000}now", "ask Saira now") == ["Sarah→Saira"])
    // Determinism: the same input gives the same steps every time.
    let a = EditAlignment.align(pasted: "one two three four", edited: "one 2 three 4")
    let b = EditAlignment.align(pasted: "one two three four", edited: "one 2 three 4")
    #expect(a == b && a.runs.count == 2)
  }

  @Test("equal-cost alignments break ties the documented way: diagonal, then delete, then insert")
  func tieBreaking() {
    // "a b" -> "b a": cost 2 either as two substitutions (diagonal twice) or
    // delete+match+insert. The diagonal wins, giving ONE two-word run.
    let result = EditAlignment.align(pasted: "a b", edited: "b a")
    #expect(result.steps.map(\.label) == [.substitute, .substitute])
    #expect(result.runs.map { "\($0.original)→\($0.replacement)" } == ["a b→b a"])
    // Mixed casing and lexical change in one run keeps both labels.
    let mixed = EditAlignment.align(pasted: "ping sarah smith", edited: "ping Sarah Smyth")
    #expect(mixed.runs.count == 1 && mixed.runs[0].labels == [.casing, .substitute])
    #expect(mixed.runs[0].original == "sarah smith" && mixed.runs[0].replacement == "Sarah Smyth")
  }

  @Test("sentence decoration stays on the surface run and off its lexical core")
  func decorationAndCore() throws {
    let r = try #require(EditAlignment.align(pasted: "Ask Sarah.", edited: "Ask Saira.").runs.first)
    #expect(r.original == "Sarah." && r.replacement == "Saira.")
    #expect(r.coreOriginal == "Sarah" && r.coreReplacement == "Saira")
    let q = try #require(
      EditAlignment.align(
        pasted: "she said \"pree anka\" today", edited: "she said \"Priyanka\" today"
      ).runs.first)
    #expect(
      q.original == "\"pree anka\"" && q.coreOriginal == "pree anka"
        && q.coreReplacement == "Priyanka")
    // Internal apostrophes, hyphens and identifier punctuation survive. (A
    // hyphen join with unchanged letters is shape-dropped, #3258; this one
    // also fixes a letter.)
    let h = try #require(
      EditAlignment.align(pasted: "use co operaton now", edited: "use co-operation now").runs.first
    )
    #expect(h.coreReplacement == "co-operation" && h.coreOriginal == "co operaton")
    // Adding only an apostrophe is punctuation-only under the shared shape rule
    // (its → it's is dropped); a lexical fix keeps its internal apostrophe.
    #expect(
      EditAlignment.align(pasted: "call oreilly, please", edited: "call O'Reilly, please").dropped
        .map(\.reason) == [.casingOrPunctuationOnly])
    let o = try #require(
      EditAlignment.align(pasted: "call oreily, please", edited: "call O'Reilly, please").runs.first
    )
    #expect(o.coreReplacement == "O'Reilly" && o.original == "oreily,")
    // Decoration-only edits are dropped with their own reason.
    let deco = EditAlignment.align(pasted: "see ( it", edited: "see ) it")
    #expect(deco.runs.isEmpty && deco.dropped.map(\.reason) == [.decorationOnly])
  }

  /// What `ObservedCorrectionWatcher.judgeBurst` hands the judge for these surviving runs: the
  /// cores and their places in `pasted`, numbered from 1. Building the request is the real
  /// consumer check.
  private func request(for runs: [EditAlignment.Run], in pasted: String) throws
    -> CorrectionJudgeRequest
  {
    let candidates = runs.enumerated().map { index, run in
      CorrectionCandidate(
        id: index + 1, original: run.coreOriginal, replacement: run.coreReplacement)
    }
    let questions = try runs.enumerated().map { index, run in
      LearnedWordCheckQuestion(
        id: index + 1, sentence: pasted,
        range: try #require(EditAlignment.coreSpan(of: run, in: pasted)),
        contextRange: pasted.startIndex..<pasted.endIndex, word: run.coreReplacement)
    }
    return try CorrectionJudgeRequest(candidates: candidates, questions: questions)
  }

  @Test(
    "the place of a run's core in the pasted text: the same words as the core, the edges cut the same way (#5673)",
    arguments: [
      // Edge punctuation stays outside; punctuation inside the run stays inside.
      ("Hi (sarah), are you in?", "Hi (Saira), are you in?", ["Hi (", "sarah", "), are you in?"]),
      ("use co-operaton, now", "use co-operation, now", ["use ", "co-operaton", ", now"]),
      ("ask mary, ann. now", "ask Marianne now", ["ask ", "mary, ann", ". now"]),
      // A possessive ending that both sides share is not part of the word (#3953).
      ("this is Quentin's.", "this is Qwen's.", ["this is ", "Quentin", "'s."]),
      ("we met James there", "we met James's there", ["we met ", "James", " there"]),
      // Two words, with the spaces that the user pasted.
      ("run cuber  netties today", "run Kubernetes today", ["run ", "cuber  netties", " today"]),
      // The second of two equal words gives the second place.
      ("sarah met sarah.", "sarah met Saira.", ["sarah met ", "sarah", "."]),
      // Emoji, and accents that are two scalars each.
      ("\u{1F469}\u{200D}\u{1F680} jose\u{301} rang \u{1F600}", "\u{1F469}\u{200D}\u{1F680} Yossi rang \u{1F600}",
        ["\u{1F469}\u{200D}\u{1F680} ", "jose\u{301}", " rang \u{1F600}"]),
    ])
  func coreSpan(pasted: String, edited: String, parts: [String]) throws {
    let runs = EditAlignment.align(pasted: pasted, edited: edited).runs
    let run = try #require(runs.count == 1 ? runs.first : nil)
    let span = try #require(EditAlignment.coreSpan(of: run, in: pasted))
    #expect([pasted[..<span.lowerBound], pasted[span], pasted[span.upperBound...]] == parts.map { $0[...] })
  }

  @Test("a text that does not hold the run's words at their place gives no place (#5673)")
  func coreSpanOfAnotherText() throws {
    let run = try #require(EditAlignment.align(pasted: "ask sarah", edited: "ask Saira").runs.first)
    #expect(EditAlignment.coreSpan(of: run, in: "sarah asks") == nil)
    #expect(EditAlignment.coreSpan(of: run, in: "ask") == nil)
  }

  @Test(
    "a replacement that is only a zero-width space is dropped before the judge, which would refuse it (#3470)"
  )
  func blankRunIsDroppedNotRefusedLater() throws {
    // The premise: the judge request trims with CharacterSet, and Character.isWhitespace disagrees.
    let zeroWidth = "\u{200B}"
    #expect(CharacterSet.whitespacesAndNewlines.contains("\u{200B}".unicodeScalars.first!))
    #expect(Character(zeroWidth).isWhitespace == false)
    let result = EditAlignment.align(pasted: "a b c", edited: "a \(zeroWidth) c")
    #expect(result.runs.isEmpty)
    #expect(result.dropped.map(\.reason) == [.decorationOnly])
    // Whatever survives must build a request. On the parent this run survived and the request
    // threw emptyRun(id: 1).
    if !result.runs.isEmpty { _ = try request(for: result.runs, in: "a b c") }
  }

  @Test("a blank edit beside a real fix keeps the real fix for the judge (#3470)")
  func blankRunDoesNotCostItsSibling() throws {
    let pasted = "meet Sarah and Tom now"
    let result = EditAlignment.align(pasted: pasted, edited: "meet Saira and \u{200B} now")
    #expect(result.runs.map { "\($0.original)→\($0.replacement)" } == ["Sarah→Saira"])
    #expect(result.dropped.map(\.reason) == [.decorationOnly])
    // On the parent both runs survived, the request threw emptyRun(id: 2), and Sarah→Saira was lost.
    let built = try request(for: result.runs, in: pasted)
    #expect(built.candidates.map(\.replacement) == ["Saira"])
  }

  @Test("a visible fix and an invisible scalar the judge does not trim are unaffected (#3470)")
  func visibleAndUntrimmedScalarsKeepTheirBehaviour() throws {
    #expect(runs("meet Sarah now", "meet Saira now") == ["Sarah→Saira"])
    // U+FEFF is trimmed by neither predicate: producer and judge request still agree it is a run.
    let bom = EditAlignment.align(pasted: "a b c", edited: "a \u{FEFF} c")
    #expect(bom.dropped.isEmpty)
    _ = try request(for: bom.runs, in: "a b c")
  }

  @Test(
    "token counts beyond the cell budget are refused as an explicit limit, never as \"no changes\"")
  func cellBudget() {
    let many = (0..<600).map { "w\($0)" }.joined(separator: " ")  // 601 × 601 cells > budget
    let result = EditAlignment.align(pasted: many, edited: many + " extra")
    #expect(
      result.limitExceeded && result.runs.isEmpty && result.dropped.isEmpty && result.steps.isEmpty)
    // Just inside the budget still aligns.
    let some = (0..<400).map { "w\($0)" }.joined(separator: " ")
    let ok = EditAlignment.align(pasted: some + " tail", edited: some + " tale")
    #expect(
      ok.limitExceeded == false
        && ok.runs.map { "\($0.original)→\($0.replacement)" } == ["tail→tale"])
    // One extremely long token is a single cell, not a budget problem.
    let long = String(repeating: "x", count: 50_000)
    let single = EditAlignment.align(pasted: "a \(long) b", edited: "a \(long)y b")
    #expect(single.limitExceeded == false && single.runs.count == 1)
  }
}
