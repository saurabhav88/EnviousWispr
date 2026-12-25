import EnviousWisprCore
import Foundation
import Testing

/// The correction-judge contract (#996): the shape the judge answers
/// through. Drift guard: when this fails we changed the seam, not what the
/// user sees.
@Suite("CorrectionJudging contract (#996)", .tags(.driftGuard))
struct CorrectionJudgingContractTests {

  private static let sentence = "send it to Elena today"

  private func question(_ id: Int, word: String = "Alina") -> LearnedWordCheckQuestion {
    let whole = Self.sentence.startIndex..<Self.sentence.endIndex
    return LearnedWordCheckQuestion(
      id: id, sentence: Self.sentence, range: whole, contextRange: whole, word: word)
  }

  /// One question per candidate, unless the test gives its own.
  private func request(
    _ candidates: [CorrectionCandidate], questions: [LearnedWordCheckQuestion]? = nil
  ) throws -> CorrectionJudgeRequest {
    try CorrectionJudgeRequest(
      candidates: candidates,
      questions: questions ?? candidates.map { question($0.id, word: $0.replacement) })
  }

  @Test("a request keeps 1 to 4 unique, non-empty, changed candidates sorted by id")
  func requestShape() throws {
    let r = try request([
      CorrectionCandidate(id: 2, original: "Elena", replacement: "Alina"),
      CorrectionCandidate(id: 1, original: "cuber netties", replacement: "Kubernetes"),
    ])
    #expect(r.candidates.map(\.id) == [1, 2])
    #expect(r.questions.map(\.word) == ["Kubernetes", "Alina"], "each question follows its candidate")
    #expect(CorrectionJudgeRequest.maxCandidates == 4)
  }

  @Test("every malformed request shape is refused by name")
  func requestRefusals() {
    let ok = CorrectionCandidate(id: 1, original: "a", replacement: "b")
    #expect(throws: CorrectionJudgeRequestError.noCandidates) { try request([]) }
    #expect(throws: CorrectionJudgeRequestError.tooManyCandidates(5)) {
      try request(
        (1...5).map { CorrectionCandidate(id: $0, original: "a\($0)", replacement: "b\($0)") })
    }
    #expect(throws: CorrectionJudgeRequestError.duplicateID(1)) {
      try request([ok, CorrectionCandidate(id: 1, original: "c", replacement: "d")])
    }
    #expect(throws: CorrectionJudgeRequestError.idOutOfRange(0)) {
      try request([CorrectionCandidate(id: 0, original: "a", replacement: "b")])
    }
    #expect(throws: CorrectionJudgeRequestError.idOutOfRange(5)) {
      try request([CorrectionCandidate(id: 5, original: "a", replacement: "b")])
    }
    #expect(throws: CorrectionJudgeRequestError.emptyRun(id: 1)) {
      try request([CorrectionCandidate(id: 1, original: "  ", replacement: "b")])
    }
    #expect(throws: CorrectionJudgeRequestError.unchangedRun(id: 1)) {
      try request([CorrectionCandidate(id: 1, original: "same ", replacement: "same")])
    }
    // A zero-width space is blank to the request (CharacterSet trims it); the producer mirrors this
    // through `runText` (#3470).
    #expect(throws: CorrectionJudgeRequestError.emptyRun(id: 1)) {
      try request([CorrectionCandidate(id: 1, original: "Sarah", replacement: "\u{200B}")])
    }
    #expect(throws: CorrectionJudgeRequestError.unchangedRun(id: 1)) {
      try request([CorrectionCandidate(id: 1, original: "Sarah", replacement: "Sarah\u{200B}")])
    }
    #expect(CorrectionJudgeRequest.runText(" \u{200B}x\n") == "x")
    // One question per candidate, with the candidate's id (#5673).
    for questions in [[], [question(2)], [question(1), question(2)], [question(1), question(1)]] {
      #expect(throws: CorrectionJudgeRequestError.questionMismatch) {
        try request([ok], questions: questions)
      }
    }
  }

  @Test(
    "validated() accepts exactly one decision per id and rejects missing, extra, duplicate and padded sets"
  )
  func validatedOutcome() throws {
    let r = try request([
      CorrectionCandidate(id: 1, original: "a", replacement: "b"),
      CorrectionCandidate(id: 3, original: "c", replacement: "d"),
    ])
    let complete = [
      CorrectionJudgeDecision(id: 3, isCorrection: false, probability: 0.1),
      CorrectionJudgeDecision(id: 1, isCorrection: true, probability: 0.9),
    ]
    #expect(
      CorrectionJudgeOutcome.validated(complete, for: r)
        == .verdict([
          CorrectionJudgeDecision(id: 1, isCorrection: true, probability: 0.9),
          CorrectionJudgeDecision(id: 3, isCorrection: false, probability: 0.1),
        ]))
    #expect(CorrectionJudgeOutcome.validated([complete[1]], for: r) == .bypass(.malformed))
    #expect(
      CorrectionJudgeOutcome.validated(
        complete + [CorrectionJudgeDecision(id: 2, isCorrection: false, probability: 0.1)], for: r)
        == .bypass(.malformed))
    #expect(
      CorrectionJudgeOutcome.validated([complete[1], complete[1]], for: r) == .bypass(.malformed))
    #expect(CorrectionJudgeOutcome.validated([], for: r) == .bypass(.malformed))
    // Duplicate id with a differing verdict cannot be repaired into a verdict.
    #expect(
      CorrectionJudgeOutcome.validated(
        [complete[0], CorrectionJudgeDecision(id: 3, isCorrection: true, probability: 0.9)], for: r)
        == .bypass(.malformed))
  }

  @Test("the bypass set is the five typed reasons and nothing else")
  func bypassSet() {
    #expect(
      CorrectionJudgeBypass.allCases.map(\.rawValue) == [
        "unavailable", "notGranted", "deadline", "cancelled", "malformed",
      ])
  }

}
