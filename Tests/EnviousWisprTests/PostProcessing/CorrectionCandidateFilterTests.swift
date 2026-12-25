import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprPostProcessing

/// #996 chunk 5b: the filter decides which runs reach the judge and which
/// Accept outcome a card would offer. Wrong here means a pair the user
/// blocked asked again, a stopword phrase judged, a sound-alike added to the wrong word, or
/// an existing word offered as new.
/// Class: `.productOutcome`.
@Suite(.tags(.productOutcome)) struct CorrectionCandidateFilterTests {

  private typealias F = CorrectionCandidateFilter

  private func run(_ original: String, _ replacement: String) -> EditAlignment.Run {
    EditAlignment.Run(
      original: original, replacement: replacement, originalRange: 0..<1, editedRange: 0..<1,
      labels: [.substitute])
  }

  private func inputs(
    userWords: [CustomWord] = [], packTerms: [CustomWord] = [], blocked: Set<String> = []
  ) -> F.Inputs {
    F.Inputs(userWords: userWords, packTerms: packTerms, blockedPairKeys: blocked)
  }

  private func disposition(_ r: EditAlignment.Run, _ inputs: F.Inputs) -> F.Disposition {
    F.filter(runs: [r], inputs: inputs)[0].disposition
  }

  // MARK: - Ineligible reasons

  @Test("a phrase made only of stopwords is ineligible; one real word makes it eligible")
  func stopwordPhrase() {
    #expect(disposition(run("and we said", "and we"), inputs()) == .ineligible(.stopwordPhrase))
    #expect(disposition(run("At the", "at it"), inputs()) == .ineligible(.stopwordPhrase))
    #expect(disposition(run("and we said", "and Wade"), inputs()) == .candidate(.newWord))
  }

  @Test("a corrected run ending in a contraction is ineligible")
  func contractionEnding() {
    for corrected in [
      "it's", "don't", "we're", "they'll", "I've", "she'd", "I'm", "Sarah\u{2019}s",
    ] {
      #expect(
        disposition(run("its", corrected), inputs()) == .ineligible(.contractionEnding), "\(corrected)")
    }
    #expect(disposition(run("sarah", "Saira"), inputs()) == .candidate(.newWord))
    #expect(disposition(run("os", "O's"), inputs()) == .ineligible(.contractionEnding))
    // A bare apostrophe word ("'s") is too short to be a contraction ending of anything.
    #expect(disposition(run("x", "'s"), inputs()) == .candidate(.newWord))
  }

  /// #3953: a fix of a name whose possessive ending both sides share teaches the bare name;
  /// a contraction, a lowercase word or a fix that ADDS the 's is still refused.
  @Test("a name fix with the same 's on both sides teaches the bare name; contractions stay out")
  func possessiveOnBothSides() {
    for (original, corrected) in [
      ("Quentin's", "Qwen's"), ("Quentin\u{2019}s", "Qwen\u{2019}s"), ("Quentin's", "Qwen\u{2019}s"),
      ("QUENTIN'S", "Qwen's"), ("Quentin's,", "Qwen's."),
    ] {
      let r = run(original, corrected)
      #expect(r.coreOriginal == "Quentin" || r.coreOriginal == "QUENTIN", "\(original)")
      #expect(r.coreReplacement == "Qwen", "\(corrected)")
      #expect(disposition(r, inputs()) == .candidate(.newWord), "\(original) -> \(corrected)")
    }
    let multi = run("Open AI's", "OpenAI's")
    #expect(multi.coreOriginal == "Open AI" && multi.coreReplacement == "OpenAI")
    for (original, corrected) in [
      ("its", "it's"), ("James", "James's"), ("os", "O's"), ("he's", "she's"), ("He's", "She's"),
      ("That's", "What's"), ("quentin's", "qwen's"), ("can't", "won't"), ("Quentin's", "Qwen'll"),
    ] {
      #expect(
        disposition(run(original, corrected), inputs()) == .ineligible(.contractionEnding),
        "\(original) -> \(corrected)")
    }
  }

  /// #3969: one number word written as the same number in digits is the
  /// user's formatting choice, never a misheard word, so it never reaches the
  /// judge. English, German and Dutch number words are read by the app's own
  /// readers; "One" -> "1" is the accepted trade-off.
  @Test(
    "one number word written as the same number in digits is ineligible",
    arguments: [
      ("two", "2"), ("Two", "2"), ("two.", "2."), ("\"two\"", "\"2\""), ("twenty", "20"),
      ("twenty-one", "21"), ("zero", "0"), ("fourth", "4th"), ("first", "1st"), ("fortieth", "40th"),
      ("twenty-first", "21st"), ("zwei", "2"), ("vierte", "4."), ("einundzwanzig", "21"), ("twee", "2"),
      ("One", "1"),
    ])
  func numberFormatting(original: String, corrected: String) {
    #expect(disposition(run(original, corrected), inputs()) == .ineligible(.numberFormatting))
  }

  @Test(
    "a different number, a kind change, a mark, a unit, a name with letters, a phrase or two numbers still reaches the judge",
    arguments: [
      ("two", "3"), ("two", "too"), ("two", "2nd"), ("fourth", "4"), ("first", "1th"), ("fortieth", "4th"),
      ("twenty-one", "20"), ("twenty-and", "20"), ("twenty one", "21"), ("one hundred", "100"),
      ("twenty first", "21st"), ("ten second", "12th"), ("twenty and first", "21st"),
      ("HTTP two", "HTTP2"), ("five G", "5G"), ("M one", "M1"), ("seven B", "7B"), ("four K", "4K"),
      ("seven eleven", "7-Eleven"), ("one", "Dune 1"), ("vierde", "4"), ("one", "-1"), ("ten", "10%"),
      ("ten", "$10"), ("one", "(1)"), ("(one)", "1"), ("-one", "1"), ("$ten", "10"), ("ten%", "10"),
      ("one thousand", "1,000"), ("two point five", "2.5"), ("four five", "4 5"), ("three, five", "3, 5"),
    ])
  func numberEditStillJudged(original: String, corrected: String) {
    #expect(disposition(run(original, corrected), inputs()) != .ineligible(.numberFormatting))
  }

  @Test("the surface check is what stops a lost sign: the cores alone look like formatting")
  func numberFormattingReadsTheSurface() {
    let signed = run("one", "-1")
    #expect(signed.coreOriginal == "one" && signed.coreReplacement == "1")
    #expect(disposition(signed, inputs()) != .ineligible(.numberFormatting))
    let ordinal = run("vierte", "4.")
    #expect(ordinal.coreReplacement == "4")
    #expect(disposition(ordinal, inputs()) == .ineligible(.numberFormatting))
  }

  @Test("no language gate: the ineligibility vocabulary has no language member (founder 2026-09-21)")
  func noLanguageGate() {
    #expect(
      F.IneligibleReason.allCases.map(\.rawValue) == [
        "stopwordPhrase", "contractionEnding", "unfinishedEdit", "numberFormatting",
        "aliasOwnedElsewhere", "blockedByUser",
      ])
    // A run in any script is judged on its own merits.
    #expect(disposition(run("さら", "サラ"), inputs()) == .candidate(.newWord))
    #expect(disposition(run("Sarah", "Saira"), inputs()) == .candidate(.newWord))
  }

  // MARK: - Target resolution and ownership

  @Test(
    "an existing user canonical resolves to .existingWord with its id; a pack term likewise, and user beats pack"
  )
  func existingWordAndPack() {
    let saira = CustomWord(canonical: "Saira", aliases: ["sara"])
    let packSaira = CustomWord(canonical: "saira", source: .pack)
    #expect(
      disposition(run("Sarah", "Saira"), inputs(userWords: [saira]))
        == .candidate(.existingWord(saira.id)))
    #expect(
      disposition(run("Sarah", "saira"), inputs(userWords: [saira]))
        == .candidate(.existingWord(saira.id)))
    #expect(
      disposition(run("Sarah", "Saira"), inputs(packTerms: [packSaira]))
        == .candidate(.existingWord(packSaira.id)))
    #expect(
      disposition(run("Sarah", "Saira"), inputs(userWords: [saira], packTerms: [packSaira]))
        == .candidate(.existingWord(saira.id)),
      "user word beats the pack term for the same canonical")
    #expect(disposition(run("Sarah", "Saira"), inputs()) == .candidate(.newWord))
  }

  @Test(
    "the target already carrying the original as its canonical or alias is alreadyCovered, not a conflict"
  )
  func alreadyCovered() {
    let saira = CustomWord(canonical: "Saira", aliases: ["Sarah"])
    #expect(disposition(run("sarah", "Saira"), inputs(userWords: [saira])) == .alreadyCovered)
    #expect(disposition(run("Saira", "saira"), inputs(userWords: [saira])) == .alreadyCovered)
    // The same alias on ANOTHER word is a conflict, not coverage.
    let other = CustomWord(canonical: "Sara", aliases: ["sarah"])
    #expect(
      disposition(
        run("sarah", "Saira"), inputs(userWords: [CustomWord(canonical: "Saira"), other]))
        == .ineligible(.aliasOwnedElsewhere))
  }

  @Test(
    "an original that is another word's trigger, or a corrected phrase that is another word's alias, is dropped as owned elsewhere"
  )
  func ownedElsewhere() {
    let anika = CustomWord(canonical: "Anika", aliases: ["annie"])
    // The original "annie" belongs to Anika; the user is fixing it to a new word Annie-Lou.
    #expect(
      disposition(run("annie", "Annalou"), inputs(userWords: [anika]))
        == .ineligible(.aliasOwnedElsewhere))
    // The corrected phrase is another word's alias.
    let kube = CustomWord(canonical: "Kubernetes", aliases: ["k8s"])
    #expect(
      disposition(run("kates", "k8s"), inputs(userWords: [kube]))
        == .ineligible(.aliasOwnedElsewhere))
    // Cross-namespace: a pack term owning the original blocks a new-word candidate too.
    let packWord = CustomWord(canonical: "Adyen", aliases: ["adiane"], source: .pack)
    #expect(
      disposition(run("adiane", "Adian"), inputs(packTerms: [packWord]))
        == .ineligible(.aliasOwnedElsewhere))
    // Same-target coverage is NOT a conflict: the resolved target holds the claim itself.
    #expect(disposition(run("annie", "Anika"), inputs(userWords: [anika])) == .alreadyCovered)
    // Unrelated words never block.
    #expect(disposition(run("annie", "Annalou"), inputs(userWords: [kube])) == .candidate(.newWord))
  }

  // MARK: - Blocked pairs (#3975)

  @Test(
    "a pair the user refused twice is blockedByUser in any letter case; its reverse is its own pair; shape reasons still win"
  )
  func blockedPairIsIneligible() {
    let r = run("Sarah", "Saira")
    let blocked: Set = [CorrectionPairKey.make(original: "Sarah", corrected: "Saira")]
    #expect(disposition(r, inputs(blocked: blocked)) == .ineligible(.blockedByUser))
    #expect(disposition(run("sarah", "SAIRA"), inputs(blocked: blocked)) == .ineligible(.blockedByUser))
    #expect(disposition(run("Saira", "Sarah"), inputs(blocked: blocked)) == .candidate(.newWord))
    // Blocked is checked before the word-list checks.
    let covered = CustomWord(canonical: "Saira", aliases: ["Sarah"])
    #expect(
      disposition(r, inputs(userWords: [covered], blocked: blocked)) == .ineligible(.blockedByUser))
    let conflict = CustomWord(canonical: "Sara", aliases: ["sarah"])
    #expect(
      disposition(r, inputs(userWords: [conflict], blocked: blocked)) == .ineligible(.blockedByUser))
    // A shape reason keeps its own token even when the pair is blocked.
    let stop: Set = [CorrectionPairKey.make(original: "and we said", corrected: "and we")]
    #expect(
      disposition(run("and we said", "and we"), inputs(blocked: stop)) == .ineligible(.stopwordPhrase))
  }

  @Test(
    "with no blocked pairs a pair undone once is an ordinary candidate again; the inputs are the word lists and the blocked keys only"
  )
  func refusalAloneIsStillACandidate() {
    let r = run("Sarah", "Saira")
    #expect(disposition(r, inputs()) == .candidate(.newWord))
    let other: Set = [CorrectionPairKey.make(original: "Sarah", corrected: "Sara")]
    #expect(disposition(r, inputs(blocked: other)) == .candidate(.newWord))
    let covered = CustomWord(canonical: "Saira", aliases: ["Sarah"])
    #expect(disposition(r, inputs(userWords: [covered])) == .alreadyCovered)
    let conflict = CustomWord(canonical: "Sara", aliases: ["sarah"])
    #expect(disposition(r, inputs(userWords: [conflict])) == .ineligible(.aliasOwnedElsewhere))
    let mirror = Mirror(reflecting: inputs())
    #expect(
      mirror.children.map { $0.label ?? "" } == ["userWords", "packTerms", "blockedPairKeys"])
  }

  // MARK: - Evidence

  @Test(
    "similarity is advisory Latin-only evidence: a number for Latin runs, nil outside, never zero")
  func similarityEvidence() {
    let latin = F.filter(runs: [run("Sarah", "Saira")], inputs: inputs())[0]
    #expect((latin.similarity ?? -1) > 0.5)
    let cyrillic = F.filter(runs: [run("Саша", "Сашо")], inputs: inputs())[0]
    #expect(cyrillic.similarity == nil)
    #expect(cyrillic.disposition == .candidate(.newWord), "no evidence is not a veto")
    let mixed = F.filter(runs: [run("Sarah", "Сара")], inputs: inputs())[0]
    #expect(mixed.similarity == nil)
    let accented = F.filter(runs: [run("Jose", "José")], inputs: inputs())[0]
    #expect(accented.similarity != nil)
  }

  // MARK: - Request shape

  @Test(
    "eligible runs are ordered capitalised-first with source order for ties, capped at four, ids assigned after the cap, and the result builds a valid request"
  )
  func orderingAndCap() throws {
    let raw = [
      run("aa", "bb"), run("cc", "Dd"), run("ee", "ff"), run("gg", "Hh"), run("ii", "jj"),
      run("and we said", "and we"),  // ineligible, must not occupy a slot
      run("kk", "Ll"),
    ]
    let filtered = F.filter(runs: raw, inputs: inputs())
    let prepared = F.prepare(filtered)
    #expect(prepared.candidates.map(\.replacement) == ["Dd", "Hh", "Ll", "bb"])
    #expect(prepared.candidates.map(\.id) == [1, 2, 3, 4])
    #expect(prepared.overflow.map(\.run.replacement) == ["ff", "jj"])
    #expect(prepared.byID[1]?.run.original == "cc" && prepared.byID[4]?.run.original == "aa")
    let sentence = "aa cc ee gg ii kk"
    let whole = sentence.startIndex..<sentence.endIndex
    let request = try CorrectionJudgeRequest(
      candidates: prepared.candidates,
      questions: prepared.candidates.map {
        LearnedWordCheckQuestion(
          id: $0.id, sentence: sentence, range: try #require(sentence.range(of: $0.original)),
          contextRange: whole, word: $0.replacement)
      })
    #expect(request.candidates.count == 4)
    // Fewer than four: no padding, ids still 1...n.
    let two = F.prepare(F.filter(runs: [run("x", "y"), run("p", "q")], inputs: inputs()))
    #expect(two.candidates.map(\.id) == [1, 2] && two.overflow.isEmpty)
    // Nothing eligible: nothing prepared.
    let none = F.prepare(F.filter(runs: [run("and we said", "and we")], inputs: inputs()))
    #expect(none.candidates.isEmpty && none.byID.isEmpty)
  }

  @Test("similarity is computed only for candidates within the character budget; ineligible and long runs get no evidence")
  func similarityBudget() {
    let ineligible = F.filter(runs: [run("it", "it's")], inputs: inputs())[0]
    #expect(ineligible.disposition == .ineligible(.contractionEnding) && ineligible.similarity == nil)
    let long = F.filter(runs: [run(String(repeating: "a", count: 300), String(repeating: "b", count: 300))], inputs: inputs())[0]
    #expect(long.disposition == .candidate(.newWord) && long.similarity == nil)
    let short = F.filter(runs: [run(String(repeating: "a", count: 200), String(repeating: "b", count: 200))], inputs: inputs())[0]
    #expect(short.similarity != nil)
  }

  @Test("alignment to filter end to end: sentence punctuation and quotes never hide an existing word, a pack term or a conflict")
  func punctuationEndToEnd() throws {
    let saira = CustomWord(canonical: "Saira")
    let packSaira = CustomWord(canonical: "saira", source: .pack)
    let conflict = CustomWord(canonical: "Sara", aliases: ["sarah"])
    for (pasted, edited) in [
      ("Ask Sarah.", "Ask Saira."), ("she said \"sarah\" today", "she said \"Saira\" today"),
      ("(Sarah)", "(Saira)"), ("Sarah?!", "Saira?!"),
      // Typographic delimiters: macOS smart quotes and guillemets.
      ("Ask \u{201C}Sarah\u{201D} today", "Ask \u{201C}Saira\u{201D} today"),
      ("Ask \u{2018}Sarah\u{2019} today", "Ask \u{2018}Saira\u{2019} today"),
      ("Ask \u{00AB}Sarah\u{00BB} today", "Ask \u{00AB}Saira\u{00BB} today"),
    ] {
      let runs = EditAlignment.align(pasted: pasted, edited: edited).runs
      #expect(runs.count == 1, "\(pasted)")
      #expect(F.filter(runs: runs, inputs: inputs(userWords: [saira]))[0].disposition == .candidate(.existingWord(saira.id)), "\(pasted)")
      #expect(F.filter(runs: runs, inputs: inputs(packTerms: [packSaira]))[0].disposition == .candidate(.existingWord(packSaira.id)), "\(pasted)")
      #expect(F.filter(runs: runs, inputs: inputs(userWords: [conflict]))[0].disposition == .ineligible(.aliasOwnedElsewhere), "\(pasted)")
      let prepared = F.prepare(F.filter(runs: runs, inputs: inputs()))
      // The judge sees the cores, never the decoration.
      #expect(prepared.candidates.map(\.replacement) == ["Saira"], "\(pasted)")
      #expect(prepared.candidates.first?.original == runs[0].coreOriginal, "\(pasted)")
    }
  }

  @Test("straight and typographic quoting give the same target, ownership and pair key; internal curly apostrophes survive")
  func typographicQuotesMatchStraightOnes() throws {
    let saira = CustomWord(canonical: "Saira")
    let conflict = CustomWord(canonical: "Sara", aliases: ["sarah"])
    let straight = EditAlignment.align(pasted: "say \"Sarah\"", edited: "say \"Saira\"").runs
    let curly = EditAlignment.align(pasted: "say \u{201C}Sarah\u{201D}", edited: "say \u{201C}Saira\u{201D}").runs
    #expect(straight.count == 1 && curly.count == 1)
    let fs = F.filter(runs: straight, inputs: inputs(userWords: [saira]))[0]
    let fc = F.filter(runs: curly, inputs: inputs(userWords: [saira]))[0]
    #expect(fs.pairKey == fc.pairKey && fs.disposition == fc.disposition && fs.disposition == .candidate(.existingWord(saira.id)))
    #expect(F.filter(runs: curly, inputs: inputs(userWords: [conflict]))[0].disposition == .ineligible(.aliasOwnedElsewhere))
    let oreilly = try #require(EditAlignment.align(pasted: "call oreily today", edited: "call O\u{2019}Reilly today").runs.first)
    #expect(oreilly.coreReplacement == "O\u{2019}Reilly")
  }

  @Test("a new-word candidate excludes no owner; an existing target excludes only itself")
  func exclusionIdentity() {
    let anika = CustomWord(canonical: "Anika", aliases: ["annie"])
    // New word: Anika's claim on the original blocks, because nobody is excluded.
    #expect(disposition(run("annie", "Annalou"), inputs(userWords: [anika])) == .ineligible(.aliasOwnedElsewhere))
    // Existing target: its own claim on the corrected canonical does not block itself.
    #expect(disposition(run("aneeka", "Anika"), inputs(userWords: [anika])) == .candidate(.existingWord(anika.id)))
    // Two runs of the same pair in one call get the same answer (no randomness).
    let twice = F.filter(runs: [run("annie", "Annalou"), run("annie", "Annalou")], inputs: inputs(userWords: [anika]))
    #expect(twice[0].disposition == twice[1].disposition)
  }

  // MARK: - #996 baseline 2026-09-20, W1: a file-name-shaped canonical

  @Test(
    "the one word of 42 the baseline never judged: a fix that changes only casing and punctuation (ClaudeMD → CLAUDE.md) is dropped at alignment BY DESIGN, before the filter, and never reaches the judge"
  )
  func dottedCasingOnlyFixIsShapeDropped() {
    // Frozen convention (plan §3.1 step 5, `EditRunShape`): casing-only and
    // punctuation-only runs are not mishearings; the exam was built on that
    // rule, so the product path drops them before any judge is asked. This
    // binds the disclosure in the PR: such a word is added by hand in
    // Settings → Dictionary, not learned from an edit.
    let aligned = EditAlignment.align(
      pasted: "Please ask ClaudeMD about the invoices today.",
      edited: "Please ask CLAUDE.md about the invoices today.")
    #expect(aligned.limitExceeded == false)
    #expect(aligned.runs.isEmpty)
    #expect(aligned.dropped.map(\.reason) == [.casingOrPunctuationOnly])
    #expect(aligned.dropped.first?.run.coreReplacement == "CLAUDE.md")
    // A real respelling of the same shape IS a candidate: the dot is not the reason.
    let respelt = EditAlignment.align(
      pasted: "Please ask cloud md about the invoices today.",
      edited: "Please ask CLAUDE.md about the invoices today.")
    #expect(respelt.runs.map(\.coreReplacement) == ["CLAUDE.md"])
    let filtered = F.filter(runs: respelt.runs, inputs: inputs())
    #expect(filtered.map(\.disposition) == [.candidate(.newWord)])
    #expect(F.prepare(filtered).candidates.map(\.replacement) == ["CLAUDE.md"])
  }

  @Test("an edit that only deletes letters is unfinished; a padded name or a join still reaches the judge (#3105)")
  func deletionOnlyEditIsUnfinished() {
    for (original, corrected) in [
      ("do fewer words", "drds"), ("Sorat", "S"), ("test experience", "texperience"),
    ] {
      #expect(
        disposition(run(original, corrected), inputs()) == .ineligible(.unfinishedEdit),
        "\(original) -> \(corrected)")
    }
    #expect(disposition(run("adiane", "Adian"), inputs()) == .candidate(.newWord))
    #expect(disposition(run("Johnson's", "Johnson"), inputs()) == .candidate(.newWord))
    #expect(disposition(run("Pay Pal", "PayPal"), inputs()) == .candidate(.newWord))
    #expect(disposition(run("day toast", "Tuist"), inputs()) == .candidate(.newWord))
  }

  @Test(
    "a fix that removes single letters in separate places reaches the judge; two or more letters gone from one place stay unfinished (#3949)",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3949", "a fix that only removes letters is never learned"))
  func scatteredSingleLetterDeletionReachesTheJudge() {
    // Founder 2026-10-19: "Whisper Eyes" -> "WisprEyes" drops `h` and `e` at two
    // spots; this shape reaches the judge under the founder's rule.
    for (original, corrected) in [
      ("Whisper Eyes", "WisprEyes"), ("Whisper", "Wispr"), ("Flicker Tumbler", "Flickr Tumblr"),
      // Only some readings scatter: "baab" -> "ba" keeps b, a and drops the
      // other a and the last b apart. A left-to-right first match would read
      // one "ab" chunk and block it.
      ("baab", "ba"),
    ] {
      #expect(
        disposition(run(original, corrected), inputs()) == .candidate(.newWord),
        "\(original) -> \(corrected)")
    }
    // Every reading removes 2 or more letters in one place: what backspacing
    // leaves, so it stays unfinished even when other letters went elsewhere.
    for (original, corrected) in [
      ("Whisper Eyes", "WisprEs"), ("microphoness", "microphone"), ("abab", "ab"),
    ] {
      #expect(
        disposition(run(original, corrected), inputs()) == .ineligible(.unfinishedEdit),
        "\(original) -> \(corrected)")
    }
    // The alignment search is quadratic, so it runs only up to
    // `maxSimilarityChars`; past it the #3105 answer stands. Both rows drop
    // the first and last letter, which scatters.
    #expect(F.maxSimilarityChars == 200)
    let atCap = String(repeating: "ab", count: 100)
    let overCap = atCap + "a"
    #expect(
      disposition(run(atCap, String(atCap.dropFirst().dropLast())), inputs()) == .candidate(.newWord))
    #expect(
      disposition(run(overCap, String(overCap.dropFirst().dropLast())), inputs())
        == .ineligible(.unfinishedEdit))
  }

  @Test(
    "a full name in an address cut to its initial reaches the judge; other cut addresses stay unfinished (#5632)",
    arguments: [
      ("johnsmith@northwind.com", "jsmith@northwind.com", true),
      ("john.smith@northwind.com", "jsmith@northwind.com", true),
      ("christopherlee@northwind.com", "clee@northwind.com", true),
      ("johnli@northwind.com", "jli@northwind.com", true),
      ("johnsmith@northwind.com", "john@northwind.com", false),
      ("johnsmith@northwind.com", "smith@northwind.com", false),
      ("johnsmith@northwind.com", "jsmi@northwind.com", false),
      ("johnsmith", "jsmith", false),
      ("support@northwind.com", "sort@northwind.com", false),
    ])
  func addressCutToItsInitial(original: String, corrected: String, isJudged: Bool) {
    #expect(
      disposition(run(original, corrected), inputs())
        == (isJudged ? .candidate(.newWord) : .ineligible(.unfinishedEdit)))
  }
}
