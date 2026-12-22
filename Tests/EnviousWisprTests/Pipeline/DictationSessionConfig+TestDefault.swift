import EnviousWisprCore

extension DictationSessionConfig {
  /// Default snapshot for tests that don't care about specific settings values.
  /// A deterministic test baseline (polish OFF, no on-device-AI dependency in CI)
  /// — NOT a mirror of the production `SettingsManager` defaults, which default
  /// polish to Apple Intelligence and emoji on (#923, SettingsDefaultValues).
  static func testDefault(
    autoCopyToClipboard: Bool = true,
    inputMode: RecordingMode = .pushToTalk,
    triggerSource: TriggerSource = .programmatic,
    autoPasteToActiveApp: Bool = false,
    copyOnlyByPreference: Bool = false,
    restoreClipboardAfterPaste: Bool = false,
    keepDictationsOutOfClipboardHistory: Bool = false,
    // Defaults OFF here while production defaults ON: every existing suite keeps
    // its legacy behaviour until it opts in explicitly.
    smartInsertion: Bool = false,
    screenAwareness: Bool = false,
    vadAutoStop: Bool = false,
    vadSilenceTimeout: Double = 1.5,
    vadSensitivity: Float = 0.5,
    vadEnergyGate: Bool = false,
    languageMode: LanguageMode = .auto,
    useStreamingASR: Bool = true,
    modelUnloadPolicy: ModelUnloadPolicy = .never,
    llmProvider: LLMProvider = .none,
    // #4473: nil means the provider's one model (EG-1: the full size), like the app before sizes.
    polishModelID: LocalPolishModelID? = nil,
    llmModel: String = "",
    polishInstructions: PolishInstructions = .default,
    selectedInputDeviceUID: String = "",
    preferredInputDeviceIDOverride: String = "",
    // #2087: both default to the pre-feature world — off, and no spool — so
    // every existing suite keeps its behaviour until it opts in explicitly.
    escapeRecoveryEnabled: Bool = false,
    recoverySessionID: String? = nil,
    s1Control: S1ControlSettings = .default,
    fasterPolish: Bool = false,
    englishSpelling: EnglishSpelling = .american,
    translationTarget: DictationTranslationTarget? = nil,
    // #4841: on, like production, so a suite that never mentions it keeps the shipped value.
    silentMicWarningsEnabled: Bool = true
  ) -> DictationSessionConfig {
    DictationSessionConfig(
      autoCopyToClipboard: autoCopyToClipboard,
      inputMode: inputMode,
      triggerSource: triggerSource,
      autoPasteToActiveApp: autoPasteToActiveApp,
      copyOnlyByPreference: copyOnlyByPreference,
      restoreClipboardAfterPaste: restoreClipboardAfterPaste,
      keepDictationsOutOfClipboardHistory: keepDictationsOutOfClipboardHistory,
      smartInsertion: smartInsertion,
      screenAwareness: screenAwareness,
      vadAutoStop: vadAutoStop,
      vadSilenceTimeout: vadSilenceTimeout,
      vadSensitivity: vadSensitivity,
      vadEnergyGate: vadEnergyGate,
      silentMicWarningsEnabled: silentMicWarningsEnabled,
      languageMode: languageMode,
      englishSpelling: englishSpelling,
      useStreamingASR: useStreamingASR,
      modelUnloadPolicy: modelUnloadPolicy,
      llmProvider: llmProvider,
      polishModelID: polishModelID ?? .singleModel(for: llmProvider),
      llmModel: llmModel,
      polishInstructions: polishInstructions,
      selectedInputDeviceUID: selectedInputDeviceUID,
      preferredInputDeviceIDOverride: preferredInputDeviceIDOverride,
      recoverySessionID: recoverySessionID,
      escapeRecoveryEnabled: escapeRecoveryEnabled,
      s1Control: s1Control,
      fasterPolish: fasterPolish,
      translationTarget: translationTarget
    )
  }
}
