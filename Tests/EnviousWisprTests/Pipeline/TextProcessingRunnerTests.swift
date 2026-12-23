import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

@MainActor
@Suite("TextProcessingRunner")
struct TextProcessingRunnerTests {

  @Test("returns the seeded context unchanged when there are no steps")
  func returnsSeededContextWhenThereAreNoSteps() async throws {
    let runner = deterministicRunner()

    let result = try await runner.run(
      rawText: "hello world",
      evidence: .locked("en"),
      targetAppName: "Notes",
      steps: []
    )

    #expect(result.context.text == "hello world")
    #expect(result.context.polishedText == nil)
    #expect(result.context.language == "en")
    #expect(result.context.targetAppName == "Notes")
    #expect(result.context.llmProvider == nil)
    #expect(result.context.llmModel == nil)
    #expect(result.polishError == nil)
  }

  @Test("The live runner carries the written target separately from the spoken language")
  func liveRunnerSeedsTranslationTarget() async throws {
    let result = try await deterministicRunner().run(
      rawText: "please send the update today",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [],
      translationTarget: .german)

    #expect(result.context.requestedTranslationTarget == .german)
    #expect(result.context.language == "en")
    #expect(result.context.acceptedTranslationTarget == nil)
  }

  // MARK: #5005 an Ollama take is a translation only if its model was sent the translate prompt

  /// How the polish dispatch ends. The two timeouts bracket the step's admission report:
  /// `timeoutBeforeStep` never runs the step, `timeoutAfterStep` lets it finish then times out.
  enum OllamaDispatchEnd: String, CaseIterable, CustomTestStringConvertible {
    case success, providerThrows, timeoutBeforeStep, timeoutAfterStep
    var testDescription: String { rawValue }
  }

  private func runOllamaTranslationTake(
    remote: Bool, end: OllamaDispatchEnd
  ) async throws -> TextProcessingRunResult {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: .ollama)
    step.llmModel = remote ? "gpt-oss:20b-cloud" : "llama3.2:3b"
    step.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: remote, thinks: false))
    }
    step.makePolisher = { _, _, _, _ in
      OllamaTranslationPolisher(fails: end == .providerThrows)
    }
    let executor: TextProcessingRunner.TimeoutExecutor =
      switch end {
      case .success, .providerThrows: { _, op in try await op() }
      case .timeoutBeforeStep: { seconds, _ in throw TimeoutError(seconds: seconds) }
      case .timeoutAfterStep: { seconds, op in
          _ = try await op()
          throw TimeoutError(seconds: seconds)
        }
      }
    let runner = TextProcessingRunner(telemetry: .silent, timeoutExecutor: executor)
    return try await runner.run(
      rawText: "please send the update today", evidence: .locked("en"), targetAppName: nil,
      steps: [step], translationTarget: spanish)
  }

  @Test("A local Ollama take is never left asking for a translation", arguments: OllamaDispatchEnd.allCases)
  func localOllamaTakeIsNotATranslation(end: OllamaDispatchEnd) async throws {
    let result = try await runOllamaTranslationTake(remote: false, end: end)

    #expect(result.context.requestedTranslationTarget == nil)
    #expect(result.context.acceptedTranslationTarget == nil)
    // The ordinary polish notice is unchanged; only the translation label is not owed.
    switch end {
    case .success: #expect(result.polishNotice == nil)
    case .providerThrows: #expect(result.polishNotice?.leadIn == .failed)
    case .timeoutBeforeStep, .timeoutAfterStep: #expect(result.polishNotice?.leadIn == .skipped)
    }
  }

  @Test("A hosted Ollama take keeps its target once the step admitted it", arguments: OllamaDispatchEnd.allCases)
  func hostedOllamaTakeKeepsAdmittedTarget(end: OllamaDispatchEnd) async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let result = try await runOllamaTranslationTake(remote: true, end: end)

    // Before the step runs nothing was sent, so nothing was asked of the model.
    #expect(result.context.requestedTranslationTarget == (end == .timeoutBeforeStep ? nil : spanish))
    #expect(result.context.acceptedTranslationTarget == (end == .success ? spanish : nil))
  }

  @Test("passes raw text, language, target app, and prior mutations through the real runner")
  func passesSeededAndMutatedContextThroughTheChain() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "Normalize") { context in
      var next = context
      next.text = "Zażółć gęślą jaźń 👩🏽‍💻"
      next.polishedText = "Zażółć gęślą jaźń 👩🏽‍💻"
      next.llmProvider = "openai"
      next.llmModel = "gpt-4.1"
      return next
    }

    let second = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += " done"
      next.polishedText = (context.polishedText ?? context.text) + " done"
      return next
    }

    let result = try await runner.run(
      rawText: "héllo 世界",
      evidence: .locked("pl"),
      targetAppName: "Notes",
      steps: [first, second]
    )

    #expect(first.runCount == 1)
    #expect(second.runCount == 1)

    #expect(first.seenInputs.count == 1)
    #expect(first.seenInputs[0].text == "héllo 世界")
    #expect(first.seenInputs[0].language == "pl")
    #expect(first.seenInputs[0].targetAppName == "Notes")
    #expect(first.seenInputs[0].polishedText == nil)

    #expect(second.seenInputs.count == 1)
    #expect(second.seenInputs[0].text == "Zażółć gęślą jaźń 👩🏽‍💻")
    #expect(second.seenInputs[0].polishedText == "Zażółć gęślą jaźń 👩🏽‍💻")
    #expect(second.seenInputs[0].language == "pl")
    #expect(second.seenInputs[0].targetAppName == "Notes")
    #expect(second.seenInputs[0].llmProvider == "openai")
    #expect(second.seenInputs[0].llmModel == "gpt-4.1")

    #expect(result.context.text == "Zażółć gęślą jaźń 👩🏽‍💻 done")
    #expect(result.context.polishedText == "Zażółć gęślą jaźń 👩🏽‍💻 done")
    #expect(result.context.language == "pl")
    #expect(result.context.targetAppName == "Notes")
    #expect(result.context.llmProvider == "openai")
    #expect(result.context.llmModel == "gpt-4.1")
    #expect(result.polishError == nil)
  }

  @Test(
    "#5620: a take carries the user's saved addresses only while the Dictionary is on",
    .tags(.productOutcome), arguments: [true, false])
  func savedAddressesFollowTheDictionarySwitch(isOn: Bool) async {
    let correction = WordCorrectionStep()
    correction.wordCorrectionEnabled = isOn
    correction.correctorVocabulary = CorrectorVocabulary(
      terms: [
        CustomWord(canonical: "Hello at Northwind.co"),
        CustomWord(canonical: "Northwind"),
        CustomWord(canonical: "pack@northwind.co", source: .pack),
      ], generation: 1)
    let context = await deterministicRunner().makeContext(
      rawText: "hello", evidence: .locked("en"), targetAppName: nil, steps: [correction])
    #expect(context.savedAddresses == (isOn ? ["hello@northwind.co"] : []))
  }

  @Test(
    "#5620: a saved address joins through the real clean-up step only with the Dictionary on",
    .tags(.productOutcome), arguments: [true, false])
  func savedAddressReachesTheCleanUp(isOn: Bool) async throws {
    let correction = WordCorrectionStep()
    correction.wordCorrectionEnabled = isOn
    correction.correctorVocabulary = CorrectorVocabulary(
      terms: [CustomWord(canonical: "rose@northwind.com")], generation: 1)
    let result = try await deterministicRunner().run(
      rawText: "use rose at northwind.com please", evidence: .locked("en"), targetAppName: nil,
      steps: [correction, InverseTextNormalizationStep(deadlines: .unbounded)])
    #expect(
      result.context.text
        == (isOn ? "use rose@northwind.com please" : "use rose at northwind.com please"))
  }

  @Test("skips disabled steps and keeps running enabled ones in order")
  func skipsDisabledSteps() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "A") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let disabled = RecordingStep(name: "B", isEnabled: false) { context in
      var next = context
      next.text += "-B"
      return next
    }

    let third = RecordingStep(name: "C") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, disabled, third]
    )

    #expect(first.runCount == 1)
    #expect(disabled.runCount == 0)
    #expect(third.runCount == 1)
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == nil)
  }

  @Test("continues after a non-LLM step failure and does not set polishError")
  func continuesAfterNonLLMStepFailure() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "Word Correction") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let failing = RecordingStep(name: "Filler Removal") { _ in
      throw StepFailure(message: "step exploded")
    }

    let third = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, failing, third]
    )

    #expect(first.runCount == 1)
    #expect(failing.runCount == 1)
    #expect(third.runCount == 1)
    #expect(third.seenInputs.count == 1)
    #expect(third.seenInputs[0].text == "start-A")
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == nil)
  }

  @Test("captures LLM polish failures in polishError and continues with prior text")
  func capturesLLMPolishFailures() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "Word Correction") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.requestFailed("service unavailable")
    }

    let third = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, llm, third]
    )

    #expect(result.context.text == "start-A-C")
    #expect(
      result.polishError == LLMError.requestFailed("service unavailable").localizedDescription)
  }

  @Test("suppresses polishError for unsupported input language skips from LLM Polish")
  func suppressesPolishErrorForUnsupportedInputLanguage() async throws {
    let runner = deterministicRunner()

    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.unsupportedInputLanguage("de")
    }

    let after = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-after"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("de"),
      targetAppName: nil,
      steps: [llm, after]
    )

    #expect(llm.runCount == 1)
    #expect(after.runCount == 1)
    #expect(after.seenInputs.count == 1)
    #expect(after.seenInputs[0].text == "start")
    #expect(result.context.text == "start-after")
    #expect(result.polishError == nil)
  }

  @Test("suppresses polishError for output language drift skips from LLM Polish")
  func suppressesPolishErrorForOutputLanguageDrift() async throws {
    let runner = deterministicRunner()

    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.outputLanguageDrift(expected: "de", actual: "en")
    }

    let after = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-after"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("de"),
      targetAppName: nil,
      steps: [llm, after]
    )

    #expect(llm.runCount == 1)
    #expect(after.runCount == 1)
    #expect(after.seenInputs.count == 1)
    #expect(after.seenInputs[0].text == "start")
    #expect(result.context.text == "start-after")
    #expect(result.polishError == nil)
  }

  @Test(
    "suppresses polishError for frameworkUnavailable skips from LLM Polish (#1080)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1080",
      "AI polish pill nagged every dictation on AI-unavailable Macs")
  )
  func suppressesPolishErrorForFrameworkUnavailable() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "Word Correction") { context in
      var next = context
      next.text += "-A"
      return next
    }

    // Pre-macOS-26 / Apple-Intelligence-off Macs throw this on EVERY dictation;
    // it must degrade silently to raw text, never surface the "AI polish failed"
    // pill the user cannot fix from the live path.
    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.frameworkUnavailable("FoundationModels not available (requires macOS 26)")
    }

    let after = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, llm, after]
    )

    #expect(llm.runCount == 1)
    #expect(after.runCount == 1)
    #expect(after.seenInputs[0].text == "start-A")
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == nil)
  }

  @Test(
    "surfaces polishError for providerUnavailable, the adversarial non-skip class (#1080)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1080",
      "genuine provider outages must keep surfacing, unlike frameworkUnavailable")
  )
  func surfacesPolishErrorForProviderUnavailable() async throws {
    let runner = deterministicRunner()

    // providerUnavailable is a genuine outage (Ollama down, cloud provider init
    // failed), NOT the macOS-26 framework gate. It must keep surfacing the pill;
    // sharing the silent-skip set with frameworkUnavailable would be a regression.
    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.providerUnavailable
    }

    let after = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-after"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [llm, after]
    )

    #expect(after.runCount == 1)
    #expect(result.context.text == "start-after")
    #expect(result.polishError == LLMError.providerUnavailable.localizedDescription)
  }

  @Test(
    "surfaces polishError for modelNotReady, the transient Apple Intelligence class (#1080)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1080",
      "model-downloading / org-restricted must stay visible, unlike the permanent frameworkUnavailable"
    )
  )
  func surfacesPolishErrorForModelNotReady() async throws {
    let runner = deterministicRunner()

    // modelNotReady is TRANSIENT (model still downloading, or org-restricted) and
    // carries an informative message. Unlike the permanent frameworkUnavailable
    // cases (pre-26 / switched off), it must keep surfacing so the user learns
    // why polish is temporarily unavailable instead of silent raw text.
    let llm = RecordingStep(name: "LLM Polish", errorSurfacePolicy: .surface) { _ in
      throw LLMError.modelNotReady(.downloadingOrRestricted)
    }

    let after = RecordingStep(name: "Suffix") { context in
      var next = context
      next.text += "-after"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [llm, after]
    )

    #expect(after.runCount == 1)
    #expect(result.context.text == "start-after")
    #expect(
      result.polishError
        == "The on-device model is not ready. It may still be downloading or restricted by your organization. Try again later or use a different provider."
    )
  }

  @Test("skips a timed-out non-LLM step and continues without polishError")
  func skipsTimedOutNonLLMStep() async throws {
    // #784 (2026-05-18): migrated from real `Task.sleep(300ms)` racing a
    // 50ms `withThrowingTimeout` deadline to a deterministic
    // `FakeTimeoutExecutor`. The fake runs normal-budget steps and throws
    // `TimeoutError` for budgets below 0.1s — sitting between the 50ms
    // slow-step budget and the 5s default budget.
    let fakeTimeout = FakeTimeoutExecutor(throwBelowSeconds: 0.1)
    let runner = TextProcessingRunner(timeoutExecutor: fakeTimeout.run)

    let first = RecordingStep(name: "A") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let slow = RecordingStep(name: "Filler Removal", maxDuration: .milliseconds(50)) { context in
      var next = context
      next.text += "-slow"
      return next
    }

    let third = RecordingStep(name: "C") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, slow, third]
    )

    #expect(first.runCount == 1)
    #expect(slow.runCount == 0)  // executor short-circuited before invoking op()
    #expect(third.runCount == 1)
    #expect(third.seenInputs.count == 1)
    #expect(third.seenInputs[0].text == "start-A")
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == nil)
    #expect(fakeTimeout.callCount == 3)
    #expect(fakeTimeout.capturedBudgets == [5.0, 0.05, 5.0])
  }

  @Test("records polishError when LLM Polish times out and continues with prior text")
  func recordsPolishErrorWhenLLMPolishTimesOut() async throws {
    // #784 (2026-05-18): see `skipsTimedOutNonLLMStep` for migration shape.
    let fakeTimeout = FakeTimeoutExecutor(throwBelowSeconds: 0.1)
    let runner = TextProcessingRunner(timeoutExecutor: fakeTimeout.run)

    let first = RecordingStep(name: "A") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let slowLLM = RecordingStep(
      name: "LLM Polish", maxDuration: .milliseconds(50), errorSurfacePolicy: .surface
    ) { context in
      var next = context
      next.text += "-slow"
      return next
    }

    let third = RecordingStep(name: "C") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, slowLLM, third]
    )

    #expect(first.runCount == 1)
    #expect(slowLLM.runCount == 0)  // executor short-circuited before invoking op()
    #expect(third.runCount == 1)
    #expect(third.seenInputs.count == 1)
    #expect(third.seenInputs[0].text == "start-A")
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == TimeoutError(seconds: 0.05).localizedDescription)
    #expect(fakeTimeout.callCount == 3)
    #expect(fakeTimeout.capturedBudgets == [5.0, 0.05, 5.0])
  }

  @Test(
    "#1707 Phase 2 (Open Decision #9): silently skips a CancellationError and continues the chain"
  )
  func silentlySkipsCancellationAndContinuesChain() async throws {
    let runner = deterministicRunner()

    let first = RecordingStep(name: "A") { context in
      var next = context
      next.text += "-A"
      return next
    }

    let cancelling = RecordingStep(name: "Cancel") { _ in
      throw CancellationError()
    }

    let third = RecordingStep(name: "C") { context in
      var next = context
      next.text += "-C"
      return next
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [first, cancelling, third]
    )

    #expect(first.runCount == 1)
    #expect(cancelling.runCount == 1)
    #expect(third.runCount == 1)
    #expect(result.context.text == "start-A-C")
    #expect(result.polishError == nil)
  }

  // MARK: - Phase G1 — error-surface policy contract tests

  @Test(
    "Renaming the polish step does NOT affect polishError when the policy stays .surface"
  )
  func policyDispatchSurvivesRename() async throws {
    let runner = deterministicRunner()

    let renamed = RecordingStep(
      name: "Polish",  // intentionally NOT "LLM Polish"
      errorSurfacePolicy: .surface
    ) { _ in
      throw StepFailure(message: "renamed surface step exploded")
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [renamed]
    )

    #expect(result.polishError == "renamed surface step exploded")
  }

  @Test(".swallow policy never sets polishError, even for a step named 'LLM Polish'")
  func swallowPolicyHidesErrorEvenForCollidingName() async throws {
    let runner = deterministicRunner()

    // Same legacy name but explicit .swallow policy: the runner must read the
    // policy, not the name. This is the symmetric guarantee for
    // policyDispatchSurvivesRename.
    let collide = RecordingStep(
      name: "LLM Polish",
      errorSurfacePolicy: .swallow
    ) { _ in
      throw StepFailure(message: "should be swallowed")
    }

    let result = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [collide]
    )

    #expect(result.polishError == nil)
  }

  @Test("LLMPolishStep declares .surface error policy")
  func llmPolishStepDeclaresSurfacePolicy() async throws {
    let llmStep = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    #expect(llmStep.errorSurfacePolicy == .surface)
  }

  // MARK: - Phase G2 — injectable logger contract tests

  @Test("Step success emits a PipelineTiming entry into the injected logger")
  func successLogsPipelineTimingEntry() async throws {
    let signalLogger = SignalPipelineLogger()
    let runner = deterministicRunner(logger: signalLogger)

    let step = RecordingStep(name: "A") { context in
      var next = context
      next.text += "-A"
      return next
    }

    _ = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [step]
    )

    // Logger work runs in fire-and-forget Task envelopes; await the exact
    // entry instead of polling — resolves the instant the envelope fires.
    let entry = try await signalLogger.waitForEntry {
      $0.category == "PipelineTiming" && $0.message.hasPrefix("A completed in")
    }
    #expect(entry.category == "PipelineTiming")
  }

  @Test("Step that mutates text emits CorrectionDebug IN/OUT lines via injected logger")
  func mutatingStepLogsCorrectionDebug() async throws {
    let signalLogger = SignalPipelineLogger()
    let runner = deterministicRunner(logger: signalLogger)

    let step = RecordingStep(name: "Renamer") { context in
      var next = context
      next.text = "polished"
      return next
    }

    _ = try await runner.run(
      rawText: "raw",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [step]
    )

    // OUT is emitted right after IN inside the same Task envelope, so once
    // OUT has been signalled IN is already in `entries`.
    let out = try await signalLogger.waitForEntry {
      $0.category == "CorrectionDebug" && $0.message.contains("[Renamer] OUT: polished")
    }
    #expect(out.message.contains("[Renamer] OUT: polished"))
    #expect(
      signalLogger.entries.contains {
        $0.category == "CorrectionDebug" && $0.message.contains("[Renamer] IN:  raw")
      }
    )
  }

  @Test("Step timeout emits a TextProcessing 'timed out' entry via injected logger")
  func timeoutLogsTextProcessingWarning() async throws {
    // #784 (2026-05-18): see `skipsTimedOutNonLLMStep` for migration shape.
    let signalLogger = SignalPipelineLogger()
    let fakeTimeout = FakeTimeoutExecutor(throwBelowSeconds: 0.1)
    let runner = TextProcessingRunner(logger: signalLogger, timeoutExecutor: fakeTimeout.run)

    let slow = RecordingStep(name: "Slow", maxDuration: .milliseconds(50)) { context in
      return context
    }

    _ = try await runner.run(
      rawText: "start",
      evidence: .locked("en"),
      targetAppName: nil,
      steps: [slow]
    )

    let entry = try await signalLogger.waitForEntry {
      $0.category == "TextProcessing" && $0.message.contains("Slow timed out")
    }
    #expect(entry.message.contains("Slow timed out"))
    #expect(slow.runCount == 0)  // executor short-circuited before invoking op()
    #expect(fakeTimeout.callCount == 1)
    #expect(fakeTimeout.capturedBudgets == [0.05])
  }
}

@MainActor
private final class RecordingStep: TextProcessingStep {
  let name: String
  let isEnabled: Bool
  let maxDuration: Duration
  let errorSurfacePolicy: ErrorSurfacePolicy

  private let transform: @MainActor (TextProcessingContext) async throws -> TextProcessingContext

  private(set) var runCount = 0
  private(set) var seenInputs: [TextProcessingContext] = []

  init(
    name: String,
    isEnabled: Bool = true,
    maxDuration: Duration = .seconds(5),
    errorSurfacePolicy: ErrorSurfacePolicy = .swallow,
    transform: @escaping @MainActor (TextProcessingContext) async throws -> TextProcessingContext
  ) {
    self.name = name
    self.isEnabled = isEnabled
    self.maxDuration = maxDuration
    self.errorSurfacePolicy = errorSurfacePolicy
    self.transform = transform
  }

  func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
    runCount += 1
    seenInputs.append(context)
    return try await transform(context)
  }
}

/// #5005: answers the translate prompt in Spanish and the same-language prompt in English, or
/// fails the request when `fails` is set.
private struct OllamaTranslationPolisher: TranscriptPolisher {
  let fails: Bool

  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    if fails { throw StepFailure(message: "Ollama request failed") }
    return LLMResult(
      polishedText: instructions.systemPrompt.contains("Translate this dictation")
        ? "Por favor, envía la actualización hoy." : "Please send the update today.")
  }
}

private struct StepFailure: LocalizedError, Equatable {
  let message: String
  var errorDescription: String? { message }
}

/// Builds a runner whose timeout executor never throws — every step runs to
/// completion regardless of how long the CI scheduler takes.
///
/// #794 (2026-05-19): replaces bare `TextProcessingRunner()` across this
/// suite. The default `TextProcessingRunner()` delegates to the real
/// `withThrowingTimeout`, which races a wall clock; on a contended CI runner
/// a step's 5s budget can expire and the runner silently degrades to prior
/// input. Tests that ARE about timeout behavior keep their own explicit
/// `FakeTimeoutExecutor(throwBelowSeconds: 0.1)` discriminator.
@MainActor
private func deterministicRunner(
  logger: SignalPipelineLogger? = nil
) -> TextProcessingRunner {
  let executor = FakeTimeoutExecutor(throwBelowSeconds: 0.0)
  if let logger {
    return TextProcessingRunner(logger: logger, timeoutExecutor: executor.run)
  }
  return TextProcessingRunner(timeoutExecutor: executor.run)
}

@MainActor
@Suite("Per-step timing log (#3105)", .tags(.observabilityContract))
struct StepTimingTests {
  @Test func logsRunSkippedAndFailedStepsWithoutContent() async throws {
    let logger = SignalPipelineLogger()
    let runner = deterministicRunner(logger: logger)
    let ran = RecordingStep(name: "Ran") { $0 }
    let skipped = RecordingStep(name: "Skipped", isEnabled: false) { $0 }
    let failed = RecordingStep(name: "Failed") { _ in
      throw StepFailure(message: "failure")
    }
    _ = try await runner.run(
      rawText: "secret text", evidence: .locked("en"), targetAppName: nil,
      steps: [ran, skipped, failed])

    let ranEntry = try await logger.waitForEntry {
      $0.category == "Pipeline" && $0.message.hasPrefix("StepTiming: step=Ran ")
    }
    let skippedEntry = try await logger.waitForEntry {
      $0.category == "Pipeline" && $0.message.hasPrefix("StepTiming: step=Skipped ")
    }
    let failedEntry = try await logger.waitForEntry {
      $0.category == "Pipeline" && $0.message.hasPrefix("StepTiming: step=Failed ")
    }
    #expect(ranEntry.message.hasSuffix(" ran=true"))
    #expect(skippedEntry.message == "StepTiming: step=Skipped ms=0 ran=false")
    #expect(failedEntry.message.hasSuffix(" ran=true"))
    #expect(!ranEntry.message.contains("secret text"))
    #expect(TextProcessingRunner.stepTimingLine(name: "A", milliseconds: 2.34, ran: true)
      == "StepTiming: step=A ms=2.3 ran=true")
  }
}

// MARK: - #2614 language resolution happens ONCE, in the runner

/// The runner resolves the dictation's language from the caller's `LanguageEvidence`
/// through `DictationLanguageResolver` and seeds the context every step reads. Before
/// #2614 the context carried only the locked code, so Automatic on the default engine
/// ran English-only rules over every language (issue #2259, #2614).
@MainActor
extension TextProcessingRunnerTests {

  /// The two deterministic steps the language decides: filler removal and inverse text
  /// normalization, both ON, spoken punctuation OFF (#1794).
  private static func cleanupSteps(backendSupportsLID: Bool) -> (
    steps: [any TextProcessingStep], itn: InverseTextNormalizationStep
  ) {
    let filler = FillerRemovalStep()
    filler.fillerRemovalEnabled = true
    let itn = InverseTextNormalizationStep(deadlines: .unbounded)
    itn.spokenPunctuation = .off
    itn.backendSupportsLID = backendSupportsLID
    return ([filler, itn], itn)
  }

  /// A runner whose recogniser answers with a fixed hypothesis: real output cannot
  /// reproducibly land under the floor at a chosen bucket.
  private static func seamRunner(
    _ identify: @escaping (String) -> (language: String, confidence: Double)?
  ) -> TextProcessingRunner {
    TextProcessingRunner(
      languageIdentifier: identify,
      timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0.0).run)
  }

  static let germanSentence = "Ich gehe heute Abend zum See und danach in die Stadt zurück."

  @Test("#2614 the ladder through run: locked beats engine beats text; abstention seeds nil")
  func languageLadderThroughRun() async throws {
    let runner = deterministicRunner()

    let locked = try await runner.run(
      rawText: Self.germanSentence,
      evidence: LanguageEvidence(
        lockedLanguage: "fr", engineDetectsLanguage: true, engineReportedLanguage: "es", englishSpelling: .american),
      targetAppName: nil, steps: [])
    #expect(locked.context.language == "fr")
    #expect(locked.context.languageSource == .locked)
    #expect(locked.context.languageConfidenceBucket == DictationLanguageResolver.Resolution.Bucket.none)
    #expect(locked.context.englishRulesVetoed == false)

    let engine = try await runner.run(
      rawText: Self.germanSentence,
      evidence: LanguageEvidence(
        lockedLanguage: nil, engineDetectsLanguage: true, engineReportedLanguage: "es", englishSpelling: .american),
      targetAppName: nil, steps: [])
    #expect(engine.context.language == "es")
    #expect(engine.context.languageSource == .engine)

    let text = try await runner.run(
      rawText: Self.germanSentence, evidence: .none, targetAppName: nil, steps: [])
    #expect(text.context.language == "de", "the text itself settles it on the default engine")
    #expect(text.context.languageSource == .dictation)
    #expect(text.context.languageConfidenceBucket == .ge90)
    #expect(text.context.englishRulesVetoed == false)

    let abstained = try await Self.seamRunner { _ in nil }.run(
      rawText: Self.germanSentence, evidence: .none, targetAppName: nil, steps: [])
    #expect(abstained.context.language == nil)
    #expect(abstained.context.languageSource == DictationLanguageResolver.Resolution.Source.none)
    #expect(
      abstained.context.languageConfidenceBucket == DictationLanguageResolver.Resolution.Bucket.none)
    #expect(abstained.context.englishRulesVetoed == false)
  }

  @Test(
    "#3111 the text's own language is seeded on every rung, from one recogniser call",
    .tags(.productOutcome))
  func textLanguageSeededOnEveryRung() async throws {
    // When this fails, EG-1 cannot tell a Polish take locked to Polish from an English one
    // locked to German, and either keeps translating or translates into the lock.
    final class Counter: @unchecked Sendable { var calls = 0 }
    let evidences: [(LanguageEvidence, DictationLanguageResolver.Resolution.Source)] = [
      (.locked("de"), .locked),
      (LanguageEvidence(
        lockedLanguage: nil, engineDetectsLanguage: true, engineReportedLanguage: "en",
        englishSpelling: .american), .engine),
      (.none, .dictation),
    ]
    for (evidence, source) in evidences {
      let counter = Counter()
      let result = try await Self.seamRunner { _ in
        counter.calls += 1
        return ("pl", 0.96)
      }.run(rawText: "x", evidence: evidence, targetAppName: nil, steps: [])
      #expect(result.context.languageSource == source)
      #expect(result.context.textLanguage == "pl", "\(source)")
      #expect(counter.calls == 1, "\(source): one recogniser call per take")
    }

    let unsure = try await Self.seamRunner { _ in ("pl", 0.6) }.run(
      rawText: "x", evidence: .locked("pl"), targetAppName: nil, steps: [])
    #expect(unsure.context.language == "pl")
    #expect(unsure.context.textLanguage == nil, "under the floor the text is unsure, whatever the lock says")
  }

  @Test("#2614 a locked non-English take keeps its lock even when the text reads as English")
  func lockedLanguageOutranksTheText() async throws {
    // Finnish locked (a language with no language rules), English spoken numbers. Automatic
    // would resolve this text to English and format the number; the lock says Dutch, so the
    // English-only ITN skips exactly as today's locked path did, and the take is byte-identical.
    let spoken = "call me at two zero three please"
    let (steps, itn) = Self.cleanupSteps(backendSupportsLID: false)
    let result = try await deterministicRunner().run(
      rawText: spoken, evidence: .locked("fi"), targetAppName: nil, steps: steps)
    #expect(result.context.text == spoken)
    #expect(result.context.language == "fi")
    #expect(result.context.languageSource == .locked)
    #expect(itn.lastRun?.skipReason == "non_english")
  }

  @Test("#2614 under the floor with an English top hypothesis: today's behaviour, no veto")
  func underFloorEnglishTopKeepsTodaysBehaviour() async throws {
    let spoken = "uh call me at two zero three"
    let (steps, itn) = Self.cleanupSteps(backendSupportsLID: false)
    let result = try await Self.seamRunner { _ in ("en", 0.62) }.run(
      rawText: spoken, evidence: .none, targetAppName: nil, steps: steps)
    // Byte-identical to a run where the recogniser had nothing to say.
    let (legacySteps, _) = Self.cleanupSteps(backendSupportsLID: false)
    let legacy = try await Self.seamRunner { _ in nil }.run(
      rawText: spoken, evidence: .none, targetAppName: nil, steps: legacySteps)
    #expect(result.context.text == legacy.context.text)
    #expect(result.context.text == "call me at 203")
    #expect(result.context.language == nil)
    #expect(result.context.languageSource == DictationLanguageResolver.Resolution.Source.none)
    #expect(result.context.languageConfidenceBucket == .f50to70)
    #expect(result.context.englishRulesVetoed == false)
    #expect(itn.lastRun?.ran == true)
  }

  @Test("#2614 under the floor with a non-English top hypothesis: English rules stand down")
  func underFloorForeignTopVetoesEnglishRules() async throws {
    // A Dutch-shaped take the recogniser cannot place above the floor. "er" (there) and
    // "ten" (at least) are real words; "uh" is a hesitation in every language measured.
    let spoken = "uh er zijn er ten minste twee"
    let (steps, itn) = Self.cleanupSteps(backendSupportsLID: false)
    let vetoed = try await Self.seamRunner { _ in ("nl", 0.55) }.run(
      rawText: spoken, evidence: .none, targetAppName: nil, steps: steps)
    #expect(vetoed.context.text == "er zijn er ten minste twee")
    #expect(vetoed.context.englishRulesVetoed == true)
    #expect(vetoed.context.language == nil, "a veto is not a resolution")
    #expect(vetoed.context.languageSource == DictationLanguageResolver.Resolution.Source.none)
    #expect(itn.lastRun?.ran == false)
    #expect(itn.lastRun?.skipReason == "language_vetoed")

    // Two-way control: the same take at the same confidence with an ENGLISH top
    // hypothesis is damaged exactly as before, so the veto is what saved it.
    let (controlSteps, controlITN) = Self.cleanupSteps(backendSupportsLID: false)
    let control = try await Self.seamRunner { _ in ("en", 0.55) }.run(
      rawText: spoken, evidence: .none, targetAppName: nil, steps: controlSteps)
    #expect(control.context.text == "zijn 10 minste twee")
    #expect(controlITN.lastRun?.ran == true)
  }

  @Test("#2614 a detecting engine that reports English runs ITN: the dead path is closed")
  func detectingEngineReportingEnglishRunsITN() async throws {
    let spoken = "the budget is seventy eight thousand dollars"
    let (steps, itn) = Self.cleanupSteps(backendSupportsLID: true)
    let result = try await deterministicRunner().run(
      rawText: spoken,
      evidence: LanguageEvidence(
        lockedLanguage: nil, engineDetectsLanguage: true, engineReportedLanguage: "en", englishSpelling: .american),
      targetAppName: nil, steps: steps)
    #expect(result.context.language == "en")
    #expect(result.context.languageSource == .engine)
    #expect(result.context.text.contains("78,000"), "\(result.context.text)")
    #expect(itn.lastRun?.ran == true)
    #expect(itn.lastRun?.skipReason == nil)

    // Two-way control: the same engine with nothing to report and a recogniser with
    // nothing to say still skips defensively, as it always has.
    let (controlSteps, controlITN) = Self.cleanupSteps(backendSupportsLID: true)
    let control = try await Self.seamRunner { _ in nil }.run(
      rawText: spoken,
      evidence: LanguageEvidence(
        lockedLanguage: nil, engineDetectsLanguage: true, engineReportedLanguage: nil, englishSpelling: .american),
      targetAppName: nil, steps: controlSteps)
    #expect(control.context.text == spoken)
    #expect(controlITN.lastRun?.skipReason == "lid_backend_nil")
  }
}
