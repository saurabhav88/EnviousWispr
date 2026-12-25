import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #5537: a live take loads its bundled polish model after its words, once, inside the cleanup
/// budget, and only when that polish will ask it. The learned-word check never needs it (#5673).
/// When this fails, the user waits longer for the paste, or loses a learned fix to a slow load.
@MainActor
@Suite("The take's polish model load (#5537)", .tags(.productOutcome, .localParallel))
struct TakeModelLoadTests {
  private struct Approver: LearnedWordChecking {
    let armName = "test_ready"
    let scoresAreComparable = false
    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision]
    {
      questions.map { .init(questionID: $0.id, approved: true) }
    }
  }

  /// A bundled engine that records what it is asked, in order. It grants no polish.
  private final class LoadSpy: EGOneLeaseProviding {
    var events: [String] = []
    var endpoint: LocalPolishEndpoint?
    func loadForTake() async { events.append("load") }
    func memoryPauseMiss() async -> OutsideStopContext? { nil }
    func activeEndpoint() async -> LocalPolishEndpoint? { endpoint }
    func acquireLocalServerLease() async -> LocalPolishLeaseAdmission { .changing }
    func releaseLocalServerLease(_ lease: LocalPolishServerLease) async {}
    func beginPolishAttempt(takeID: String?) async -> LocalPolishAttempt {
      events.append("ask")
      return LocalPolishAttempt(
        admission: .changing, endpoint: nil, missedOutsideStop: nil, recoveryOutsideStop: nil)
    }
  }

  private let spoken = "The day toast regenerated my project."
  private let fixed = "The day Tuist regenerated my project."
  private let vocabulary = CorrectorVocabulary(
    terms: [
      .init(
        canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"],
        learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
    ], generation: 1)
  private let egOneSettings = RecordingSettingsSnapshot(
    backendType: .parakeet, backendSupportsLanguageDetection: false, languageMode: .locked("en"),
    wordCorrectionEnabled: true, fillerRemovalEnabled: false, emojiFormatterEnabled: false,
    spokenPunctuationEnabled: false, spokenPunctuationStartWords: nil,
    spokenPunctuationEnglishPeriodWord: nil, llmProvider: LLMProvider.egOne.rawValue,
    llmModel: "none", egOneSize: nil, s1Control: nil, englishSpelling: nil, casualModeEnabled: nil)

  private func steps(_ spy: LoadSpy) -> [any TextProcessingStep] {
    let learned = LearnedWordCheckStep()
    learned.wordCorrectionEnabled = true
    learned.correctorVocabulary = vocabulary
    learned.checker = {
      spy.events.append("check")
      return Approver()
    }
    let polish = LLMPolishStep(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, telemetry: .silent())
    polish.setPolish(provider: .egOne)
    polish.llmModel = LLMProvider.egOneModelName
    polish.egOneRuntime = spy
    return [learned, polish]
  }

  @Test("a live take checks its words, loads once and asks; a take with no polish loads nothing")
  func loadsOnlyForAPolish() async throws {
    let spy = LoadSpy()
    let runner = TextProcessingRunner(
      telemetry: .silent, recordTakeMemory: { spy.events.append("memory \($0)") })
    func events(_ text: String, takeID: String) async throws -> [String] {
      spy.events = []
      _ = try await runner.run(
        rawText: text, evidence: .locked("en"), targetAppName: nil, steps: steps(spy),
        takeID: takeID)
      return spy.events
    }
    #expect(
      try await events(spoken, takeID: "take-load") == ["check", "memory take-load", "load", "ask"])
    #expect(try await events("Run toast.", takeID: "take-short") == ["check"])
    // A text too long for the window is skipped whole, so the sleeping engine is not loaded.
    spy.endpoint = LocalPolishEndpoint(
      socketPath: "/t/1.sock", authToken: "t", contextTokens: 1_600)
    #expect(try await events(spoken, takeID: "take-long") == ["check", "ask"])
  }

  @Test("file import and recovery never ask the engine to load")
  func importAndRecoveryNeverLoad() async throws {
    let spy = LoadSpy()
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil,
      egOneRuntime: spy, learnedWordChecker: { Approver() })
    processor.applySettings(egOneSettings)
    processor.applyCustomWordsVocabulary(corrector: vocabulary, polish: .empty)
    #expect(await processor.process(rawText: spoken).text == fixed)
    #expect(spy.events == ["ask"])
    spy.events = []
    let importer = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, egOneRuntime: spy,
      learnedWordChecker: { Approver() })
    importer.freeze(settings: egOneSettings, vocabulary: vocabulary, cloudModelList: nil)
    #expect(try await importer.process(part: spoken).text == fixed)
    #expect(spy.events == ["ask"])
  }

  @Test("the load's time comes out of the polish budget")
  func loadTimeComesOutOfThePolishBudget() async throws {
    let spy = LoadSpy()
    let executor = FakeTimeoutExecutor(throwBelowSeconds: 0)
    var asked: [Double] = []
    let runner = TextProcessingRunner(
      telemetry: .silent,
      loadExecutor: { seconds, _ in
        asked.append(seconds)
        return .seconds(10)
      }, timeoutExecutor: executor.run)
    _ = try await runner.run(
      rawText: spoken, evidence: .locked("en"), targetAppName: nil,
      steps: Array(steps(spy).suffix(1)), takeID: "take-budget")
    #expect(asked == [15])
    #expect(executor.capturedBudgets == [5])
  }

  @Test("a load that uses the whole budget is an EG-1 timeout: basic text with its learned fix")
  func loadThatUsesTheWholeBudgetIsATimeout() async throws {
    let spy = LoadSpy()
    var skips: [String] = []
    let runner = TextProcessingRunner(
      telemetry: .init(
        captureError: { _, _, _, _, _, _ in }, recordPolishFailed: { _, _, _, _, _, _, _ in },
        recordPolishSkipped: { _, reason, _, _ in skips.append(reason) }),
      loadExecutor: { _, _ in nil }, timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run)
    let result = try await runner.run(
      rawText: spoken, evidence: .locked("en"), targetAppName: nil, steps: steps(spy),
      takeID: "take-gave-up")
    #expect(spy.events == ["check"])
    #expect(skips == ["local_polish_timeout"])
    #expect(result.polishError == nil)
    #expect(result.context.polishedText == nil)
    #expect(result.context.text == fixed)
  }
}
