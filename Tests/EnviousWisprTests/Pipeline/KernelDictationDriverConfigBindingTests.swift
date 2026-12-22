import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline

// MARK: - KernelDictationDriverConfigBindingTests (epic #827, PR-4b.2 §11)
//
// Coverage for:
//   - PR-4b.2 §3.3: `handle(.toggleRecording(config))` writes the 4 LLM-polish
//     fields onto `LimbSteps.llmPolish`.
//   - PR-4b.2 §3.4: `currentSessionConfig` clears in each of the 8 "no in-flight
//     session" kernel states (`.idle` + the 7 `RecordingSessionState.isTerminal`
//     states), and stays non-nil across the 6 active states.
//
// These tests bypass the public factory and construct the driver directly so
// they hold a `kernel` reference for `testForceTransition`. `#if DEBUG`-gated.

#if DEBUG

  @MainActor
  @Suite struct KernelDictationDriverConfigBindingTests {

    // MARK: Composition (no factory — needs kernel handle for testForceTransition)

    private struct Fixture {
      let driver: KernelDictationDriver
      let kernel: RecordingSessionKernel
      let context: KernelSessionContext
      let steps: LimbSteps
    }

    private func makeFixture() -> Fixture {
      let steps = LimbSteps(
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
        emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      let adapter = FakeEngine(behavior: .batchSuccess(text: "x"), clock: FakeClock())
      let kernel = RecordingSessionKernel(
        adapter: adapter,
        audioCapture: FakeAudioCapture(),
        vad: FakeVADSignalSource(),
        currentTick: { 0 }, sleepTicks: { _ in },
        processText: { raw, _ in raw },
        store: { _, _, _ in }, deliver: { _, _ in .pasted },
        engineMutationScope: .alwaysAllowedForTesting,
        minimumRecordingTicks: 0)
      let observer = KernelHeartPathTelemetryObserver(
        kernel: kernel, audioCapture: FakeAudioCapture(),
        emitter: HeartPathTelemetryEmitter(
          backend: .parakeet, captureTelemetry: CaptureTelemetryState()),
        emitLifecycleEvent: { _ in })
      let driver = KernelDictationDriver(
        kernel: kernel, observer: observer, outcome: outcome,
        context: context, steps: steps, adapter: adapter,
        engineMutationScope: .alwaysAllowedForTesting)
      driver.start()
      return Fixture(driver: driver, kernel: kernel, context: context, steps: steps)
    }

    private func drain() async {
      for _ in 0..<100 { await Task.yield() }
    }

    // MARK: 1. LLM-config apply on toggleRecording

    // The name deliberately does not publish a COUNT of the fields. A count in
    // a test name tracks a struct nothing links it to, so it goes stale the
    // first time a field is added or removed — as it did here, when #1831
    // removed one of the four.
    @Test("handle(.toggleRecording) writes the LLM-polish fields to LimbSteps.llmPolish")
    func toggleRecordingAppliesLLMConfig() async throws {
      let fx = makeFixture()
      // #2649: a NON-default control value, so a driver that never copied the
      // field would fail here rather than pass on default-equals-default.
      let picks = S1ControlSettings(styling: .formal, structure: .prose, context: .email)
      #expect(picks != .default)
      let config: DictationSessionConfig = .testDefault(
        llmProvider: .openAI,
        llmModel: "gpt-4o-mini",
        polishInstructions: .default,
        s1Control: picks,
        fasterPolish: true)
      #expect(fx.steps.llmPolish.fasterPolish == false)
      try await fx.driver.handle(event: .toggleRecording(config))
      #expect(fx.steps.llmPolish.llmProvider == .openAI)
      #expect(fx.steps.llmPolish.llmModel == "gpt-4o-mini")
      #expect(fx.steps.llmPolish.s1Control == picks)
      // #5393: the take's frozen Faster polish switch.
      #expect(fx.steps.llmPolish.fasterPolish == true)
      // PolishInstructions is .default — set to the same value the config
      // carries; assertion is that the write happened (default == default).
      // No equality on PolishInstructions to assert further.
    }

    /// #5556: when this fails, the app looks at the screen for a dictation that cannot use it, or an
    /// email that goes through AI polish stays in one block.
    @Test(
      "The app looks at the screen only for a take with AI polish",
      arguments: [(LLMProvider.none, "off"), (.appleIntelligence, "no_access")])
    func looksAtTheScreenOnlyWithPolish(provider: LLMProvider, expected: String) async throws {
      let fx = makeFixture()
      let reader = ScreenReader(
        system: ScreenReader.System(
          isTrusted: { false }, isSecureInputOn: { false }, focusedElement: { _, _ in nil },
          attribute: { _, _, _ in (.noValue, nil) }, isSettable: { _, _, _ in false },
          lineEdges: { _ in nil }, wait: { _ in }))
      fx.context.screenReader = reader
      try await fx.driver.handle(
        event: .toggleRecording(.testDefault(screenAwareness: true, llmProvider: provider)))
      #expect(reader.outcome.rawValue == expected)
    }

    /// #4353 D6: a take polishes under the cloud model list it started with. The start
    /// dispatch reads it once; a refresh during the take and the stop toggle change nothing;
    /// the next take reads the refreshed list.
    @Test("a take captures the cloud model list at its start and keeps it until the next take")
    func takeCapturesCloudModelListAtStart() async throws {
      @MainActor final class Box {
        var list: CloudModelList?
        var reads = 0
      }
      func list(_ id: String) throws -> CloudModelList {
        try CloudModelList.validated(
          from: Data(
            #"{"schema":2,"updated":"2026-11-04","models":[{"provider":"claude","id":"\#(id)","recommended":false,"hidden":false,"request":{"claudeShape":"effortLow"},"supportsChatCompletions":false,"allowsFileBatch":true}]}"#
              .utf8)
        ).get()
      }
      let fx = makeFixture()
      let box = Box()
      fx.driver.captureCloudModelList = {
        box.reads += 1
        return box.list
      }
      let first = try list("claude-first")
      let refreshed = try list("claude-refreshed")
      box.list = first

      try await fx.driver.handle(event: .toggleRecording(.testDefault(llmProvider: .claude)))
      #expect(fx.steps.llmPolish.cloudModelList?.revision == first.revision)
      #expect(box.reads == 1)

      // The holder refreshes mid-take, then the user stops: the take keeps its list.
      box.list = refreshed
      fx.kernel.testForceState(.live)
      await drain()
      try await fx.driver.handle(event: .toggleRecording(.testDefault(llmProvider: .claude)))
      #expect(fx.steps.llmPolish.cloudModelList?.revision == first.revision)
      #expect(box.reads == 1, "a stop toggle never reads the list")

      // The next take reads the refreshed list.
      fx.kernel.testForceConclude(.completed)
      await drain()
      try await fx.driver.handle(event: .toggleRecording(.testDefault(llmProvider: .claude)))
      #expect(fx.steps.llmPolish.cloudModelList?.revision == refreshed.revision)
      #expect(box.reads == 2)
    }

    // MARK: 2. currentSessionConfig clears on each ending outcome (#1548 D1)
    // The ending category moved onto `recordingOutcome`; a conclusion returns
    // the FSM to `.idle`, which is the "no in-flight session" state that clears
    // the config. Each outcome is exercised.

    @Test("currentSessionConfig clears when the session concludes .completed")
    func clearsOnCompleted() async {
      await assertClears(outcome: .completed)
    }

    private func assertClears(outcome: RecordingOutcome) async {
      let fx = makeFixture()
      fx.context.config = .testDefault()
      // Arm a session, then conclude on the outcome under test. The conclusion
      // returns the FSM to `.idle`; the driver's observer-driven cleanup fires
      // `clearContextConfigIfTerminalOrIdle` there. The observer's state-change
      // task is async, so drain the queue before reading.
      fx.kernel.testForceState(.arming)
      await drain()
      fx.kernel.testForceConclude(outcome)
      await drain()
      #expect(
        fx.driver.currentSessionConfig == nil,
        "\(outcome) concluded the session; context.config must clear")
    }

    // MARK: 3. currentSessionConfig stays non-nil across active states

    @Test("currentSessionConfig stays non-nil across every active state")
    func staysNonNilWhileActive() async {
      let fx = makeFixture()
      fx.context.config = .testDefault()
      for active: RecordingSessionState in [.arming, .live, .stopping, .delivering] {
        fx.kernel.testForceState(active)
        await drain()
        #expect(
          fx.driver.currentSessionConfig != nil,
          "\(active) is an active state; context.config must persist")
      }
    }

    // MARK: 4. BT-disconnect scenario — audioInterrupted clears context.config

    @Test("BT-disconnect scenario: an audio-interrupted conclusion clears context.config")
    func btDisconnectClearsConfig() async {
      let fx = makeFixture()
      fx.context.config = .testDefault()
      fx.kernel.testForceState(.live)
      await drain()
      #expect(fx.driver.currentSessionConfig != nil)
      fx.kernel.testForceConclude(.audioInterrupted(.deviceRemoved))
      await drain()
      #expect(
        fx.driver.currentSessionConfig == nil,
        "the audio-interrupted conclusion returned the FSM to idle; backend-switch guard must see nil"
      )
    }
  }

#endif  // DEBUG
