import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

/// #5556 part 3: when this fails, a name lands in the wrong place of the pasted text, a name that the
/// word check did not confirm is pasted, or a slow step holds the paste.
@Suite("Screen spellings in the pasted text (#5556)", .tags(.productOutcome))
struct ScreenNameEditsTests {
  private static func edits(_ said: String, _ names: [String: String]) -> ScreenNameEdits {
    let edits = names.flatMap { heard, shown in
      said.ranges(of: heard).map { (range: $0, shown: shown) }
    }
    return ScreenNameEdits(
      said: said, edits: edits.sorted { $0.range.lowerBound < $1.range.lowerBound })
  }

  @Test("The spelling goes into each form the paste rules make of the text")
  func everyPayload() {
    let edits = Self.edits(
      "Brian asked for the session store, and Brian left.",
      ["Brian": "Bryan", "session store": "SessionStore"])
    for (payload, shown) in [
      (
        "Brian asked for the session store, and Brian left. ",
        "Bryan asked for the SessionStore, and Bryan left. "
      ),
      (
        " brian asked for the session store, and Brian left",
        " Bryan asked for the SessionStore, and Bryan left"
      ),
      (
        "Brian. Brian asked for the session store, and Brian left",
        "Brian. Bryan asked for the SessionStore, and Bryan left"
      ),
    ] {
      #expect(edits.text(in: payload) == shown)
    }
    #expect(edits.text(in: "Another text. ") == nil)
    // The field already ends with the first word, so the seam rules took it away.
    #expect(
      edits.text(in: "asked for the session store, and Brian left")
        == "asked for the SessionStore, and Bryan left")
    #expect(
      Self.edits("The Brian plan.", ["Brian": "Bryan"]).text(in: "brian plan") == "Bryan plan")
    #expect(Self.edits("Ask Brian.", [:]).text(in: "Ask Brian.") == nil)
    // The AI polish put the last name between code marks.
    #expect(
      Self.edits("Compare it with `package.JSON`.", ["`package.JSON`": "package.json"])
        .text(in: "compare it with `package.JSON`. ") == "compare it with package.json. ")
  }

  @Test("#5556: every applied edit carries kind, span, and any learnable person pair")
  func appliedEditsMetadata() async throws {
    let edits = try #require(await Self.make(.says(0.99)))
    let applied = edits.appliedEdits(in: Self.said)
    #expect(edits.count == 1)
    #expect(
      applied == [
        ScreenAppliedEdit(
          kind: .personName, heard: "Brian", shown: "Bryan", tokenRange: 1..<2,
          learnablePair: ScreenPair(heard: "Brian", shown: "Bryan")),
        ScreenAppliedEdit(
          kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 3..<4,
          learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin")),
        ScreenAppliedEdit(
          kind: .fileName, heard: "Brian notes dot swift", shown: "BryanNotes.swift",
          tokenRange: 5..<6, learnablePair: nil),
      ])
    #expect(edits.appliedEdits(in: "Another text. ").isEmpty)
    // The field already ends with the first word, so the seam rules took it away.
    let said = "Brian met Joakim."
    let names = [("Brian", "Bryan"), ("Joakim", "Joaquin")].compactMap { heard, shown in
      said.range(of: heard).map { ScreenSpelling.Edit(range: $0, heard: heard, shown: shown) }
    }
    let two = ScreenNameEdits(said: said, names: names)
    #expect(
      two.appliedEdits(in: "met Joakim.") == [
        ScreenAppliedEdit(
          kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 1..<2,
          learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin"))
      ])
    #expect(two.text(in: "met Joakim.") == "met Joaquin.")
  }

  @Test("#5556: a pair the user blocked is left as heard")
  func blockedPairStays() async throws {
    let blocked: Set = [CorrectionPairKey.make(original: "Brian", corrected: "Bryan")]
    // #5772: also when the right spelling is saved, which alone keeps nothing.
    let saved = ["Bryan", "Joaquin"]
    let free = try #require(await Self.make(.says(0.99), file: nil, saved: saved))
    #expect(free.text(in: Self.said) == "Ask Bryan and Joaquin about Bryan notes dot swift.")
    for saved in [[], saved] {
      let edits = try #require(
        await Self.make(.says(0.99), file: nil, saved: saved, blocked: blocked))
      #expect(edits.text(in: Self.said) == "Ask Brian and Joaquin about Brian notes dot swift.")
      #expect(
        edits.appliedEdits(in: Self.said) == [
          ScreenAppliedEdit(
            kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 3..<4,
            learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin"))
        ])
      #expect(edits.nameCount == 1)
    }
  }

  @Test(
    "#5556: only a broken spelling is worth saving",
    arguments: [
      ("Kerov", "Kairav", true), ("Zorvick Shawn", "Zorvik Shaun", false), ("Zorvick", "Zorvik", true),
      ("Brian", "Bryan", false), ("care of", "Kairav", false), ("Miss Yuna", "Miss Juna", false),
      ("kerov", "Kerov", false), ("Xq", "Xue", false), ("Run", "Ryn", false),
      // #5716: only the marks differ, so the window's name is enough.
      ("Anais", "Anaïs", true), ("Jose", "José", true), ("Muller", "Müller", true),
      ("jose", "José", false), ("Sara", "Sarah", false),
    ])
  func worthSaving(heard: String, shown: String, isWorth: Bool) {
    let pair = ScreenPair(heard: heard, shown: shown)
    let known = ScreenNames.WordKnowledge.sample
    let words = ScreenNames.WordKnowledge(
      isOrdinary: { known.isOrdinary($0) || ["care", "miss", "of"].contains($0.lowercased()) },
      isKnownSpelling: known.isKnownSpelling, nameWords: known.nameWords, isFamous: known.isFamous,
      isOrdinaryPhrase: known.isOrdinaryPhrase)
    #expect(ScreenNameLearning.isWorthSaving(pair, words: words) == isWorth)
    #expect(ScreenNameLearning.isWorthSaving(pair, words: nil) == false, "nothing to ask")
  }

  @Test("Rules that are not done in time never hold the paste")
  func neverWaits() async {
    // Opened only after the answer: a wait for the stuck rules would never end.
    let gate = DispatchSemaphore(value: 0)
    let said = "Open session store dot swift."
    let names = ScreenFileNames(texts: ["SessionStore.swift"])
    let stuck = await ScreenNameEdits.make(for: said, within: .milliseconds(50)) {
      gate.wait()
      return names.edits(in: said)
    }
    gate.signal()
    #expect(stuck == nil)

    let edits = await ScreenNameEdits.make(for: said, within: .seconds(60)) {
      names.edits(in: said)
    }
    #expect(edits?.count == 1 && edits?.text(in: said) == "Open SessionStore.swift.")
    #expect(edits?.changesLastWord == true)
  }

  // MARK: - People and files in one sentence

  private struct Checker: LearnedWordChecking {
    let armName = "test"
    let scoresAreComparable = true
    let answer: @Sendable ([LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision]

    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision] {
      try await answer(questions)
    }

    /// The same answer to every question.
    static func says(_ score: Double) -> Checker {
      Checker { $0.map { .init(questionID: $0.id, approved: score > 0.5, score: score) } }
    }
  }

  /// "Brian" is sure to be Bryan. Whether "Joakim" is Joaquin is a question. The second "Brian" belongs to
  /// the file name, so only the file rules may change it.
  private static let said = "Ask Brian and Joakim about Brian notes dot swift."
  private static let sure = "Ask Bryan and Joakim about BryanNotes.swift."

  private static func make(
    _ checker: Checker?, within limit: Duration = .seconds(60),
    words: ScreenNames.WordKnowledge = .sample, file: String? = "BryanNotes.swift",
    saved: [String] = [], blocked: Set<String> = []
  ) async -> ScreenNameEdits? {
    let window = ["Bryan Keller", "Joaquin Reyes"] + (file.map { [$0] } ?? [])
    let files = ScreenFileNames(texts: window)
    let names = ScreenSpelling(
      items: window.map { ScreenItem(.text, $0) }, codingApp: false, words: words)
    let fileRules: @Sendable () -> [ScreenNameEdits.Edit] = { files.edits(in: said) }
    return await ScreenNameEdits.make(
      for: said, within: limit, spelling: names, saved: saved, checker: checker, blocked: blocked,
      fileRules: file == nil ? nil : fileRules)
  }

  @Test("Only a full set of answers decides a question, and what is sure changes without one")
  func answersDecide() async throws {
    struct Failure: Error {}
    let cases: [(String, Checker?, ScreenNameEdits.Check, String)] = [
      ("yes", .says(0.99), .answered, "Ask Bryan and Joaquin about BryanNotes.swift."),
      ("no", .says(0.1), .answered, Self.sure),
      ("late", Checker { _ in throw CancellationError() }, .late, Self.sure),
      ("failed", Checker { _ in throw Failure() }, .unavailable, Self.sure),
      ("no answer", Checker { _ in [] }, .unavailable, Self.sure),
      (
        "another id", Checker { $0.map { .init(questionID: $0.id + 1, approved: true, score: 0.99) } },
        .unavailable, Self.sure
      ),
      ("no checker", nil, .unavailable, Self.sure),
    ]
    for (name, checker, check, shown) in cases {
      let edits = try #require(await Self.make(checker), "\(name)")
      #expect(edits.text(in: Self.said) == shown, "\(name)")
      #expect(edits.check == check && edits.questionCount == 1, "\(name)")
      #expect(edits.count == 1 && edits.nameCount == (shown == Self.sure ? 1 : 2), "\(name)")
    }
  }

  @Test("A window with people and no file name changes the people")
  func peopleOnly() async throws {
    let edits = try #require(await Self.make(.says(0.99), file: nil))
    #expect(edits.text(in: Self.said) == "Ask Bryan and Joaquin about Bryan notes dot swift.")
    #expect(edits.count == nil && edits.nameCount == 3)
  }

  @Test("File names come first, then code names, then the other names, and each works without the others")
  func codeNames() async throws {
    // "Bryan notes" is in the file name, in a code name and holds a person's name.
    let window = ["BryanNotes.swift", "let bryanNotes = load()", "Bryan Keller", "Joaquin Reyes"]
      .map { ScreenItem(.text, $0) }
    let said = "Ask Joakim to open Bryan notes dot swift and rename Bryan notes."
    let files = ScreenFileNames(texts: ["BryanNotes.swift"])
    for (name, code, names, check, shown) in [
      (
        "both", .says(0.99), .says(0.99), .answered,
        "Ask Joaquin to open BryanNotes.swift and rename bryanNotes."
      ),
      (
        "no code name", .says(0.1), .says(0.99), .answered,
        "Ask Joaquin to open BryanNotes.swift and rename Bryan notes."
      ),
      (
        "only code", .says(0.99), nil, .answered,
        "Ask Joakim to open BryanNotes.swift and rename bryanNotes."
      ),
      (
        "no code check", nil, .says(0.99), .unavailable,
        "Ask Joaquin to open BryanNotes.swift and rename Bryan notes."
      ),
    ] as [(String, Checker?, Checker?, ScreenNameEdits.Check, String)] {
      let edits = try #require(
        await ScreenNameEdits.make(
          for: said, within: .seconds(60), codeNames: ScreenCodeNames(items: [window[1]]),
          codeChecker: code,
          spelling: ScreenSpelling(items: window, codingApp: true, words: .sample), checker: names
        ) { files.edits(in: said) }, "\(name)")
      #expect(edits.text(in: said) == shown, "\(name)")
      #expect(edits.codeCheck == check, "\(name)")
      #expect(edits.codeCount == (shown.contains("bryanNotes") ? 1 : 0), "\(name)")
    }
  }

  enum StuckStep: CaseIterable { case check, codeCheck, dictionary }

  @Test("A check or a dictionary that hangs never holds the paste", arguments: StuckStep.allCases)
  func neverWaitsForNames(_ stuck: StuckStep) async {
    // Opened only after the answer. A paste that waits for the stuck step gets another `check` below.
    let (check, dictionary) = (BoundedWait.Signal(), DispatchSemaphore(value: 0))
    let known = ScreenNames.WordKnowledge.sample
    let words = ScreenNames.WordKnowledge(
      isOrdinary: known.isOrdinary, isKnownSpelling: known.isKnownSpelling,
      nameWords: { text in
        // It answered while the window was read, and hangs on the dictation.
        if stuck == .dictionary, text == Self.said {
          _ = dictionary.wait(timeout: .now() + 5)  // deadline-fallback: only when the paste waits for it
        }
        return known.nameWords(text)
      }, isFamous: known.isFamous,
      isOrdinaryPhrase: known.isOrdinaryPhrase)
    let hangs = Checker { _ in
      // deadline-fallback: only when the paste waits for it
      try await BoundedWait.until(check, deadline: .seconds(5))
      return []
    }
    let edits =
      stuck == .codeCheck
      ? await ScreenNameEdits.make(
        for: "Set the retry count.", within: .milliseconds(50),
        codeNames: ScreenCodeNames(items: [ScreenItem(.text, "let retryCount = 3")]),
        codeChecker: hangs, fileRules: nil)
      : await Self.make(hangs, within: .milliseconds(50), words: words, file: nil)
    check.fire()
    dictionary.signal()
    #expect((stuck == .codeCheck ? edits?.codeCheck : edits?.check) == .late)
  }

  @Test("#5791: file, code, and person spans survive EmailEnvelope layout and punctuation-only token drops")
  func appliedEditsThroughEmailLayoutAndLimit() throws {
    let said = "Hi Joakim , open Brian notes dot swift and set retry count thanks Owen"
    let joakimRange = try #require(said.range(of: "Joakim"))
    let fileRange = try #require(said.range(of: "Brian notes dot swift"))
    let codeRange = try #require(said.range(of: "retry count"))
    let edits = ScreenNameEdits(
      said: said,
      files: [(fileRange, "BryanNotes.swift")],
      code: [ScreenSpelling.Edit(range: codeRange, heard: "retry count", shown: "retryCount")],
      names: [ScreenSpelling.Edit(range: joakimRange, heard: "Joakim", shown: "Joaquin")])

    let namesText = try #require(edits.text(in: said))
    #expect(namesText == "Hi Joaquin , open BryanNotes.swift and set retryCount thanks Owen")
    // Standalone "," dropped when greeting absorbed comma and sign-off broke onto lines.
    let deliveredText =
      "Hi Joaquin,\n\nOpen BryanNotes.swift and set retryCount\n\nThanks,\nOwen"
    let projected = edits.appliedEdits(
      inPlain: said, namesText: namesText, deliveredText: deliveredText)
    let deliveredTokens = InverseTextNormalizer.splitWords(deliveredText)
    #expect(
      projected == [
        ScreenAppliedEdit(
          kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 1..<2,
          learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin")),
        ScreenAppliedEdit(
          kind: .fileName, heard: "Brian notes dot swift", shown: "BryanNotes.swift",
          tokenRange: 3..<4, learnablePair: nil),
        ScreenAppliedEdit(
          kind: .codeName, heard: "retry count", shown: "retryCount", tokenRange: 6..<7,
          learnablePair: nil),
      ])
    #expect(deliveredTokens[projected[0].tokenRange] == ["Joaquin,"])
    #expect(deliveredTokens[projected[1].tokenRange] == ["BryanNotes.swift"])
    #expect(deliveredTokens[projected[2].tokenRange] == ["retryCount"])

    // Long Apple Mail formatted draft (> 500 words) preserves spans via O(n) wordTokenMap,
    // while mismatched delivered text returns empty cleanly.
    let tail = Array(repeating: "word", count: 505).joined(separator: " ")
    let longSaid = "Hi Joakim could you \(tail) thanks Owen"
    let longRange = try #require(longSaid.range(of: "Joakim"))
    let longEdits = ScreenNameEdits(
      said: longSaid,
      names: [ScreenSpelling.Edit(range: longRange, heard: "Joakim", shown: "Joaquin")])
    let longNames = try #require(longEdits.text(in: longSaid))
    let longDelivered = try #require(
      EmailEnvelope.layout(longNames, language: .english, startsLine: true, endsLine: true)?.text)
    let longProjected = longEdits.appliedEdits(
      inPlain: longSaid, namesText: longNames, deliveredText: longDelivered)
    #expect(
      longProjected == [
        ScreenAppliedEdit(
          kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 1..<2,
          learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin"))
      ])
    #expect(
      InverseTextNormalizer.splitWords(longDelivered)[longProjected[0].tokenRange] == ["Joaquin,"])
    #expect(
      longEdits.appliedEdits(inPlain: longSaid, namesText: longNames, deliveredText: "completely different")
        .isEmpty)
  }
}
