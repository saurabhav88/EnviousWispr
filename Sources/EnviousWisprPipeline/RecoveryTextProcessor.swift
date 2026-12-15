import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import Foundation

// MARK: - Recovery text-processing seam (#1063 PR0)
//
// Recovery must run the SAME post-ASR text chain a live dictation runs
// (word correction -> learned-word check -> filler removal -> emoji -> inverse text normalization ->
// LLM polish -> emoji restore), but OUTSIDE the live kernel. The chain's runner
// and steps are internal to Pipeline and not reusable from the App layer, so
// this is the small PUBLIC seam that reuses the internal `TextProcessingRunner`
// + the same step instances.
//
// It is a limb of a limb: a recovered transcript that fails to polish lands as
// raw text (the raw-fallback contract), exactly like a live dictation whose
// polish limb fails.

/// The outcome of running the recovery text chain on a recovered transcript.
public struct RecoveryTextOutcome: Sendable {
  /// The deterministic text after the non-polish steps (the raw-fallback floor).
  public let text: String
  /// The polished text, or nil when polish was disabled / failed / skipped.
  public let polishedText: String?
  /// A user-surfacable polish error, or nil. Recovery still saves `text`.
  public let polishError: String?

  public init(text: String, polishedText: String?, polishError: String?) {
    self.text = text
    self.polishedText = polishedText
    self.polishError = polishError
  }
}

/// Runs the standard post-ASR text chain on a recovered transcript.
@MainActor
public final class RecoveryTextProcessor {
  private let steps: LimbSteps
  /// The polish step this processor replays through, for a test to read what
  /// `applySettings` wrote. `internal`, reached only via `@testable`; the same
  /// seam shape `LLMPolishStep.makePolisher` offers, and a read, never a knob.
  var llmPolishStep: LLMPolishStep { steps.llmPolish }
  /// The ITN step this replay built, so a test can see which spoken-punctuation setting reached it (#2450).
  var inverseTextNormalizationStep: InverseTextNormalizationStep { steps.inverseTextNormalization }
  private let runner: TextProcessingRunner
  /// The recording's locked decode language (or nil for auto), applied from the
  /// snapshot. Recovery replays under the ORIGINAL language exactly as the live
  /// path derives the runner language from the frozen session config — never a
  /// caller-supplied or re-detected language (Codex PR0 P2).
  private var recordedLanguage: String?
  /// #2614: whether the recording's engine really detected language, from the
  /// snapshot. Defaults to `false` so a `process` call that arrives before
  /// `applySettings` (the public API does not enforce the order) resolves from
  /// the text rather than trusting a phantom engine.
  private var recordedEngineDetectsLanguage = false
  /// #3124: the spelling in force at record time; a spool from before English (UK) is American.
  private var recordedEnglishSpelling: EnglishSpelling = .american

  /// `cloudModelList` is the list the replay captured when it began (#4353 D6). It is never
  /// read from the spool: recovery polishes under the list current at replay time.
  public init(
    keychainManager: KeychainManager, localPolishers: BundledLocalPolisherFactories,
    cloudModelList: CloudModelList?,
    openAIAuth: OpenAIAuthMode = .apiKey,
    outputClassifierHolder: OutputClassifierHolder? = nil,
    egOneRuntime: (any EGOneEndpointProviding)? = nil,
    additionalLocalRuntimes: [LocalPolishModelID: any EGOneEndpointProviding] = [:],
    s1MiniRuntime: (any EGOneEndpointProviding)? = nil,
    checkerSelectionProvider: (@MainActor (LocalPolishModelID, String?) async -> LearnedWordCheckerSelection)? = nil
  ) {
    let llmPolish = LLMPolishStep(
      keychainManager: keychainManager, localPolishers: localPolishers, telemetry: .silent())
    // Standalone (no live kernel attached): no streaming/lifecycle callbacks.
    llmPolish.onWillProcess = nil
    llmPolish.onToken = nil
    llmPolish.outputClassifierHolder = outputClassifierHolder
    llmPolish.cloudModelList = cloudModelList
    llmPolish.openAIAuth = openAIAuth
    // #5393: a recovered take polishes at standard speed.
    llmPolish.fasterPolish = false
    // #1271: recovery polishes through the SAME EG-1 server as live dictation
    // (or silently skips when it is not ready) — never crashes on a nil handle.
    llmPolish.egOneRuntime = egOneRuntime
    for (model, runtime) in additionalLocalRuntimes { llmPolish.localRuntimes[model] = runtime }
    // #2649: a recovered take is re-polished under the settings it was
    // captured with, so the second engine needs its handle here too.
    llmPolish.s1MiniRuntime = s1MiniRuntime
    // `emojiRestore` is the final limb (#761): always-on and data-driven, it
    // no-ops unless the recovered take polished under a RESTORING path (Apple
    // Intelligence, or local Ollama since #1948) and a glyph was dropped, so it
    // needs no settings from the snapshot.
    self.steps = LimbSteps(
      snippetExpansion: SnippetExpansionStep(),
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: llmPolish,
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
    self.steps.learnedWordCheck.selectionProvider = checkerSelectionProvider
    // #945 / #1446 / #1461: crash recovery is invisible to live-polish
    // telemetry. The runner and LLMPolishStep each own separate emitter sets,
    // so recovery constructs both with their complete `.silent` presets.
    // Recovery's own coarse result reporting remains owned by its replay flow.
    self.runner = TextProcessingRunner(telemetry: .silent)
  }

  private var fixLearnedWords = true

  /// Apply the recording's record-time settings snapshot so recovery replays
  /// under the ORIGINAL settings (engine, language, polish provider/model, limb
  /// toggles), NOT the user's current ones — preventing the "recorded in
  /// Spanish, recovered under English" failure. The custom-words VOCABULARY is
  /// not in the snapshot (only its version); PR2 reconstructs and assigns it via
  /// `wordCorrectionStep.correctorVocabulary` separately.
  public func applySettings(_ snapshot: RecordingSettingsSnapshot) {
    fixLearnedWords = snapshot.fixLearnedWords ?? true
    steps.wordCorrection.wordCorrectionEnabled = snapshot.wordCorrectionEnabled
    steps.learnedWordCheck.wordCorrectionEnabled = snapshot.wordCorrectionEnabled
    steps.fillerRemoval.fillerRemovalEnabled = snapshot.fillerRemovalEnabled
    steps.emojiFormatter.emojiFormatterEnabled = snapshot.emojiFormatterEnabled
    // #3737: a spool from before Casual mode records nothing; absent means OFF, the default.
    steps.casualEnding.casualModeEnabled = snapshot.casualModeEnabled ?? false
    // #1794: a legacy spool records no preference for this setting, absence is not an
    // affirmative opt-in, and the founder-directed default is OFF. Does NOT depend on
    // whether the take was ever delivered. #2450: the recorded effective start words travel
    // with it (`RecordingSettingsSnapshot.spokenPunctuationSettings` owns the reading).
    steps.inverseTextNormalization.spokenPunctuation = snapshot.spokenPunctuationSettings
    // Match the live ITN language gate: a LID engine with unknown language skips
    // ITN rather than rewriting possibly-non-English text. Sourced from the
    // record-time capability, never an engine-identity literal (Codex PR0 P2).
    steps.inverseTextNormalization.backendSupportsLID = snapshot.backendSupportsLanguageDetection
    // #4473: the recorded provider and model. A nil model (an EG-1 size this build does not
    // know) skips local polish.
    steps.llmPolish.setPolish(
      provider: LLMProvider(rawValue: snapshot.llmProvider) ?? .none,
      model: snapshot.polishModelID)
    // Replay the RECORDED model, as chosen (#4353 decision 4 supersedes the #1770 swap to the
    // default): a model the provider has withdrawn fails at request time and the recovered
    // take keeps its deterministic text, the same as a live dictation.
    steps.llmPolish.llmModel = snapshot.llmModel
    steps.llmPolish.backend = snapshot.backendType
    // #2649: replay the recorded control-line picks. A spool from before the
    // pickers carries nil and was polished under the shipped default, so that
    // is the honest reproduction rather than the user's current picks.
    steps.llmPolish.s1Control = snapshot.s1Control ?? .default
    // #1831 removed the record-time reasoning setting this used to replay. The
    // reason it existed still holds and is now satisfied structurally rather
    // than by carrying state: a recovered take must polish under the same
    // request shape the live dictation would have used, and that shape is now
    // determined entirely by provider + model, both of which ARE replayed from
    // the snapshot two lines above.
    // No persisted language-detection result for a recovered take; the planner
    // treats nil detection safely.
    steps.llmPolish.languageDetection = nil
    // `polishInstructions` is intentionally left at the step default: the live
    // value (`SettingsManager.activePolishInstructions`) is the constant
    // `.default` since the preset axis was removed (#614), so there is nothing
    // per-recording to restore. The custom-words VOCABULARY (`correctorVocabulary`
    // / `polishVocabulary`) is also not in the snapshot (only its version); PR2
    // reconstructs and assigns it separately.
    // Replay under the recording's locked decode language (or nil for auto),
    // exactly as the live path derives the runner language from the frozen
    // session config's languageMode. Using a caller-supplied or re-detected
    // language instead could rewrite a locked non-English take as English
    // (Codex PR0 P2).
    if case .locked(let code) = snapshot.languageMode {
      recordedLanguage = code
    } else {
      recordedLanguage = nil
    }
    recordedEngineDetectsLanguage = snapshot.backendSupportsLanguageDetection
    recordedEnglishSpelling = snapshot.englishSpelling ?? .american
  }

  /// Assign the CURRENT custom-words vocabulary, best-effort (#1063 PR2). The
  /// snapshot carries only the custom-words VERSION, not the terms, so recovery
  /// cannot replay the exact record-time vocabulary; it applies the user's
  /// current words instead. Recovery promises normal-quality, not byte-exact —
  /// without this, a power user's recovered transcript would skip word
  /// correction the live take had. Caller builds the two vocabularies from the
  /// live custom-words home (`CustomWordsVocabularySplit.split`).
  public func applyCustomWordsVocabulary(
    corrector: CorrectorVocabulary, polish: PolishVocabulary
  ) {
    steps.wordCorrection.correctorVocabulary = corrector
    steps.learnedWordCheck.correctorVocabulary = corrector
    steps.llmPolish.polishVocabulary = polish
  }

  /// Hand recovery the CURRENT snippet store and keyword (#628).
  ///
  /// A separate seam, deliberately parallel to `applyCustomWordsVocabulary` above, because
  /// recovery has exactly the same shape of gap for both: `applySettings` restores record-time
  /// TOGGLES, and the vocabulary CONTENTS are not in that snapshot — only its version. Without
  /// this call the expansion step would replay every recovered dictation against an empty
  /// vocabulary, which fails silently and looks like a recording that simply had no snippets.
  ///
  /// Current-store semantics rather than record-time, matching custom words: a snippet the
  /// user has since edited replays with the text they have now, which is the version they
  /// would expect to be pasted today.
  public func applySnippetVocabulary(_ vocabulary: SnippetVocabulary) {
    steps.snippetExpansion.snippetVocabulary = vocabulary
  }

  /// Run the chain. Limb failures inside the chain (a step erroring or timing
  /// A blank polish is not a polish (#1948). Returns nil for nil, empty, or
  /// whitespace-only input so the caller delivers the deterministic floor instead.
  ///
  /// Named and tested rather than inlined because it encodes the same rule as live
  /// finalization's empty-output floor (`KernelFinalizationWiring` `:349`), which this
  /// replay path does not share. Without it a blank result is saved to History AS the
  /// polished text and reported `polishFellBack: false` (`RecoverySpoolReplayer` `:323`,
  /// `:383`) — telemetry claiming a polish succeeded when it produced nothing.
  static func usablePolish(_ polished: String?) -> String? {
    guard let polished,
      !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return polished
  }

  /// out) are absorbed by the runner and surface as a raw-fallback outcome;
  /// only cancellation propagates, and that too falls back to raw.
  public func process(rawText: String, targetAppName: String? = nil) async
    -> RecoveryTextOutcome
  {
    do {
      let frozenCorrectorVocabulary = steps.wordCorrection.correctorVocabulary
      // #2614: no persisted per-take engine answer exists for a recovered take, so
      // the engine rung reports nothing and the runner resolves from the lock or
      // the text — the same ladder the live path walks.
      let result = try await runner.run(
        rawText: rawText,
        evidence: LanguageEvidence(
          lockedLanguage: recordedLanguage,
          engineDetectsLanguage: recordedEngineDetectsLanguage,
          engineReportedLanguage: nil,
          englishSpelling: recordedEnglishSpelling),
        targetAppName: targetAppName,
        steps: steps.orderedChain,
        frozenCorrectorVocabulary: frozenCorrectorVocabulary, fixLearnedWords: fixLearnedWords)
      // #1948: a BLANK polish is not a polish. Live finalization has an empty-output
      // recovery floor (`KernelFinalizationWiring` `:349`) that turns "" into the intact
      // deterministic text; this replay path has none, so a blank result would be saved to
      // History as the polished text AND reported as `polishFellBack: false`
      // (`RecoverySpoolReplayer` `:323`, `:383`) — telemetry claiming a polish succeeded
      // when it produced nothing. Reachable the same way as on the live path:
      // `OllamaConnector` accepts a whitespace response as success and trims it to "", and
      // `validatePolishOutput` has no empty guard below 10 input words.
      //
      // Normalising to nil here delivers `context.text`, the post-ITN deterministic floor,
      // which is what the live path's floor produces for the same input.
      // #628. Before `usablePolish`, and before either field is read: this replay path has no
      // empty-output floor of its own (see the comment above), so a sentinel reaching
      // `RecoveryTextOutcome` would be written to History with nothing left to resolve it.
      // The finalizer does NOT replace `usablePolish` — it resolves snippets, `usablePolish`
      // normalises a blank polish, and the two answer different questions.
      var context = result.context
      SnippetFinalizer.finalize(&context)
      return RecoveryTextOutcome(
        text: context.text,
        polishedText: Self.usablePolish(context.polishedText),
        polishError: result.polishError)
    } catch {
      return RecoveryTextOutcome(text: rawText, polishedText: nil, polishError: nil)
    }
  }
}
