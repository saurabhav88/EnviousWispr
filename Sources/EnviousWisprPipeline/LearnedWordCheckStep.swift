import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// #3105: the ONLY place an automatically learned word may change dictated text.
///
/// Runs right after `WordCorrectionStep`, which no longer swaps learned claims
/// (`WordCorrector.TriggerOwner.checkerOnly`). Candidates are exact occurrences
/// of a checker word's known misspellings (`LearnedWordCandidates`; no
/// sound-alike search since 2026-09-25); each becomes one question for the
/// dictionary model inside the app, whichever polish the user picked (#5673),
/// and only approved spots change (`LearnedWordSpanApplier`).
///
/// #5716: in an English take, `LearnedAccentStep` writes every place that only gains a name's
/// letter marks, after the number clean-up has written the addresses. The model is asked only
/// about such a place that is not sure (`AccentName.isSure`).
///
/// A limb, never the heart path: a model that did not load, throws, answers
/// late (`answerDeadline`) or returns malformed decisions leaves the text
/// exactly as it arrived, with a closed `fallbackReason`. Plan:
/// docs/feature-requests/issue-3105-2026-09-23-auto-dictionary.md §3.1-3.3.
@MainActor
public final class LearnedWordCheckStep: TextProcessingStep, CorrectorVocabularyConsumer {
  public let name = "Learned Word Check"

  /// The corrector lane. Read as a snapshot at the start of `process`; the
  /// finalization wiring freezes one value per take for both this step and
  /// Word Correction (plan §3.1 step 1).
  public var correctorVocabulary: CorrectorVocabulary = .empty

  /// The dictionary model, read once at the start of `process`. Nil when it failed to load
  /// in this run of the app: the text stays as it is and the row records `no_checker`.
  public var checker: @MainActor () -> (any LearnedWordChecking)? = { nil }

  /// The user's "Enable Dictionary" switch, the same value `WordCorrectionStep`
  /// follows on every path (live settings sync, recovery snapshot, file-import
  /// freeze). Off means no learned word changes text (Codex PR-3 review).
  public var wordCorrectionEnabled: Bool = false

  /// The last invocation's counts and closed fallback reason (nil reason when it
  /// reached a decision). Content-free; it rides on the take's terminal row.
  public private(set) var lastOutcome: Outcome?

  /// The last invocation's counts and closed reason, never any text.
  public struct Outcome: Sendable, Equatable {
    public enum FallbackReason: String, Sendable, Equatable {
      case noChecker = "no_checker"
      case noCandidates = "no_candidates"
      case checkerError = "checker_error"
      /// The runner's cap cancelled the checker before it answered.
      case deadline = "deadline"
      case malformedAnswer = "malformed_answer"
    }
    public let flagged: Int
    public let approved: Int
    public let applied: Int
    public let contested: Int
    public let latencyMs: Int
    public let arm: String
    public let fallbackReason: FallbackReason?
    /// #3518, local log only: questions built from a learned word inside a learned phrase,
    /// candidates cut by the question budget, and the time spent finding candidates.
    public var composed = 0
    public var truncated = 0
    public var candidateMs = 0
  }

  /// Where the take's counts go: the take's `dictation.terminal` row
  /// (`TelemetryService.recordLearnedCheck`). A seam so tests observe the facts.
  var recordTerminalFacts: @MainActor (String, LearnedCheckTerminalFacts) -> Void = {
    TelemetryService.shared.recordLearnedCheck(takeID: $0, facts: $1)
  }

  public init() {}

  /// On for a user whose edits taught the Dictionary a word.
  public var isEnabled: Bool {
    wordCorrectionEnabled && correctorVocabulary.terms.contains(where: \.isAutoLearned)
  }

  /// Also on for a take whose text holds a shipped check-only misspelling (the
  /// built-in Claude's "clod"/"clawed", #3339). Without that spot the step stays
  /// off, so a user with no learned words records no check row on an ordinary take.
  func isEnabled(for context: TextProcessingContext) -> Bool {
    guard wordCorrectionEnabled, context.fixLearnedWords else { return false }
    let terms = (context.frozenCorrectorVocabulary ?? correctorVocabulary).terms
    if terms.contains(where: \.isAutoLearned) { return true }
    let shipped = terms.filter { $0.source == .builtin && $0.hasCheckerAliases }
    guard !shipped.isEmpty else { return false }
    return !LearnedWordCandidates.questions(
      for: context.text, learned: LearnedWordCandidates.learnedWords(from: shipped),
      knownSpellings: terms.filter { $0.source != .pack }.map(\.canonical)
    ).isEmpty
  }

  private func candidates(for context: TextProcessingContext) -> LearnedWordCandidates.Search {
    let vocabulary = context.frozenCorrectorVocabulary ?? correctorVocabulary
    return LearnedWordCandidates.search(
      for: context.text,
      learned: LearnedWordCandidates.learnedWords(from: vocabulary.terms),
      knownSpellings: vocabulary.terms.filter { $0.source != .pack }.map(\.canonical),
      hardSwapRanges: context.hardSwapRanges,
      isAccent: { context.learnedAccents != nil && AccentName.isSure(heard: $0, saved: $1) })
  }

  /// #5716: what `LearnedAccentStep` needs for this take; nil when the take is not English. What a
  /// hard swap wrote is a known spelling there, because its place in the text moves.
  private func accents(for context: TextProcessingContext) -> LearnedAccents? {
    guard
      DictationLanguageResolver.readsAsEnglish(
        language: context.language, learnLanguage: context.learnLanguage)
    else { return nil }
    let terms = (context.frozenCorrectorVocabulary ?? correctorVocabulary).terms
    let bytes = Array(context.text.utf8)
    return LearnedAccents(
      learned: LearnedWordCandidates.learnedWords(from: terms),
      knownSpellings: terms.filter { $0.source != .pack }.map(\.canonical)
        + context.hardSwapRanges.map { String(decoding: bytes[$0], as: UTF8.self) })
  }

  /// Runner cap. A checker answer that arrives later is discarded by the
  /// runner and the text continues unchanged. The dictionary model answers a
  /// question in about 4 ms on an M1 (#5673); the rest is room for its load.
  public var maxDuration: Duration { .milliseconds(1500) }

  /// The step's OWN answer deadline, inside `maxDuration`. The runner's
  /// `withThrowingTimeout` cancels on its cap but its task group still waits for
  /// the cancelled child, so a checker that ignores cancellation could hold the
  /// take past the cap (Codex PR-3 review). The step instead races the checker
  /// against this clock and returns the unchanged text the moment it passes,
  /// never awaiting the late checker.
  var answerDeadline: Duration = .milliseconds(1200)

  public func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    guard context.fixLearnedWords else { return context }
    let checker = self.checker()
    defer {
      if let outcome = lastOutcome {
        // #3105: only live dictation has a take id and a terminal row.
        if let takeID = context.takeID {
          recordTerminalFacts(
            takeID,
            LearnedCheckTerminalFacts(
              flagged: outcome.flagged, approved: outcome.approved, applied: outcome.applied,
              contested: outcome.contested, latencyMs: outcome.latencyMs, arm: outcome.arm,
              fallbackReason: outcome.fallbackReason?.rawValue,
              checkerIdentity: checker?.identity,
              checkerStatus: checker == nil ? "no_checker" : "ran"))
        }
        Task {
          await AppLogger.shared.log(
            "LearnedWordCheck: flagged=\(outcome.flagged) approved=\(outcome.approved) applied=\(outcome.applied) contested=\(outcome.contested) latency_ms=\(outcome.latencyMs) arm=\(outcome.arm) reason=\(outcome.fallbackReason?.rawValue ?? "none") composed=\(outcome.composed) truncated=\(outcome.truncated) candidate_ms=\(outcome.candidateMs)",
            level: .info, category: "Pipeline")
        }
      }
    }
    lastOutcome = nil
    guard let checker else {
      lastOutcome = Outcome(
        flagged: 0, approved: 0, applied: 0, contested: 0, latencyMs: 0,
        arm: "none", fallbackReason: .noChecker)
      return context
    }
    var context = context
    // Not only when this text has an accent place: filler removal can still make one.
    context.learnedAccents = accents(for: context)
    let searchStart = ContinuousClock.now
    let search = candidates(for: context)
    let searchElapsed = ContinuousClock.now - searchStart
    let questions = search.questions
    let start = ContinuousClock.now
    func outcome(approved: Int, applied: Int, contested: Int, reason: Outcome.FallbackReason?)
      -> Outcome
    {
      let elapsed = ContinuousClock.now - start
      return Outcome(
        flagged: questions.count, approved: approved, applied: applied, contested: contested,
        latencyMs: Int(elapsed.components.seconds) * 1000
          + Int(elapsed.components.attoseconds / 1_000_000_000_000_000),
        arm: checker.armName, fallbackReason: reason, composed: search.composed,
        truncated: search.truncated,
        candidateMs: Int(searchElapsed.components.seconds) * 1000
          + Int(searchElapsed.components.attoseconds / 1_000_000_000_000_000))
    }
    guard !questions.isEmpty else {
      lastOutcome = outcome(approved: 0, applied: 0, contested: 0, reason: .noCandidates)
      return context
    }
    let decisions: [LearnedWordCheckDecision]
    switch await BoundedWordCheck.decide(checker, questions, within: answerDeadline) {
    case .decided(let answer):
      decisions = answer
    case .late, .cancelled:
      lastOutcome = outcome(approved: 0, applied: 0, contested: 0, reason: .deadline)
      return context
    case .failed:
      lastOutcome = outcome(approved: 0, applied: 0, contested: 0, reason: .checkerError)
      return context
    }
    // One decision per question, by id, or the answer is not trusted at all.
    let ids = decisions.map(\.questionID)
    guard ids.count == questions.count, Set(ids) == Set(questions.map(\.id)) else {
      lastOutcome = outcome(approved: 0, applied: 0, contested: 0, reason: .malformedAnswer)
      return context
    }
    let approvedIDs = Set(decisions.filter(\.approved).map(\.questionID))
    var marksOnly: [Int: LearnedAccents.Pair] = [:]
    if context.learnedAccents != nil {
      for question in questions {
        let heard = String(question.sentence[question.range])
        if AccentName.addsMarks(heard: heard, saved: question.word) {
          marksOnly[question.id] = .init(heard: heard, saved: question.word)
        }
      }
      let refused = marksOnly.filter { !approvedIDs.contains($0.key) }.values
      context.learnedAccents?.approved = Set(marksOnly.values).subtracting(refused)
    }
    let result = LearnedWordSpanApplier.apply(
      text: context.text, questions: questions.filter { marksOnly[$0.id] == nil },
      decisions: decisions.filter { marksOnly[$0.questionID] == nil },
      scoresComparable: checker.scoresAreComparable)
    lastOutcome = outcome(
      approved: approvedIDs.count, applied: result.applied,
      contested: result.contested, reason: nil)
    context.text = result.text
    return context
  }
}
