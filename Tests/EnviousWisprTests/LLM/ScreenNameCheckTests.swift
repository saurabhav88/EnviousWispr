import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprLLM
@testable import EnviousWisprPostProcessing

/// The names step asks this model before it writes a name from the screen (#5556). When the app
/// reads a question another way than the trial did, the user gets wrong names and no error.
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct ScreenNameCheckTests {
  /// One question of the trial. `start` and `end` count Unicode scalars, `snd` and `num` are what
  /// the sound comparison and the trial script gave, `mac` is the trial copy's answer.
  private struct Row: Decodable {
    let sentence: String
    let start: Int
    let end: Int
    let word: String
    let snd: [String]
    let num: [Double]
    let mac: Double

    var heard: String { String(sentence[question(id: 0).range]) }

    func question(id: Int) -> LearnedWordCheckQuestion {
      let scalars = sentence.unicodeScalars
      let from = scalars.index(scalars.startIndex, offsetBy: start)
      return LearnedWordCheckQuestion(
        id: id, sentence: sentence, range: from..<scalars.index(from, offsetBy: end - start),
        contextRange: sentence.startIndex..<sentence.endIndex, word: word)
    }
  }

  private static let silent: ScreenNameCheck.Sound = { _, _ in (0, "", "", false) }
  private static let resources = OutputClassifierTestPaths.repoRoot.appending(
    path: "Sources/EnviousWisprLLM/Resources")

  @Test("the app gives the answers of the trial copy")
  func answersMatchTheTrial() async throws {
    let rows = try Self.trial.split(separator: "\n").map {
      try JSONDecoder().decode(Row.self, from: Data($0.utf8))
    }
    let check = ScreenNameCheck(resourceURL: Self.resources) { heard, shown in
      guard let row = rows.first(where: { $0.heard == heard && $0.word == shown }) else {
        return (0, "", "", false)
      }
      return (row.num[0], row.snd[0], row.snd[1], row.num[1] == 1)
    }
    check.prepare()
    await check.loading?.value

    let decisions = try await check.decide(
      rows.enumerated().map { $1.question(id: $0) })
    #expect(decisions.map(\.questionID) == Array(rows.indices))
    for (row, decision) in zip(rows, decisions) {
      let score = try #require(decision.score)
      #expect(abs(score - row.mac) < 0.03, "\(row.heard) for \(row.word)")
      #expect(decision.approved == (score >= 0.5))
      #expect(
        ScreenNameCheckInput.numbers(
          heard: row.heard, shown: row.word, likeness: row.num[0], sameConsonants: row.num[1] == 1)
          == row.num, "\(row.heard) for \(row.word)")
    }
  }

  @Test(
    "a receiver of a mail who was heard in two words",
    arguments: [
      ("Angela Zeqja", "Hi, Miss Zek Shaw. Thank you.", "Hi, Miss Zeqja. Thank you."),
      ("Angela Zeqja", "I talked to Zek Shaw today.", "I talked to Zeqja today."),
      // Somebody else, with the highest score that was seen.
      (
        "Peter Qingqing", "I talked to Cheng Cheng about the plan yesterday.",
        "I talked to Cheng Cheng about the plan yesterday."
      ),
      // A mail puts the greeting on its own line.
      (
        "Angela Zeqja", "Hi Miss Zek Shaw,\n\nthank you for your help yesterday.",
        "Hi Miss Zeqja,\n\nthank you for your help yesterday."
      ),
    ])
  func receiverInTwoWords(receiver: String, said: String, shown: String) async throws {
    let check = ScreenNameCheck(resourceURL: Self.resources) {
      let sound = ScreenNameSound.compare(heard: $0, shown: $1)
      return (sound.likeness, sound.heard, sound.shown, sound.sameConsonants)
    }
    check.prepare()
    await check.loading?.value
    let spelling = ScreenSpelling(
      items: [ScreenItem(.to, receiver)], codingApp: false, words: .sample)
    let draft = spelling.draft(said, saved: [])
    let edits = spelling.finish(draft, try await check.decide(draft.questions))
    let written = edits.reversed().reduce(into: said) {
      $0.replaceSubrange($1.range, with: $1.shown)
    }
    #expect(written == shown)
  }

  @Test("a question never waits for the load, and a failed load is not tried again")
  func neverWaits() async throws {
    // The load ends only when the test says so. A `decide` that waits for it hits the time limit.
    let (gate, open) = AsyncStream<Void>.makeStream()
    let check = ScreenNameCheck(
      load: {
        for await _ in gate {}
        throw OutputClassifierError.disabled(.modelLoadFailed)
      }, sound: Self.silent)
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
    let check = ScreenNameCheck(resourceURL: resources, sound: Self.silent)
    check.prepare()
    await check.loading?.value
    await #expect(throws: SmallModelFailure.unavailable(.missingFile)) {
      try await check.decide([])
    }
  }

  @Test(
    "release discards an in-flight load, keeps unavailable sticky, and lets a later prepare retry")
  func releaseLifecycle() async throws {
    let (gate, open) = AsyncStream<Void>.makeStream()
    let check = ScreenNameCheck(
      load: {
        for await _ in gate {}
        throw OutputClassifierError.disabled(.modelLoadFailed)
      }, sound: Self.silent)
    check.prepare()
    let loading = try #require(check.loading)
    #expect(check.release())
    open.finish()
    await loading.value
    await #expect(throws: SmallModelFailure.notReady) { try await check.decide([]) }

    check.prepare()
    let second = try #require(check.loading)
    await second.value
    #expect(!check.release())
    await #expect(throws: SmallModelFailure.unavailable(.modelLoadFailed)) {
      try await check.decide([])
    }
  }

  /// Pieces are the numbers in the text here, so the cut is easy to see. No trial question was
  /// long enough to be cut. The name holds an invisible mark, as names in chat apps can, and an
  /// accent that is a character of its own. With either one left in, its piece would be 9.
  @Test(
    "a long sentence keeps the words around the place",
    arguments: [
      (left: 100, right: 100, keptLeft: 41, keptRight: 42),
      (left: 10, right: 100, keptLeft: 10, keptRight: 73),
      (left: 100, right: 10, keptLeft: 73, keptRight: 10),
      (left: 41, right: 42, keptLeft: 41, keptRight: 42),
    ])
  func longSentence(left: Int, right: Int, keptLeft: Int, keptRight: Int) throws {
    let before = (0..<left).map { 1000 + $0 }
    let after = (0..<right).map { 2000 + $0 }
    let word = "7\u{200E} 7\u{0301}"
    let input = try #require(try Self.input(before: before, after: after, word: word))
    let expected =
      [101] + before.suffix(keptLeft) + [9, 5, 9] + after.prefix(keptRight)
      + [102, 7, 7, 102, 3, 102, 4, 4, 102]
    #expect(input.ids == expected)
    #expect(input.ids[input.place] == [5])
    #expect(input.ids[input.name] == [7, 7])
  }

  @Test("a name that does not fit has no question")
  func tooLong() throws {
    let word = Array(repeating: "7", count: ScreenNameCheckInput.length).joined(separator: " ")
    #expect(try Self.input(before: [1], after: [2], word: word) == nil)
  }

  private static func input(before: [Int], after: [Int], word: String) throws
    -> ScreenNameCheckInput?
  {
    let pieces = try SmallModelPieces(
      contract: TokenizerContract.load(from: OutputClassifierTestPaths.contract)
    ) { text in text.split(separator: " ").map { Int($0) ?? 9 } }
    let left = before.map(String.init).joined(separator: " ") + " "
    let sentence = left + "5 " + after.map(String.init).joined(separator: " ")
    let place = sentence.index(sentence.startIndex, offsetBy: left.count)
    return ScreenNameCheckInput(
      LearnedWordCheckQuestion(
        id: 0, sentence: sentence, range: place..<sentence.index(after: place),
        contextRange: sentence.startIndex..<sentence.endIndex, word: word),
      sound: (1, "3", "44", true), pieces: pieces)
  }

  /// `model/fixture.json` of run 20261223-230006-5556-names-pr1-13ae: 15 of its 6,998 questions.
  private static let trial = #"""
    {"sentence": "Minjin will check the numbers and Saoirse will talk to the client about the new date.", "start": 72, "end": 79, "word": "Thandiwe", "snd": ["Tenev", "TandIv"], "num": [0.7, 0.0, 0.429, 1.0, 0.3, 0.4, 1.0, 0.0], "mac": 0.005222320556640625}
    {"sentence": "Agniska will check the numbers and Shiomara will talk to the client about the new date.", "start": 74, "end": 81, "word": "Thandiwe", "snd": ["Tenev", "TandIv"], "num": [0.7, 0.0, 0.429, 1.0, 0.3, 0.4, 1.0, 0.0], "mac": 0.005489349365234375}
    {"sentence": "Hi Zhao, can you send me the draft?", "start": 22, "end": 28, "word": "Mehmet", "snd": ["mEt", "memet"], "num": [0.563, 0.0, 0.545, 1.0, 0.25, 0.3, 1.0, 0.0], "mac": 0.1260986328125}
    {"sentence": "Hi Ngozi, can you send me the draft?", "start": 23, "end": 29, "word": "Mehmet", "snd": ["mEt", "memet"], "num": [0.563, 0.0, 0.545, 1.0, 0.25, 0.3, 1.0, 0.0], "mac": 0.039642333984375}
    {"sentence": "Can you send me the draft?", "start": 13, "end": 19, "word": "Mehmet", "snd": ["mEt", "memet"], "num": [0.563, 0.0, 0.545, 1.0, 0.25, 0.3, 1.0, 0.0], "mac": 0.3203125}
    {"sentence": "We still need someone to check the numbers before Friday, so please send the file to Arav.", "start": 82, "end": 89, "word": "Thandiwe", "snd": ["tOrav", "tandIv"], "num": [0.5, 0.0, 0.286, 1.0, 0.3, 0.4, 1.0, 0.0], "mac": 0.386474609375}
    {"sentence": "Just confirming that Surin will be handling task A.", "start": 21, "end": 26, "word": "Saoirse", "snd": ["surin", "sErs"], "num": [0.514, 0.0, 0.333, 1.0, 0.25, 0.35, 0.0, 1.0], "mac": 0.476806640625}
    {"sentence": "The second part looks good to me, but Surin's draft still needs a date.", "start": 38, "end": 43, "word": "Saoirse", "snd": ["surin", "sErs"], "num": [0.514, 0.0, 0.333, 1.0, 0.25, 0.35, 0.0, 1.0], "mac": 0.68603515625}
    {"sentence": "Hi Nayeli, Minjun, and Sersha.", "start": 23, "end": 29, "word": "Saoirse", "snd": ["serSa", "sErSa"], "num": [0.931, 1.0, 0.308, 1.0, 0.3, 0.35, 0.0, 1.0], "mac": 0.72705078125}
    {"sentence": "Hi Sersha, Xiomara and Hygien.", "start": 3, "end": 9, "word": "Saoirse", "snd": ["serSa", "sErSa"], "num": [0.931, 1.0, 0.308, 1.0, 0.3, 0.35, 0.0, 1.0], "mac": 0.89208984375}
    {"sentence": "Hi Minjin, Agnishka and Shiomara, thanks for joining the call today.", "start": 3, "end": 9, "word": "Mehmet", "snd": ["minin", "memet"], "num": [0.525, 0.0, 0.167, 1.0, 0.3, 0.3, 0.0, 1.0], "mac": 0.916015625}
    {"sentence": "I talked to Ji-Hun about it this morning.", "start": 12, "end": 18, "word": "Jihoon", "snd": ["Jihun", "JihUn"], "num": [0.924, 1.0, 0.727, 1.0, 0.25, 0.3, 0.0, 1.0], "mac": 0.9873046875}
    {"sentence": "The headline is Samura's, so I would rather not rewrite it without asking her first.", "start": 16, "end": 22, "word": "Samira", "snd": ["samura", "samira"], "num": [0.939, 1.0, 0.833, 1.0, 0.3, 0.3, 0.0, 1.0], "mac": 0.98193359375}
    {"sentence": "Kilani will check the numbers and Wochek will talk to the client about the new date.", "start": 34, "end": 40, "word": "Wojciech", "snd": ["voCek", "voyCek"], "num": [0.87, 1.0, 0.571, 1.0, 0.3, 0.4, 0.0, 1.0], "mac": 0.9912109375}
    {"sentence": "Let's wait until Zhao gets back to us before we send anything to the client.", "start": 17, "end": 21, "word": "Xiaoyu", "snd": ["zaO", "zEaOEu"], "num": [0.571, 1.0, 0.4, 0.0, 0.2, 0.3, 0.0, 1.0], "mac": 0.9921875}
    """#
}
