import Foundation

// MARK: - Correction judging contract (#996, learn custom words from edits)
//
// The narrow seam between the edit watcher and the dictionary model
// (`DictionaryJudge`, #5673): one `CorrectionJudgeRequest` in, one
// `CorrectionJudgeOutcome` out. Value types and validation only; how the
// judge is loaded and what it learns from are decided by the module that
// implements it (LLM) and composed by the App shell.

/// One changed run the user made inside a pasted dictation: what the
/// recogniser wrote and what the user typed instead. Ids are 1-based and
/// unique inside a request so a judge's decisions can be matched back.
package struct CorrectionCandidate: Sendable, Equatable, Hashable {
  package let id: Int
  package let original: String
  package let replacement: String

  package init(id: Int, original: String, replacement: String) {
    self.id = id
    self.original = original
    self.replacement = replacement
  }
}

/// The answer for one candidate. `ObservedCorrectionWatcher` learns EVERY decision whose
/// `isCorrection` is true, a real word fixed to another real name included (Elena -> Alina),
/// and the saved word keeps its original as a replacement alias (#996, #3101).
package struct CorrectionJudgeDecision: Sendable, Equatable {
  package let id: Int
  /// A name, term or spelling fix, and not a rewording, grammar, formatting, punctuation or
  /// temporary-typo edit.
  package let isCorrection: Bool
  /// The judge's P(correction). #3101: weak completion evidence is accepted only above a
  /// higher score.
  package let probability: Double

  package init(id: Int, isCorrection: Bool, probability: Double) {
    self.id = id
    self.isCorrection = isCorrection
    self.probability = probability
  }
}

/// Why a judge gave no verdict. Every bypass is a counted outcome; the
/// watcher learns nothing.
package enum CorrectionJudgeBypass: String, Sendable, Equatable, CaseIterable {
  /// The judge cannot answer in this run of the app (its model did not load, was let go
  /// while the question waited, or gave no number).
  case unavailable
  /// The shared permit was never granted (the caller was cancelled while
  /// queued behind other model work).
  case notGranted
  /// The watcher's time limit ended first, the load of the model included.
  case deadline
  /// The caller was cancelled while the judge worked.
  case cancelled
  /// The judge answered, but not one decision per candidate id.
  case malformed
}

package enum CorrectionJudgeOutcome: Sendable, Equatable {
  case verdict([CorrectionJudgeDecision])
  case bypass(CorrectionJudgeBypass)

  /// A verdict only when `decisions` covers every candidate id exactly once
  /// and names nothing else; otherwise `.bypass(.malformed)`. A judge
  /// funnels its raw answer through this, so it cannot return a partial or
  /// padded verdict.
  package static func validated(
    _ decisions: [CorrectionJudgeDecision], for request: CorrectionJudgeRequest
  ) -> CorrectionJudgeOutcome {
    let expected = Set(request.candidates.map(\.id))
    let seen = decisions.map(\.id)
    guard seen.count == expected.count, Set(seen) == expected else {
      return .bypass(.malformed)
    }
    return .verdict(decisions.sorted { $0.id < $1.id })
  }
}

package enum CorrectionJudgeRequestError: Error, Equatable {
  case noCandidates
  case tooManyCandidates(Int)
  case duplicateID(Int)
  case idOutOfRange(Int)
  case emptyRun(id: Int)
  case unchangedRun(id: Int)
  /// The questions are not one per candidate with the candidate's id.
  case questionMismatch

  /// A closed, content-free cause for Sentry (#3105); counts stay out of it.
  package var causeCode: String {
    switch self {
    case .noCandidates: "no_candidates"
    case .tooManyCandidates: "too_many_candidates"
    case .duplicateID: "duplicate_id"
    case .idOutOfRange: "id_out_of_range"
    case .emptyRun: "empty_run"
    case .unchangedRun: "unchanged_run"
    case .questionMismatch: "question_mismatch"
    }
  }
}

/// What a judge is asked: up to `maxCandidates` changed runs, each with its own question
/// (#5673). Validated at construction so a judge can assume the shape.
package struct CorrectionJudgeRequest: Sendable, Equatable {
  /// Plan §3.1 step 5: at most four candidates per settled paste.
  package static let maxCandidates = 4

  package let candidates: [CorrectionCandidate]
  /// One per candidate, in the same order and with the same id: the pasted text, the marked
  /// words in it, and the word that the user wrote.
  package let questions: [LearnedWordCheckQuestion]

  /// The one definition of a run's blank-or-unchanged text. The producer
  /// (`EditAlignment.dropReason`) and this validator both use it, so a run the
  /// validator refuses is dropped before it is sent (#3470). `CharacterSet`
  /// trims U+200B while `Character.isWhitespace` does not, so a producer that
  /// tested only `isWhitespace` handed over a run this init then refused.
  package static func runText(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  package init(candidates: [CorrectionCandidate], questions: [LearnedWordCheckQuestion]) throws {
    guard !candidates.isEmpty else { throw CorrectionJudgeRequestError.noCandidates }
    guard candidates.count <= Self.maxCandidates else {
      throw CorrectionJudgeRequestError.tooManyCandidates(candidates.count)
    }
    var seen = Set<Int>()
    for candidate in candidates {
      guard (1...Self.maxCandidates).contains(candidate.id) else {
        throw CorrectionJudgeRequestError.idOutOfRange(candidate.id)
      }
      guard seen.insert(candidate.id).inserted else {
        throw CorrectionJudgeRequestError.duplicateID(candidate.id)
      }
      let original = Self.runText(candidate.original)
      let replacement = Self.runText(candidate.replacement)
      guard !original.isEmpty, !replacement.isEmpty else {
        throw CorrectionJudgeRequestError.emptyRun(id: candidate.id)
      }
      guard original != replacement else {
        throw CorrectionJudgeRequestError.unchangedRun(id: candidate.id)
      }
    }
    let candidates = candidates.sorted { $0.id < $1.id }
    let questions = questions.sorted { $0.id < $1.id }
    guard questions.map(\.id) == candidates.map(\.id) else {
      throw CorrectionJudgeRequestError.questionMismatch
    }
    self.candidates = candidates
    self.questions = questions
  }
}

package protocol CorrectionJudging: Sendable {
  /// Answers, or returns a typed bypass; never throws, never retries, never alters the text
  /// it was asked about. The caller owns the time limit and cancels the call at its end.
  /// No language gate: every dictation language is eligible (founder decision 2026-09-21,
  /// "roll this out for every language, no restrictions"; the toggle is the safety).
  func judge(_ request: CorrectionJudgeRequest) async -> CorrectionJudgeOutcome
}
