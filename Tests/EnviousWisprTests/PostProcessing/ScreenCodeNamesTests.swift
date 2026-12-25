import EnviousWisprCore
import Testing

@testable import EnviousWisprPostProcessing

/// #5556: when this fails, the user's normal words turn into code, or a code name on their screen is
/// written wrong or not at all.
@Suite("Code names on screen (#5556)", .tags(.productOutcome))
struct ScreenCodeNamesTests {
  private static func names(_ window: String) -> ScreenCodeNames {
    ScreenCodeNames(items: [ScreenItem(.text, window)])
  }

  /// The text after the model said the same to every question.
  private static func write(
    _ window: String, _ said: String, before: String? = nil, saved: [String] = [],
    protected: String? = nil, approved: Bool = true, score: Double? = 1
  ) -> String {
    let names = names(window)
    let draft = names.draft(
      said, before: before, saved: saved, protected: protected.flatMap { said.range(of: $0) }.map { [$0] } ?? [])
    let decisions = draft.questions.map {
      LearnedWordCheckDecision(questionID: $0.id, approved: approved, score: score)
    }
    return names.finish(draft, decisions).reversed().reduce(into: said) {
      $0.replaceSubrange($1.range, with: $1.shown)
    }
  }

  @Test(
    "Spoken words become the visible code name, and other words stay",
    arguments: [
      // The ways to write a name.
      ("let retryCount = 3", "Set the retry count to five.", "Set the retryCount to five."),
      ("user_name = input()", "Check the user name again.", "Check the user_name again."),
      ("MAX_RETRIES = 4", "Raise max retries to six.", "Raise MAX_RETRIES to six."),
      ("class OrderQueue {", "The order queue is empty.", "The OrderQueue is empty."),
      ("npm run `build-cache`", "Clear the build cache now.", "Clear the build-cache now."),
      // In a normal sentence, words with a hyphen are no name.
      ("It is a well-known bug.", "This is a well known bug.", "This is a well known bug."),
      // Misheard, but every word of the name is there.
      ("func parseConfig() {", "Why does purse config fail?", "Why does parseConfig fail?"),
      ("func fetchUser() {", "Move the fetch usher call.", "Move the fetchUser call."),
      ("func fetchUser() {", "Move the fresh paint call.", "Move the fresh paint call."),
      // Numbers and letters that are spoken as words.
      ("let v2Config = load()", "Load v two config first.", "Load v2Config first."),
      ("let jobQueue = []", "Drain the job q first.", "Drain the jobQueue first."),
      ("func drainQ() {", "Call drain queue twice.", "Call drainQ twice."),
      // The ending that was said stays.
      ("let retryCount = 3", "Print all retry counts.", "Print all retryCounts."),
      ("let retryCount = 3", "The retry count's limit.", "The retryCount's limit."),
      ("let retryCount = 3", "The retry count’s limit.", "The retryCount’s limit."),
      // Text that is code already.
      ("let retryCount = 3", "Keep retryCount as it is.", "Keep retryCount as it is."),
      ("let retryCount = 3", "Set `retry count` to one.", "Set `retry count` to one."),
      ("let retryCount = 3", "Use my.retry count here.", "Use my.retry count here."),
      // The words belong to two sentences, or only sound alike across a comma.
      ("let retryCount = 3", "It was a retry. Count them.", "It was a retry. Count them."),
      ("func fetchUser() {", "First fetch, usher them in.", "First fetch, usher them in."),
      // "Caf" is not a word here.
      ("let cafMenu = 1", "Read the Café menu aloud.", "Read the Café menu aloud."),
      // Two names share "retry": the longer place wins.
      ("maxRetry(retryCount)", "Set the max retry count.", "Set the max retryCount."),
      // Two names in one text.
      (
        "let retryCount = 3\nmax_attempts = 4", "Rename retry count to max attempts.",
        "Rename retryCount to max_attempts."
      ),
    ])
  func writes(window: String, said: String, written: String) {
    #expect(Self.write(window, said) == written)
  }

  @Test("One spoken word asks nothing, two words ask once")
  func asksOnlyAboutTwoWords() {
    let names = Self.names("let retryCount = 3")
    #expect(names.draft("Set the retrycount to five.", saved: []).questions.isEmpty)
    #expect(names.draft("Set the retry count to five.", saved: []).questions.count == 1)
    #expect(Self.names("The retry count is well-known.").isEmpty)
  }

  @Test("Saved words, file names and places that the model does not approve stay")
  func leavesOtherPlaces() {
    let (window, said) = ("let sessionStore = 1", "Open session store dot swift now.")
    #expect(Self.write(window, said) == "Open sessionStore dot swift now.")
    #expect(Self.write(window, said, saved: ["Session"]) == said)
    #expect(Self.write(window, said, protected: "session store dot swift") == said)
    #expect(Self.write(window, said, approved: false) == said)
    #expect(Self.write(window, said, score: nil) == said)
  }

  /// EG-1 writes such words itself. Nothing is asked about them.
  @Test(
    "When the AI polish joins the words in its own way, the window decides the spelling",
    arguments: [
      ("func startUpload()", "rename start upload", "Rename StartUpload.", "Rename startUpload."),
      ("load_user_settings(a)", "load user settings", "loadUserSettings", "load_user_settings"),
      ("let retryCount = 3", "the retry count", "The `retry_count`.", "The `retryCount`."),
      // The user said one word.
      ("let youTube = 1", "open youtube", "Open YouTube.", "Open YouTube."),
      // Part of a path.
      ("func startUpload()", "a start upload", "a/StartUpload", "a/StartUpload"),
      // The window has both.
      ("startUpload(StartUpload)", "start upload", "StartUpload", "StartUpload"),
    ])
  func respells(window: String, before: String, polished: String, written: String) {
    #expect(Self.write(window, polished, before: before, approved: false) == written)
  }

  @Test("The model reads the line that looks most like code, cut around the name")
  func givesTheBestLine() throws {
    let code =
      String(repeating: "a ", count: 60) + "retryCount = 3;" + String(repeating: " b", count: 60)
    let draft = Self.names("The retryCount is low.\n\(code)\nretryCount again")
      .draft("Set the retry count to five.", saved: [])
    let question = try #require(draft.questions.first)
    #expect(question.word == "retryCount")
    #expect(question.sentence[question.range] == "retry count")
    #expect(
      question.code
        == CodeNameFacts(
          words: "retry count",
          line: String(repeating: "a ", count: 25) + "retryCount = 3;"
            + String(repeating: " b", count: 22) + " ",
          note: "camel", numbers: [1, 1, 0, 0, 0, 0.5, 0, 0, 0, 1, 1, 1, 1, 1]))
  }
}
