import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline

/// The public recovery text-processing seam (#1063 PR0) must run the SAME chain
/// a live dictation runs, configured by the recording's settings snapshot. With
/// polish disabled (provider `.none`) the deterministic steps are observable, so
/// these tests prove the chain actually runs and honors the snapshot toggles.
@MainActor
@Suite("Recovery text processor (#1063)")
struct RecoveryTextProcessorTests {

  private func snapshot(
    fillerRemoval: Bool, provider: String = "none",
    backendType: ASRBackendType = .parakeet, lidCapable: Bool = false,
    languageMode: LanguageMode = .auto,
    s1Control: S1ControlSettings? = nil,
    englishSpelling: EnglishSpelling? = nil,
    casualMode: Bool? = nil,
    spokenPunctuation: Bool = false,
    periodWord: Bool? = nil
  ) -> RecordingSettingsSnapshot {
    RecordingSettingsSnapshot(
      backendType: backendType,
      backendSupportsLanguageDetection: lidCapable,
      languageMode: languageMode,
      wordCorrectionEnabled: false,
      fillerRemovalEnabled: fillerRemoval,
      emojiFormatterEnabled: false,
      spokenPunctuationEnabled: spokenPunctuation, spokenPunctuationStartWords: nil,
      spokenPunctuationEnglishPeriodWord: periodWord,
      customWordsVersion: nil,
      llmProvider: provider,
      llmModel: "none",
      egOneSize: nil,
      polishPromptVersion: nil,
      s1Control: s1Control,
      englishSpelling: englishSpelling, casualModeEnabled: casualMode)
  }

  /// #2649: a recovered take polishes under the tone the user had picked WHEN
  /// THEY SPOKE, and a spool from before the pickers existed replays under the
  /// shipped default, because that is what it was polished under.
  @Test("the snapshot's S1-mini picks reach the polish step, and a legacy spool gets the default")
  func s1ControlReplaysFromSnapshot() {
    let picks = S1ControlSettings(styling: .formal, structure: .prose, context: .email)
    #expect(picks != .default, "a default-valued pick could not show the write happened")

    let recorded = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    recorded.applySettings(snapshot(fillerRemoval: false, s1Control: picks))
    #expect(recorded.llmPolishStep.s1Control == picks)

    let legacy = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    // Poison first, so the nil branch is shown to WRITE the default rather than
    // merely leave a fresh step's default in place.
    legacy.llmPolishStep.s1Control = picks
    legacy.applySettings(snapshot(fillerRemoval: false, s1Control: nil))
    #expect(legacy.llmPolishStep.s1Control == .default)
  }

  @Test("the recovery chain runs the standard steps end to end, polish disabled")
  func chainRunsEndToEnd() async {
    // Inverse text normalization is the robust observable transform here (its
    // 2s runner budget tolerates CPU-saturated parallel runs, unlike filler
    // removal's 50ms budget — `tests-no-real-time-scheduling-precision`). A
    // non-LID engine with auto language runs ITN. Proves the seam executes the
    // chain and keeps polish off under provider .none.
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(snapshot(fillerRemoval: true))
    let outcome = await processor.process(rawText: "the code is two zero three")
    #expect(outcome.text == "the code is 203")
    #expect(outcome.polishedText == nil)  // provider .none ⇒ no polish
    #expect(outcome.polishError == nil)
  }

  /// #3124: a recovered take replays under the spelling in force when it was recorded, and a spool
  /// from before English (UK) replays American.
  @Test("a British recording recovers British; a legacy spool recovers American")
  func englishSpellingReplays() async {
    let british = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    british.applySettings(
      snapshot(fillerRemoval: false, languageMode: .locked("en"), englishSpelling: .british))
    let britishOutcome = await british.process(rawText: "the color of the center")
    #expect(britishOutcome.text == "the colour of the centre")
    #expect(britishOutcome.polishedText == nil)  // provider .none: polish bypassed

    let legacy = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    legacy.applySettings(
      snapshot(fillerRemoval: false, languageMode: .locked("en"), englishSpelling: nil))
    let legacyOutcome = await legacy.process(rawText: "the color of the center")
    #expect(legacyOutcome.text == "the color of the center")
  }

  /// #3737: a recovered take keeps or drops its final full stop as the live take did, and a spool
  /// from before Casual mode replays with it OFF.
  @Test("Casual mode replays from the snapshot; a legacy spool keeps the full stop")
  func casualModeReplays() async {
    let casual = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    casual.applySettings(
      snapshot(fillerRemoval: false, languageMode: .locked("en"), casualMode: true))
    let casualOutcome = await casual.process(rawText: "see you soon.")
    #expect(casualOutcome.text.hasSuffix("soon"))

    let legacy = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    legacy.applySettings(
      snapshot(fillerRemoval: false, languageMode: .locked("en"), casualMode: nil))
    let legacyOutcome = await legacy.process(rawText: "see you soon.")
    #expect(legacyOutcome.text.hasSuffix("soon."))
  }

  /// #4216: a recovered take replays under the period switch recorded with it; a spool from before the
  /// switch replays with "period" still a command.
  @Test("a recording made with the period switch OFF recovers with the word kept; a legacy spool converts it")
  func periodSwitchReplays() async {
    let spoken = "We met over a period of weeks full stop"
    let off = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    off.applySettings(
      snapshot(
        fillerRemoval: false, languageMode: .locked("en"), spokenPunctuation: true,
        periodWord: false))
    let offOutcome = await off.process(rawText: spoken)
    #expect(offOutcome.text == "We met over a period of weeks.")

    let legacy = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    legacy.applySettings(
      snapshot(
        fillerRemoval: false, languageMode: .locked("en"), spokenPunctuation: true, periodWord: nil))
    let legacyOutcome = await legacy.process(rawText: spoken)
    #expect(legacyOutcome.text.contains("period") == false, "\(legacyOutcome.text)")
    #expect(legacyOutcome.text.hasSuffix("weeks."))
  }

  @Test("disabling filler removal in the snapshot leaves the text untouched")
  func snapshotTogglesThreadThrough() async {
    let input = "um hello uh there world"
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(snapshot(fillerRemoval: false))
    let outcome = await processor.process(rawText: input)
    #expect(outcome.text == input)
    #expect(outcome.polishedText == nil)
  }

  /// The recovered take must hit the SAME inverse-text-normalization language
  /// gate the live pipeline does (Codex PR0 P2). Since #2614 both engines resolve
  /// the language through the runner: a recovered take has no persisted engine
  /// answer, so the text itself decides, and confidently English text runs ITN
  /// on BOTH engines. Before #2614 the Whisper arm skipped (`lid_backend_nil`)
  /// because nil meant "unknown"; nil now means "the resolver abstained", and it
  /// does not abstain on this sentence.
  @Test("the ITN language gate matches the live pipeline for the recorded engine")
  func itnLanguageGateMatchesLiveEngine() async {
    let spoken = "call me at two zero three"

    // Non-LID engine (Parakeet-class): English text runs ITN → digits.
    let parakeet = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    parakeet.applySettings(
      snapshot(fillerRemoval: false, backendType: .parakeet, lidCapable: false))
    let parakeetOut = await parakeet.process(rawText: spoken)
    #expect(parakeetOut.text == "call me at 203")

    // LID engine (Whisper): the text resolves to English, so ITN runs here too
    // (#2614 closed the Automatic dead path on this engine).
    let whisperProcessor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    whisperProcessor.applySettings(
      snapshot(fillerRemoval: false, backendType: .whisper, lidCapable: true))
    let whisperOut = await whisperProcessor.process(rawText: spoken)
    #expect(whisperOut.text == "call me at 203")
  }

  /// #2614: an Automatic snapshot on the default engine used to replay Dutch under
  /// English rules and strip every "er" (there). The runner now resolves the
  /// language from the text, so the filler table protects it.
  @Test("#2614 an Automatic Dutch take on the default engine keeps every \"er\"")
  func automaticDutchTakeKeepsEr() async {
    let spoken = "Er zijn er nog twee over, dus we hebben er genoeg."
    // Control: the English rules alone would have damaged this exact sentence.
    #expect(FillerRemovalStep.removingFillers(from: spoken, language: nil) != spoken)

    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(
      snapshot(fillerRemoval: true, backendType: .parakeet, lidCapable: false))
    let outcome = await processor.process(rawText: spoken)
    #expect(outcome.text == spoken)
  }

  /// A take recorded with a LOCKED non-English language must replay under THAT
  /// language, derived from the snapshot — not nil/auto — so the chain never
  /// rewrites it as English (Codex PR0 P2). With Spanish locked, the English-
  /// only ITN must skip, leaving the spoken-form numbers intact.
  @Test("a locked non-English snapshot replays under its own language")
  func lockedLanguageReplaysUnderSnapshot() async {
    let spoken = "llamame al dos cero tres two zero three"
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    // Non-LID engine: were the locked language NOT applied, language would be
    // nil and ITN would run (non-LID + nil) and rewrite "two zero three" → 203.
    processor.applySettings(
      snapshot(
        fillerRemoval: false, backendType: .parakeet, lidCapable: false,
        languageMode: .locked("es")))
    let outcome = await processor.process(rawText: spoken)
    #expect(outcome.text == spoken)  // Spanish locked ⇒ English ITN skipped
  }

  /// #4473: a recovered take polishes through the connector factory the replay was GIVEN for
  /// the model it was recorded under, on that model's endpoint. When it is wrong, a recovered
  /// S1-mini take is read by EG-1's connector (or the reverse) or gets no polish, silently.
  @Test(
    "#4473 a recovered take polishes through the supplied factory of its recorded bundled model",
    arguments: [LLMProvider.egOne, .s1Mini])
  func recoveryUsesTheSuppliedFactory(provider: LLMProvider) async {
    let spy = LocalPolisherFactorySpy()
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: spy.factories, cloudModelList: nil,
      egOneRuntime: ReadyEGOneRuntime(), s1MiniRuntime: ReadyEGOneRuntime())
    processor.applySettings(LocalPolisherFactorySpy.snapshot(for: provider))
    let outcome = await processor.process(rawText: LocalPolisherFactorySpy.transcript)
    #expect(outcome.polishError == nil)
    #expect(outcome.polishedText == LocalPolisherFactorySpy.answer(for: provider))
    spy.expectOnlyFactory(of: provider)
  }

  /// A recording from a newer build names an EG-1 size this build does not know: its words stay
  /// as the deterministic steps left them, and no other size's server answers. The dictionary
  /// model is in the app, so the word check asks it whatever the size (#5673).
  @Test("#4473 a recovered take of an unknown EG-1 size reaches no server")
  func recoveryOfAnUnknownSizeReachesNothing() async {
    let spoken = LocalPolisherFactorySpy.transcript + " and the day toast regenerated my project"
    let vocabulary = CorrectorVocabulary(
      terms: [
        .init(
          canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"],
          learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
      ], generation: 1)
    func run(_ snapshot: RecordingSettingsSnapshot) async -> (
      outcome: RecoveryTextOutcome, spy: LocalPolisherFactorySpy, checkerCalls: Int
    ) {
      let spy = LocalPolisherFactorySpy()
      var checkerCalls = 0
      let processor = RecoveryTextProcessor(
        keychainManager: KeychainManager(), localPolishers: spy.factories, cloudModelList: nil,
        egOneRuntime: ReadyEGOneRuntime(), s1MiniRuntime: ReadyEGOneRuntime(),
        learnedWordChecker: {
          checkerCalls += 1
          return nil
        })
      processor.applySettings(snapshot)
      processor.applyCustomWordsVocabulary(corrector: vocabulary, polish: .empty)
      return (await processor.process(rawText: spoken), spy, checkerCalls)
    }

    // The deterministic text: the same take with polish off.
    let baseline = await run(LocalPolishExactModelTests.snapshot(provider: .none, size: nil))
    let unknown = await run(LocalPolishExactModelTests.snapshot(provider: .egOne, size: "giant"))
    #expect(unknown.outcome.polishedText == nil)
    #expect(unknown.outcome.text == baseline.outcome.text)
    #expect(unknown.spy.egOneEndpoints.isEmpty && unknown.spy.s1MiniEndpoints.isEmpty)
    #expect(unknown.checkerCalls == 1)

    // Control: no size saved means the full size, which does reach its server.
    let full = await run(LocalPolishExactModelTests.snapshot(provider: .egOne, size: nil))
    #expect(full.spy.egOneEndpoints == [LocalPolisherFactorySpy.endpoint])
    #expect(full.checkerCalls == 1)
  }

  // MARK: - Telemetry silence (#945, extended by #1446)

  /// A `KeychainManager` whose reads always throw, driving the cloud connector's
  /// `getAPIKey` catch arm (`.apiKeyUnreadable`, #1446). The `.legacyFiles` backend
  /// is the DEBUG/dev one, so the founder's real Keychain is never touched, and the
  /// throw lands before any network request is built.
  private struct UnreadableKeyStore: LegacyKeyFileStorage {
    func store(key: String, value: String) throws { throw KeyStoreError.storeFailed(-1) }
    func retrieve(key: String) throws -> String { throw KeyStoreError.retrieveFailed(-1) }
    func delete(key: String) throws {}
  }

  @Test("a recovered take whose polish fails still lands as deterministic text with its notice")
  func recoveryPolishFailureFallsBackToRawWithNotice() async {
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(backend: .legacyFiles, legacyStore: UnreadableKeyStore()),
      localPolishers: .llamaForTests,
      cloudModelList: nil)
    processor.applySettings(snapshot(fillerRemoval: false, provider: "openAI"))

    // Long enough to clear the polish step's short-transcript short-circuit.
    let outcome = await processor.process(
      rawText: "so i was thinking we could maybe ship the new thing some time next week or so")

    #expect(outcome.polishedText == nil)
    // #1446: `.apiKeyUnreadable` reuses `.apiKeyMissing`'s copy verbatim, so the
    // split is invisible to the user even on the recovery path.
    #expect(
      outcome.polishError == "AI polish skipped: no OpenAI API key set yet. Add one in Settings.")
  }

  /// #945 / #1446: recovery must emit NO polish telemetry — a live-only metric.
  ///
  /// Asserted against the source rather than by observing telemetry, deliberately.
  /// The seams are private to the runner, so the only behavioral observation point
  /// is a process-global delegate; a negative assertion through one can pass
  /// vacuously when a sibling suite replaces the hook mid-`await`, which makes it a
  /// guard that silently stops guarding (`swift-patterns.md`
  /// `tests-no-process-global-mutable-delegate`). Reading the wiring is race-free
  /// and strictly stronger: it fails if recovery hand-rolls its own seams, which is
  /// exactly the mistake `TextProcessingRunner.TelemetrySeams.silent` exists to
  /// prevent.
  @Test(
    "RecoveryTextProcessor silences telemetry via the one .silent value, not per-seam closures",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "a second telemetry seam must not be left live in crash recovery")
  )
  func recoveryWiresTheSilentSeams() throws {
    let path = RepoRoot.url.appending(
      path: "Sources/EnviousWisprPipeline/RecoveryTextProcessor.swift")
    let source = try String(contentsOf: path, encoding: .utf8)
    let code = source.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.hasPrefix("//") }
      .joined(separator: " ")

    // Bound to locals so a failure prints the verdict, not the whole source file.
    let buildsRunnerFromSilent = code.contains("TextProcessingRunner(telemetry: .silent)")
    // Hand-rolled seams here are the regression: they silence what exists today and
    // silently miss whatever seam is added tomorrow. (`recordPolishSkipped` is the
    // one that WAS missed — it called TelemetryService directly until the cloud
    // review of PR #1460 found it.)
    let handRolledSeams = ["captureError:", "recordPolishFailed:", "recordPolishSkipped:"]
      .filter { code.contains($0) }

    #expect(buildsRunnerFromSilent)
    #expect(handRolledSeams.isEmpty, "recovery must name .silent, not per-seam closures")
  }

  /// #1461: `TextProcessingRunner.TelemetrySeams.silent` only ever covered the
  /// RUNNER's own three seams — it cannot reach `LLMPolishStep`'s own emitters,
  /// which fired identically on a live take and a recovered replay until this
  /// plan gave the step its own `.live`/`.silent` seam. Same static-source-check
  /// pattern as `recoveryWiresTheSilentSeams` above, not a process-global hook
  /// (`swift-patterns.md` RULE: tests-no-process-global-mutable-delegate) —
  /// deliberately proving the real construction call site, not just that
  /// `.silent` behaves correctly in isolation (that's `LLMPolishStepTelemetryTests`).
  @Test(
    "RecoveryTextProcessor silences LLMPolishStep's own telemetry via .silent, not per-seam closures",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1461",
      "LLMPolishStep's own emitters must not leak into crash recovery")
  )
  func recoveryWiresLLMPolishStepSilent() throws {
    let path = RepoRoot.url.appending(
      path: "Sources/EnviousWisprPipeline/RecoveryTextProcessor.swift")
    let source = try String(contentsOf: path, encoding: .utf8)
    let code = source.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.hasPrefix("//") }
      .joined(separator: " ")

    // #4473: the call now spans two source lines; `code` joins lines with one space.
    let buildsStepFromSilent = code.contains(
      "LLMPolishStep( keychainManager: keychainManager, localPolishers: localPolishers, "
        + "telemetry: .silent()")
    let handRolledSeams = [
      "limbFailureObserved:", "breadcrumbStarted:", "captureProviderInitError:",
      "captureAFMPolishError:", "breadcrumbCompleted:", "recordPolishSkipped:",
    ].filter { code.contains($0) }

    #expect(buildsStepFromSilent)
    #expect(handRolledSeams.isEmpty, "recovery must name .silent, not per-seam closures")
  }

  // MARK: - The replay seam requests the recorded model as chosen (#4353)


  /// The WIRING, proved without adding a production test seam (`steps` is private by
  /// design; the established pattern in this file is a static source check).
  ///
  /// #4353 decision 4 supersedes #1770 here: recovery replays the recorded model as chosen.
  /// Swapping a withdrawn id for the default made the requested model disagree with the one
  /// the user chose and still sees in Settings.
  @Test("the replay seam requests the snapshot model as recorded")
  func recoveryReplaysRecordedModel() throws {
    let path = RepoRoot.url.appending(
      path: "Sources/EnviousWisprPipeline/RecoveryTextProcessor.swift")
    let source = try String(contentsOf: path, encoding: .utf8)
    let code = source.split(separator: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.hasPrefix("//") }
      .joined(separator: " ")

    #expect(code.contains("steps.llmPolish.llmModel = snapshot.llmModel"))
    #expect(code.contains("replacingRetiredModel") == false)
  }
  // MARK: - Blank polish never reaches History (#1948, emoji design review Q1)

  /// Live finalization turns an empty polish into the deterministic floor
  /// (`KernelFinalizationWiring` `:349`); this replay path has no such floor. Without
  /// normalisation a blank result is saved to History AS the polished text and reported
  /// `polishFellBack: false` — telemetry claiming a polish succeeded when it produced
  /// nothing. Reachable the same way as live: `OllamaConnector` accepts a whitespace
  /// response as success and trims it to "", and `validatePolishOutput` has no empty guard
  /// below 10 input words.
  @Test(
    "blank polish normalises to nil so recovery delivers the deterministic floor",
    arguments: [nil, "", "   ", "\n", " \n\t "])
  func blankPolishBecomesNil(polished: String?) {
    #expect(RecoveryTextProcessor.usablePolish(polished) == nil)
  }

  /// Two-way control: real content must survive untouched, including text that merely
  /// contains whitespace. Without this, returning nil unconditionally would pass above.
  @Test(
    "a non-blank polish is returned unchanged",
    arguments: ["Ship it.", "  padded but real  ", "🙏", "line one\nline two"])
  func nonBlankPolishSurvives(polished: String) {
    #expect(RecoveryTextProcessor.usablePolish(polished) == polished)
  }

}
