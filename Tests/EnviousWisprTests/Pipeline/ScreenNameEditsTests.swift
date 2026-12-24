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
    let answer: @Sendable ([LearnedWordCheckQuestion]) throws -> [LearnedWordCheckDecision]

    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision] {
      try answer(questions)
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
  private static let limit = Duration.seconds(60)

  private static func make(
    _ checker: Checker?, words: ScreenNames.WordKnowledge = .sample,
    file: String? = "BryanNotes.swift",
    timer: @escaping BoundedWordCheck.Timer = BoundedWordCheck.realTime
  ) async -> ScreenNameEdits? {
    let window = ["Bryan Keller", "Joaquin Reyes"] + (file.map { [$0] } ?? [])
    let files = ScreenFileNames(texts: window)
    let names = ScreenSpelling(
      items: window.map { ScreenItem(.text, $0) }, codingApp: false, words: words)
    let fileRules: @Sendable () -> [ScreenNameEdits.Edit] = { files.edits(in: said) }
    return await ScreenNameEdits.make(
      for: said, within: limit, spelling: names, checker: checker, timer: timer,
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

  /// A step that hangs, and a time limit that runs out only once it does. So no earlier step is ever
  /// late, however busy the Mac is.
  private struct StuckStep {
    private let reached = BoundedWait.Signal()
    private let gate = DispatchSemaphore(value: 0)

    func hang() {
      reached.fire()
      // deadline-fallback: a paste that waits for this step fails the test and does not block it.
      _ = gate.wait(timeout: .now() + 60)
    }

    @Sendable func timer(_ left: Duration) async {
      #expect(left <= limit, "all steps share one limit")
      try? await BoundedWait.until(reached, deadline: limit)
    }

    func release() { gate.signal() }
  }

  @Test("A check or a dictionary that hangs never holds the paste")
  func neverWaitsForNames() async {
    let (check, dictionary) = (StuckStep(), StuckStep())
    let stuckCheck = await Self.make(
      Checker { _ in
        check.hang()
        return []
      }, timer: check.timer)
    check.release()
    #expect(stuckCheck?.check == .late && stuckCheck?.text(in: Self.said) == Self.sure)

    let known = ScreenNames.WordKnowledge.sample
    let hangs: @Sendable (String) -> Set<String> = { text in
      // It answered while the window was read, and hangs on the dictation.
      if text == Self.said { dictionary.hang() }
      return known.nameWords(text)
    }
    let stuckWords = await Self.make(
      nil,
      words: .init(
        isOrdinary: known.isOrdinary, isKnownSpelling: known.isKnownSpelling, nameWords: hangs,
        placeWords: known.placeWords, isFamous: known.isFamous,
        isOrdinaryPhrase: known.isOrdinaryPhrase),
      timer: dictionary.timer)
    dictionary.release()
    #expect(
      stuckWords?.check == .late
        && stuckWords?.text(in: Self.said) == "Ask Brian and Joakim about BryanNotes.swift.")
  }
}
