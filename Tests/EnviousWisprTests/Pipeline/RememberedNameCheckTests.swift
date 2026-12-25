import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprPipeline

/// #5556: when this fails, a name is written because of an answer about another sentence or another name,
/// or the paste waits for questions that were asked during the polish.
@Suite("Answers from during the polish count for the same question only (#5556)", .tags(.productOutcome))
struct RememberedNameCheckTests {
  /// Gives the first question the score 1, the second one 2, so each answer can be told apart.
  private struct Checker: LearnedWordChecking {
    let armName = "test"
    let scoresAreComparable = true
    let asked = OSAllocatedUnfairLock(initialState: 0)
    var answer: @Sendable (_ id: Int, _ count: Int) async throws -> [LearnedWordCheckDecision] = {
      [.init(questionID: $0, approved: true, score: Double($1))]
    }
    var count: Int { asked.withLock { $0 } }

    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision] {
      var decisions: [LearnedWordCheckDecision] = []
      for question in questions {
        let count = asked.withLock {
          $0 += 1
          return $0
        }
        decisions += try await answer(question.id, count)
      }
      return decisions
    }
  }

  private static func question(
    _ sentence: String, _ heard: String = "Joakim", shown: String = "Joaquin", id: Int = 0,
    line: String? = nil
  ) throws -> LearnedWordCheckQuestion {
    let range = try #require(sentence.range(of: heard, options: .literal))
    return LearnedWordCheckQuestion(
      id: id, sentence: sentence, range: range,
      contextRange: sentence.startIndex..<sentence.endIndex, word: shown,
      code: line.map { CodeNameFacts(words: "retry count", line: $0, note: "camel", numbers: [1]) })
  }

  @Test("The same question is asked once, and a question that differs in anything is asked again")
  func onlyTheSameQuestion() async throws {
    let checker = Checker()
    let check = RememberedNameCheck(checker)
    let first = try Self.question("Ask Joakim about the café.")
    check.askAhead { [first] }
    await check.early?.value
    #expect(checker.count == 1)

    let again = try await check.decide([try Self.question("Ask Joakim about the café.", id: 7)])
    #expect(again == [LearnedWordCheckDecision(questionID: 7, approved: true, score: 1)])
    #expect(checker.count == 1 && check.reused == 1)

    let others = [
      try Self.question("Tell Joakim about the café."),
      try Self.question("Ask Joakim about the bar."),
      // Swift calls this text the same. The model reads other letters.
      try Self.question("Ask Joakim about the cafe\u{301}."),
      try Self.question("Ask Joakim about the café.", shown: "Joachim"),
      try Self.question("Ask Joakin about the café.", "Joakin"),
      // A code name with its line of the window, and the same one beside another line.
      try Self.question("Ask Joakim about the café.", line: "let retryCount = 3"),
      try Self.question("Ask Joakim about the café.", line: "retryCount += 1"),
    ]
    let answers = try await check.decide(others)
    #expect(answers.map(\.score) == [2, 3, 4, 5, 6, 7, 8])
    #expect(check.reused == 1)
  }

  @Test("A check that failed, or answered another question, is asked again at the paste")
  func onlyRealAnswers() async throws {
    struct Failure: Error {}
    for wrong in [nil, [], [LearnedWordCheckDecision(questionID: 9, approved: true, score: 0.99)]] {
      let checker = Checker { id, count in
        if count > 1 { return [.init(questionID: id, approved: false, score: 0.1)] }
        guard let wrong else { throw Failure() }
        return wrong
      }
      let check = RememberedNameCheck(checker)
      let question = try Self.question("Ask Joakim.")
      check.askAhead { [question] }
      await check.early?.value
      #expect(try await check.decide([question]).map(\.approved) == [false])
      #expect(checker.count == 2 && check.reused == 0)
    }
  }

  @Test("The paste does not wait for a question that hangs, and nothing more is asked ahead")
  func neverWaits() async throws {
    let (asked, open) = (BoundedWait.Signal(), BoundedWait.Signal())
    let checker = Checker { id, count in
      if count == 1 {
        asked.fire()
        try await BoundedWait.until(open)
      }
      return [.init(questionID: id, approved: true, score: Double(count))]
    }
    let check = RememberedNameCheck(checker)
    let questions = [try Self.question("Ask Joakim."), try Self.question("Tell Joakim.", id: 1)]
    check.askAhead { questions }
    try await BoundedWait.until(asked)
    check.stopAskingAhead()
    // The first question still hangs here.
    #expect(try await check.decide([questions[0]]).map(\.score) == [2])
    open.fire()
    await check.early?.value
    #expect(checker.count == 2, "the second question was not asked ahead")
  }
}
