import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline

// MARK: - KernelDictationDriverFactoryWhisperTests (epic #827, PR-5 Rung 4)
//
// Coverage for `KernelDictationDriverFactory.makeForWhisper(inputs:)` — the
// second-engine factory branch added in Rung 4. The branch ships
// production-unwired this rung (no App caller); these unit tests are the only
// runtime exercise of the WhisperKit factory path until Rung 5's App cutover.
//
// Council coverage review (GPT, 2026-05-27) asked that this file assert
// identity propagation through every backend-stamped consumer the assembler
// wires (polish step, heart-path telemetry emitter, lifecycle telemetry sink).
// The polish-step stamp is directly readable via `@testable` (the driver
// exposes `llmPolish` and the step exposes `backend`). The emitter and
// lifecycle sink are constructed inside the assembler's closure scope and held
// only via kernel + observer callbacks — exposing them for runtime inspection
// would require dropping `private` on their `backend` properties OR adding a
// `#if DEBUG`-only test entry point that returns the full assembled stack.
// Both options add production surface area for a test.
//
// Council intent (verify the shared assembler stamps every consumer correctly)
// is satisfied at source level by the strengthened `EngineIdentityFreezeTests
// .readerSitesUseAdapterIdentity` (Rung 4 raised the assertion from "at least
// one `adapter.engineIdentity` read in the factory file" to "at least three"
// — one per consumer: polish at :150, emitter at :160, sink at :231). Source-
// level enforcement is stronger than runtime inspection here because it
// catches a future refactor that moves any of the three reads to a different
// identity source.
//
// `#if DEBUG`-gated to match `KernelDictationDriverSurfaceTests`.

#if DEBUG

  @MainActor
  @Suite(.tags(.productOutcome)) struct KernelDictationDriverFactoryWhisperTests {

    // MARK: Helpers

    /// Construct via the real transcribe.cpp backend actor — lazy, does not
    /// load a model until `prepare()` runs. Factory does not call
    /// `prepare()` (warm-up is kernel-driven post-construction), so the
    /// backend stays `isReady == false` after factory return.
    private func makeDriver() -> KernelDictationDriver {
      let audio = FakeAudioCapture()
      let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(audioCapture: audio)
      let inputs = KernelDictationDriverFactory.WhisperInputs(
        audioCapture: audio,
        whisperBackend: LiveTranscribeCppWhisperBackend(
          driver: LiveWhisperExecutorDriver(), modelVariant: "q8_0", admittedModelPath: { nil }),
        languageDetector: LanguageDetector(),
        vadSignalSource: vad,
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: TranscriptStore()),
        keychainManager: KeychainManager(), localPolishers: .llamaForTests,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting,
        vendorDecodeOccupancy: VendorDecodeOccupancy(),
        whisperModelIdentity: nil, revealPatience: PasteRevealPatience(),
        snippetStartup: .alreadyReady)
      return KernelDictationDriverFactory.makeForWhisper(inputs: inputs)
    }

    // MARK: 1. Construction returns a Whisper-identity driver

    @Test("makeForWhisper returns a driver whose polish step is stamped .whisper")
    func makeForWhisperReturnsDriverWithWhisperIdentity() {
      let driver = makeDriver()
      // The assembler does `limbSteps.llmPolish.backend = adapter.engineIdentity.backendType`.
      // For the Whisper branch, `adapter.engineIdentity.backendType == .whisper`
      // (`WhisperEngineAdapter.engineIdentity` declares it). The polish stamp
      // is the directly observable proof that the assembler routed identity
      // correctly. (Emitter + lifecycle sink stamps covered transitively by
      // the strengthened freeze test — see file header.)
      #expect(driver.llmPolish.backend == .whisper)
    }

    // MARK: 2. Factory construction does not load the model

    @Test("makeForWhisper does not call backend.prepare() (factory is lazy)")
    func makeForWhisperDoesNotLoadModel() async {
      let backend = LiveTranscribeCppWhisperBackend(
          driver: LiveWhisperExecutorDriver(), modelVariant: "q8_0", admittedModelPath: { nil })
      let audio = FakeAudioCapture()
      let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(audioCapture: audio)
      let inputs = KernelDictationDriverFactory.WhisperInputs(
        audioCapture: audio,
        whisperBackend: backend,
        languageDetector: LanguageDetector(),
        vadSignalSource: vad,
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: TranscriptStore()),
        keychainManager: KeychainManager(), localPolishers: .llamaForTests,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting,
        vendorDecodeOccupancy: VendorDecodeOccupancy(),
        whisperModelIdentity: nil, revealPatience: PasteRevealPatience(),
        snippetStartup: .alreadyReady)
      _ = KernelDictationDriverFactory.makeForWhisper(inputs: inputs)
      // Factory construction is synchronous and pure — no warm-up dispatch.
      // Backend's `isReady` flips to true only after `prepare()` completes.
      // If a future refactor accidentally fires warm-up from inside the
      // factory, this assertion catches it.
      let isReady = await backend.isReady
      #expect(isReady == false)
    }

    // MARK: 3. The supplied connector factories reach the live polish step (#4473)

    /// #4473: the live driver's polish step uses the connector factory the composition root
    /// supplied for the selected bundled model, on that model's endpoint. When it is wrong, a
    /// dictation set to one bundled model is answered through the other model's connector or
    /// pastes unpolished text, silently. Rig: this file's real factory construction, with the
    /// driver's own polish step run once outside a recording.
    @Test(
      "the live driver polishes through the supplied factory of the selected bundled model",
      arguments: [LLMProvider.egOne, .s1Mini])
    func liveDriverUsesTheSuppliedFactory(provider: LLMProvider) async throws {
      let spy = LocalPolisherFactorySpy()
      let audio = FakeAudioCapture()
      let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(audioCapture: audio)
      let inputs = KernelDictationDriverFactory.WhisperInputs(
        audioCapture: audio,
        whisperBackend: LiveTranscribeCppWhisperBackend(
          driver: LiveWhisperExecutorDriver(), modelVariant: "q8_0", admittedModelPath: { nil }),
        languageDetector: LanguageDetector(),
        vadSignalSource: vad,
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: TranscriptStore()),
        keychainManager: KeychainManager(), localPolishers: spy.factories,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting,
        vendorDecodeOccupancy: VendorDecodeOccupancy(),
        whisperModelIdentity: nil,
        egOneRuntime: ReadyEGOneRuntime(), s1MiniRuntime: ReadyEGOneRuntime(),
        revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady)
      let driver = KernelDictationDriverFactory.makeForWhisper(inputs: inputs)
      driver.llmPolish.setPolish(provider: provider)
      driver.llmPolish.llmModel = LLMProvider.localModel(for: provider, ollamaModel: "") ?? ""

      let executor = FakeTimeoutExecutor(throwBelowSeconds: 0.0)
      let runner = TextProcessingRunner(telemetry: .silent, timeoutExecutor: executor.run)
      let result = try await runner.run(
        rawText: LocalPolisherFactorySpy.transcript, evidence: .locked("en"),
        targetAppName: nil, steps: [driver.llmPolish])
      #expect(result.polishError == nil)
      #expect(result.context.polishedText == LocalPolisherFactorySpy.answer(for: provider))
      spy.expectOnlyFactory(of: provider)
    }
  }

#endif
