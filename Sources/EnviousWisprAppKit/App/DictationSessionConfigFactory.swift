import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation

/// Builds a per-recording `DictationSessionConfig` snapshot from the trigger
/// source, current settings, paste-intent inference, and active-pipeline idle
/// state at recording-start dispatch. Stateless: no stored state, no lifecycle.
///
/// Extracted from the former root state's recording-config construction per
/// epic #763 PR5. Decision-tree rule #17 in `state-ownership.md`.
enum DictationSessionConfigFactory {
  @MainActor
  static func make(
    asrManager: any ASRManagerInterface,
    drivers: DictationDriverRoster,
    settings: SettingsManager,
    polishModel: LocalPolishModelID,
    polishWireModel: String,
    translationTarget: DictationTranslationTarget? = nil,
    polishIntent: DictationPolishIntent = .configured,
    fixLearnedWords: Bool,
    triggerSource: TriggerSource,
    recoverySessionID: String? = nil,
    recoveryPayload: Data? = nil
  ) -> DictationSessionConfig {
    // PR-5 Rung 5 (#827): both backends share `PipelineState` vocabulary now,
    // so the per-backend idle switch collapses; the legacy `.ready` case
    // (Whisper-only) maps to `.idle` in the kernel driver's state mapping.
    let active = drivers.driver(for: asrManager.activeBackendType)
    let activePipelineIdle = active.state.allowsAutoPaste
    // #500: drop the legacy `permissions.hasAccessibilityPermission` gate so the
    // paste cascade always runs. The cascade already handles AX-not-trusted
    // gracefully at PasteCascadeExecutor.swift:106-118 (forces `.nonText`,
    // skips all tiers, falls through to clipboard) AND emits the
    // `.clipboardOnlyAccessibilityDenied` outcome which routes to the
    // educational `.accessibilityToast` overlay. The legacy gate bypassed
    // the cascade entirely (the wiring's direct copyToClipboard branch),
    // depriving AX-denied users of both the diagnostic and the toast.
    let copyOnlyByPreference = !settings.automaticDictationPasteEnabled
    let autoPaste = activePipelineIdle && !copyOnlyByPreference
    // #1173 / #4473: the effective model name the caller captured with `polishModel`
    // (`SettingsManager.effectiveLLMModel`), never a second settings read here.
    let resolvedModel = polishWireModel
    // #3905: frozen as the ACTIVE engine can honour it (an unhonoured lock runs as Auto).
    let languageMode = LanguageLockOptions.effectiveLanguageMode(
      settings.languageMode, for: asrManager.activeBackendType)
    return DictationSessionConfig(
      autoCopyToClipboard: settings.autoCopyToClipboard,
      inputMode: settings.recordingMode,
      triggerSource: triggerSource,
      autoPasteToActiveApp: autoPaste,
      copyOnlyByPreference: copyOnlyByPreference,
      restoreClipboardAfterPaste: settings.restoreClipboardAfterPaste,
      keepDictationsOutOfClipboardHistory: settings.keepDictationsOutOfClipboardHistory,
      remoteDesktopPasteMode: settings.remoteDesktopPasteMode,
      smartInsertion: settings.smartInsertion,
      screenAwareness: settings.screenAwareness,
      screenAwarenessSkippedApps: settings.screenAwarenessSkippedApps,
      vadAutoStop: settings.vadAutoStop,
      vadSilenceTimeout: settings.vadSilenceTimeout,
      vadSensitivity: settings.vadSensitivity,
      vadEnergyGate: settings.vadEnergyGate,
      silentMicWarningsEnabled: settings.silentMicWarnings,
      languageMode: languageMode,
      // #3124: the EFFECTIVE value, decided once here and frozen for the take.
      englishSpelling: EnglishSpelling.effective(
        languageMode: languageMode, stored: settings.englishSpelling),
      fixLearnedWords: fixLearnedWords,
      useStreamingASR: settings.useStreamingASR,
      modelUnloadPolicy: settings.modelUnloadPolicy,
      // #4473: provider and model from the caller's ONE capture, never a second settings read.
      llmProvider: polishModel.provider,
      polishModelID: polishModel,
      llmModel: resolvedModel,
      polishInstructions: settings.activePolishInstructions,
      selectedInputDeviceUID: settings.selectedInputDeviceUID,
      preferredInputDeviceIDOverride: settings.preferredInputDeviceIDOverride,
      recoverySessionID: recoverySessionID,
      recoveryPayload: recoveryPayload,
      // #2087: frozen here, so the rules a recording ends under are the rules it
      // started under. `RecordingSessionKernel`'s cancel branch is the reader.
      escapeRecoveryEnabled: settings.escapeRecoveryEnabled,
      // #2649: frozen here like provider and model, so a pick changed
      // mid-dictation applies to the next recording.
      s1Control: settings.s1Control,
      // #5393: the switch of the provider this take polishes with, frozen like the model.
      fasterPolish: settings.fasterPolish(for: polishModel.provider),
      openAIAuth: settings.openAIAuthMode,
      translationTarget: translationTarget,
      polishIntent: polishIntent
    )
  }
}

extension PipelineState {
  /// Whether a delivery may paste automatically: only while this (the active) pipeline is idle.
  /// #3437: shared by the recording-start config and the Escape Recovery Undo, which reads it at
  /// the press. An extension, not a factory method: the factory's one outward API stays `make`.
  var allowsAutoPaste: Bool {
    // #1891: EXHAUSTIVE on purpose — the previous `default: return false` made
    // this the one consumer the compiler could not flag. Adding `.advisory`
    // without this line would have silently disabled auto-paste on the NEXT
    // take: the user fixes their muted microphone, dictates successfully, and
    // the text never lands. That is a heart-path regression hiding behind a
    // green build and a green test suite. A future state must fail to compile
    // here rather than quietly opt out of pasting.
    switch self {
    case .idle, .complete, .error, .advisory: return true
    case .loadingModel, .recording, .transcribing, .polishing: return false
    }
  }
}
