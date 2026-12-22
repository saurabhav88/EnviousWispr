import Foundation

/// The invocation surface that initiated this dictation session.
///
/// Distinct from `RecordingMode` (pushToTalk vs toggle): `RecordingMode` is the
/// user's configured recording behavior, while `TriggerSource` is the surface
/// the request arrived through. PostHog `dictation.invoked` events carry both:
/// `input_mode` (configured behavior) and `trigger_source` (invoking surface),
/// so analyst funnels can separate "user pressed PTT" from "user clicked the
/// toolbar Record button while configured for toggle."
///
/// Raw values are snake-case to match the PostHog property convention.
public enum TriggerSource: String, Sendable, CaseIterable {
  /// PTT hotkey held down (key-down → start). Distinct from `toggleHotkey`.
  case pttHotkey = "ptt_hotkey"
  /// Discrete toggle hotkey (Carbon-registered, e.g. F5). Distinct from `pttHotkey`.
  case toggleHotkey = "toggle_hotkey"
  /// Record/Stop button inside the main window (toolbar or in-window control).
  case toolbar = "toolbar"
  /// macOS menu bar item (system menu bar at top of screen, NOT a status bar tray).
  case menuBar = "menu_bar"
  /// Reserved first-run onboarding trigger value for telemetry compatibility.
  case onboarding = "onboarding"
  /// Internal / test / future automation. Reserve value. Used by
  /// `DictationSessionConfig.testDefault()`; do NOT use from production UI code.
  case programmatic = "programmatic"
}

/// Whether this dictation follows the user's configured AI Polish setting, skips AI Polish for
/// this take (#5109), or asks AI Polish to translate this take into the Record and translate key's
/// language (#5005). Only `.translate` carries a translation target; `.translate` records what
/// the user asked for, not proof that a translation was delivered.
///
/// Raw values are snake-case to match the PostHog property convention.
public enum DictationPolishIntent: String, Sendable, Equatable {
  case configured = "configured"
  case skipPolish = "skip_polish"
  case translate = "translate"
}

/// Per-recording configuration snapshot. Captured at `startRecording`; immutable for the
/// duration of the recording. Settings mutated mid-recording apply to the NEXT recording.
///
/// Contains only values that must be frozen per recording. Live-mutable settings
/// (hotkey registration, `wordCorrectionEnabled`, `fillerRemovalEnabled`,
/// `spokenPunctuation` (the switch and the per-language start words, #2450), custom-words dictionary, Ollama RAM eviction
/// side-effects) stay in `PipelineSettingsSync`.
///
/// #1794 note: the live-mutable Cleanup toggles are ALSO frozen into
/// `RecordingSettingsSnapshot` at capture start, so flipping one mid-recording can make
/// the live take and a later recovered replay of that same take disagree. That is
/// pre-existing and shared by all four Cleanup toggles, deliberately not fixed for one
/// of them alone; fixing it means moving all four here, as one change.
public struct DictationSessionConfig: Sendable {
  // MARK: Paste / clipboard

  public let autoCopyToClipboard: Bool
  /// Input mode active when the recording request was accepted. Configured
  /// recording behavior (pushToTalk vs toggle). NOT the invoking surface; see
  /// `triggerSource`.
  public let inputMode: RecordingMode
  /// Invocation surface that initiated this dictation session. Distinct from
  /// `inputMode`: a user configured for `toggle` who clicks the toolbar Record
  /// button has `inputMode == .toggle` and `triggerSource == .toolbar`.
  /// Issue #723.
  public let triggerSource: TriggerSource
  /// Input-mode-derived at `startRecording`. True when the user triggered via hotkey
  /// or push-to-talk with accessibility permission available; false for menu-triggered
  /// recordings or when the paste target cannot be resolved. Consolidates the previously
  /// scattered writes to `pipeline.autoPasteToActiveApp` in the former root state.
  public let autoPasteToActiveApp: Bool
  /// The user explicitly chose clipboard delivery for this take.
  public let copyOnlyByPreference: Bool
  public let restoreClipboardAfterPaste: Bool
  /// FROZEN at recording start with `restoreClipboardAfterPaste` (#3672): mark the temporary
  /// paste write and the clipboard we give back as transient, so clipboard-history apps that follow
  /// the nspasteboard.org convention skip them. Has an effect only while the restore is on.
  public let keepDictationsOutOfClipboardHistory: Bool
  /// FROZEN at recording start (#1070): opt-in paste shortcut for third-party remote desktop and
  /// virtual-machine clients. Defaults to `.off` (clipboard-only).
  public let remoteDesktopPasteMode: RemoteDesktopPasteMode
  /// Adjust spacing and capitalisation to the text around the caret.
  ///
  /// FROZEN at recording start, like `restoreClipboardAfterPaste` above. A
  /// change made mid-dictation governs the NEXT recording, never the one in
  /// flight — otherwise flipping the switch would silently rewrite text the
  /// user is still speaking.
  public let smartInsertion: Bool
  /// #5556: whether the app may look at the target's text box and page, and the apps it must leave
  /// alone (bundle ids). Frozen like `smartInsertion`; turning it off also ends the take's own read.
  /// Off unless the construction site says otherwise.
  public let screenAwareness: Bool
  public let screenAwarenessSkippedApps: [String]

  // MARK: VAD

  public let vadAutoStop: Bool
  public let vadSilenceTimeout: Double
  public let vadSensitivity: Float
  public let vadEnergyGate: Bool

  /// #4841: show the silent-mic notice on the pill when the microphone sends
  /// exact digital silence. Frozen per take like every other field here: a
  /// change in Settings applies to the next dictation. It only chooses whether
  /// the notice shows; exact zeros never end a take either way.
  public let silentMicWarningsEnabled: Bool

  // MARK: ASR

  /// Single source of truth for language selection. Pipelines derive
  /// `TranscriptionOptions` from this at session start.
  public let languageMode: LanguageMode
  /// #3124: the spelling IN FORCE for this take (`EnglishSpelling.effective`), frozen with the
  /// language so a picker change mid-recording applies to the next take.
  public let englishSpelling: EnglishSpelling

  /// Frozen when this recording is accepted.
  public let fixLearnedWords: Bool
  /// Parakeet-only. Committed at start — there is no mid-record reconfiguration path
  /// in the dictation kernel.
  public let useStreamingASR: Bool
  public let modelUnloadPolicy: ModelUnloadPolicy

  // MARK: LLM polish

  public let llmProvider: LLMProvider
  /// #4473: the exact polish model of this recording: for EG-1, one size. Frozen here with the
  /// provider, so a size picked while recording applies to the next take.
  public let polishModelID: LocalPolishModelID
  /// Resolved model ID: `"apple-intelligence"` for Apple, `ollamaModel` for Ollama,
  /// `llmModel` for cloud. Construction-time resolution avoids cascading-didSet
  /// races inside `SettingsManager`.
  public let llmModel: String
  public let polishInstructions: PolishInstructions
  public let translationTarget: DictationTranslationTarget?
  /// #5109: whether this take requested configured AI Polish or a per-take skip-polish bypass.
  /// Frozen at recording start alongside `llmProvider`, `polishModelID`, `llmModel`, and
  /// `translationTarget`, so telemetry and downstream consumers can distinguish an explicit
  /// skip-polish keybind from global AI Polish turned Off.
  public let polishIntent: DictationPolishIntent
  /// #2649: the S1-mini control-line picks this recording polishes under.
  /// Frozen here for the same reason as provider and model: a pick changed
  /// mid-dictation governs the NEXT recording, never the one in flight. Read
  /// by exactly one prompt builder; every other provider ignores it.
  ///
  /// Defaults to the shipped values so a construction site that forgets it
  /// gets today's behaviour, which is the same trade `escapeRecoveryEnabled`
  /// makes below. The live producer (`DictationSessionConfigFactory`) passes
  /// the user's value and is the site a test must watch.
  public let s1Control: S1ControlSettings

  /// #5393 Faster polish for this take's provider (`SettingsManager.fasterPolish(for:)`),
  /// frozen with the provider and model. Defaults to false, today's request, for a site that
  /// forgets it. `KernelDictationDriver` gives an Escape-recovered take standard speed.
  public let fasterPolish: Bool

  /// #5394: which OpenAI credential this take uses, frozen with the provider and model.
  public let openAIAuth: OpenAIAuthMode

  // MARK: Audio device selection

  /// Already de-facto frozen — `AudioCaptureManager` reads device UIDs at source
  /// construction, and the source is rebuilt between recordings. Including here
  /// makes the contract explicit.
  public let selectedInputDeviceUID: String
  public let preferredInputDeviceIDOverride: String

  // MARK: Crash recovery (#1063 PR1)

  /// Durable per-recording id minted host-side when the crash-recovery limb is
  /// armed (nil when recovery is off or could not arm). Stamped onto the saved
  /// `Transcript.recoverySessionID` so the host can delete this session's spool
  /// after the transcript is durably saved. NOT the kernel's internal
  /// `SessionID` — recovery only needs a durable id shared between the spool and
  /// its transcript, and the host mints it before the kernel starts.
  public let recoverySessionID: String?
  /// Opaque encoded `RecoverySpoolDirective` the kernel forwards to the audio
  /// helper at `beginCapturePhase`. The kernel never interprets it (recovery is
  /// a limb the kernel is unaware of); nil ⇒ the helper behaves exactly as today.
  public let recoveryPayload: Data?

  // MARK: Escape Recovery (#2087)

  /// Was Escape Recovery on when THIS recording started?
  ///
  /// Frozen here, and the kernel never reads live `SettingsManager` state, so
  /// toggling mid-dictation governs the NEXT recording rather than the one in
  /// flight. Same classification as every other per-recording setting.
  ///
  /// The contract is predictability, not protection: a recording ends under the
  /// rules it began under, so pressing the cancel shortcut does what it would
  /// have done when the user started speaking.
  ///
  /// Be precise about the direction of the trade, because it is easy to state
  /// backwards. Freezing means a user who turns the feature OFF mid-recording
  /// still gets THIS recording kept — the live-read alternative is what would
  /// destroy it. Neither is a safety win over the other; the reason to freeze is
  /// that a setting changed for the next dictation must not silently rewrite the
  /// one already in progress.
  ///
  /// Defaults to `false` so a construction site that forgets it gets today's
  /// behaviour — an immediate discard — rather than silently retaining a
  /// cancelled dictation the user never opted into.
  public let escapeRecoveryEnabled: Bool

  public init(
    autoCopyToClipboard: Bool,
    inputMode: RecordingMode,
    triggerSource: TriggerSource,
    autoPasteToActiveApp: Bool,
    copyOnlyByPreference: Bool = false,
    restoreClipboardAfterPaste: Bool,
    keepDictationsOutOfClipboardHistory: Bool,
    remoteDesktopPasteMode: RemoteDesktopPasteMode = .off,
    smartInsertion: Bool,
    screenAwareness: Bool = false,
    screenAwarenessSkippedApps: [String] = [],
    vadAutoStop: Bool,
    vadSilenceTimeout: Double,
    vadSensitivity: Float,
    vadEnergyGate: Bool,
    silentMicWarningsEnabled: Bool = true,
    languageMode: LanguageMode,
    englishSpelling: EnglishSpelling,
    fixLearnedWords: Bool = true,
    useStreamingASR: Bool,
    modelUnloadPolicy: ModelUnloadPolicy,
    llmProvider: LLMProvider,
    polishModelID: LocalPolishModelID,
    llmModel: String,
    polishInstructions: PolishInstructions,
    selectedInputDeviceUID: String,
    preferredInputDeviceIDOverride: String,
    recoverySessionID: String? = nil,
    recoveryPayload: Data? = nil,
    escapeRecoveryEnabled: Bool = false,
    s1Control: S1ControlSettings = .default,
    fasterPolish: Bool = false,
    openAIAuth: OpenAIAuthMode = .apiKey,
    translationTarget: DictationTranslationTarget? = nil,
    polishIntent: DictationPolishIntent = .configured
  ) {
    self.autoCopyToClipboard = autoCopyToClipboard
    self.inputMode = inputMode
    self.triggerSource = triggerSource
    self.autoPasteToActiveApp = autoPasteToActiveApp
    self.copyOnlyByPreference = copyOnlyByPreference
    self.restoreClipboardAfterPaste = restoreClipboardAfterPaste
    self.keepDictationsOutOfClipboardHistory = keepDictationsOutOfClipboardHistory
    self.remoteDesktopPasteMode = remoteDesktopPasteMode
    self.smartInsertion = smartInsertion
    self.screenAwareness = screenAwareness
    self.screenAwarenessSkippedApps = screenAwarenessSkippedApps
    self.vadAutoStop = vadAutoStop
    self.vadSilenceTimeout = vadSilenceTimeout
    self.vadSensitivity = vadSensitivity
    self.vadEnergyGate = vadEnergyGate
    self.silentMicWarningsEnabled = silentMicWarningsEnabled
    self.languageMode = languageMode
    self.englishSpelling = englishSpelling
    self.fixLearnedWords = fixLearnedWords
    self.useStreamingASR = useStreamingASR
    self.modelUnloadPolicy = modelUnloadPolicy
    self.llmProvider = llmProvider
    self.polishModelID = polishModelID
    self.llmModel = llmModel
    self.polishInstructions = polishInstructions
    self.translationTarget = translationTarget
    self.polishIntent = polishIntent
    self.selectedInputDeviceUID = selectedInputDeviceUID
    self.preferredInputDeviceIDOverride = preferredInputDeviceIDOverride
    self.recoverySessionID = recoverySessionID
    self.recoveryPayload = recoveryPayload
    self.escapeRecoveryEnabled = escapeRecoveryEnabled
    self.s1Control = s1Control
    self.fasterPolish = fasterPolish
    self.openAIAuth = openAIAuth
  }

  /// The user's locked dictation language, or nil on Auto-detect. Single authority
  /// for "what language is THIS dictation locked to" — every reader of
  /// `languageMode` that wants the locked code, not the mode itself, uses this
  /// so the extraction cannot drift between call sites (issue #2259).
  public var lockedLanguageCode: String? {
    if case .locked(let code) = languageMode { return code }
    return nil
  }
}
