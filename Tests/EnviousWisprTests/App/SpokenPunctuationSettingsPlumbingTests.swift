import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #2450: the spoken-punctuation setting as ONE value, carried from the settings store to both pipeline
/// drivers, the recovery snapshot, the file-import snapshot and the cleanup step.
///
/// **Product Outcome.** When these fail the setting a user chose never reaches the step that applies
/// it, or a recovered or imported recording replays under different start words than the ones in force
/// when it was made. Nothing here proves routing: no non-English punctuation is applied in this change
/// (that is the routing chunk), so the start words are carried and observed, not yet used.
@MainActor
@Suite("Spoken punctuation plumbing (#2450)", .tags(.productOutcome))
struct SpokenPunctuationSettingsPlumbingTests {

  private static let allDefaults = [
    "de": "Diktiere", "fr": "Place", "es": "Añade", "it": "Metti", "pl": "Dyktuj", "ru": "Вставить",
    "pt": "Escreva",
  ]
  /// What `effectiveStartWords` returns with nothing customised: the seven defaults plus English, whose
  /// default is no start word (the empty string).
  private static let effectiveDefaults = allDefaults.merging(["en": ""]) { a, _ in a }

  private static func freshSettings() -> SettingsManager {
    SettingsManager(defaults: TestDefaults.suite("SP-2450-\(UUID().uuidString)")!)
  }

  private func makeSync() -> (
    PipelineSettingsSync, SettingsManager, KernelDictationDriver, KernelDictationDriver
  ) {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let settings = Self.freshSettings()
    let sync = PipelineSettingsSync(
      drivers: DictationDriverRoster(parakeet: parakeet, whisper: whisperDriver),
      audioCapture: audio,
      asrManager: asr,
      hotkeyService: HotkeyService(effects: RecordingDesktopHotkeyEffects()), cloudModelList: { nil },
      ollamaRemotenessLookup: { _ in nil })
    return (sync, settings, parakeet, whisperDriver)
  }

  @Test("#3737: Casual mode initially syncs and changes on both drivers")
  func casualModeSync() {
    let (sync, settings, parakeet, whisperDriver) = makeSync()
    settings.casualModeEnabled = true
    sync.applyInitialSettings(settings)
    #expect(parakeet.casualModeEnabled == true)
    #expect(whisperDriver.casualModeEnabled == true)
    for enabled in [false, true] {
      settings.casualModeEnabled = enabled
      sync.handleSettingChanged(.casualModeEnabled, settings: settings)
      #expect(parakeet.casualModeEnabled == enabled)
      #expect(whisperDriver.casualModeEnabled == enabled)
    }
  }

  private func snapshot(
    enabled: Bool?, words: [String: String]?, periodWord: Bool?
  ) -> RecordingSettingsSnapshot {
    RecordingSettingsSnapshot(
      backendType: .parakeet,
      backendSupportsLanguageDetection: false,
      languageMode: .auto,
      wordCorrectionEnabled: false,
      fillerRemovalEnabled: false,
      emojiFormatterEnabled: false,
      spokenPunctuationEnabled: enabled,
      spokenPunctuationStartWords: words,
      spokenPunctuationEnglishPeriodWord: periodWord,
      llmProvider: "none",
      llmModel: "none",
      egOneSize: nil,
      s1Control: nil,
      englishSpelling: nil, casualModeEnabled: nil)
  }

  // MARK: - Settings store to both drivers

  @Test("Initial sync hands both drivers the whole value")
  func initialSyncCarriesTheWholeValue() {
    let (sync, settings, parakeet, whisperDriver) = makeSync()
    settings.spokenPunctuation.enabled = true
    settings.commitSpokenPunctuationStartWord("Sprich", language: "de")
    sync.applyInitialSettings(settings)

    let expected = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    #expect(parakeet.spokenPunctuation == expected)
    #expect(whisperDriver.spokenPunctuation == expected)
  }

  @Test("A live change to either half reaches both drivers")
  func liveChangesReachBothDrivers() {
    let (sync, settings, parakeet, whisperDriver) = makeSync()
    sync.applyInitialSettings(settings)
    #expect(parakeet.spokenPunctuation == SpokenPunctuationSettings.off)

    settings.spokenPunctuation.enabled = true
    sync.handleSettingChanged(.spokenPunctuation, settings: settings)
    #expect(
      parakeet.spokenPunctuation
        == SpokenPunctuationSettings(enabled: true, startWordOverrides: [:], englishPeriodWord: true))
    #expect(whisperDriver.spokenPunctuation == parakeet.spokenPunctuation)

    settings.commitSpokenPunctuationStartWord("Schreibe", language: "de")
    sync.handleSettingChanged(.spokenPunctuation, settings: settings)
    let expected = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Schreibe"], englishPeriodWord: true)
    #expect(parakeet.spokenPunctuation == expected)
    #expect(whisperDriver.spokenPunctuation == expected)
  }

  // MARK: - The cleanup step reads one snapshot of the value

  @Test("The step passes the enabled flag of the value in force to the unchanged English hook")
  func stepPassesEnabledToTheEnglishHook() async throws {
    final class Seen: @unchecked Sendable {
      private let lock = NSLock()
      private var flags: [Bool] = []
      func add(_ flag: Bool) { lock.withLock { flags.append(flag) } }
      var all: [Bool] { lock.withLock { flags } }
    }
    let seen = Seen()
    let step = InverseTextNormalizationStep(requestWork: { request in
      seen.add(request.spokenPunctuation.enabled)
      return ITNWorkResult(text: request.input, punctuationRulesFired: nil)
    }, deadlines: .unbounded)
    let context = TextProcessingContext(text: "hello world", language: nil)

    step.spokenPunctuation = SpokenPunctuationSettings(
      enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    _ = try await step.process(context)
    step.spokenPunctuation = SpokenPunctuationSettings(
      enabled: false, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    _ = try await step.process(context)

    #expect(seen.all == [true, false])
  }

  @Test("A step built in isolation defaults to off with nothing customised")
  func stepDefaultsToOff() {
    #expect(InverseTextNormalizationStep().spokenPunctuation == SpokenPunctuationSettings.off)
  }

  // MARK: - The snapshot reads back as the same value

  @Test("A snapshot reads back its switch and its recorded words; absent means off and none")
  func snapshotReadsBack() {
    let recorded = snapshot(enabled: true, words: Self.allDefaults, periodWord: true)
    #expect(recorded.spokenPunctuationSettings.enabled == true)
    #expect(recorded.spokenPunctuationSettings.startWordOverrides == Self.allDefaults)

    let legacy = snapshot(enabled: nil, words: nil, periodWord: nil)
    #expect(legacy.spokenPunctuationSettings == SpokenPunctuationSettings.off)

    let switchOnly = snapshot(enabled: true, words: nil, periodWord: true)
    #expect(
      switchOnly.spokenPunctuationSettings
        == SpokenPunctuationSettings(enabled: true, startWordOverrides: [:], englishPeriodWord: true))
  }

  @Test("A snapshot read-back drops an invalid recorded word and keeps the rest")
  func snapshotReadBackRevalidates() {
    let tampered = snapshot(enabled: true, words: ["de": "Punkt", "fr": "Sprich", "xx": "Wort", "es": "zwei Worte"], periodWord: true)
    #expect(tampered.spokenPunctuationSettings.startWordOverrides == ["fr": "Sprich"])
  }

  // MARK: - Recovery

  @Test("A recovered take replays under the start words recorded with it")
  func recoveryAppliesTheRecordedValue() {
    let recorded = ["de": "Sprich", "fr": "Place", "es": "Añade", "it": "Metti"]
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(snapshot(enabled: true, words: recorded, periodWord: true))
    #expect(
      processor.inverseTextNormalizationStep.spokenPunctuation
        == SpokenPunctuationSettings(enabled: true, startWordOverrides: recorded, englishPeriodWord: true))
  }

  @Test("A recorded word that equals today's default is still carried")
  func recoveryKeepsADefaultEqualWord() {
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(snapshot(enabled: true, words: Self.allDefaults, periodWord: true))
    #expect(
      processor.inverseTextNormalizationStep.spokenPunctuation.startWordOverrides
        == Self.allDefaults)
  }

  @Test("A spool from before start words replays off with the shipped defaults")
  func legacySpoolReplaysOff() {
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    // Poison first, so the nil branch is shown to WRITE the default rather than leave a fresh one.
    processor.inverseTextNormalizationStep.spokenPunctuation = SpokenPunctuationSettings(
      enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    processor.applySettings(snapshot(enabled: nil, words: nil, periodWord: nil))
    #expect(
      processor.inverseTextNormalizationStep.spokenPunctuation == SpokenPunctuationSettings.off)
    #expect(
      SpokenPunctuationRules.effectiveStartWords(
        overrides: processor.inverseTextNormalizationStep.spokenPunctuation.startWordOverrides)
        == Self.effectiveDefaults)
  }

  // MARK: - File import

  @Test("An import freezes the effective start words at Start")
  func importFreezeCapturesEffectiveWords() {
    let settings = Self.freshSettings()
    settings.spokenPunctuation.enabled = true
    settings.commitSpokenPunctuationStartWord("Sprich", language: "de")

    let frozen = FileImportSettingsFreeze.snapshot(settings: settings, choice: FileSpeechChoice(model: .parakeet))
    #expect(frozen.spokenPunctuationEnabled == true)
    #expect(
      frozen.spokenPunctuationStartWords
        == Self.effectiveDefaults.merging(["de": "Sprich"]) { _, override in override })
  }

  @Test("With nothing customised the import freezes every default, English as no start word")
  func importFreezeCapturesDefaults() {
    let frozen = FileImportSettingsFreeze.snapshot(settings: Self.freshSettings(), choice: FileSpeechChoice(model: .parakeet))
    #expect(frozen.spokenPunctuationEnabled == false)
    #expect(frozen.spokenPunctuationStartWords == Self.effectiveDefaults)
  }

  @Test("A frozen import is unaffected by a later settings change")
  func importFreezeIsAuthoritative() {
    let settings = Self.freshSettings()
    settings.commitSpokenPunctuationStartWord("Sprich", language: "de")
    let frozen = FileImportSettingsFreeze.snapshot(settings: settings, choice: FileSpeechChoice(model: .parakeet))
    settings.commitSpokenPunctuationStartWord("Schreibe", language: "de")
    settings.spokenPunctuation.enabled = true
    #expect(frozen.spokenPunctuationStartWords?["de"] == "Sprich")
    #expect(frozen.spokenPunctuationEnabled == false)
  }

  @Test("The import runner applies the frozen value to the steps it builds")
  func importRunnerAppliesTheFrozenValue() {
    let recorded = ["de": "Sprich", "fr": "Place", "es": "Añade", "it": "Metti"]
    let runner = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    let steps = runner.makeSteps(settings: snapshot(enabled: true, words: recorded, periodWord: true))
    #expect(
      steps.inverseTextNormalization.spokenPunctuation
        == SpokenPunctuationSettings(enabled: true, startWordOverrides: recorded, englishPeriodWord: true))

    let legacy = runner.makeSteps(settings: snapshot(enabled: nil, words: nil, periodWord: nil))
    #expect(legacy.inverseTextNormalization.spokenPunctuation == SpokenPunctuationSettings.off)
  }

  // MARK: - #4216 the period switch travels with the value

  @Test("Turning the period switch off reaches both drivers on initial sync and on change")
  func periodSwitchReachesBothDrivers() {
    let (sync, settings, parakeet, whisperDriver) = makeSync()
    settings.spokenPunctuation.enabled = true
    settings.spokenPunctuation.englishPeriodWord = false
    sync.applyInitialSettings(settings)
    #expect(parakeet.spokenPunctuation.englishPeriodWord == false)
    #expect(whisperDriver.spokenPunctuation.englishPeriodWord == false)

    settings.spokenPunctuation.englishPeriodWord = true
    sync.handleSettingChanged(.spokenPunctuation, settings: settings)
    #expect(parakeet.spokenPunctuation.englishPeriodWord == true)
    #expect(whisperDriver.spokenPunctuation.englishPeriodWord == true)
  }

  @Test("A recovered take and an import replay the recorded period switch OFF")
  func recordedPeriodSwitchOffIsReplayed() {
    let processor = RecoveryTextProcessor(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests, cloudModelList: nil)
    processor.applySettings(snapshot(enabled: true, words: [:], periodWord: false))
    #expect(processor.inverseTextNormalizationStep.spokenPunctuation.englishPeriodWord == false)

    let runner = FileImportRunner(
      keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    let steps = runner.makeSteps(settings: snapshot(enabled: true, words: [:], periodWord: false))
    #expect(steps.inverseTextNormalization.spokenPunctuation.englishPeriodWord == false)
  }

  @Test("A file import freezes the period switch, and a later change does not reach the freeze")
  func periodSwitchIsFrozenAtStart() {
    let settings = Self.freshSettings()
    #expect(FileImportSettingsFreeze.snapshot(settings: settings, choice: FileSpeechChoice(model: .parakeet)).spokenPunctuationEnglishPeriodWord == true)
    settings.spokenPunctuation.englishPeriodWord = false
    let frozen = FileImportSettingsFreeze.snapshot(settings: settings, choice: FileSpeechChoice(model: .parakeet))
    settings.spokenPunctuation.englishPeriodWord = true
    #expect(frozen.spokenPunctuationEnglishPeriodWord == false)
    #expect(frozen.spokenPunctuationSettings.englishPeriodWord == false)
  }
}
