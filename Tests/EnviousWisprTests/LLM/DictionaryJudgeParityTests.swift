import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprLLM

/// The dictionary model (#5673) decides what the app learns and which learned word it writes.
/// **When this fails, the app reads a question another way than the model was trained on, so the
/// user gets wrong words and no error.** The oracle is the training code's reader and Python's
/// Core ML, run by `scripts/dictionary-judge/build.py fixture`, never this code.
@Suite(.tags(.productOutcome), .timeLimit(.minutes(2)))
struct DictionaryJudgeParityTests {
  /// One reference question. `start` and `end` count Unicode scalars; `yes` holds the learn score
  /// and the word-check score.
  private struct Row: Decodable {
    let sentence: String
    let start: Int
    let end: Int
    let word: String
    let ids: [Int]
    let place: [Int]
    let name: [Int]
    let num: [Double]
    let yes: [Double]

    func question(id: Int) -> LearnedWordCheckQuestion {
      let scalars = sentence.unicodeScalars
      let from = scalars.index(scalars.startIndex, offsetBy: start)
      return LearnedWordCheckQuestion(
        id: id, sentence: sentence, range: from..<scalars.index(from, offsetBy: end - start),
        contextRange: sentence.startIndex..<sentence.endIndex, word: word)
    }
  }

  private static let resources = OutputClassifierTestPaths.repoRoot.appending(
    path: "Sources/EnviousWisprLLM/Resources")
  private static let table = resources.appending(path: "DictionaryJudgeData/words.bin")

  private static func model() async throws -> DictionaryModel {
    try await DictionaryModel.load(
      resourceURL: resources,
      computeUnits: ScreenNameCheck.computeUnits(ProcessInfo.processInfo.operatingSystemVersion))
  }

  @Test("the app reads every reference question the same way and gets the same answers")
  func matchesTheReference() async throws {
    let rows = try JSONDecoder().decode(
      [Row].self,
      from: Data(contentsOf: RepoRoot.sourceURL("Tests/Fixtures/dictionary-judge/parity.json")))
    #expect(rows.count > 250)
    let model = try await Self.model()
    var mismatches: [String] = []
    for (index, row) in rows.enumerated() {
      let question = row.question(id: index)
      let input = try await model.input(question)
      let scores = try await model.scores(question)
      var wrong: [String] = []
      if input.ids != row.ids { wrong.append("ids \(input.ids)") }
      if [input.place.lowerBound, input.place.upperBound] != row.place { wrong.append("place") }
      if [input.name.lowerBound, input.name.upperBound] != row.name { wrong.append("name") }
      if input.num.count != 29 || row.num.count != 29 {
        wrong.append("number count")
      } else {
        for (position, pair) in zip(input.num, row.num).enumerated()
        where abs(pair.0 - pair.1) > 0.001 {
          wrong.append("num[\(position)] \(pair.0) for \(pair.1)")
        }
      }
      if abs(scores.learn - row.yes[0]) > 0.05 || abs(scores.meant - row.yes[1]) > 0.05 {
        wrong.append("scores \(scores.learn) \(scores.meant) for \(row.yes)")
      }
      for cutoff in [DictionaryJudge.learn, DictionaryJudge.learnWeakEvidence]
      where (scores.learn >= cutoff) != (row.yes[0] >= cutoff) {
        wrong.append("other side of \(cutoff)")
      }
      if (scores.meant >= DictionaryJudge.meant) != (row.yes[1] >= DictionaryJudge.meant) {
        wrong.append("other side of the word-check cutoff")
      }
      if !wrong.isEmpty {
        mismatches.append(
          "row \(index) \(row.word.debugDescription): \(wrong.joined(separator: "; "))")
      }
    }
    #expect(
      mismatches.isEmpty,
      "\(mismatches.count) of \(rows.count) differ, first: \(mismatches.prefix(5))")
  }

  @Test("the judge gives the two answers from the bundled files")
  func bundledJudge() async throws {
    let judge = DictionaryJudge(resourceURL: Self.resources)
    let sentence = "M\u{00FC}LLER rief an"
    let question = LearnedWordCheckQuestion(
      id: 7, sentence: sentence,
      range: sentence.startIndex..<sentence.index(sentence.startIndex, offsetBy: 6),
      contextRange: sentence.startIndex..<sentence.endIndex, word: "Mueller")
    let learn = try await judge.learnScores([question])
    #expect(learn.count == 1)
    #expect(abs(try #require(learn.first) - 7.4609) < 0.05)
    let decision = try #require(try await judge.decide([question]).first)
    #expect(decision.questionID == 7)
    #expect(!decision.approved)
    // sigmoid(-1.7012)
    #expect(abs(try #require(decision.score) - 0.1543) < 0.01)
  }

  @Test("only the text of the context is read")
  func contextOnly() async throws {
    let model = try await Self.model()
    let context = "Please ask Clarenthal today."
    let sentence = "Before. " + context + " After."
    func question(_ text: String, context range: Range<String.Index>) throws
      -> LearnedWordCheckQuestion
    {
      LearnedWordCheckQuestion(
        id: 0, sentence: text, range: try #require(text.range(of: "Clarenthal")),
        contextRange: range, word: "Klarenthal")
    }
    let inside = try await model.input(
      question(sentence, context: try #require(sentence.range(of: context))))
    let alone = try await model.input(
      question(context, context: context.startIndex..<context.endIndex))
    #expect(inside == alone)
  }

  @Test("the word table knows how common a word is, and refuses a cut file")
  func wordTable() throws {
    let table = try WordTable(url: Self.table)
    #expect(table.steps(of: "the") == 15)
    #expect(table.steps(of: "xqzvbn") == 0)
    let data = try Data(contentsOf: Self.table)
    #expect(throws: WordTable.LoadError.malformed) { try WordTable(data: data.dropLast()) }
    #expect(throws: WordTable.LoadError.malformed) { try WordTable(data: data.prefix(100)) }
  }
}
