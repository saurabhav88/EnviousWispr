@preconcurrency import AVFoundation
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPipeline
@testable import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Unit tests for `DictationSessionConfigFactory.make(...)` (PR5 of epic #763).
///
/// The factory body is lifted verbatim from `the former root state(triggerSource:)`,
/// so end-to-end behavior is exercised by existing the former root state toggleRecording tests
/// and the runtime UAT. These tests pin three deterministic data-transformation
/// invariants: trigger-source passthrough, LLM-model resolution per provider,
/// and settings passthrough on the parakeet-idle path (the common case).
///
/// Pipeline-state branching (whisper `.ready` etc.) is covered end-to-end by
/// `HeartPathIntegrationTests` after this PR rewires `toggleRecording` through
/// the factory.
@MainActor
@Suite("DictationSessionConfigFactory — make()")
struct DictationSessionConfigFactoryTests {

  // MARK: - Trigger source passthrough

  @Test("trigger source flows through to the config")
  func triggerSourcePassthrough() async throws {
    let harness = try Harness.make(backend: .parakeet)

    for source in TriggerSource.allCases {
      let config = DictationSessionConfigFactory.make(
        asrManager: harness.asrManager,
        kernelDriver: harness.kernelDriver,
        whisperKernelDriver: harness.whisperKernelDriver,
        settings: harness.settings,
        polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
        polishWireModel: harness.settings.effectiveLLMModel,
        fixLearnedWords: harness.settings.fixLearnedWords,
        triggerSource: source
      )
      #expect(config.triggerSource == source, "triggerSource=\(source) must pass through")
    }
  }

  @Test("Smart insertion is frozen at recording start by the production factory")
  func smartInsertionFrozenAtRecordingStart() async throws {
    // Drives the REAL factory against a mutated SettingsManager. Two
    // independently constructed test configs would pass even if the factory
    // ignored the setting entirely, which is why that version was replaced.
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.smartInsertion = true

    let captured = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    // The user flips the switch mid-dictation.
    harness.settings.smartInsertion = false
    let next = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    #expect(captured.smartInsertion == true, "the in-flight config must not follow the setting")
    #expect(next.smartInsertion == false, "the next recording observes the new value")
  }

  @Test("#4841: the silent-mic warning switch is frozen at recording start by the production factory")
  func silentMicWarningsFrozenAtRecordingStart() async throws {
    let harness = try Harness.make(backend: .parakeet)
    // The harness store outlives this test, and this test turns the switch off below; it sets its
    // own starting value and puts it back, so neither run order nor a rerun decides the outcome.
    #expect(SettingsDefaultValues.silentMicWarnings == true, "the switch ships on (founder decision)")
    let original = harness.settings.silentMicWarnings
    harness.settings.silentMicWarnings = true
    defer { harness.settings.silentMicWarnings = original }

    let captured = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    // The user turns the warning off mid-dictation.
    harness.settings.silentMicWarnings = false
    let next = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    #expect(captured.silentMicWarningsEnabled == true, "the in-flight config must not follow the setting")
    #expect(next.silentMicWarningsEnabled == false, "the next recording observes the new value")
  }

  /// #3124: the factory freezes the EFFECTIVE spelling. British needs an English lock; the same
  /// stored preference under another language is American; a change after `make` belongs to the
  /// next recording.
  @Test("English spelling is frozen as the effective value at recording start")
  func englishSpellingFrozenAsEffectiveValue() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.languageMode = .locked("en")
    harness.settings.englishSpelling = .british
    let make = {
      DictationSessionConfigFactory.make(
        asrManager: harness.asrManager,
        kernelDriver: harness.kernelDriver,
        whisperKernelDriver: harness.whisperKernelDriver,
        settings: harness.settings,
        polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
        polishWireModel: harness.settings.effectiveLLMModel,
        fixLearnedWords: harness.settings.fixLearnedWords,
        triggerSource: .pttHotkey)
    }
    let british = make()
    #expect(british.englishSpelling == .british)
    #expect(british.lockedLanguageCode == "en", "the engine still receives plain English")

    harness.settings.languageMode = .locked("de")
    let german = make()
    #expect(german.englishSpelling == .american, "a British preference under German is not in force")
    #expect(british.englishSpelling == .british, "the in-flight config must not follow the setting")

    harness.settings.languageMode = .auto
    #expect(make().englishSpelling == .american, "Auto never applies British spelling")
  }

  @Test("The dictation config uses the captured translation choice after Settings changes")
  func keepsCapturedTranslationTarget() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.languageMode = .locked("en")
    harness.settings.llmProvider = .claude
    harness.settings.dictationTranslationTarget = .german
    let captured = harness.settings.dictationTranslationTarget
    harness.settings.dictationTranslationTarget = .hindi

    let config = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager, kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver, settings: harness.settings,
      polishModel: .singleModel(for: .claude), polishWireModel: "claude-haiku-4-5",
      translationTarget: captured, fixLearnedWords: true, triggerSource: .pttHotkey)

    #expect(config.translationTarget == .german)
    #expect(config.lockedLanguageCode == "en")
  }

  /// #3905: the fast engine cannot honour a Japanese lock, so the take runs as
  /// Auto everywhere. The stored setting keeps the lock for a later engine switch.
  @Test("A lock the active engine cannot honour is frozen as Auto")
  func unhonouredLockFrozenAsAuto() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.languageMode = .locked("ja")
    harness.settings.englishSpelling = .british
    let config = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey)
    #expect(config.languageMode == .auto)
    #expect(config.lockedLanguageCode == nil)
    #expect(config.englishSpelling == .american)
    #expect(harness.settings.languageMode == .locked("ja"), "the stored lock is kept")

    harness.settings.languageMode = .locked("de")
    #expect(harness.makeConfig().lockedLanguageCode == "de", "an honoured lock is kept")

    harness.settings.languageMode = .locked("en")
    let english = harness.makeConfig()
    #expect(english.lockedLanguageCode == "en")
    #expect(english.englishSpelling == .british, "English UK still works on the fast engine")
  }

  @Test("The multilingual engine keeps a lock the fast engine cannot honour")
  func whisperKeepsTheLock() async throws {
    let harness = try Harness.make(backend: .whisper)
    harness.settings.languageMode = .locked("ja")
    #expect(harness.makeConfig().lockedLanguageCode == "ja")
  }

  /// #2087. Same shape as the smart-insertion freeze above, applied to a setting
  /// whose value is more visible to the user: it decides whether the cancel
  /// shortcut destroys a dictation or keeps it.
  ///
  /// The asserted contract is predictability, NOT protection, and the direction
  /// is worth stating exactly because it is easy to get backwards. Freezing
  /// means a recording that STARTED with the feature on stays recoverable even
  /// if the user turns it off before cancelling; a live read is what would
  /// destroy it. The reason to freeze is that a setting changed for the next
  /// dictation must not silently rewrite the one already running.
  @Test("Escape Recovery is frozen at recording start by the production factory")
  func escapeRecoveryFrozenAtRecordingStart() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.escapeRecoveryEnabled = true

    let captured = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    // The user turns it OFF mid-dictation — the direction that must not leak.
    harness.settings.escapeRecoveryEnabled = false
    let next = DictationSessionConfigFactory.make(
      asrManager: harness.asrManager,
      kernelDriver: harness.kernelDriver,
      whisperKernelDriver: harness.whisperKernelDriver,
      settings: harness.settings,
      polishModel: harness.settings.polishModelID(for: harness.settings.llmProvider),
      polishWireModel: harness.settings.effectiveLLMModel,
      fixLearnedWords: harness.settings.fixLearnedWords,
      triggerSource: .pttHotkey
    )

    #expect(
      captured.escapeRecoveryEnabled == true,
      "the in-flight recording keeps the rules it started under")
    #expect(
      next.escapeRecoveryEnabled == false,
      "the next recording observes the new value")
  }

  // MARK: - LLM model resolution

  @Test("appleIntelligence resolves to apple-intelligence literal")
  func llmModelAppleIntelligence() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.llmProvider = .appleIntelligence
    harness.settings.llmModel = "should-be-ignored-for-AI"
    let config = harness.makeConfig()
    #expect(config.llmModel == "apple-intelligence")
  }

  @Test("ollama resolves to settings.ollamaModel")
  func llmModelOllama() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.llmProvider = .ollama
    harness.settings.ollamaModel = "llama3:8b"
    harness.settings.llmModel = "should-be-ignored-for-ollama"
    let config = harness.makeConfig()
    #expect(config.llmModel == "llama3:8b")
  }

  @Test("default branch resolves to settings.llmModel")
  func llmModelDefaultBranch() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.llmProvider = .none
    harness.settings.llmModel = "claude-sonnet-4-5"
    let config = harness.makeConfig()
    #expect(config.llmModel == "claude-sonnet-4-5")
  }

  // MARK: - Active-pipeline idle path

  @Test("autoPasteToActiveApp is true when parakeet pipeline is idle")
  func autoPasteOnIdleParakeet() async throws {
    let harness = try Harness.make(backend: .parakeet)
    let config = harness.makeConfig()
    #expect(config.autoPasteToActiveApp == true)
  }

  @Test("autoPasteToActiveApp is true when the Whisper pipeline is idle")
  func autoPasteOnIdleWhisper() async throws {
    // Pins the happy path of the Whisper branch: when
    // `asrManager.activeBackendType == .whisper`, the factory must produce
    // `autoPasteToActiveApp == true` while `whisperKernelDriver.state == .idle`.
    //
    // Note on coverage limits (Codex r2 finding): both pipelines start `.idle`
    // at construction, so this test would not catch a hypothetical regression
    // where the factory mistakenly reads `pipeline.state` instead of
    // `whisperKernelDriver.state`. That mismatch is, however, already prevented
    // by the type system: `WhisperKitPipelineState` includes cases (`.ready`,
    // `.startingUp`) that `PipelineState` does not, so swapping the operand of
    // the Whisper `switch` is a compile error. Driving a pipeline to a non-
    // idle state in unit tests would require booting real audio capture / ASR
    // (the only public mutator is `startRecording(config:)`); the runtime UAT
    // covers that path.
    let harness = try Harness.make(backend: .whisper)
    let config = harness.makeConfig()
    #expect(config.autoPasteToActiveApp == true)
  }

  @Test("automatic paste off is frozen separately from the saved auto-copy choice")
  func clipboardOnlyPreferenceIsFrozenAtStart() throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.autoCopyToClipboard = false
    harness.settings.automaticDictationPasteEnabled = false
    let clipboardOnly = harness.makeConfig()

    harness.settings.automaticDictationPasteEnabled = true
    let automatic = harness.makeConfig()

    #expect(clipboardOnly.copyOnlyByPreference == true)
    #expect(clipboardOnly.autoPasteToActiveApp == false)
    #expect(clipboardOnly.autoCopyToClipboard == false)
    #expect(automatic.copyOnlyByPreference == false)
    #expect(automatic.autoPasteToActiveApp == true)
    #expect(harness.settings.autoCopyToClipboard == false)
  }

  // MARK: - Settings field passthrough

  @Test("settings fields pass through unchanged")
  func settingsPassthrough() async throws {
    let harness = try Harness.make(backend: .parakeet)
    harness.settings.autoCopyToClipboard = false
    harness.settings.restoreClipboardAfterPaste = true
    harness.settings.keepDictationsOutOfClipboardHistory = true
    harness.settings.remoteDesktopPasteMode = .controlV
    harness.settings.vadAutoStop = true
    harness.settings.vadSilenceTimeout = 2.5
    harness.settings.vadSensitivity = 0.7
    harness.settings.vadEnergyGate = true
    harness.settings.languageMode = .locked("en")
    harness.settings.useStreamingASR = false

    let config = harness.makeConfig()
    #expect(config.autoCopyToClipboard == false)
    #expect(config.restoreClipboardAfterPaste == true)
    #expect(config.keepDictationsOutOfClipboardHistory == true)
    #expect(config.remoteDesktopPasteMode == .controlV)
    #expect(config.vadAutoStop == true)
    #expect(config.vadSilenceTimeout == 2.5)
    #expect(config.vadSensitivity == 0.7)
    #expect(config.vadEnergyGate == true)
    #expect(config.languageMode == .locked("en"))
    #expect(config.useStreamingASR == false)
  }
}

// MARK: - Test harness

@MainActor
private struct Harness {
  let asrManager: FactoryFakeASRManager
  let kernelDriver: KernelDictationDriver
  let whisperKernelDriver: KernelDictationDriver
  let settings: SettingsManager

  static func make(backend: ASRBackendType) throws -> Harness {
    let asr = FactoryFakeASRManager(backend: backend)
    // Reuse the existing test fixture path — a tiny WAV is enough to satisfy
    // FixtureAudioCapture's init. The factory never drives capture; pipelines
    // are constructed only to satisfy the factory parameter list and remain
    // in `.idle` state for the duration of these tests.
    let fixture = try SyntheticAudioFixture.make(
      fileName: "factory-harness.wav",
      pattern: .toneBurst
    )
    let audio = try FixtureAudioCapture(fixtureURL: fixture.url)
    let store = TranscriptStore()
    let pipeline = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperKernelDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let settings = SettingsManager()
    return Harness(
      asrManager: asr,
      kernelDriver: pipeline,
      whisperKernelDriver: whisperKernelDriver,
      settings: settings
    )
  }

  func makeConfig(triggerSource: TriggerSource = .programmatic) -> DictationSessionConfig {
    DictationSessionConfigFactory.make(
      asrManager: asrManager,
      kernelDriver: kernelDriver,
      whisperKernelDriver: whisperKernelDriver,
      settings: settings,
      polishModel: settings.polishModelID(for: settings.llmProvider),
      polishWireModel: settings.effectiveLLMModel,
      fixLearnedWords: settings.fixLearnedWords,
      triggerSource: triggerSource
    )
  }
}

// MARK: - Fakes

/// Minimal `ASRManagerInterface` for factory unit tests. The factory only reads
/// `activeBackendType`; everything else traps to make accidental use loud.
@MainActor
private final class FactoryFakeASRManager: ASRManagerInterface {
  var activeBackendType: ASRBackendType
  init(backend: ASRBackendType) { self.activeBackendType = backend }

  var isModelLoaded: Bool { true }
  let vendorDecodeOccupancy = VendorDecodeOccupancy()
  var onVendorDecodeChunkScheduled: (@MainActor @Sendable () -> Void)?
  var onTranscriptionProgress: (@MainActor @Sendable (Double) -> Void)?
  var isStreaming: Bool { false }
  var activeBackendSupportsStreaming: Bool { false }
  var onServiceInterrupted: (() -> Void)?
  var loadProgressTickReporter: (@MainActor @Sendable (Date?, String) -> Void)?

  func loadModel() async throws { fatalError("not used in DictationSessionConfigFactoryTests") }
  func unloadModel() async { fatalError("not used in DictationSessionConfigFactoryTests") }
  func setInitialBackendType(_: ASRBackendType) { fatalError("not used") }
  func switchBackend(to _: ASRBackendType) async { fatalError("not used") }
  func transcribe(
    audioSamples _: [Float], options _: TranscriptionOptions,
    onInferenceEntered _: ASRInferenceEntryObserver? = nil
  ) async throws
    -> ASRResult
  {
    fatalError("not used")
  }
  func startStreaming(
    options _: TranscriptionOptions, attemptID: UUID,
    onWindowInferenceEntered _: ASRInferenceEntryObserver? = nil
  ) async throws {
    fatalError("not used")
  }
  func feedAudio(_: AVAudioPCMBuffer) async throws { fatalError("not used") }
  func finalizeStreaming() async throws -> ASRResult { fatalError("not used") }
  func cancelStreaming() async { fatalError("not used") }
  func noteTranscriptionComplete(policy _: ModelUnloadPolicy) { fatalError("not used") }
  func cancelIdleTimer() { fatalError("not used") }
  func cancelInFlightLoad() { fatalError("not used") }
}
