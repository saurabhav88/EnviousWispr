import EnviousWisprCore
import Testing

@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline

/// #2648 — the chain one part of an imported transcript runs through.
///
/// **When this fails, an imported recording of somebody else's meeting comes back with the user's saved
/// snippet text substituted into it, or with a limb silently missing.** Product coverage.
@Suite(.tags(.productOutcome))
@MainActor
struct FileImportRunnerTests {

  private func makeSteps() -> LimbSteps {
    LimbSteps(
      snippetExpansion: SnippetExpansionStep(),
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests),
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
  }

  /// **Snippet expansion must not run on an imported file.** A trigger word spoken by somebody in a
  /// recording would be replaced by the user's saved text, putting words the speaker never said into a
  /// transcript of their speech.
  ///
  /// Asserted STRUCTURALLY — by type, over the real chain — rather than by comparing against a list
  /// written here. A list written here would be a second opinion that can drift.
  @Test("the import chain contains no snippet expansion")
  func importChainExcludesSnippetExpansion() {
    let steps = makeSteps()

    #expect(!steps.orderedChainForFileImport.contains { $0 is SnippetExpansionStep })
    #expect(
      steps.orderedChain.contains { $0 is SnippetExpansionStep },
      "the control: the ordinary chain DOES include it, so the assertion above is about the filter")
  }

  /// **Every other limb must still run**, and the import chain must not be a hand-written list that
  /// drifts from the one place the order is declared.
  ///
  /// This is the row that fails when someone adds a limb to `orderedChain` and forgets imports: the
  /// counts stop agreeing. It is derived from the producer on both sides, so it cannot be satisfied by
  /// updating a literal.
  @Test("the import chain is the ordinary chain minus exactly one step, in the same order")
  func importChainIsDerivedFromTheOrderedChain() {
    let steps = makeSteps()
    let ordinary = steps.orderedChain
    let imported = steps.orderedChainForFileImport

    #expect(imported.count == ordinary.count - 1)
    let ordinaryWithoutSnippets = ordinary.filter { !($0 is SnippetExpansionStep) }
    #expect(
      zip(imported, ordinaryWithoutSnippets).allSatisfy {
        ObjectIdentifier(type(of: $0)) == ObjectIdentifier(type(of: $1))
      },
      "the import chain is not the ordinary chain's order with the snippet step removed")
  }

  @Test("file stages retain exactly the original chain instances around its configured polisher")
  func fileStagesPreserveIdentityAndOrder() {
    let steps = makeSteps()
    let stages = steps.fileImportStages
    let recombined = stages.beforePolish + [stages.polish] + stages.afterPolish
    let original = steps.orderedChainForFileImport
    #expect(stages.polish === steps.llmPolish)
    #expect(recombined.count == original.count)
    #expect(
      zip(recombined, original).allSatisfy {
        ObjectIdentifier($0 as AnyObject) == ObjectIdentifier($1 as AnyObject)
      })
    #expect(stages.beforePolish.contains { $0 is LLMPolishStep } == false)
    #expect(stages.afterPolish.contains { $0 is LLMPolishStep } == false)
    #expect(recombined.contains { $0 is SnippetExpansionStep } == false)
  }

  /// #3124: an imported part is spelled under the choice frozen at Start, British or American.
  @Test("a part imported under English (UK) comes back British; American stays American")
  func importedPartFollowsFrozenSpelling() async throws {
    func snapshot(_ spelling: EnglishSpelling?) -> RecordingSettingsSnapshot {
      RecordingSettingsSnapshot(
        backendType: .parakeet, backendSupportsLanguageDetection: false,
        languageMode: .locked("en"), wordCorrectionEnabled: false, fillerRemovalEnabled: false,
        emojiFormatterEnabled: false, spokenPunctuationEnabled: false,
        spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: nil,
        llmProvider: "none",
        llmModel: "none", egOneSize: nil, s1Control: nil, englishSpelling: spelling, casualModeEnabled: nil)
    }
    let british = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    british.freeze(settings: snapshot(.british), vocabulary: nil, cloudModelList: nil)
    let britishPart = try await british.process(part: "the color of the center")
    #expect(britishPart.displayText == "the colour of the centre")
    #expect(britishPart.polishedText == nil)  // provider none: polish bypassed

    let american = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    american.freeze(settings: snapshot(.american), vocabulary: nil, cloudModelList: nil)
    #expect(
      try await american.process(part: "the color of the center").displayText
        == "the color of the center")
  }

  /// #4216: an imported part follows the period switch frozen at Start.
  @Test("a part imported with the period switch OFF keeps the word; full stop still converts")
  func importedPartFollowsFrozenPeriodSwitch() async throws {
    func snapshot(_ periodWord: Bool?) -> RecordingSettingsSnapshot {
      RecordingSettingsSnapshot(
        backendType: .parakeet, backendSupportsLanguageDetection: false,
        languageMode: .locked("en"), wordCorrectionEnabled: false, fillerRemovalEnabled: false,
        emojiFormatterEnabled: false, spokenPunctuationEnabled: true,
        spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: periodWord,
        llmProvider: "none", llmModel: "none", egOneSize: nil, s1Control: nil, englishSpelling: nil,
        casualModeEnabled: nil)
    }
    let spoken = "We met over a period of weeks full stop"
    let off = FileImportRunner(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    off.freeze(settings: snapshot(false), vocabulary: nil, cloudModelList: nil)
    #expect(try await off.process(part: spoken).displayText == "We met over a period of weeks.")

    let legacy = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    legacy.freeze(settings: snapshot(nil), vocabulary: nil, cloudModelList: nil)
    let converted = try await legacy.process(part: spoken).displayText
    #expect(converted.contains("period") == false, "\(converted)")
    #expect(converted.hasSuffix("weeks."))
  }

  /// #3111: an EG-1 import is told the language its text is in, exactly like a dictation, and so is
  /// a second pass over the same saved text (what "Clean it again" runs). When this fails, an imported
  /// Polish recording comes back translated into English.
  @Test(
    "#3111 an EG-1 import names the text's language, and so does a second pass over the saved text")
  func egOneImportNamesTheLanguage() async throws {
    let capture = NamedPromptCapture()
    let runner = FileImportRunner(
      keychainManager: KeychainManager(),
      localPolishers: .llamaForTests.replacingEGOne { _ in
        PromptCapturingPolisher(capture: capture)
      },
      egOneRuntime: ReadyEGOneRuntime(), additionalLocalRuntimes: [:], s1MiniRuntime: nil,
      outputClassifierHolder: nil, languageIdentifier: { _ in ("pl", 0.97) },
      promptPlanner: DefaultPromptPlanner(egOneFamily: .egOneEnvelopeNamedLanguage))
    runner.freeze(settings: Self.egOneSnapshot, vocabulary: nil, cloudModelList: nil)
    _ = try await runner.process(part: Self.polishPart)
    _ = try await runner.process(part: Self.polishPart)
    #expect(capture.systemPrompts == [Self.namedPolishPrompt, Self.namedPolishPrompt])
  }

  /// #4473: a file import polishes through the connector factory it was GIVEN for its frozen
  /// model, on that model's endpoint. When it is wrong, an import frozen on one bundled model
  /// is answered through the other model's connector (whose empty-answer rule is the opposite
  /// one) or gets no polish, and nothing on screen says so. Rig: the existing ready runtime.
  @Test(
    "#4473 an import polishes through the supplied factory of its frozen bundled model",
    arguments: [LLMProvider.egOne, .s1Mini])
  func importUsesTheSuppliedFactory(provider: LLMProvider) async throws {
    let spy = LocalPolisherFactorySpy()
    let runner = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: spy.factories,
      egOneRuntime: ReadyEGOneRuntime(), additionalLocalRuntimes: [:], s1MiniRuntime: ReadyEGOneRuntime(),
      outputClassifierHolder: nil, languageIdentifier: { _ in ("en", 0.99) },
      promptPlanner: DefaultPromptPlanner(egOneFamily: .egOneEnvelopeNamedLanguage))
    runner.freeze(
      settings: LocalPolisherFactorySpy.snapshot(for: provider), vocabulary: nil,
      cloudModelList: nil)
    let outcome = try await runner.process(part: LocalPolisherFactorySpy.transcript)
    #expect(outcome.polishedText == LocalPolisherFactorySpy.answer(for: provider))
    spy.expectOnlyFactory(of: provider)
  }

  nonisolated static let polishPart =
    "daty płatności są późniejsze niż daty zakupu prawdopodobnie różnica w rejestracji transakcji"

  @Test("polishing a saved dictation leaves its already processed words intact at model input")
  func savedDictationSkipsSpokenPunctuation() async throws {
    let capture = NamedPromptCapture()
    let runner = FileImportRunner(
      keychainManager: KeychainManager(),
      localPolishers: .llamaForTests.replacingEGOne { _ in
        PromptCapturingPolisher(capture: capture)
      },
      egOneRuntime: ReadyEGOneRuntime(), additionalLocalRuntimes: [:], s1MiniRuntime: nil,
      outputClassifierHolder: nil, languageIdentifier: { _ in ("en", 0.99) },
      promptPlanner: DefaultPromptPlanner(egOneFamily: .egOneEnvelopeNamedLanguage))
    runner.freeze(
      settings: RecordingSettingsSnapshot(
        backendType: .parakeet, backendSupportsLanguageDetection: false,
        languageMode: .locked("en"), wordCorrectionEnabled: false, fillerRemovalEnabled: false,
        emojiFormatterEnabled: false, spokenPunctuationEnabled: true,
        spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: true,
        llmProvider: LLMProvider.egOne.rawValue, llmModel: LLMProvider.egOneModelName,
        egOneSize: nil, s1Control: nil, englishSpelling: nil, casualModeEnabled: false),
      vocabulary: nil, cloudModelList: nil)
    let words = "We talked about the launch schedule for a long period before finalizing the dates"
    let result = try await runner.polishSavedDictation(words, language: "en")
    #expect(result?.contains(words) == true)
  }
  nonisolated static let namedPolishPrompt =
    EGOneEnvelopePromptBuilder.systemPrompt
    + " The transcript is in Polish; write the cleaned text in Polish."
  static let egOneSnapshot = RecordingSettingsSnapshot(
    backendType: .parakeet, backendSupportsLanguageDetection: false,
    languageMode: .auto, wordCorrectionEnabled: false, fillerRemovalEnabled: false,
    emojiFormatterEnabled: false, spokenPunctuationEnabled: false, spokenPunctuationStartWords: nil,
    spokenPunctuationEnglishPeriodWord: nil,
    llmProvider: LLMProvider.egOne.rawValue, llmModel: LLMProvider.egOneModelName, egOneSize: nil, s1Control: nil,
    englishSpelling: nil, casualModeEnabled: nil)

  /// A part cannot run before the import's configuration is frozen. This is a programming error rather
  /// than a user-facing one, and it fails loudly instead of running under whatever the defaults happen
  /// to be — which would silently polish with the wrong provider.
  @Test("a part refuses to run before the import is configured")
  func partRefusesBeforeFreeze() async {
    let runner = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)

    await #expect(throws: FileImportRunnerError.notConfigured) {
      _ = try await runner.process(part: "some words")
    }
  }

  /// The floor: a part whose polish did not land shows its deterministic text and is MARKED, never
  /// hidden and never dropped.
  @Test("an unpolished part reports itself as unpolished and still carries text")
  func unpolishedPartKeepsItsText() {
    let outcome = FileImportRunner.PartOutcome(
      text: "the deterministic floor", polishedText: nil)

    #expect(outcome.displayText == "the deterministic floor")
    #expect(outcome.isUnpolished)
  }

  @Test("a polished part shows the polished text")
  func polishedPartShowsPolish() {
    let outcome = FileImportRunner.PartOutcome(
      text: "the floor", polishedText: "The polished sentence.")

    #expect(outcome.displayText == "The polished sentence.")
    #expect(!outcome.isUnpolished)
  }

  /// **A step that was never asked to run did not fail.**
  ///
  /// With the user's polisher set to None, every part comes back with no
  /// polished text — the same shape as a part whose polisher was asked and could
  /// not answer. One field carried both meanings, so a document the user
  /// deliberately chose not to have polished was marked, passage by passage,
  /// "This passage could not be cleaned up": the app accusing itself of failing
  /// at something nobody asked for. Found by Codex.
  ///
  /// The deterministic cleanup DID run and DID succeed, which is why the text is
  /// still worth showing without a warning over it.
  @Test("a part nobody asked to polish is not reported as a failure")
  func skippedPolishIsNotAFailure() {
    let skipped = FileImportRunner.PartOutcome(
      text: "the deterministic floor", polishedText: nil,
      polishAttempted: false)

    #expect(skipped.displayText == "the deterministic floor")
    #expect(!skipped.isUnpolished, "a skipped polish was reported as a failed one")
    #expect(!skipped.wasPolishAttempted)
  }

  /// The other direction, so a rule that called everything "skipped" would fail
  /// too: an asked-for polish that did not answer IS a failure and stays marked.
  @Test("a polish that was asked for and did not answer is still a failure")
  func attemptedPolishThatFailedIsStillMarked() {
    let failed = FileImportRunner.PartOutcome(
      text: "the deterministic floor", polishedText: nil,
      polishAttempted: true)

    #expect(failed.isUnpolished, "a real polish failure stopped being marked")
    #expect(failed.wasPolishAttempted)
  }

  /// #3904: an on-device polish that times out was asked and did not answer, so its part is
  /// attempted and unpolished and keeps its deterministic text. A deliberate skip stays a
  /// bypass, so its part is neither.
  @Test(
    "an on-device timeout in an import is an attempted, unpolished part; a deliberate skip is not",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3904"),
    arguments: ["egOne-timeout", "s1Mini-timeout", "egOne-notReady"])
  func anOnDeviceTimeoutIsAnAttemptedUnpolishedPart(arm: String) async throws {
    let provider: LLMProvider = arm.hasPrefix("s1Mini") ? .s1Mini : .egOne
    let error: any Error =
      arm.hasSuffix("timeout") ? TimeoutError(seconds: 15) : LLMError.egOneSkipped(.notReady)
    let factory: BundledLocalPolisherFactories.Factory = { _ in ThrowingPartPolisher(error: error) }
    let runner = FileImportRunner(
      keychainManager: KeychainManager(),
      localPolishers: BundledLocalPolisherFactories(egOne: factory, s1Mini: factory),
      egOneRuntime: ReadyEGOneRuntime(), additionalLocalRuntimes: [:],
      s1MiniRuntime: ReadyEGOneRuntime(), outputClassifierHolder: nil,
      languageIdentifier: { _ in ("en", 0.99) }, promptPlanner: DefaultPromptPlanner())
    runner.freeze(
      settings: LocalPolisherFactorySpy.snapshot(for: provider), vocabulary: nil,
      cloudModelList: nil)

    let outcome = try await runner.process(part: LocalPolisherFactorySpy.transcript)

    let timedOut = arm.hasSuffix("timeout")
    #expect(outcome.polishedText == nil)
    #expect(outcome.displayText == LocalPolisherFactorySpy.transcript)
    #expect(outcome.wasPolishAttempted == timedOut)
    #expect(outcome.isUnpolished == timedOut)
  }
}

private struct ThrowingPartPolisher: TranscriptPolisher {
  let error: any Error
  func polish(
    text: String, instructions: PolishInstructions, config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult { throw error }
}
