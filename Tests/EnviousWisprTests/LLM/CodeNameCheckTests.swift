import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprLLM

/// The app asks this model before it writes a code name from the screen (#5556). When this fails,
/// the user sees normal words turned into code, or their code name stays unwritten.
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct CodeNameCheckTests {
  /// One made-up question of the trial. `start` and `end` count Unicode scalars, `mac` is the
  /// trial copy's answer.
  private struct Row: Decodable {
    let sentence: String
    let start: Int
    let end: Int
    let name: String
    let words: String
    let line: String
    let note: String
    let numbers: [Double]
    let mac: Double

    func question(id: Int) -> LearnedWordCheckQuestion {
      let scalars = sentence.unicodeScalars
      let from = scalars.index(scalars.startIndex, offsetBy: start)
      return LearnedWordCheckQuestion(
        id: id, sentence: sentence, range: from..<scalars.index(from, offsetBy: end - start),
        contextRange: sentence.startIndex..<sentence.endIndex, word: name,
        code: CodeNameFacts(words: words, line: line, note: note, numbers: numbers))
    }
  }

  private struct Text: Decodable {
    let text: String
    let pieces: [Int]

    init(from decoder: Decoder) throws {
      var pair = try decoder.unkeyedContainer()
      text = try pair.decode(String.self)
      pieces = try pair.decode([Int].self)
    }
  }

  private static let resources = OutputClassifierTestPaths.repoRoot.appending(
    path: "Sources/EnviousWisprLLM/Resources")

  private static func rows() throws -> [Row] {
    try trial.split(separator: "\n").map {
      try JSONDecoder().decode(Row.self, from: Data($0.utf8))
    }
  }

  private static func ready() async -> CodeNameCheck {
    let check = CodeNameCheck(resourceURL: resources)
    check.prepare()
    await check.loading?.value
    return check
  }

  @Test("the app gives the answers of the trial copy")
  func answersMatchTheTrial() async throws {
    let rows = try Self.rows()
    let decisions = try await Self.ready().decide(
      rows.enumerated().map { $1.question(id: $0) })
    #expect(decisions.map(\.questionID) == Array(rows.indices))
    for (row, decision) in zip(rows, decisions) {
      let score = try #require(decision.score)
      #expect(abs(score - row.mac) < 0.02, "\(row.sentence)")
      #expect(decision.approved == (row.mac >= 0.87), "\(row.sentence)")
    }
  }

  @Test("the app reads the word pieces that the trial read")
  func pieces() async throws {
    let texts = try JSONDecoder().decode([Text].self, from: Data(Self.texts.utf8))
    #expect(texts.count == 20)
    let pieces = try await CodeNameCheck.pieces(resourceURL: Self.resources)
    for text in texts {
      #expect(pieces.encode(text.text) == text.pieces, "\(text.text)")
    }
  }

  @Test(
    "no text makes no piece, as where the heard words start or end the sentence",
    arguments: ["", " ", " \n"])
  func noText(text: String) async throws {
    let pieces = try await CodeNameCheck.pieces(resourceURL: Self.resources)
    #expect(pieces.encode(text) == [])
  }

  @Test("a question without the facts about its code name has no answer")
  func noCodeFacts() async throws {
    let check = await Self.ready()
    let row = try #require(try Self.rows().first).question(id: 0)
    let bare = LearnedWordCheckQuestion(
      id: 0, sentence: row.sentence, range: row.range, contextRange: row.contextRange,
      word: row.word)
    await #expect(throws: SmallModelFailure.unavailable(.inferenceError)) {
      try await check.decide([bare])
    }
  }

  @Test("a question never waits for the load, and a failed load is not tried again")
  func neverWaits() async throws {
    // The load ends only when the test says so. A `decide` that waits for it hits the time limit.
    let (gate, open) = AsyncStream<Void>.makeStream()
    let check = CodeNameCheck(load: {
      for await _ in gate {}
      throw OutputClassifierError.disabled(.modelLoadFailed)
    })
    await #expect(throws: SmallModelFailure.notReady) { try await check.decide([]) }
    check.prepare()
    let loading = try #require(check.loading)
    await #expect(throws: SmallModelFailure.notReady) { try await check.decide([]) }

    open.finish()
    await loading.value
    check.prepare()
    #expect(check.loading == nil)
    await #expect(throws: SmallModelFailure.unavailable(.modelLoadFailed)) {
      try await check.decide([])
    }
  }

  @Test(
    "a missing file makes the check unavailable", arguments: [URL?.none, URL(filePath: "/none")])
  func missingFile(resources: URL?) async throws {
    let check = CodeNameCheck(resourceURL: resources)
    check.prepare()
    await check.loading?.value
    await #expect(throws: SmallModelFailure.unavailable(.missingFile)) {
      try await check.decide([])
    }
  }

  @Test(
    "release drops a ready model, discards a cancelled load, keeps unavailable sticky, and allows reload"
  )
  func releaseLifecycle() async throws {
    let readyCheck = await Self.ready()
    #expect(try await readyCheck.decide([]) == [])
    #expect(readyCheck.release())
    #expect(!readyCheck.release())
    await #expect(throws: SmallModelFailure.notReady) { try await readyCheck.decide([]) }
    readyCheck.prepare()
    await readyCheck.loading?.value
    #expect(try await readyCheck.decide([]) == [])

    let (gate, open) = AsyncStream<Void>.makeStream()
    let inflight = CodeNameCheck(load: {
      for await _ in gate {}
      throw OutputClassifierError.disabled(.modelLoadFailed)
    })
    #expect(!inflight.release())
    inflight.prepare()
    let loading = try #require(inflight.loading)
    #expect(inflight.release())
    open.finish()
    await loading.value
    await #expect(throws: SmallModelFailure.notReady) { try await inflight.decide([]) }

    // A normal failed load remains sticky across release and prepare.
    let failed = CodeNameCheck(resourceURL: nil)
    failed.prepare()
    await failed.loading?.value
    #expect(!failed.release())
    failed.prepare()
    #expect(failed.loading == nil)
    await #expect(throws: SmallModelFailure.unavailable(.missingFile)) {
      try await failed.decide([])
    }
  }

  /// Pieces are the numbers in the text here, so the cut is easy to see. The spaces next to the
  /// heard words are left out before the pieces are made.
  @Test(
    "a long sentence keeps the words around the place",
    arguments: [
      (left: 100, right: 100, keptLeft: 57, keptRight: 58),
      (left: 10, right: 200, keptLeft: 10, keptRight: 105),
      (left: 200, right: 10, keptLeft: 105, keptRight: 10),
    ])
  func longSentence(left: Int, right: Int, keptLeft: Int, keptRight: Int) throws {
    let before = (0..<left).map { 1000 + $0 }
    let after = (0..<right).map { 2000 + $0 }
    // A number text with a space at an end gets one more piece, a 9.
    let pieces = SmallModelPieces(start: 101, separator: 102, padding: 0) { text in
      let kept = text.split(separator: " ").map { Int($0) ?? 9 }
      let atAnEnd = text.first == " " || text.last == " "
      return atAnEnd && text.contains(where: \.isNumber) ? kept + [9] : kept
    }
    let start = before.map(String.init).joined(separator: " ") + "  "
    let sentence = start + "5  " + after.map(String.init).joined(separator: " ")
    let place = sentence.index(sentence.startIndex, offsetBy: start.count)
    let code = CodeNameFacts(words: "7 7", line: "3", note: "4 4", numbers: [1])
    let input = try #require(
      CodeNameCheckInput.read(
        LearnedWordCheckQuestion(
          id: 0, sentence: sentence, range: place..<sentence.index(after: place),
          contextRange: sentence.startIndex..<sentence.endIndex, word: "sevenSeven", code: code),
        code: code, pieces: pieces))
    let expected =
      [101] + before.suffix(keptLeft) + pieces.opening + [5] + pieces.closing
      + after.prefix(keptRight) + [102, 7, 7, 102, 3, 102, 4, 4, 102]
    #expect(input.ids == expected)
    #expect(input.ids.count == CodeNameCheckInput.length)
    #expect(input.ids[input.place] == [5])
    #expect(input.ids[input.name] == [7, 7])
  }

  /// `ref/fixture-questions.jsonl` of run 20261224-210630-5556-code-names-in-app-8d06.
  private static let trial = #"""
    {"sentence": "Set the max retree count to five.", "start": 8, "end": 24, "name": "maxRetryCount", "words": "max retry count", "line": "  let maxRetryCount = 3", "note": "camel | m a k s r e t r E t s U n t | m a k s r e t r i t s U n t", "numbers": [0.901, 0.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 0.857, 1.0, 1.0, 0.978, 1.0], "mac": 0.9941}
    {"sentence": "Call load leisure rows before you close the file.", "start": 5, "end": 22, "name": "load_ledger_rows", "words": "load ledger rows", "line": "def load_ledger_rows(path):", "note": "snake | l O d l E s u r e r o v s | l O d l e d J e r o v s", "numbers": [0.702, 0.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 0.733, 0.714, 1.0, 0.716, 0.0], "mac": 0.979}
    {"sentence": "The drain cue function never returns when the list is empty.", "start": 4, "end": 13, "name": "drainQueue", "words": "drain queue", "line": "func drainQueue() async {", "note": "camel | d r A n C U | d r A n C U", "numbers": [0.825, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 0.7, 1.0, 1.0, 1.0, 1.0], "mac": 0.999}
    {"sentence": "Add an index on brewery ID, please.", "start": 16, "end": 26, "name": "brewery_id", "words": "brewery id", "line": "  brewery_id UUID NOT NULL", "note": "snake", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 1.0}
    {"sentence": "Check if his title locked flag is still true.", "start": 9, "end": 25, "name": "isTidalLocked", "words": "is tidal locked", "line": "  if (isTidalLocked) return null;", "note": "camel | h i s t i t l e l o t s k e d | i s t i d a l o t s k e d", "numbers": [0.71, 0.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 0.714, 0.75, 0.0, 0.735, 0.0], "mac": 0.981}
    {"sentence": "Raise heron pole MS to one thousand.", "start": 6, "end": 19, "name": "HERON_POLL_MS", "words": "heron poll ms", "line": "export const HERON_POLL_MS = 500", "note": "upper snake | h e r o n p o l e m s | h e r o n p o l m s", "numbers": [0.926, 0.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 0.909, 1.0, 1.0, 0.937, 1.0], "mac": 0.9761}
    {"sentence": "We only call expand search window once, so high ranked players wait forever.", "start": 13, "end": 33, "name": "expandSearchWindow", "words": "expand search window", "line": "func (m *Matcher) expandSearchWindow(t *MatchTicket) {", "note": "camel", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.999}
    {"sentence": "Can drain dead letters run safely while the normal consumer is still working?", "start": 4, "end": 22, "name": "drainDeadLetters", "words": "drain dead letters", "line": "suspend fun drainDeadLetters(limit: Int = 100) {", "note": "camel", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.998}
    {"sentence": "Café 🙂 naïve 日本. Can drain dead letters run safely while the normal consumer is still working?\n\n- can drain dead letters run safely while the normal consumer is still working?", "start": 21, "end": 39, "name": "drainDeadLetters", "words": "drain dead letters", "line": "suspend fun drainDeadLetters(limit: Int = 100) {", "note": "camel", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.8618}
    {"sentence": "On the dark theme the accent strong color is hard to read behind white text.", "start": 22, "end": 35, "name": "accent-strong", "words": "accent strong", "line": "  background: var(--accent-strong);", "note": "kebab", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.0049}
    {"sentence": "Honestly I think the max retry count was bumped by somebody without telling the team.", "start": 21, "end": 36, "name": "maxRetryCount", "words": "max retry count", "line": "maxRetryCount=5 again", "note": "camel", "numbers": [1.0, 1.0, 0.0, 0.0, 0.0, 0.75, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.0118}
    {"sentence": "Check the Better Auth changelog before you upgrade anything on the login side.", "start": 10, "end": 21, "name": "betterAuth", "words": "better auth", "line": "import { betterAuth } from \"better-auth\";", "note": "camel", "numbers": [1.0, 1.0, 0.0, 0.0, 1.0, 0.5, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0], "mac": 0.0179}
    """#

  /// `ref/fixture-pieces.json` of the same run: each text with the pieces that Python gives.
  private static let texts = #"""
    [
    ["Set the max retree count to five.", [2724, 6, 6241, 688, 10067, 2338, 8, 507, 4]],
    ["Call load leisure rows before you close the file.", [2292, 2457, 21346, 12614, 7379, 156, 18, 560, 6, 815, 4]],
    ["The drain cue function never returns when the list is empty.", [22, 5541, 11942, 1269, 258, 2791, 76, 6, 423, 13, 3013, 4]],
    ["Add an index on brewery ID, please.", [1983, 42, 3243, 20, 10514, 7771, 2359, 5, 543, 4]],
    ["  let maxRetryCount = 3", [415, 6241, 4421, 10275, 20268, 1514, 144]],
    ["def load_ledger_rows(path):", [14658, 2457, 354, 31542, 354, 23236, 293, 9951, 28, 37]],
    ["func drainQueue() async {", [28563, 5541, 30902, 293, 28, 10, 14870, 9839]],
    ["  brewery_id UUID NOT NULL", [10514, 7771, 354, 3946, 30916, 2650, 20395]],
    ["struct BoatRampView: View {", [23816, 5231, 2009, 1063, 8083, 8716, 37, 2836, 9839]],
    ["  if (isTidalLocked) return null;", [78, 30, 1560, 913, 25372, 17832, 307, 28, 792, 10662, 87]],
    ["export const HERON_POLL_MS = 500", [4877, 22894, 9037, 17888, 354, 24986, 1208, 354, 7999, 1514, 2079]],
    ["camel | w i n d O s w i T | e n d s w i T", [15998, 1241, 2497, 322, 1690, 1600, 852, 1251, 2497, 322, 627, 1241, 597, 1690, 1600, 1251, 2497, 322, 627]],
    ["upper snake", [2516, 8390]],
    [" <<", [2152, 3373]],
    [">> ", [1756, 1210]],
    ["retry count", [26437, 2338]],
    ["Café naïve", [450, 8440, 3, 4960, 3, 155]],
    ["日本 🙂", [247, 3, 247, 3]],
    ["let x = foo_bar(baz: [1, 2]) // done", [415, 924, 1514, 23694, 354, 4818, 293, 29455, 37, 384, 175, 5, 132, 330, 28, 572, 61, 357]],
    ["it’s the user's\nsecond line", [21, 3, 12, 6, 865, 23, 12, 305, 420]]
    ]
    """#
}
