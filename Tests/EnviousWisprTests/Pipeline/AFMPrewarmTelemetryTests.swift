import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #3195 PR B: `afm_prewarm` rides `llm.polish_completed` for a completed live Apple
/// polish, and nowhere else. When these fail, the field report on whether the key-up
/// session was used is missing, or it lands on rows it does not describe.
@MainActor
@Suite("afm_prewarm on llm.polish_completed (#3195)", .tags(.observabilityContract), .serialized)
struct AFMPrewarmTelemetryTests {

  #if DEBUG
    final class Box: @unchecked Sendable { var event: CapturedTelemetryEvent? }

    private static func transcript(provider: String, polished: String?)
      -> EnviousWisprCore.Transcript
    {
      EnviousWisprCore.Transcript(
        text: "hello there friend",
        polishedText: polished,
        llmProvider: provider,
        llmModel: "m",
        metrics: ExecutionMetrics(
          asrLatencySeconds: 0.2, llmLatencySeconds: 0.6, pasteTier: "cgevent",
          pasteLatencyMs: 5, e2eSeconds: 1.0))
    }

    private func polishCompleted(
      _ t: EnviousWisprCore.Transcript, takeID: String?, afmPrewarm: String?
    ) -> CapturedTelemetryEvent? {
      let box = Box()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { @Sendable event in
        MainActor.assumeIsolated {
          if event.name == "llm.polish_completed" { box.event = event }
        }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }
      TelemetryService.shared.reportDictationCompleted(
        transcript: t, inputMode: "ptt", model: nil, takeID: takeID, afmPrewarm: afmPrewarm)
      return box.event
    }

    @Test(
      "a completed Apple polish carries the outcome it was given",
      arguments: ["hit", "miss_key", "none"])
    func appleSuccessCarriesTheOutcome(value: String) throws {
      let event = try #require(
        polishCompleted(
          Self.transcript(provider: "appleIntelligence", polished: "Hello there, friend."),
          takeID: "take-1", afmPrewarm: value))
      #expect(event.stringProps["result"] == "success")
      #expect(event.stringProps["afm_prewarm"] == value)
      #expect(event.stringProps["take_id"] == "take-1")
    }

    @Test("a skipped Apple polish, another provider, or no take never carries it")
    func absentOutsideACompletedLiveApplePolish() throws {
      let skipped = try #require(
        polishCompleted(
          Self.transcript(provider: "appleIntelligence", polished: nil),
          takeID: "take-1", afmPrewarm: "hit"))
      #expect(skipped.stringProps["result"] == "skipped")
      #expect(skipped.stringProps["afm_prewarm"] == nil)

      let other = try #require(
        polishCompleted(
          Self.transcript(provider: "egOne", polished: "Hello there, friend."),
          takeID: "take-1", afmPrewarm: "hit"))
      #expect(other.stringProps["afm_prewarm"] == nil)

      let noTake = try #require(
        polishCompleted(
          Self.transcript(provider: "appleIntelligence", polished: "Hello there, friend."),
          takeID: nil, afmPrewarm: "hit"))
      #expect(noTake.stringProps["afm_prewarm"] == nil)
    }
  #endif
}

#if canImport(FoundationModels)
  import FoundationModels

  private func appleModelAvailable() -> Bool {
    guard #available(macOS 26.0, *) else { return false }
    return SystemLanguageModel.default.availability == .available
  }

  /// The finalization chain end to end short of the kernel (#3195, #5069, #5092): a session
  /// prepared for the take is claimed by the step and its outcome lands on the finalization
  /// outcome under that take, driven deterministically in the everyday lane plus the real
  /// connector handoff in the opt-in real-boundary lane.
  @MainActor
  @Suite(
    "afm_prewarm through the real finalization chain (#3195)", .tags(.productOutcome),
    .serialized)
  struct AFMPrewarmFinalizationChainTests {
    private func waitForPrewarm(
      _ stream: AsyncStream<String>, takeID: String, timeoutSeconds: Double = 5
    ) async -> Bool {
      // deadline-fallback: fail fast when a prewarm signal never arrives
      await withDeadline(seconds: timeoutSeconds) {
        for await id in stream where id == takeID { return true }
        return false
      } ?? false
    }

    private func makePolishStep() -> LLMPolishStep {
      let polish = LLMPolishStep(
        keychainManager: KeychainManager(), localPolishers: .llamaForTests, telemetry: .silent())
      polish.setPolish(provider: .appleIntelligence)
      polish.llmModel = "apple-intelligence"
      polish.prepareAFMSession = { _ in "prepared-session" }
      polish.polishClaimedAFMSessionForTesting = { _, claimed in
        let cleaned = LLMResult(
          polishedText: "So the invoice is still open, I think, and I was going to send it today.")
        return (cleaned, (claimed as? String) == "prepared-session" ? .hit : .none)
      }
      polish.appleDeadlineExecutor = { _, operation in await operation() }
      return polish
    }

    private func wiring(
      _ outcome: KernelFinalizationOutcome, polish: LLMPolishStep, takeID: String
    ) -> KernelFinalizationWiring {
      let telemetry = KernelTelemetryState()
      telemetry.resetForNewSession(takeID: takeID, polishEnabled: true)
      return KernelFinalizationWiring(
        outcome: outcome,
        context: KernelSessionContext(),
        adapter: FakeEngine(behavior: .batchSuccess(text: "hi"), clock: FakeClock()),
        steps: LimbSteps(
          snippetExpansion: SnippetExpansionStep(),
          wordCorrection: WordCorrectionStep(),
          learnedWordCheck: LearnedWordCheckStep(),
          fillerRemoval: FillerRemovalStep(),
          emojiFormatter: EmojiFormatterStep(),
          inverseTextNormalization: InverseTextNormalizationStep(deadlines: .unbounded),
          englishSpelling: EnglishSpellingStep(target: .text),
          llmPolish: polish,
          englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
          emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep()),
        textProcessingRunner: TextProcessingRunner(
          telemetry: .silent, timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
        save: { _, _ in nil },
        deliverPaste: { _ in
          PasteDeliveryResult(
            tier: .cgEvent, durationMs: 1, outcome: .delivered(tier: .cgEvent, durationMs: 1))
        },
        pasteCompletionRegistry: nil,
        telemetryState: telemetry,
        copyToClipboard: { _, _ in true })
    }

    private let raw = "so the invoice is still open I think and I was going to send it today"

    @Test("a session prepared for this take is used, and the outcome carries the take")
    func preparedTakeHits() async throws {
      let polish = makePolishStep()
      let resolved = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(8))
      defer { resolved.continuation.finish() }
      polish.onAFMPrewarmResolvedForTesting = { resolved.continuation.yield($0) }
      polish.beginAFMPrewarm(takeID: "take-live", expectedDetectedLanguage: nil)
      try #require(await waitForPrewarm(resolved.stream, takeID: "take-live"))
      let outcome = KernelFinalizationOutcome()
      _ = try await wiring(outcome, polish: polish, takeID: "take-live").processText(raw) {}
      #expect(outcome.afmPrewarmOutcome == .hit)
      #expect(outcome.afmPrewarmTakeID == "take-live")
    }

    @Test("without a prepared session the outcome is none")
    func nothingPreparedIsNone() async throws {
      let polish = makePolishStep()
      let outcome = KernelFinalizationOutcome()
      _ = try await wiring(outcome, polish: polish, takeID: "take-live").processText(raw) {}
      #expect(outcome.afmPrewarmOutcome == AppleIntelligenceConnector.AFMPrewarmOutcome.none)
      #expect(outcome.afmPrewarmTakeID == "take-live")
    }

    @Test("the prewarm waiter gives up at its deadline when no signal arrives")
    func prewarmWaiterDeadlineControl() async {
      let resolved = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(8))
      defer { resolved.continuation.finish() }
      let arrived = await waitForPrewarm(resolved.stream, takeID: "never-sent", timeoutSeconds: 0.01)
      #expect(arrived == false)
    }

    @Test(
      "the real Apple connector handoff uses the step's prepared session",
      .tags(.realBoundary), .realBoundaryRun,
      .enabled(if: appleModelAvailable(), "needs the on-device Apple model"))
    func realConnectorHandoffHits() async throws {
      let polish = LLMPolishStep(
        keychainManager: KeychainManager(), localPolishers: .llamaForTests, telemetry: .silent())
      polish.setPolish(provider: .appleIntelligence)
      polish.llmModel = "apple-intelligence"
      polish.appleDeadlineSecondsForTesting = 30
      let resolved = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(8))
      defer { resolved.continuation.finish() }
      polish.onAFMPrewarmResolvedForTesting = { resolved.continuation.yield($0) }
      polish.beginAFMPrewarm(takeID: "take-live", expectedDetectedLanguage: nil)
      try #require(await waitForPrewarm(resolved.stream, takeID: "take-live", timeoutSeconds: 30))
      let outcome = KernelFinalizationOutcome()
      _ = try await wiring(outcome, polish: polish, takeID: "take-live").processText(raw) {}
      #expect(outcome.afmPrewarmOutcome == .hit)
      #expect(outcome.afmPrewarmTakeID == "take-live")
    }
  }
#endif
