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
/// #5716: in an English take, a place that only gains a name's letter marks (`AccentName.isSure`)
/// is approved here and not asked, unless it is part of an address.
///
/// A limb, never the heart path: a model that did not load, throws, answers
/// late (`answerDeadline`) or returns malformed decisions changes only those
/// accent places, with a closed `fallbackReason`. A model that did not load
/// changes nothing. Plan:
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
    /// #5716: accent places among `applied`.
    public var accentApplied = 0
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
      accentNames: DictationLanguageResolver.readsAsEnglish(
        language: context.language, learnLanguage: context.learnLanguage))
  }

  /// The most text of one take that the address reader gets, in characters of the sentences. It
  /// reads each one twice, about 15 microseconds a character, before the model's deadline starts.
  private nonisolated static let maxAddressCharacters = 2000

  /// #5716: the accent places that are not part of an email or web address, a handle or a file
  /// name. The address reader answers: it reads the sentence as heard and with the marks at this
  /// one place. A sentence that can hold none of those is not read. A place past the limit stays
  /// as heard.
  @concurrent private nonisolated static func outsideAddresses(
    _ places: [LearnedWordCheckQuestion], savedAddresses: Set<String>
  ) async -> [Int] {
    let normalizer = InverseTextNormalizer()
    var charactersLeft = maxAddressCharacters
    return places.filter { place in
      let text = place.sentence
      let range = LearnedWordCandidates.sentenceRange(in: text, around: place.range)
      let heard = String(text[range])
      let lower = heard.lowercased()
      guard
        lower.contains(where: { "@#_/\\".contains($0) })
          || lower.range(of: #"\.[\p{L}\p{N}]"#, options: .regularExpression) != nil
          || ["dot", "underscore", "slash", "hashtag"].contains(where: lower.contains)
      else { return true }
      charactersLeft -= heard.count
      guard charactersLeft >= 0 else { return false }
      let marked =
        String(text[range.lowerBound..<place.range.lowerBound]) + place.word
        + String(text[place.range.upperBound..<range.upperBound])
      // Spoken symbols are written here whatever the user's switch says: "Jose underscore 7" is a
      // handle either way.
      let asHeard = normalizer.normalize(
        heard, spokenPunctuation: true, savedAddresses: savedAddresses)
      let asMarked = normalizer.normalize(
        marked, spokenPunctuation: true, savedAddresses: savedAddresses)
      guard AccentName.unmarked(asHeard) == AccentName.unmarked(asMarked) else { return false }
      // A symbol before a letter or digit of the same token makes the name part of it.
      return !asMarked.split(whereSeparator: \.isWhitespace).contains { token in
        place.word.split(whereSeparator: \.isWhitespace).contains {
          token.range(of: $0, options: .caseInsensitive) != nil
        }
          && token.range(of: #"[@#._/\\][\p{L}\p{N}]"#, options: .regularExpression) != nil
      }
    }.map(\.id)
  }

  /// Runner cap. A checker answer that arrives later is discarded by the
  /// runner and the text continues unchanged. The dictionary model answers a
  /// question in about 4 ms on an M1 (#5673); the rest is room for its load.
  public var maxDuration: Duration { .milliseconds(1500) }

  /// The step's OWN answer deadline, inside `maxDuration`. The runner's
  /// `withThrowingTimeout` cancels on its cap but its task group still waits for
  /// the cancelled child, so a checker that ignores cancellation could hold the
  /// take past the cap (Codex PR-3 review). The step instead races the checker
  /// against this clock and goes on without its answers the moment it passes
  /// (only accent places change then, #5716), never awaiting the late checker.
  var answerDeadline: Duration = .milliseconds(1200)

  public func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    guard context.fixLearnedWords else { return context }
    let checker = self.checker()
    // #5716: true when only accent places were found, so no model was asked.
    var modelNotNeeded = false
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
              checkerIdentity: modelNotNeeded ? nil : checker?.identity,
              checkerStatus: checker == nil ? "no_checker" : modelNotNeeded ? "not_needed" : "ran",
              accentApplied: outcome.accentApplied))
        }
        Task {
          await AppLogger.shared.log(
            "LearnedWordCheck: flagged=\(outcome.flagged) approved=\(outcome.approved) applied=\(outcome.applied) contested=\(outcome.contested) latency_ms=\(outcome.latencyMs) arm=\(outcome.arm) reason=\(outcome.fallbackReason?.rawValue ?? "none") composed=\(outcome.composed) truncated=\(outcome.truncated) candidate_ms=\(outcome.candidateMs) accent=\(outcome.accentApplied)",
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
    let sure =
      search.accentIDs.isEmpty
      ? []
      : await Self.outsideAddresses(
        questions.filter { search.accentIDs.contains($0.id) },
        savedAddresses: context.savedAddresses)
    var decisions = sure.map { LearnedWordCheckDecision(questionID: $0, approved: true) }
    let asked = questions.filter { !search.accentIDs.contains($0.id) }
    var fallback: Outcome.FallbackReason?
    if asked.isEmpty {
      modelNotNeeded = true
    } else {
      switch await BoundedWordCheck.decide(checker, asked, within: answerDeadline) {
      case .decided(let answer):
        // One decision per question, by id, or the answer is not trusted at all.
        let ids = answer.map(\.questionID)
        if ids.count == asked.count, Set(ids) == Set(asked.map(\.id)) {
          decisions += answer
        } else {
          fallback = .malformedAnswer
        }
      case .late, .cancelled: fallback = .deadline
      case .failed: fallback = .checkerError
      }
    }
    let result = LearnedWordSpanApplier.apply(
      text: context.text, questions: questions, decisions: decisions,
      scoresComparable: checker.scoresAreComparable)
    var finished = outcome(
      approved: decisions.filter(\.approved).count, applied: result.applied,
      contested: result.contested, reason: fallback)
    finished.accentApplied = result.appliedIDs.intersection(sure).count
    lastOutcome = finished
    var updated = context
    updated.text = result.text
    return updated
  }
}
