import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #3438 chunk 4. A take's AI polish setup is frozen when the take starts, carried through the
/// real finalization step, and handed back once after the take concludes. When this fails, a
/// card or warning is raised by another take, by a stale setup, twice, or never.
@MainActor
@Suite(
  "A take's polish outcome is frozen, carried and handed back once (#3438)", .tags(.productOutcome, .localParallel))
struct PolishTakeOutcomeCarryTests {

  @MainActor
  final class HookLog {
    var freezes = 0
    var frozen: PolishSetupTakeContext?
    var classified: [(PolishSetupEvidence, PolishSetupTakeContext)] = []
    var answer: PolishSetupProblemTag?
    var recorded: [(String, PolishSetupProblemTag)] = []
    var ingested: [PolishTakeOutcome] = []
    /// #5005: the held translation warning handed on with each outcome.
    var translations: [SetupCardTranslationNotice?] = []
    var writtenWarnings: [String] = []

    var hooks: PolishSetupTakeHooks {
      PolishSetupTakeHooks(
        freeze: {
          self.freezes += 1
          return self.frozen
        },
        classify: {
          self.classified.append(($0, $1))
          return self.answer
        },
        recordTerminalProblem: { self.recorded.append(($0, $1)) },
        ingest: { outcome, _, translation in
          self.ingested.append(outcome)
          self.translations.append(translation)
        })
    }
  }

  private static func steps(
    polish: LLMPolishStep = LLMPolishStep(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
  )
    -> LimbSteps
  {
    LimbSteps(
      snippetExpansion: SnippetExpansionStep(),
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: polish,
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
  }

  private struct Driver {
    let driver: KernelDictationDriver
    let context: KernelSessionContext
  }

  private static func driver() -> Driver {
    let context = KernelSessionContext()
    let adapter = FakeEngine(behavior: .batchSuccess(text: "x"), clock: FakeClock())
    let kernel = RecordingSessionKernel(
      adapter: adapter, audioCapture: FakeAudioCapture(), vad: FakeVADSignalSource(),
      currentTick: { 0 }, sleepTicks: { _ in },
      processText: { raw, _ in raw },
      store: { _, _, _ in }, deliver: { _, _ in .pasted },
      engineMutationScope: .alwaysAllowedForTesting, minimumRecordingTicks: 0)
    let observer = KernelHeartPathTelemetryObserver(
      kernel: kernel, audioCapture: FakeAudioCapture(),
      emitter: HeartPathTelemetryEmitter(
        backend: .parakeet, captureTelemetry: CaptureTelemetryState()),
      emitLifecycleEvent: { _ in })
    let driver = KernelDictationDriver(
      kernel: kernel, observer: observer, outcome: KernelFinalizationOutcome(),
      context: context, steps: steps(), adapter: adapter,
      engineMutationScope: .alwaysAllowedForTesting)
    driver.start()
    return Driver(driver: driver, context: context)
  }

  private static let openAITake = PolishSetupTakeContext(
    provider: .openAI, model: "gpt-4o-mini", configurationRevision: 4, episode: 2)

  // MARK: - Frozen at the take's start

  @Test("the start freezes the setup beside the config, only when it names the same model")
  func freezesAtStart() async throws {
    let matching = Self.driver()
    let log = HookLog()
    log.frozen = Self.openAITake
    matching.driver.polishSetupHooks = log.hooks
    try await matching.driver.handle(
      event: .toggleRecording(.testDefault(llmProvider: .openAI, llmModel: "gpt-4o-mini")))
    #expect(log.freezes == 1)
    #expect(matching.context.polishSetupContext == Self.openAITake)
    #expect(matching.context.polishSetupHooks != nil)

    // The setup moved between the config and the freeze: freeze nothing rather than lie.
    let moved = Self.driver()
    let movedLog = HookLog()
    movedLog.frozen = Self.openAITake
    moved.driver.polishSetupHooks = movedLog.hooks
    try await moved.driver.handle(
      event: .toggleRecording(.testDefault(llmProvider: .openAI, llmModel: "gpt-5-mini")))
    #expect(moved.context.polishSetupContext == nil)

    // No warning owner wired: nothing is frozen.
    let unwired = Self.driver()
    try await unwired.driver.handle(
      event: .toggleRecording(.testDefault(llmProvider: .openAI, llmModel: "gpt-4o-mini")))
    #expect(unwired.context.polishSetupContext == nil)
  }

  // MARK: - Carried through the real finalization step

  private struct MissingKeyPolisher: TranscriptPolisher {
    func polish(
      text: String, instructions: PolishInstructions, config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      throw LLMError.classified(.apiKeyMissing)
    }
  }

  private static func wiring(
    _ outcome: KernelFinalizationOutcome, context: KernelSessionContext, takeID: String
  ) -> KernelFinalizationWiring {
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .openAI)
    polish.llmModel = "gpt-4o-mini"
    polish.makePolisher = { _, _, _, _ in MissingKeyPolisher() }
    let telemetry = KernelTelemetryState()
    telemetry.resetForNewSession(takeID: takeID, polishEnabled: true)
    return KernelFinalizationWiring(
      outcome: outcome, context: context,
      adapter: FakeEngine(behavior: .batchSuccess(text: "hi"), clock: FakeClock()),
      steps: steps(polish: polish),
      textProcessingRunner: TextProcessingRunner(
        timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0.0).run),
      save: { _, _ in nil },
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 1, outcome: .delivered(tier: .cgEvent, durationMs: 1))
      },
      pasteCompletionRegistry: nil, telemetryState: telemetry, copyToClipboard: { _, _ in true })
  }

  private let raw = "so the invoice is still open I think and I was going to send it today"

  @Test("the finalization step classifies under the frozen setup and keeps the take's own ID")
  func carriedThroughFinalization() async throws {
    let log = HookLog()
    log.answer = .cloudKeyMissing
    let context = KernelSessionContext()
    context.config = .testDefault(llmProvider: .openAI, llmModel: "gpt-4o-mini")
    context.polishSetupContext = Self.openAITake
    context.polishSetupHooks = log.hooks
    let outcome = KernelFinalizationOutcome()
    let text = try await Self.wiring(outcome, context: context, takeID: "take-live")
      .processText(raw) {}

    let polish = try #require(outcome.polishTakeOutcome)
    #expect(polish.takeID == "take-live")
    #expect(polish.context == Self.openAITake)
    #expect(polish.evidence == .cloudKeyMissing)
    #expect(polish.setupProblem == .cloudKeyMissing)
    #expect(log.classified.count == 1)
    #expect(log.classified.first?.1 == Self.openAITake, "judged for the FROZEN setup")
    #expect(log.recorded.count == 1)
    #expect(log.recorded.first?.0 == "take-live")
    // The text that ships and the notice are today's.
    #expect(text.isEmpty == false)
    #expect(outcome.polishNotice?.leadIn == .skipped)
  }

  @Test("no frozen setup or no hooks: nothing is classified, recorded or carried")
  func nothingWithoutAFrozenSetup() async throws {
    let log = HookLog()
    log.answer = .cloudKeyMissing
    let context = KernelSessionContext()
    context.config = .testDefault(llmProvider: .openAI, llmModel: "gpt-4o-mini")
    context.polishSetupHooks = log.hooks
    let outcome = KernelFinalizationOutcome()
    _ = try await Self.wiring(outcome, context: context, takeID: "take-live").processText(raw) {}
    #expect(outcome.polishTakeOutcome == nil)
    #expect(log.classified.isEmpty)
    #expect(log.recorded.isEmpty)
    #expect(
      KernelFinalizationWiring.polishSetupProbe(
        takeID: nil, context: Self.openAITake, hooks: log.hooks) == nil)
  }

  // MARK: - #3988: an engine stopped from outside the app

  /// A bundled engine that is restarting after an outside stop: admission is
  /// refused and its one observation names the stop.
  @MainActor
  final class RestartingEngine: EGOneLeaseProviding {
    var missed: OutsideStopContext?
    var recovery: OutsideStopContext?
    private(set) var attempts: [String?] = []
    init(missed: OutsideStopContext?, recovery: OutsideStopContext?) {
      self.missed = missed
      self.recovery = recovery
    }
    func loadForTake() async {}
    func memoryPauseMiss() async -> OutsideStopContext? { nil }
    func activeEndpoint() async -> LocalPolishEndpoint? { nil }
    func acquireLocalServerLease() async -> LocalPolishLeaseAdmission { .changing }
    func releaseLocalServerLease(_ lease: LocalPolishServerLease) async {}
    func beginPolishAttempt(takeID: String?) async -> LocalPolishAttempt {
      attempts.append(takeID)
      return LocalPolishAttempt(
        admission: .changing, endpoint: nil, missedOutsideStop: missed,
        recoveryOutsideStop: recovery)
    }
  }

  private static let egOneTake = PolishSetupTakeContext(
    provider: .egOne, model: LLMProvider.egOneModelName, configurationRevision: 9, episode: nil)
  private static let stop = OutsideStopContext(provider: .egOne, generation: 4, memoryPressure: .warning)

  private static func runEGOne(
    _ engine: RestartingEngine, text: String
  ) async throws -> PolishTakeOutcome? {
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: .egOne)
    step.llmModel = LLMProvider.egOneModelName
    step.egOneRuntime = engine
    let probe = PolishSetupTakeProbe(
      takeID: "take-stopped", context: egOneTake, classify: { _ in nil },
      recordTerminalProblem: { _, _ in }, now: { .now })
    let runner = TextProcessingRunner(
      telemetry: .init(
        captureError: { _, _, _, _, _, _ in }, recordPolishFailed: { _, _, _, _, _, _, _ in },
        recordPolishSkipped: { _, _, _, _ in }),
      timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0.0).run)
    return try await runner.run(
      rawText: text, evidence: .locked("en"), targetAppName: nil, steps: [step],
      polishSetup: probe, takeID: "take-stopped"
    ).polishTakeOutcome
  }

  @Test("a take refused while the engine restarts carries the stop it met, frozen at the miss")
  func admissionMissCarriesTheStop() async throws {
    let engine = RestartingEngine(missed: Self.stop, recovery: Self.stop)
    let outcome = try #require(try await Self.runEGOne(engine, text: raw))
    #expect(outcome.result == .skippedSilently)
    #expect(outcome.evidence == .localEngineNotReady)
    #expect(outcome.outsideStopMiss == Self.stop)
    #expect(outcome.outsideStopRecovery == Self.stop)
    #expect(engine.attempts == ["take-stopped"], "one decision, for the live take")
  }

  @Test("the miss keeps the wall-clock time it happened, even if the clock moves before settlement")
  func missTimeIsStampedAtTheMiss() async throws {
    let engine = RestartingEngine(missed: Self.stop, recovery: Self.stop)
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: .egOne)
    step.llmModel = LLMProvider.egOneModelName
    step.egOneRuntime = engine
    var wall = Date(timeIntervalSince1970: 1_800_000_000)
    let missTime = wall
    step.wallNow = { wall }
    let runner = TextProcessingRunner(
      telemetry: .init(
        captureError: { _, _, _, _, _, _ in }, recordPolishFailed: { _, _, _, _, _, _, _ in },
        recordPolishSkipped: { _, _, _, _ in }),
      timeoutExecutor: { _, operation in
        do {
          return try await operation()
        } catch {
          // Between the miss and settlement, someone sets the clock an hour forward.
          wall = wall.addingTimeInterval(3600)
          throw error
        }
      })
    let probe = PolishSetupTakeProbe(
      takeID: "take-clock", context: Self.egOneTake, classify: { _ in nil },
      recordTerminalProblem: { _, _ in }, now: { .now })
    let outcome = try #require(
      try await runner.run(
        rawText: raw, evidence: .locked("en"), targetAppName: nil, steps: [step],
        polishSetup: probe, takeID: "take-clock"
      ).polishTakeOutcome)
    #expect(outcome.outsideStopMiss == Self.stop)
    #expect(outcome.outsideStopMissedAt == missTime)
    #expect(wall != missTime)
  }

  @Test("#3988: the real finish step writes the recovery take's stop onto its terminal summary")
  func recoveryReachesTheTerminalSummary() async throws {
    let takeID = UUID().uuidString
    let engine = RestartingEngine(missed: Self.stop, recovery: Self.stop)
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .egOne)
    polish.llmModel = LLMProvider.egOneModelName
    polish.egOneRuntime = engine
    let log = HookLog()
    let context = KernelSessionContext()
    context.config = .testDefault(llmProvider: .egOne, llmModel: LLMProvider.egOneModelName)
    context.polishSetupContext = Self.egOneTake
    context.polishSetupHooks = log.hooks
    let telemetry = KernelTelemetryState()
    telemetry.resetForNewSession(takeID: takeID, polishEnabled: true)
    let outcome = KernelFinalizationOutcome()
    let wiring = KernelFinalizationWiring(
      outcome: outcome, context: context,
      adapter: FakeEngine(behavior: .batchSuccess(text: "hi"), clock: FakeClock()),
      steps: Self.steps(polish: polish),
      textProcessingRunner: TextProcessingRunner(
        timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0.0).run),
      save: { _, _ in nil },
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 1, outcome: .delivered(tier: .cgEvent, durationMs: 1))
      },
      pasteCompletionRegistry: nil, telemetryState: telemetry, copyToClipboard: { _, _ in true })
    TelemetryService.shared.dictationStarted(takeID: takeID, backend: "parakeet", model: nil)
    defer { _ = TelemetryService.shared.takeStages.close(takeID: takeID) }
    _ = try await wiring.processText(raw) {}
    #expect(outcome.polishTakeOutcome?.outsideStopRecovery == Self.stop)
    let summary = try #require(TelemetryService.shared.takeStages.close(takeID: takeID))
    #expect(
      summary.outsideStopRecovery
        == OutsideStopRecoveryTerminalFacts(
          engine: "egOne", generation: 4, memoryPressure: "warning",
          polishResult: "skippedSilently"))
  }

  @Test("an ordinary not-ready miss, or a too-short take, carries no stop")
  func noStopWithoutOne() async throws {
    let ordinary = RestartingEngine(missed: nil, recovery: nil)
    let missed = try #require(try await Self.runEGOne(ordinary, text: raw))
    #expect(missed.evidence == .localEngineNotReady)
    #expect(missed.outsideStopMiss == nil)
    #expect(missed.outsideStopMissedAt == nil)
    #expect(missed.outsideStopRecovery == nil)

    // A deliberate bypass never asks the engine, so it cannot claim the stop.
    let stopped = RestartingEngine(missed: Self.stop, recovery: Self.stop)
    let bypassed = try #require(try await Self.runEGOne(stopped, text: "ok thanks"))
    #expect(bypassed.result == .bypassed)
    #expect(bypassed.outsideStopMiss == nil)
    #expect(bypassed.outsideStopRecovery == nil)
    #expect(stopped.attempts.isEmpty)
  }

  // MARK: - Handed back once, for the concluded take only

  private static func outcome(_ takeID: String) -> PolishTakeOutcome {
    PolishTakeOutcome(
      takeID: takeID, context: openAITake, result: .skippedWithNotice,
      evidence: .cloudKeyMissing, setupProblem: .cloudKeyMissing, observedAt: .now)
  }

  @Test("only the concluded take's own outcome is handed back, and only once")
  func handedBackOnce() {
    let a = Self.outcome("take-A")
    // Not concluded yet, or another take concluded: nothing.
    #expect(
      KernelDictationDriver.deliverablePolishOutcome(
        a, concludedTakeID: nil, alreadyDelivered: nil) == nil)
    #expect(
      KernelDictationDriver.deliverablePolishOutcome(
        a, concludedTakeID: "take-B", alreadyDelivered: nil) == nil)
    // Concluded: handed back.
    #expect(
      KernelDictationDriver.deliverablePolishOutcome(
        a, concludedTakeID: "take-A", alreadyDelivered: nil) == a)
    // A second state notification for the same take: nothing.
    #expect(
      KernelDictationDriver.deliverablePolishOutcome(
        a, concludedTakeID: "take-A", alreadyDelivered: "take-A") == nil)
    // The next take, after the previous one was delivered: handed back.
    let b = Self.outcome("take-B")
    #expect(
      KernelDictationDriver.deliverablePolishOutcome(
        b, concludedTakeID: "take-B", alreadyDelivered: "take-A") == b)
  }

  @Test("a real take hands its own outcome back once after it concludes, and never to the next take")
  func realTakeHandsBackOnce() async throws {
    let clock = FakeClock()
    let engine = FakeEngine(behavior: .batchSuccess(text: "hello"), clock: clock)
    let capture = FakeAudioCapture()
    let wrapper = KernelRecordingSession(
      engine: engine, capture: capture, vad: FakeVADSignalSource(), clock: clock,
      paste: FakePasteTarget())
    let outcome = KernelFinalizationOutcome()
    let observer = KernelHeartPathTelemetryObserver(
      kernel: wrapper.testKernel, audioCapture: capture,
      emitter: HeartPathTelemetryEmitter(
        backend: .parakeet, captureTelemetry: CaptureTelemetryState()),
      emitLifecycleEvent: { _ in })
    let driver = KernelDictationDriver(
      kernel: wrapper.testKernel, observer: observer, outcome: outcome,
      context: KernelSessionContext(), steps: Self.steps(), adapter: engine,
      engineMutationScope: .alwaysAllowedForTesting)
    let log = HookLog()
    driver.polishSetupHooks = log.hooks
    driver.start()

    // Take A starts; its finalization step writes A's outcome.
    await wrapper.apply(.start)
    capture.deliverBuffer()
    await wrapper.drainReadyWork()
    let takeA = try #require(wrapper.telemetryState.takeID)
    outcome.polishTakeOutcome = Self.outcome(takeA)
    // Still in flight: nothing is handed back, and nothing blocks a pill yet.
    driver.deliverPolishTakeOutcome()
    #expect(log.ingested.isEmpty)
    #expect(driver.lastPolishSetupBlocked == false)
    // #5005: an outcome that is not deliverable because no take of this driver has concluded
    // has no card owner, so a held translation warning is written at once, and only once.
    let inFlight = SetupCardTranslationNotice(sentence: "in flight") {
      log.writtenWarnings.append("in flight")
    }
    driver.deliverPolishTakeOutcome(translation: inFlight)
    inFlight.showFallbackWarning()
    #expect(log.ingested.isEmpty)
    #expect(log.writtenWarnings == ["in flight"])
    log.writtenWarnings.removeAll()

    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()
    #expect(driver.lastTakeID == takeA)
    // A's confirmed setup problem is what the completion planner reads for A.
    #expect(driver.lastPolishSetupBlocked)
    // Repeated state notifications: once. #5005: the held translation warning travels with
    // the one hand-off; a repeat's copy is dropped, since the first hand-off owns that take's
    // disclosure.
    let first = SetupCardTranslationNotice(sentence: "first") {
      log.writtenWarnings.append("first")
    }
    let repeated = SetupCardTranslationNotice(sentence: "repeat") {
      log.writtenWarnings.append("repeat")
    }
    driver.deliverPolishTakeOutcome(translation: first)
    driver.deliverPolishTakeOutcome(translation: repeated)
    #expect(log.ingested.map(\.takeID) == [takeA])
    #expect(log.translations.map { $0 === first } == [true])
    #expect(log.writtenWarnings.isEmpty, "the driver wrote a warning the card owner now owns")
    // With no hooks wired, nothing can offer a card: the held warning is written at once.
    driver.polishSetupHooks = nil
    let orphan = SetupCardTranslationNotice(sentence: "unowned") {
      log.writtenWarnings.append("unowned")
    }
    driver.deliverPolishTakeOutcome(translation: orphan)
    #expect(log.writtenWarnings == ["unowned"])
    driver.polishSetupHooks = log.hooks

    // Take B concludes with A's outcome still in the slot: B gets nothing of A's.
    await wrapper.apply(.start)
    capture.deliverBuffer()
    await wrapper.drainReadyWork()
    let takeB = try #require(wrapper.telemetryState.takeID)
    #expect(takeB != takeA)
    await wrapper.apply(.stop)
    await wrapper.drainUntilConcluded()
    #expect(driver.lastTakeID == takeB)
    #expect(driver.lastPolishSetupBlocked == false, "B was judged by A's outcome")
    log.writtenWarnings.removeAll()
    // #5005: B's slot holds A's outcome, so the concluded take (B) has none of its own and
    // nothing will offer a card for it: a held translation warning is written now, unlike the
    // repeat for A above, which was dropped.
    let mismatched = SetupCardTranslationNotice(sentence: "mismatched") {
      log.writtenWarnings.append("mismatched")
    }
    driver.deliverPolishTakeOutcome(translation: mismatched)
    #expect(log.ingested.map(\.takeID) == [takeA])
    #expect(log.writtenWarnings == ["mismatched"])
  }
}
