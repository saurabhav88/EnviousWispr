import EnviousWisprCore
import os

/// A word check of one dictation, for the names on screen (#5556). It is asked while the AI polish runs,
/// so that the paste finds the answers and does not wait for them.
///
/// It only saves time. The paste makes its own questions from the final text, and an answer counts for a
/// question only when it was given for exactly the same one. Every other question is asked then.
final class RememberedNameCheck: LearnedWordChecking {
  /// What the check reads of a question: the words before, the heard words, the words after and the visible
  /// name. As bytes, because Swift calls two ways to write "é" the same text and the check does not.
  private struct Question: Hashable {
    private let parts: [[UInt8]]
    private let code: CodeNameFacts?

    init(_ question: LearnedWordCheckQuestion) {
      let (sentence, heard, around) = (question.sentence, question.range, question.contextRange)
      parts = [
        sentence[around.lowerBound..<heard.lowerBound], sentence[heard],
        sentence[heard.upperBound..<around.upperBound], question.word[...],
      ].map { Array($0.utf8) }
      code = question.code
    }
  }

  private struct State {
    var answers: [Question: LearnedWordCheckDecision] = [:]
    var reused = 0
    var early: Task<Void, Never>?
  }

  private let check: any LearnedWordChecking
  private let state = OSAllocatedUnfairLock(initialState: State())

  init(_ check: any LearnedWordChecking) { self.check = check }

  var armName: String { check.armName }
  var scoresAreComparable: Bool { check.scoresAreComparable }

  /// How many questions `decide` answered from memory.
  var reused: Int { state.withLock { $0.reused } }

  /// Asks these questions in the background, one after the other. Nobody waits for the answers, and a check
  /// that fails leaves the rest to the paste.
  func askAhead(_ questions: @escaping @Sendable () async -> [LearnedWordCheckQuestion]) {
    let early = Task {
      if Task.isCancelled { return }
      for question in await questions() {
        if Task.isCancelled { return }
        do { _ = try await ask(question) } catch { return }
      }
    }
    state.withLock { $0.early = early }
  }

  /// The asking that runs now. Tests wait for its end; the paste never does.
  var early: Task<Void, Never>? { state.withLock { $0.early } }

  /// Asks nothing more ahead. The answers that are there stay.
  func stopAskingAhead() { early?.cancel() }

  func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision] {
    var decisions: [LearnedWordCheckDecision] = []
    for question in questions {
      let known = state.withLock { state in
        let known = state.answers[Question(question)]
        if known != nil { state.reused += 1 }
        return known
      }
      if let known {
        decisions.append(
          LearnedWordCheckDecision(
            questionID: question.id, approved: known.approved, score: known.score))
      } else {
        decisions += try await ask(question)
      }
    }
    return decisions
  }

  private func ask(_ question: LearnedWordCheckQuestion) async throws -> [LearnedWordCheckDecision] {
    let decisions = try await check.decide([question])
    if decisions.count == 1, decisions[0].questionID == question.id {
      state.withLock { $0.answers[Question(question)] = decisions[0] }
    }
    return decisions
  }
}
