import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

// MARK: - KernelFinalizationWiringMetadataPropagationTests (epic #827, PR-5 Rung 2A)
//
// Sentinel coverage for the protocol-typed `adapter.lastResult` read at
// `KernelFinalizationWiring.swift:156-158`. Drives the production `store`
// closure with a `FakeEngine` whose engine identity is `.whisper` and
// whose `lastResult` is seeded with deterministic metadata. A future
// refactor that re-narrows the `adapter:` parameter back to a concrete type
// fails to compile here (FakeEngine is not `ParakeetEngineAdapter`); a
// silent regression that bypassed the protocol getter would corrupt the
// metadata reads asserted below.

@MainActor
@Suite struct KernelFinalizationWiringMetadataPropagationTests {

  @Test("store closure reads ASR metadata + backend through the protocol existential")
  func metadataReadsThroughProtocol() async throws {
    let engine = FakeEngine(behavior: .batchSuccess(text: "hi"), clock: FakeClock())
    engine.engineIdentity = ASREngineIdentity(backendType: .whisper)
    engine.lastResult = ASRResult(
      text: "hi", language: "es", duration: 1.5, processingTime: 0.2,
      backendType: .whisper)

    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "hi"

    let saved = SavedTranscriptBox()
    let wiring = KernelFinalizationWiring(
      outcome: outcome,
      context: KernelSessionContext(),
      adapter: engine,
      steps: LimbSteps(
        snippetExpansion: SnippetExpansionStep(),
        wordCorrection: WordCorrectionStep(),
        learnedWordCheck: LearnedWordCheckStep(),
        fillerRemoval: FillerRemovalStep(),
        emojiFormatter: EmojiFormatterStep(),
        inverseTextNormalization: InverseTextNormalizationStep(),
        englishSpelling: EnglishSpellingStep(target: .text),
        llmPolish: LLMPolishStep(
          keychainManager: KeychainManager(), localPolishers: .llamaForTests),
        englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
        emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep()),
      textProcessingRunner: TextProcessingRunner(),
      save: { transcript, _ in saved.transcript = transcript; return nil },
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 1,
          outcome: .delivered(tier: .cgEvent, durationMs: 1))
      },
      pasteCompletionRegistry: nil,
      // #2146: absorbed, never the real clipboard.
      copyToClipboard: { _, _ in true })

    // #1230 — the kernel mints the id and threads it in so the saved History
    // entry's id equals the debug audio-archive folder name. Assert the closure
    // honors the passed id rather than defaulting a fresh UUID.
    let mintedID = UUID()
    try await wiring.store("hi", mintedID, .ordinary)

    let transcript = try #require(saved.transcript)
    #expect(transcript.id == mintedID)
    #expect(transcript.language == "es")
    #expect(transcript.duration == 1.5)
    #expect(transcript.processingTime == 0.2)
    #expect(transcript.backendType == .whisper)
    #expect(outcome.transcript?.language == "es")
  }
}

@MainActor
private final class SavedTranscriptBox {
  var transcript: Transcript?
}
