import AppKit
import EnviousWisprCore

@MainActor
@Observable
public final class SettingsManager {
  public enum SettingKey {
    case selectedBackend
    case recordingMode
    case llmProvider
    case llmModel
    case ollamaModel
    /// #2772: the file-import polisher, chosen independently of dictation's.
    /// One key per field, matching the dictation trio above, so a delta names
    /// which one moved.
    case fileImportLLMProvider
    case fileImportLLMModel
    case fileImportOllamaModel
    /// #4287: the meeting summary engine, chosen independently of dictation's and the
    /// import's. One key per field, matching the two trios above.
    case meetingSummaryLLMProvider
    case meetingSummaryLLMModel
    case meetingSummaryOllamaModel
    /// #2649: S1-mini's three control-line picks, one key each so a change to
    /// one axis emits one delta and telemetry can answer which axis users touch.
    case s1MiniStyling
    case s1MiniStructure
    case s1MiniContext
    case automaticDictationPasteEnabled
    case autoCopyToClipboard
    /// #5393 Faster polish, one key per provider so a delta names which provider moved.
    case fasterPolishOpenAI
    case fasterPolishClaude
    /// #5394: "ChatGPT plan" or "API key" on the OpenAI card.
    case openAIAuthMode
    /// #3972: whether EnviousMeet records the call sound, remembered for the next meeting. Shown
    /// inverted as "Record only my voice" (#4058).
    case meetingCaptureCallSound
    /// #3972: the user has read EnviousMeet's explainer before macOS first asks to record the
    /// sound the Mac plays.
    case meetingCallSoundExplained
    /// #3972: "Write a summary when a meeting ends".
    case meetingWriteSummary
    /// #4069: "Turn off dictation during meetings".
    case meetingTurnsOffDictation
    case meetingFollowsCallMute
    /// #4017: the user finished EnviousMeet's setup; EnviousMeet is locked until then.
    case meetingOnboardingComplete
    /// #4017: "Name meetings from my calendar".
    case meetingUseCalendarForNames
    /// Optional user identity & role/company context for meeting summaries.
    case meetingSummaryUserName
    case meetingSummaryUserContext
    /// #4012 D1: when a call starts: ask, start by itself, or off.
    case meetingCallDetection
    /// #5746: 3-mode live recording overlay (maxStealth default, floatingPill, notesOverlay).
    case meetingLiveOverlayMode
    /// #4012 D5: the call apps switched off in "Ask in these apps".
    case meetingCallAppsOff
    /// #5750: user-added custom call-app bundle identifiers (Ask-only, never auto-start).
    case meetingCustomCallApps
    /// #4012 D6, #5748: rolling 14-day wall-clock dismissal timestamps per app switch, and whether
    /// the first tip showed.
    case meetingCallNoTimestamps
    case meetingCallFirstTipShown
    /// #3973 (decision 16): the language EnviousMeet transcribes in; its own, never dictation's.
    case meetingLanguageMode
    /// #3973 C3 (decision 19): the engine that writes a meeting's final transcript.
    case meetingTranscriptEngine
    /// #4105: the engine meeting live words run on (Apple's meeting module or Universal); unset
    /// until the user picks one or the first ready guess is saved.
    case meetingLiveWordsEngine
    /// #4105: the BCP-47 language meeting live words run in; unset like the engine.
    case meetingLiveWordsLanguage
    case hotkeyEnabled
    case vadAutoStop
    /// #4841: show the silent-mic notice on the pill. Default on.
    case silentMicWarnings
    case vadSilenceTimeout
    case vadSensitivity
    case vadEnergyGate
    case onboardingState
    case hasCompletedOnboarding  // Legacy — kept for backward-compat writes only
    case cancelKeyCode
    case cancelModifiers
    /// #5109: optional second recording keybind that skips AI Polish for one take.
    case recordUnpolishedBinding
    /// #5005: optional record keybind whose take is translated into `translateKeyTarget`.
    case recordTranslatedBinding
    /// #5746: optional global Start / Stop meeting shortcut (.unbound default).
    case toggleMeetingBinding
    case quickAddKeyCode
    case quickAddModifiers
    case pasteLastKeyCode
    case pasteLastModifiers
    case copyLastKeyCode
    case copyLastModifiers
    case toggleKeyCode
    case toggleModifiers
    case pushToTalkKeyCode
    case pushToTalkModifiers
    case modelUnloadPolicy
    case localPolishUnloadPolicy
    case restoreClipboardAfterPaste
    case keepDictationsOutOfClipboardHistory
    case remoteDesktopPasteMode
    case quickAddClipboardFallback
    case smartInsertion
    /// #5556: use what is on screen, and the apps to leave alone.
    case screenAwareness
    case screenAwarenessSkippedApps
    case escapeRecoveryEnabled
    /// #5060: opt-in Sticky Keys single-modifier Toggle tap for bare Option or Control.
    case stickyKeysModifierTap
    case wordCorrectionEnabled
    /// #5268: the Dismiss button on the "Switching from another dictation app?" card, one flag per page.
    case switchingCardHiddenOnYourWords
    case switchingCardHiddenOnSnippets
    /// #5634: the video above the words on Transcribe a File's Done page, in a narrow window.
    case transcribeFileShowsVideo
    case fillerRemovalEnabled
    case emojiFormatterEnabled
    case spokenPunctuation
    /// #3737: Casual mode, leave off the final full stop.
    case casualModeEnabled
    case crashRecoveryEnabled
    /// #3269: the PostHog usage-metrics switch.
    case shareUsageMetrics
    /// #3269: the Sentry crash-reports switch.
    case sendCrashReports
    case contactsSyncOnLaunchEnabled
    case isDebugModeEnabled
    case debugLogLevel
    case whisperKitLanguage
    case languageMode
    /// #3124: the English spelling preference; frozen per recording with `languageMode`.
    case englishSpelling
    /// #5005: the language a Record and translate take is translated into.
    case translateKeyTarget
    /// #4473: the EG-1 size preference.
    case egOneSize
    case selectedInputDeviceUID
    case preferredInputDeviceIDOverride
    /// #2664: per-device "Microphone socket" choice, keyed by device UID.
    case inputChannelByDeviceUID
    case fastBluetoothByDeviceUID
    case useStreamingASR
    case livePreviewEnabled
    case livePreviewEngine
    case warmEnginePolicy
    case appearance
    case overlayPillPosition
    case recordingPillDesignWithoutWords
    case recordingPillDesignWithWords
    case showBluetoothTips
    /// #2480: keep the Dock icon for the whole run, or only while a window is open.
    case showInDock
    /// #3441: the gold update wave on the menu bar icon.
    case showMenuBarUpdateAlert
    case playRecordingSounds
    case recordingSoundPairing
    case otherAudioWhileDictating
    /// #996: ask before remembering a word the user fixed in pasted text.
    case learnFromEdits
    case fixLearnedWords
    /// #3147: save a recording of each new dictation (D1), how long dictation and meeting
    /// recordings are kept, and the storage warning.
    case saveDictationRecordings
    case dictationRecordingRetention
    case meetingRecordingRetention
    case recordingStorageWarningThreshold
    case recordingThresholdBehavior
  }

  public var onChange: ((SettingKey) -> Void)?

  /// Telemetry Bible Phase 4 (#1173) support flag — true only while async model
  /// DISCOVERY (`applyDiscoveredModels`) is auto-correcting a setting behind the
  /// user's back, so the change observer can stamp that delta `source=system`.
  /// Provider-switch canonicalization is deliberately NOT flagged — it is part of
  /// the user's provider gesture and stays `source=user` (Codex r5). NOT a
  /// product-behavior knob: it gates no logic, only the telemetry label. Set/
  /// reset synchronously on the main actor (no `await` between, so no reentrancy).
  public var isApplyingSystemWrite = false

  #if DEBUG
    /// #3765: true only while the DEBUG dev control door is writing a setting, so the change
    /// observer stamps that delta `source=dev_control` instead of `user`. Like
    /// `isApplyingSystemWrite` it gates no behavior, only the telemetry label, and is set and
    /// restored synchronously around the write (`DevControlSettings.attributed`).
    public var isDevControlWrite = false
  #endif

  /// The store backing all user-preference reads/writes. Injected for testability;
  /// production resolves to `SettingsDefaults.store` (the build-shared suite, #923).
  /// EXCEPTION: the per-build `devAdapterPolishEnabled` knob (DEBUG only)
  /// deliberately uses `UserDefaults.standard` directly, never this store.
  private let defaults: UserDefaults
  public let physicalMemoryBytes: UInt64

  /// The UserDefaults keys SettingsManager owns that are UNIFIED across builds
  /// (the #923 migration's source of truth). Excludes the per-build DEBUG
  /// `devAdapterPolishEnabled` knob; the legacy `noiseSuppression` key is not a
  /// live setting and is stripped on load by the #734 migration below.
  public nonisolated static let unifiedDefaultsKeys: [String] = [
    "selectedBackend", "recordingMode", "llmProvider", "lastLLMProvider", "llmModel", "ollamaModel",
    "meetingSummaryLLMProvider", "meetingSummaryLLMModel", "meetingSummaryOllamaModel",
    SettingsManager.dictationCloudModelMemoryKey, SettingsManager.fileImportCloudModelMemoryKey,
    SettingsManager.meetingSummaryCloudModelMemoryKey,
    "s1MiniStyling", "s1MiniStructure", "s1MiniContext",
    "automaticDictationPasteEnabled",
    "autoCopyToClipboard", "fasterPolishOpenAI", "fasterPolishClaude", "openAIAuthMode",
    "meetingCaptureCallSound", "meetingCallSoundExplained",
    "meetingWriteSummary", "meetingTurnsOffDictation", "meetingFollowsCallMute",
    "meetingOnboardingComplete", "meetingUseCalendarForNames", "meetingSummaryUserName",
    "meetingSummaryUserContext", "meetingSummaryCustomTemplatesJSON", "meetingCallDetection",
    "meetingLiveOverlayMode", "meetingLiveOverlayOrigin",
    "meetingCallAppsOff", "meetingCustomCallApps", "meetingCallNoTimestamps",
    "meetingCallFirstTipShown", "meetingLanguageMode",
    egmUpgradeNudgeDismissedKey,
    "meetingTranscriptEngine", "meetingLiveWordsEngine", "meetingLiveWordsLanguage",
    "hotkeyEnabled", "vadAutoStop", "vadSilenceTimeout",
    "vadSensitivity", "vadEnergyGate", "silentMicWarnings", "onboardingState",
    "hasCompletedOnboarding",
    SettingsManager.onboardingCheckpointKey,
    "cancelKeyCode", "cancelModifiersRaw", "recordUnpolishedBinding", "recordTranslatedBinding",
    "toggleMeetingBinding",
    "toggleKeyCode", "toggleModifiersRaw",
    "quickAddKeyCode", "quickAddModifiersRaw",
    "pasteLastKeyCode", "pasteLastModifiersRaw", "copyLastKeyCode", "copyLastModifiersRaw",
    "pushToTalkKeyCode", "pushToTalkModifiersRaw", "modelUnloadPolicy", "localPolishUnloadPolicy",
    "restoreClipboardAfterPaste", "keepDictationsOutOfClipboardHistory", "remoteDesktopPasteMode",
    "quickAddClipboardFallback",
    "smartInsertion", "escapeRecoveryEnabled", "stickyKeysModifierTap",
    "screenAwareness", "screenAwarenessSkippedApps",
    "wordCorrectionEnabled", "switchingCardHiddenYourWords", "switchingCardHiddenSnippets",
    "transcribeFileShowsVideo",
    "fillerRemovalEnabled", "emojiFormatterEnabled", "spokenPunctuationEnabled",
    "spokenPunctuationStartWords", "spokenPunctuationEnglishPeriodWord", "casualModeEnabled",
    "crashRecoveryEnabled", "shareUsageMetrics", "sendCrashReports", "contactsSyncOnLaunchEnabled",
    "isDebugModeEnabled", "debugLogLevel",
    "egOneSize", "whisperKitLanguage", "languageMode", "englishSpelling",
    SettingsManager.translateKeyTargetKey,
    "selectedInputDeviceUID", "preferredInputDeviceIDOverride", "inputChannelByDeviceUID",
    "fastBluetoothByDeviceUID", "useStreamingASR", "livePreviewEnabled", "livePreviewEngine",
    "warmEnginePolicy", "appearancePreference",
    "overlayPillPosition",
    "recordingPillDesignWithoutWords", "recordingPillDesignWithWords",
    "showBluetoothTips", "showInDock", "showMenuBarUpdateAlert", "playRecordingSounds",
    "recordingSoundPairing",
    "otherAudioWhileDictating", "learnFromEdits", "fixLearnedWords",
    "saveDictationRecordings", "dictationRecordingRetention", "meetingRecordingRetention",
    "recordingStorageWarningThreshold", "recordingThresholdBehavior",
    WhatsNewConstants.lastSeenVersionDefaultsKey,
    globeGuidanceClaimKey,
    recordingDisclosureCohortKey, recordingDisclosureAcknowledgedKey,
    translationMovedNoticeCohortKey, translationMovedNoticeAcknowledgedKey,
    chatGPTPlanNoticeAcknowledgedKey,
    lastHistoryTabKey,
  ]

  /// A stored language choice as it may be used: a supported locked code, lowercased, or Auto
  /// for anything empty, unknown or case-variant, so a stale or bogus persisted value cannot
  /// lock the user into a non-existent language. Shared by `languageMode` and
  /// `meetingLanguageMode`.
  nonisolated static func validatedLanguageMode(_ mode: LanguageMode) -> LanguageMode {
    switch mode {
    case .auto:
      return .auto
    case .locked(let code):
      let normalized = code.lowercased()
      guard !normalized.isEmpty, LanguageTypes.isSupported(normalized) else {
        return .auto
      }
      return .locked(normalized)
    }
  }

  // MARK: - Globe key guidance (#1987)

  /// Not a user setting: a once-per-installation record that the "free up the
  /// Globe key" explanation has been shown. Deliberately not in `SettingKey`, so
  /// it emits no settings delta and appears in no snapshot.
  ///
  /// `unifiedDefaultsKeys` references this constant rather than repeating the
  /// string. Written twice, the claim could migrate under one name while the
  /// build-unification list carried the other, and the user would be re-shown the
  /// explanation after an update with every test still green.
  private nonisolated static let globeGuidanceClaimKey = "hasClaimedGlobeKeyGuidance"

  /// #3147 C9: whether this install was set up before dictation recordings existed, decided
  /// ONCE (the first launch of a build that has recordings) from durable onboarding history and
  /// stored, so finishing onboarding later never turns a fresh install into an upgrade. Not a
  /// user setting: no `SettingKey`, no settings delta, no snapshot (like the Globe-key claim).
  private nonisolated static let recordingDisclosureCohortKey = "recordingDisclosureCohort"
  /// #3147 §3.3: the History tab the user last opened. View memory, not a setting: no change
  /// event, no telemetry, never seeded at load.
  nonisolated static let lastHistoryTabKey = "lastHistoryTab"
  /// #3147 C9: the user dismissed the History banner's recording disclosure. One authority for
  /// every surface.
  private nonisolated static let recordingDisclosureAcknowledgedKey =
    "recordingDisclosureAcknowledged"

  /// True when this install predates recordings, so History shows the one-time disclosure.
  public private(set) var isRecordingDisclosureUpgrade = false
  /// True once the recording disclosure was seen on any surface.
  public private(set) var recordingDisclosureAcknowledged = false

  /// The History banner shows only to an upgrading install that has not seen the disclosure.
  public var showsRecordingUpgradeDisclosure: Bool {
    isRecordingDisclosureUpgrade && !recordingDisclosureAcknowledged
  }

  /// Records that the History banner was dismissed. Opening Settings from the banner is not a
  /// dismissal.
  public func acknowledgeRecordingDisclosure() {
    guard !recordingDisclosureAcknowledged else { return }
    recordingDisclosureAcknowledged = true
    defaults.set(true, forKey: Self.recordingDisclosureAcknowledgedKey)
  }

  /// Decides the cohort once and loads both values. Runs in `init`, after the durable
  /// onboarding flag's backfill and before any onboarding screen can complete.
  private func loadRecordingDisclosure() {
    let cohort: String
    if let stored = defaults.string(forKey: Self.recordingDisclosureCohortKey) {
      cohort = stored
    } else {
      cohort = defaults.bool(forKey: Self.onboardingEverCompletedKey) ? "upgrade" : "fresh"
      defaults.set(cohort, forKey: Self.recordingDisclosureCohortKey)
    }
    isRecordingDisclosureUpgrade = cohort == "upgrade"
    recordingDisclosureAcknowledged = defaults.bool(forKey: Self.recordingDisclosureAcknowledgedKey)
  }

  // MARK: - Translation moved notice (#5005)

  /// The persisted key of `translateKeyTarget`. Kept as the v2.6.2 name so a language chosen in the
  /// old AI Polish picker becomes the Record and translate key's language unchanged.
  nonisolated static let translateKeyTargetKey = "dictationTranslationTarget"
  /// #5005 §3.4: whether this install had chosen a translation language before translation moved to
  /// Keybinds, decided ONCE at the first launch of a build that has the key, from the raw stored
  /// value read before any target write, and stored (false for absent or invalid input), so a
  /// language chosen later never puts a fresh install in the cohort. Not a user setting: no
  /// `SettingKey`, no settings delta, no snapshot (like `recordingDisclosureCohortKey`).
  private nonisolated static let translationMovedNoticeCohortKey = "translationMovedNoticeCohort"
  /// #5005 §3.4: the user dismissed the History banner saying translation moved to Keybinds.
  private nonisolated static let translationMovedNoticeAcknowledgedKey =
    "translationMovedNoticeAcknowledged"

  /// True when this install had a translation language saved before translation moved to Keybinds.
  public private(set) var isTranslationMovedNoticeCohort = false
  /// True once the translation-moved banner was dismissed.
  public private(set) var translationMovedNoticeAcknowledged = false

  /// The History banner shows only to that cohort, until it is dismissed.
  public var showsTranslationMovedNotice: Bool {
    isTranslationMovedNoticeCohort && !translationMovedNoticeAcknowledged
  }

  /// Records that the translation-moved banner was dismissed. Opening Keybinds from the banner is
  /// not a dismissal.
  public func acknowledgeTranslationMovedNotice() {
    guard !translationMovedNoticeAcknowledged else { return }
    translationMovedNoticeAcknowledged = true
    defaults.set(true, forKey: Self.translationMovedNoticeAcknowledgedKey)
  }

  /// #5394: the person closed the one-time note that polish counts toward their ChatGPT usage.
  private nonisolated static let chatGPTPlanNoticeAcknowledgedKey =
    "chatGPTPlanNoticeAcknowledged"
  public private(set) var chatGPTPlanNoticeAcknowledged = false

  public func acknowledgeChatGPTPlanNotice() {
    guard !chatGPTPlanNoticeAcknowledged else { return }
    chatGPTPlanNoticeAcknowledged = true
    defaults.set(true, forKey: Self.chatGPTPlanNoticeAcknowledgedKey)
  }

  /// Claim the right to present the Globe-key guidance, exactly once per install.
  ///
  /// Lives here rather than in a view because Settings and onboarding do NOT share
  /// bind-completion logic. They share the capture view and, since #1987, the
  /// `HotkeyCapture` acceptance authority; what remains separate is what each does
  /// AFTER a bind is accepted, which is exactly where this decision sits. So a
  /// per-surface flag would show the explanation twice, or show it in one surface
  /// and never the other. `SettingsManager` already owns the shared `UserDefaults` store both
  /// surfaces write through, which makes it the one place the answer can be
  /// consistent.
  ///
  /// Returns true to exactly ONE caller, ever. Both binding surfaces call it after
  /// a successful bind and only the caller receiving true presents the popover.
  /// A non-Globe key does NOT consume the claim, so a user who binds Right Option
  /// first still gets the explanation when they later choose Globe.
  @discardableResult
  package func claimGlobeKeyGuidancePresentation(for keyCode: UInt16) -> Bool {
    guard keyCode == ModifierKeyCodes.globe else { return false }
    guard !defaults.bool(forKey: Self.globeGuidanceClaimKey) else { return false }
    defaults.set(true, forKey: Self.globeGuidanceClaimKey)
    return true
  }

  /// #5414: the speech model dictation uses, stored under the same key the engine family used, so
  /// "parakeet" and "whisper" read back unchanged. A build that does not know a stored value
  /// falls back to the default model.
  public var selectedSpeechModel: SpeechModelID {
    didSet {
      defaults.set(selectedSpeechModel.rawValue, forKey: "selectedBackend")
      normalizeStreamingPreference()
      onChange?(.selectedBackend)
    }
  }

  /// The engine family of `selectedSpeechModel`. Writing a family picks its first model, or
  /// keeps the selected model when it already belongs to that family.
  public var selectedBackend: ASRBackendType {
    get { selectedSpeechModel.family }
    set {
      selectedSpeechModel =
        selectedSpeechModel.family == newValue
        ? selectedSpeechModel : SpeechModelID.defaultModel(of: newValue)
    }
  }

  public var recordingMode: RecordingMode {
    didSet {
      defaults.set(recordingMode.rawValue, forKey: "recordingMode")
      onChange?(.recordingMode)
    }
  }

  // #3776: transient provider/ownership identities. Source setters record every change,
  // including A -> B -> A before a view renders; these are not persisted user settings.
  package private(set) var dictationProviderSelectionRevision: UInt64 = 0
  package private(set) var importProviderSelectionRevision: UInt64 = 0

  public var llmProvider: LLMProvider {
    didSet {
      if oldValue != llmProvider {
        dictationProviderSelectionRevision &+= 1
        if fileImportLLMProvider == nil { importProviderSelectionRevision &+= 1 }
      }
      if oldValue != llmProvider {
        TelemetryService.shared.providerChanged(from: oldValue.rawValue, to: llmProvider.rawValue)
      }
      defaults.set(llmProvider.rawValue, forKey: "llmProvider")
      // Canonicalize the model for the new provider. This is NOT flagged a system
      // write (#1173 / Codex r5): it is a synchronous consequence of the user's
      // provider pick, so the resulting `llm_model` delta stays `source=user`,
      // consistent across providers (turning polish off from Apple Intelligence
      // vs OpenAI both read `user`). Only async background discovery
      // (`applyDiscoveredModels`) is `system`.
      if oldValue != llmProvider, CloudModelMemory.cloudProviders.contains(llmProvider) {
        llmModel = dictationCloudModelMemory.model(for: llmProvider) ?? ""
      }
      canonicalizeLLMModelForProvider()
      // Remember the last real engine so the top on/off toggle can restore it
      // when polish is turned back on (#1285). `.none` is the "off" state, not
      // an engine, so it is never remembered. Maintained here (and seeded in
      // init) so SettingsManager is the single owner of the remembered engine.
      if llmProvider != .none {
        lastLLMProvider = llmProvider
      }
      onChange?(.llmProvider)
    }
  }

  /// The last non-off polish engine the user selected. Backs the AI Polish
  /// on/off toggle (#1285): turning polish off sets `llmProvider = .none`;
  /// turning it back on restores this. Plain stored property with a persisting
  /// `didSet` (NOT an observed setting with an `onChange` case) — nothing in the
  /// pipeline reconciles on it, it is pure UI memory. Seeded in `init` with an
  /// explicit write-through because Swift does not fire `didSet` for init
  /// assignments.
  public var lastLLMProvider: LLMProvider {
    didSet {
      defaults.set(lastLLMProvider.rawValue, forKey: "lastLLMProvider")
    }
  }

  /// Canonicalize `llmModel` for the current provider (single authority —
  /// called from the provider didSet AND init). Fixed-literal providers
  /// (Apple Intelligence, EG-1) pin their literal; switching AWAY from one
  /// must sweep that literal too, or a cloud provider inherits it as its
  /// model name and every polish request fails until discovery repairs it
  /// (#1271 Codex r7: only "apple-intelligence" was swept, so "eg-1"
  /// leaked into OpenAI/Gemini). The same class of bug applies BETWEEN
  /// cloud providers too — switching OpenAI→Gemini→Claude with a real
  /// model already selected left it unswept, so every request failed
  /// until async discovery happened to repair it (#158, Codex r4):
  /// `modelIDLooksLikeCloudProvider` catches that case as well.
  private func canonicalizeLLMModelForProvider() {
    llmModel = Self.normalizedModel(
      for: llmProvider, cloudModel: llmModel, ollamaModel: ollamaModel,
      remembered: dictationCloudModelMemory.model(for: llmProvider))
  }

  /// #2772: the same sweep for the FILE-IMPORT provider, run synchronously on every import
  /// provider change.
  ///
  /// **Seeding is not validation, and chunk-2 review caught the gap.** Becoming an
  /// overrider copies dictation's model into the import fields; if the user then picks a
  /// DIFFERENT provider, that copy is the old provider's id. Gemini for dictation and
  /// OpenAI for imports — the founder's own example — produced an OpenAI configuration
  /// carrying a Gemini model id, and every import 404'd until something repaired it.
  /// A follower has no fields of its own to sweep, so it is skipped.
  private func canonicalizeFileImportLLMModelForProvider() {
    guard fileImportLLMProvider != nil else { return }
    fileImportLLMModel = Self.normalizedModel(
      for: effectiveFileImportLLMProvider,
      cloudModel: fileImportLLMModel,
      ollamaModel: fileImportOllamaModel,
      remembered: fileImportCloudModelMemory.model(for: effectiveFileImportLLMProvider))
  }

  /// Which model id a provider may legitimately carry — ONE policy, two surfaces (#2772).
  ///
  /// Fixed-literal providers (Apple Intelligence, EG-1, S1-mini) pin their literal;
  /// switching AWAY from one must sweep that literal too, or a cloud provider inherits it
  /// as its model name and every polish request fails until discovery repairs it (#1271
  /// Codex r7: only "apple-intelligence" was swept, so "eg-1" leaked into OpenAI/Gemini).
  /// The same class applies BETWEEN cloud providers — OpenAI→Gemini→Claude with a real
  /// model selected left it unswept and every request failed until async discovery
  /// happened to repair it (#158, Codex r4); `modelIDLooksLikeCloudProvider` catches that.
  ///
  /// #4353 D1: `remembered` is the surface's `CloudModelMemory` entry for `provider`. When the
  /// current id cannot serve a cloud provider (a provider switch left the previous provider's
  /// id, or a fixed literal, or nothing), the remembered id comes back byte for byte, so a
  /// provider round trip returns the user's own pick instead of the provider default.
  static func normalizedModel(
    for provider: LLMProvider, cloudModel: String, ollamaModel: String, remembered: String?
  ) -> String {
    let fixedLiterals = [
      "apple-intelligence", LLMProvider.egOneModelName, LLMProvider.egMModelName,
      LLMProvider.s1MiniModelName,
    ]
    switch provider {
    case .appleIntelligence:
      return "apple-intelligence"
    case .egOne:
      return LLMProvider.egOneModelName
    case .egM:
      return LLMProvider.egMModelName
    case .s1Mini:
      return LLMProvider.s1MiniModelName
    case .ollama:
      // #1305: empty stays empty for Ollama — refilling from `ollamaModel`
      // here silently re-armed the phantom picker selection at every launch
      // after discovery had cleared it. Only discovery and an explicit user
      // pick may arm an Ollama model; fixed literals still get swept.
      if fixedLiterals.contains(cloudModel) {
        return ollamaModel
      }
      // #2772: and a value that is not the armed model is a LEFTOVER, swept to empty. The
      // picker writes this field and the settings sync mirrors it into `ollamaModel`, so at
      // a provider change the two either agree or this one is stale: the previous cloud
      // provider's id, or an Ollama name discovery has since replaced. Left in place, the
      // mirror copied it over the armed model ("gpt-5" became the import's Ollama model),
      // and the readiness gate then blocked on a model the daemon does not have. Empty
      // does not mirror, so the armed model survives. Found by the cloud review of
      // PR #2786; the same line serves dictation, whose provider change runs this too.
      return cloudModel == ollamaModel ? cloudModel : ""
    case .none:
      // Polish off keeps the cloud pick, so turning polish back on restores it; only a fixed
      // literal is swept (the same result the shared arm gave `.none` before #4353 D2).
      return fixedLiterals.contains(cloudModel) ? "" : cloudModel
    case .openAI, .gemini, .claude:
      // #4353 D2: a provider-compatible id stays byte-for-byte, retired or not. Whether a chosen
      // model still works is the request's answer, never a launch-time sweep, and nothing
      // invents a model: a fixed literal, another provider's id or empty restores this
      // surface's remembered pick for the provider, else stays empty ("Choose a model").
      if fixedLiterals.contains(cloudModel) || cloudModel.isEmpty
        || !LLMProvider.modelIDLooksLikeCloudProvider(cloudModel, provider)
      {
        if let remembered, CloudModelMemory.accepts(remembered, for: provider) {
          return remembered
        }
        return ""
      }
      return cloudModel
    }
  }

  /// The Ollama model a fresh install starts with and the guided download suggests, owned by
  /// `SettingsDefaultValues` (#4353 D2 retired the shared default-model function that carried it).
  public nonisolated static let recommendedOllamaModel = SettingsDefaultValues.ollamaModel

  // MARK: - Cloud model memory (#4353 D1)

  nonisolated static let dictationCloudModelMemoryKey = "cloudModelByProvider"
  nonisolated static let fileImportCloudModelMemoryKey = "fileImportCloudModelByProvider"
  nonisolated static let meetingSummaryCloudModelMemoryKey = "meetingSummaryCloudModelByProvider"

  /// The cloud model each surface last had for each cloud provider. One `llmModel` per surface
  /// serves every cloud provider, so without these a provider round trip refilled the provider
  /// default and the user's pick was lost (#4353). Written by the model fields' `didSet`s
  /// (every accepted write, user and system alike), read by `normalizedModel` and by the
  /// discovery repair, which leaves a remembered cloud selection alone.
  ///
  /// On an actual provider CHANGE to a cloud provider the field never carries over: the provider
  /// `didSet`s put the remembered entry, or nothing (which canonicalization fills), in its
  /// place before canonicalizing. The leftover belongs to the previous provider, and the prefix
  /// check cannot tell ownership: an Ollama model can carry a cloud-shaped name (`gpt-oss:20b`
  /// passes OpenAI's check), directly, through polish-off, or through an import override seeded
  /// from dictation's Ollama pick. Kept, it would be recorded as the cloud provider's choice.
  public private(set) var dictationCloudModelMemory: CloudModelMemory {
    didSet {
      Self.persist(dictationCloudModelMemory, key: Self.dictationCloudModelMemoryKey, in: defaults)
    }
  }

  /// Transcribe a File's own memory, written only while the import overrides dictation.
  public private(set) var fileImportCloudModelMemory: CloudModelMemory {
    didSet {
      Self.persist(
        fileImportCloudModelMemory, key: Self.fileImportCloudModelMemoryKey, in: defaults)
    }
  }

  /// Meeting summaries' own memory.
  public private(set) var meetingSummaryCloudModelMemory: CloudModelMemory {
    didSet {
      Self.persist(
        meetingSummaryCloudModelMemory, key: Self.meetingSummaryCloudModelMemoryKey, in: defaults)
    }
  }

  /// Records `model` for `provider` in one surface's memory. Writes nothing when the pair is not
  /// a cloud selection or the entry already holds it, so an unchanged write does not persist.
  private func recordCloudModel(
    _ model: String, for provider: LLMProvider,
    in memory: ReferenceWritableKeyPath<SettingsManager, CloudModelMemory>
  ) {
    var updated = self[keyPath: memory]
    guard updated.model(for: provider) != model, updated.record(model, for: provider) else {
      return
    }
    self[keyPath: memory] = updated
  }

  private static func persist(_ memory: CloudModelMemory, key: String, in defaults: UserDefaults) {
    guard let data = try? JSONEncoder().encode(memory) else { return }
    defaults.set(data, forKey: key)
  }

  /// The stored memory, or `nil` when the key is absent or unreadable. `nil` means "seed me";
  /// a present empty memory means seeding already ran and must not repeat.
  private static func loadCloudModelMemory(key: String, from defaults: UserDefaults)
    -> CloudModelMemory?
  {
    guard let data = defaults.data(forKey: key) else { return nil }
    return try? JSONDecoder().decode(CloudModelMemory.self, from: data)
  }

  /// Seeds one surface's memory ONCE, from the RAW stored model (never an init fallback), and
  /// persists it even when empty so the seed never repeats (#4353 D1 migration).
  private func seedCloudModelMemoryIfAbsent(
    _ memory: ReferenceWritableKeyPath<SettingsManager, CloudModelMemory>, key: String,
    rawModel: String?, provider: LLMProvider?
  ) {
    guard Self.loadCloudModelMemory(key: key, from: defaults) == nil else { return }
    var seeded = CloudModelMemory()
    if let rawModel, let provider { seeded.record(rawModel, for: provider) }
    self[keyPath: memory] = seeded
  }

  public var llmModel: String {
    didSet {
      defaults.set(llmModel, forKey: "llmModel")
      recordCloudModel(llmModel, for: llmProvider, in: \.dictationCloudModelMemory)
      onChange?(.llmModel)
    }
  }

  public var ollamaModel: String {
    didSet {
      defaults.set(ollamaModel, forKey: "ollamaModel")
      onChange?(.ollamaModel)
    }
  }

  // MARK: - File-import polisher (#2772)

  /// The polisher Transcribe a File uses, chosen independently of dictation's.
  ///
  /// **Three states in one optional**, because `LLMProvider` has its own `.none` case:
  /// - `nil` — never chosen for imports. Follow dictation, provider AND model together.
  ///   New users, and everyone who never opens the wizard, are here, so nobody carries a
  ///   second stale choice they did not make.
  /// - `.some(LLMProvider.none)` — polish explicitly OFF for imports, dictation untouched.
  /// - `.some(provider)` — that provider.
  ///
  /// A DOUBLE optional was the first shape and chunk-2 review rejected it: it admits TWO
  /// spellings of "off" (`Optional.some(Optional.none)` and
  /// `Optional.some(Optional.some(LLMProvider.none))`), and a field with two spellings of
  /// one state is a field that will eventually hold both.
  ///
  /// **Opening the wizard must never write this.** Only an explicit provider or model
  /// edit does, and it does so even when the chosen provider equals dictation's — a user
  /// who picks the same engine on purpose has still chosen, and must not silently start
  /// following dictation again on the next change.
  public var fileImportLLMProvider: LLMProvider? {
    didSet {
      if oldValue != fileImportLLMProvider { importProviderSelectionRevision &+= 1 }
      if let chosen = fileImportLLMProvider {
        defaults.set(chosen.rawValue, forKey: "fileImportLLMProvider")
      } else {
        defaults.removeObject(forKey: "fileImportLLMProvider")
      }
      // Synchronous, and before the notification: a provider change can leave the model
      // field holding the PREVIOUS provider's id, and every consumer of the change must
      // see the pair already consistent. Chunk-2 review, blocking finding 1.
      if oldValue != fileImportLLMProvider, let chosen = fileImportLLMProvider,
        CloudModelMemory.cloudProviders.contains(chosen)
      {
        fileImportLLMModel = fileImportCloudModelMemory.model(for: chosen) ?? ""
      }
      canonicalizeFileImportLLMModelForProvider()
      onChange?(.fileImportLLMProvider)
    }
  }

  /// The import polisher's CLOUD model. Read only when `fileImportLLMProvider` is an
  /// override; a follower reads dictation's, per `effectiveFileImportLLMModel`.
  public var fileImportLLMModel: String {
    didSet {
      defaults.set(fileImportLLMModel, forKey: "fileImportLLMModel")
      // A follower has no import choice of its own: its model is dictation's.
      if let overridden = fileImportLLMProvider {
        recordCloudModel(fileImportLLMModel, for: overridden, in: \.fileImportCloudModelMemory)
      }
      onChange?(.fileImportLLMModel)
    }
  }

  /// The import polisher's OLLAMA model. Separate from `fileImportLLMModel` for exactly
  /// the reason the dictation pair is separate: `effectiveLLMModel` reads the Ollama field
  /// for Ollama, and a single field would make a remembered Ollama pick look unarmed after
  /// a visit to another provider (`applyDiscoveredModels`, #1914).
  public var fileImportOllamaModel: String {
    didSet {
      defaults.set(fileImportOllamaModel, forKey: "fileImportOllamaModel")
      onChange?(.fileImportOllamaModel)
    }
  }

  /// Copies dictation's models into the import fields, ONCE, at the moment the user is
  /// about to become an overrider.
  ///
  /// Without this, the first explicit pick would hand the import provider a model field
  /// seeded from a cold default rather than from the value the user was already looking
  /// at — the import screen showed dictation's model while following, so changing only
  /// the PROVIDER would silently change the model too.
  ///
  /// A no-op once an override exists, because after that the import fields are the user's
  /// own and copying over them would discard a real choice.
  ///
  /// #4353 D1: `target` is the provider the import is about to use. The import's cloud field
  /// starts from the import's OWN remembered entry for `target` when it has one (an earlier
  /// override), else from dictation's entry for `target`, which is then copied into the
  /// import's memory. No other entry is copied.
  public func seedFileImportPolishModelsIfNeeded(for target: LLMProvider) {
    guard fileImportLLMProvider == nil else { return }
    if fileImportCloudModelMemory.model(for: target) == nil,
      let dictationPick = dictationCloudModelMemory.model(for: target)
    {
      recordCloudModel(dictationPick, for: target, in: \.fileImportCloudModelMemory)
    }
    fileImportLLMModel = fileImportCloudModelMemory.model(for: target) ?? llmModel
    fileImportOllamaModel = ollamaModel
  }

  /// Puts the import back to following dictation. Backs the wizard's
  /// "Use dictation's polish settings", which is the only way out of an override — an
  /// override is otherwise permanent, and a user who tried a second engine once would
  /// have no way to say "actually, just do what my dictation does".
  public func followDictationForFileImportPolish() {
    fileImportLLMProvider = nil
  }

  /// #5613: what Cancel puts back on the AI polish page of Transcribe a File: the engine, its two
  /// model fields, the models remembered for the other cloud engines, and which OpenAI account
  /// pays. The last is shared with dictation, but the page does not say so. It does say so for the
  /// EG-1 size and the S1-mini styles, which apply at once and are not in it.
  public struct FileImportPolishChoice: Equatable, Sendable {
    public let provider: LLMProvider?
    let cloudModel: String
    let ollamaModel: String
    let remembered: CloudModelMemory
    let openAIAuth: OpenAIAuthMode
  }

  public var fileImportPolishChoice: FileImportPolishChoice {
    FileImportPolishChoice(
      provider: fileImportLLMProvider, cloudModel: fileImportLLMModel,
      ollamaModel: fileImportOllamaModel, remembered: fileImportCloudModelMemory,
      openAIAuth: openAIAuthMode)
  }

  /// Cancel on that page. Writes only what differs, so an unchanged field notifies nobody.
  public func restoreFileImportPolish(_ choice: FileImportPolishChoice) {
    // Before the engine, whose `didSet` fills the model from it.
    if fileImportCloudModelMemory != choice.remembered {
      fileImportCloudModelMemory = choice.remembered
    }
    if fileImportLLMProvider != choice.provider { fileImportLLMProvider = choice.provider }
    if fileImportLLMModel != choice.cloudModel { fileImportLLMModel = choice.cloudModel }
    // After the cloud field, which the settings sync copies into this one for Ollama.
    if fileImportOllamaModel != choice.ollamaModel { fileImportOllamaModel = choice.ollamaModel }
    // Again, because the engine's `didSet` can record a default model.
    if fileImportCloudModelMemory != choice.remembered {
      fileImportCloudModelMemory = choice.remembered
    }
    // Last: going back to the ChatGPT plan fills any model that is still empty.
    if openAIAuthMode != choice.openAIAuth { openAIAuthMode = choice.openAIAuth }
  }

  /// The polisher an import will actually use. Following takes dictation's provider AND
  /// model TOGETHER — never dictation's provider beside a stale import model.
  public var effectiveFileImportLLMProvider: LLMProvider {
    fileImportLLMProvider ?? llmProvider
  }

  /// The model an import will actually ask for.
  ///
  /// **Resolved through the same policy as dictation, never a second copy of it.** When
  /// the user is following, this IS `effectiveLLMModel`. When they have overridden, the
  /// same provider-to-field mapping runs over the import fields.
  ///
  /// #2772 §3.3: the shipped import path froze the RAW `llmModel`, which for Ollama is
  /// the wrong field — `applyDiscoveredModels` arms `ollamaModel` and deliberately does
  /// not refill `llmModel` (#1305, #1914), so an Ollama import could be configured with a
  /// cloud model id left over from another provider. Routing every import read through
  /// this resolver is what fixes it.
  public var effectiveFileImportLLMModel: String {
    guard let overridden = fileImportLLMProvider else { return effectiveLLMModel }
    return Self.model(
      for: overridden,
      cloudModel: fileImportLLMModel,
      ollamaModel: fileImportOllamaModel)
  }

  /// #5613: whether "Use dictation's polish settings" would change what the next file uses:
  /// another engine, or the same engine with another model. A file choice that equals
  /// dictation's stays stored; it only has nothing to undo until dictation changes.
  public var fileImportPolishDiffersFromDictation: Bool {
    guard let chosen = fileImportLLMProvider else { return false }
    if chosen != llmProvider { return true }
    // Only these engines have a model of their own for files. A name left in a field that
    // the others never read is not a difference.
    switch chosen {
    case .openAI, .gemini, .claude, .ollama:
      return effectiveFileImportLLMModel != effectiveLLMModel
    case .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      return false
    }
  }

  // MARK: - Meeting summary engine (#4287)

  /// #4287: transient identity of the summary provider selection, like the two counters
  /// above. Every actual change bumps it, including A -> B -> A, so discovery admissions
  /// started for an older selection can be refused. Not a persisted user setting.
  package private(set) var meetingSummaryProviderSelectionRevision: UInt64 = 0

  static let meetingSummaryProviderKey = "meetingSummaryLLMProvider"

  /// The engine EnviousMeet writes meeting summaries with, chosen independently of
  /// dictation's AI Polish (#4287, founder decisions 7-15).
  ///
  /// - `nil` only before the one-time migration has run (onboarding not yet completed), or
  ///   when a later build stored a provider this build does not know. It is NEVER "follow
  ///   dictation": after migration the two settings never follow each other. Readers use
  ///   `effectiveMeetingSummaryLLMProvider`, which reads `nil` as no engine.
  /// - `.none` is an explicit "no summary engine", stored by migration for users whose
  ///   dictation polish was off or S1-mini, or chosen by the user.
  public var meetingSummaryLLMProvider: LLMProvider? {
    didSet {
      if oldValue != meetingSummaryLLMProvider { meetingSummaryProviderSelectionRevision &+= 1 }
      if let chosen = meetingSummaryLLMProvider {
        defaults.set(chosen.rawValue, forKey: Self.meetingSummaryProviderKey)
      } else {
        defaults.removeObject(forKey: Self.meetingSummaryProviderKey)
      }
      // Synchronous, before any notification, for the reason the import twin gives: a
      // provider change can leave the cloud field holding the previous provider's id.
      if oldValue != meetingSummaryLLMProvider, let chosen = meetingSummaryLLMProvider,
        CloudModelMemory.cloudProviders.contains(chosen)
      {
        meetingSummaryLLMModel = meetingSummaryCloudModelMemory.model(for: chosen) ?? ""
      }
      canonicalizeMeetingSummaryLLMModelForProvider()
      onChange?(.meetingSummaryLLMProvider)
    }
  }

  /// The summary engine's CLOUD model (OpenAI, Gemini, Claude).
  public var meetingSummaryLLMModel: String {
    didSet {
      defaults.set(meetingSummaryLLMModel, forKey: "meetingSummaryLLMModel")
      if let provider = meetingSummaryLLMProvider {
        recordCloudModel(
          meetingSummaryLLMModel, for: provider, in: \.meetingSummaryCloudModelMemory)
      }
      onChange?(.meetingSummaryLLMModel)
    }
  }

  /// The summary engine's OLLAMA model, separate from the cloud field for the reason the
  /// dictation and import pairs are separate (`effectiveLLMModel` reads the Ollama field).
  public var meetingSummaryOllamaModel: String {
    didSet {
      defaults.set(meetingSummaryOllamaModel, forKey: "meetingSummaryOllamaModel")
      onChange?(.meetingSummaryOllamaModel)
    }
  }

  /// The provider a summary will use. An unmigrated or unreadable choice is no engine.
  public var effectiveMeetingSummaryLLMProvider: LLMProvider {
    meetingSummaryLLMProvider ?? .none
  }

  /// The model a summary will ask for, through the same provider-to-field policy as
  /// dictation and file import (`model(for:cloudModel:ollamaModel:)`).
  public var effectiveMeetingSummaryLLMModel: String {
    Self.model(
      for: effectiveMeetingSummaryLLMProvider,
      cloudModel: meetingSummaryLLMModel,
      ollamaModel: meetingSummaryOllamaModel)
  }

  /// The pair `MeetingSummaryOwner` reads, provider and model together.
  public var meetingSummarySelection: (provider: LLMProvider, model: String) {
    (effectiveMeetingSummaryLLMProvider, effectiveMeetingSummaryLLMModel)
  }

  /// The import sweep's twin over the summary fields. An unmigrated choice has no fields
  /// of its own yet, so it is skipped.
  private func canonicalizeMeetingSummaryLLMModelForProvider() {
    guard let provider = meetingSummaryLLMProvider else { return }
    meetingSummaryLLMModel = Self.normalizedModel(
      for: provider,
      cloudModel: meetingSummaryLLMModel,
      ollamaModel: meetingSummaryOllamaModel,
      remembered: meetingSummaryCloudModelMemory.model(for: provider))
  }

  /// #4287 founder decisions 13-15: the summary engine each user starts with, mapped ONCE
  /// from dictation's stored polish provider.
  ///
  /// The stored object is decoded here, not the resolved `llmProvider`: an ABSENT key is
  /// the shipped default the user has been running (init never persists it), so it maps
  /// like that default; a PRESENT value that is not a known provider (a provider a later
  /// build added, read after a downgrade, or a non-string value) maps to explicit no engine
  /// rather than to the default, which the user never chose. Presence is read with
  /// `object(forKey:)` by the caller because `string(forKey:)` reports a non-string value
  /// as absent. Every case is named so a new provider cannot compile without a decision.
  public static func cachedAppleIntelligenceAvailable(
    in defaults: UserDefaults,
    macOSMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
  ) -> Bool {
    guard macOSMajor >= 26,
      let data = defaults.data(forKey: "aiDiagnosticsLatestReport"),
      let report = try? JSONDecoder().decode(AppleIntelligenceAvailabilityReport.self, from: data)
    else { return false }
    return report.overallStatus == .available
  }

  static func migratedMeetingSummaryProvider(
    storedDictationProvider stored: Any?, resolvedDictationProvider: LLMProvider,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
    appleIntelligenceAvailable: Bool = false
  ) -> LLMProvider {
    let source: LLMProvider
    if let stored {
      guard let raw = stored as? String, let known = LLMProvider(rawValue: raw) else {
        return .none
      }
      source = known
    } else {
      source = resolvedDictationProvider
    }
    switch source {
    case .appleIntelligence: return .appleIntelligence
    // EG-1 no longer summarizes; dictation EG-1 migrates to EG-M on 16 GB+ Macs, or falls back on <16 GB.
    case .egOne, .egM:
      if LLMProvider.isEGMSupported(physicalMemoryBytes: physicalMemoryBytes) {
        return .egM
      }
      return appleIntelligenceAvailable ? .appleIntelligence : .none
    // Decision 14 taken literally (plan I5): an Ollama user keeps provider AND model, even an
    // EG-1/S1 Ollama model that cannot summarize; capability reports that, never migration.
    case .ollama: return .ollama
    case .openAI: return .openAI
    case .gemini: return .gemini
    case .claude: return .claude
    case .s1Mini, .none: return .none
    }
  }

  /// Runs the one-time migration when the summary choice is absent and the user has
  /// finished onboarding now or ever (a Diagnostics restart resets only the former).
  /// Called at the end of `init` (init assignments bypass `didSet`) and when onboarding
  /// completes, so a fresh install maps from the polish engine it picked in onboarding.
  ///
  /// Never overwrites a stored choice: the key's presence, not a readable value, is the
  /// completion marker. Models are written BEFORE the provider key, so an interruption
  /// between them leaves the key absent and the next launch repeats the same mapping.
  ///
  /// #4353 D1: the copied dictation model is remembered for the mapped provider BEFORE the
  /// provider write, whose canonicalization then restores it byte for byte. Without that, a
  /// copied retired id (a summary field written while the provider is still nil records
  /// nothing) was replaced by the default the moment the provider landed. At launch this runs
  /// before any canonicalization, so it copies the stored dictation model.
  @discardableResult
  func migrateMeetingSummaryEngineIfNeeded() -> Bool {
    guard defaults.object(forKey: Self.meetingSummaryProviderKey) == nil else { return false }
    guard onboardingState == .completed || onboardingEverCompleted else { return false }
    let mapped = Self.migratedMeetingSummaryProvider(
      storedDictationProvider: defaults.object(forKey: "llmProvider"),
      resolvedDictationProvider: llmProvider,
      physicalMemoryBytes: physicalMemoryBytes,
      appleIntelligenceAvailable: Self.cachedAppleIntelligenceAvailable(in: defaults))
    meetingSummaryLLMModel = llmModel
    meetingSummaryOllamaModel = ollamaModel
    recordCloudModel(llmModel, for: mapped, in: \.meetingSummaryCloudModelMemory)
    meetingSummaryLLMProvider = mapped
    return true
  }

  public static let meetingSummaryEGMMigrationKey = "meetingSummaryEGMMigration.v1"

  @discardableResult
  public func migrateMeetingSummaryEGOneToEGMIfNeeded(
    physicalMemoryBytes: UInt64? = nil,
    appleIntelligenceAvailable: Bool? = nil
  ) -> Bool {
    guard onboardingState == .completed || onboardingEverCompleted else { return false }
    let memory = physicalMemoryBytes ?? self.physicalMemoryBytes
    if !LLMProvider.isEGMSupported(physicalMemoryBytes: memory) {
      if meetingSummaryLLMProvider == .egOne || meetingSummaryLLMProvider == .egM {
        let aiReady =
          appleIntelligenceAvailable ?? Self.cachedAppleIntelligenceAvailable(in: defaults)
        isApplyingSystemWrite = true
        defer { isApplyingSystemWrite = false }
        if aiReady {
          meetingSummaryLLMModel = "apple-intelligence"
          meetingSummaryLLMProvider = .appleIntelligence
        } else {
          meetingSummaryLLMProvider = LLMProvider.none
        }
        defaults.set(true, forKey: Self.meetingSummaryEGMMigrationKey)
        return true
      }
      if !defaults.bool(forKey: Self.meetingSummaryEGMMigrationKey),
        meetingSummaryLLMProvider != nil
      {
        defaults.set(true, forKey: Self.meetingSummaryEGMMigrationKey)
      }
      return false
    }
    guard !defaults.bool(forKey: Self.meetingSummaryEGMMigrationKey) else { return false }
    guard meetingSummaryLLMProvider == .egOne else {
      if meetingSummaryLLMProvider != nil {
        defaults.set(true, forKey: Self.meetingSummaryEGMMigrationKey)
      }
      return false
    }
    isApplyingSystemWrite = true
    defer { isApplyingSystemWrite = false }
    meetingSummaryLLMModel = LLMProvider.egMModelName
    meetingSummaryLLMProvider = .egM
    defaults.set(true, forKey: Self.meetingSummaryEGMMigrationKey)
    return true
  }

  // MARK: - S1-mini control line (#2649)

  /// Persisted as three raw strings, one per axis. Each raw value is the exact
  /// token the model was trained on (`S1ControlSettings`), and an unknown or
  /// missing stored string falls back to the shipped default at load, so a key
  /// written by a newer build can never put an untrained value on the wire.
  public var s1MiniStyling: S1Styling {
    didSet {
      defaults.set(s1MiniStyling.rawValue, forKey: "s1MiniStyling")
      onChange?(.s1MiniStyling)
    }
  }

  public var s1MiniStructure: S1Structure {
    didSet {
      defaults.set(s1MiniStructure.rawValue, forKey: "s1MiniStructure")
      onChange?(.s1MiniStructure)
    }
  }

  public var s1MiniContext: S1Context {
    didSet {
      defaults.set(s1MiniContext.rawValue, forKey: "s1MiniContext")
      onChange?(.s1MiniContext)
    }
  }

  /// The three axes as the one value the pipeline freezes per recording. Read
  /// by `DictationSessionConfigFactory` and `RecoveryCoordinator`; the pickers
  /// write the three stored properties above directly.
  public var s1Control: S1ControlSettings {
    S1ControlSettings(styling: s1MiniStyling, structure: s1MiniStructure, context: s1MiniContext)
  }

  public var automaticDictationPasteEnabled: Bool {
    didSet {
      defaults.set(automaticDictationPasteEnabled, forKey: "automaticDictationPasteEnabled")
      onChange?(.automaticDictationPasteEnabled)
    }
  }

  public var autoCopyToClipboard: Bool {
    didSet {
      defaults.set(autoCopyToClipboard, forKey: "autoCopyToClipboard")
      onChange?(.autoCopyToClipboard)
    }
  }

  /// #5393 Faster polish: ask OpenAI for its fast lane on models the cloud model list marks
  /// fast. Off by default; frozen per take (`DictationSessionConfig.fasterPolish`).
  public var fasterPolishOpenAI: Bool {
    didSet {
      guard fasterPolishOpenAI != oldValue else { return }
      defaults.set(fasterPolishOpenAI, forKey: "fasterPolishOpenAI")
      onChange?(.fasterPolishOpenAI)
    }
  }

  /// #5393 Faster polish for Claude, same contract as `fasterPolishOpenAI`.
  public var fasterPolishClaude: Bool {
    didSet {
      guard fasterPolishClaude != oldValue else { return }
      defaults.set(fasterPolishClaude, forKey: "fasterPolishClaude")
      onChange?(.fasterPolishClaude)
    }
  }

  /// #5394: which OpenAI credential polish uses. Seeded once at first launch
  /// (`seededOpenAIAuthMode`), then only the person, or an API key saved in Setup, changes it.
  /// Frozen per take (`DictationSessionConfig.openAIAuth`).
  public var openAIAuthMode: OpenAIAuthMode {
    didSet {
      guard openAIAuthMode != oldValue else { return }
      defaults.set(openAIAuthMode.rawValue, forKey: Self.openAIAuthModeKey)
      onChange?(.openAIAuthMode)
    }
  }

  static let openAIAuthModeKey = "openAIAuthMode"

  /// #5394: what a new install starts on. A key saved in Setup still changes it to `.apiKey`.
  static let newInstallOpenAIAuthMode: OpenAIAuthMode = .chatGPTPlan

  /// #5394: a new install starts on `newInstallOpenAIAuthMode`; every install with any trace of
  /// earlier use stays on "API key", which is how it worked before. Read before anything is
  /// written.
  static func seededOpenAIAuthMode(defaults: UserDefaults) -> OpenAIAuthMode {
    if let saved = defaults.string(forKey: openAIAuthModeKey).flatMap(OpenAIAuthMode.init) {
      return saved
    }
    let evidence = [
      "llmProvider", "lastLLMProvider", "onboardingState", onboardingEverCompletedKey,
      "hasCompletedOnboarding",
    ]
    let used = evidence.contains { defaults.object(forKey: $0) != nil }
    return used ? .apiKey : newInstallOpenAIAuthMode
  }

  /// #5393: the Faster polish switch for `provider`; false for every provider without one.
  public func fasterPolish(for provider: LLMProvider) -> Bool {
    switch provider {
    case .openAI: fasterPolishOpenAI
    case .claude: fasterPolishClaude
    case .gemini, .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: false
    }
  }

  /// #3972: whether an EnviousMeet recording also captures what the Mac plays (the call sound).
  /// Read once when a meeting starts; changing it never affects a meeting already recording.
  public var meetingCaptureCallSound: Bool {
    didSet {
      defaults.set(meetingCaptureCallSound, forKey: "meetingCaptureCallSound")
      onChange?(.meetingCaptureCallSound)
    }
  }

  /// #3972: true once the user continued past EnviousMeet's call-sound explainer (shown before
  /// the first Start that records the call sound). It never resets: macOS remembers its own
  /// answer, and the page explains a refusal on its own.
  public var meetingCallSoundExplained: Bool {
    didSet {
      defaults.set(meetingCallSoundExplained, forKey: "meetingCallSoundExplained")
      onChange?(.meetingCallSoundExplained)
    }
  }

  /// #3972 R39: whether EnviousMeet writes a summary with the AI Polish provider when a
  /// meeting's transcript is ready. Read when each meeting becomes ready; turning it off never
  /// stops a summary already being written.
  public var meetingWriteSummary: Bool {
    didSet {
      defaults.set(meetingWriteSummary, forKey: "meetingWriteSummary")
      onChange?(.meetingWriteSummary)
    }
  }

  /// #4069: while a meeting records, a dictation start press records nothing. Read at each start
  /// press; a dictation already running is never stopped.
  public var meetingTurnsOffDictation: Bool {
    didSet {
      defaults.set(meetingTurnsOffDictation, forKey: "meetingTurnsOffDictation")
      onChange?(.meetingTurnsOffDictation)
    }
  }

  /// #4248: while a supported call app shows the user muted, EnviousMeet leaves their microphone
  /// out of the meeting recording. Read when following starts and whenever it changes.
  public var meetingFollowsCallMute: Bool {
    didSet {
      defaults.set(meetingFollowsCallMute, forKey: "meetingFollowsCallMute")
      onChange?(.meetingFollowsCallMute)
    }
  }

  // MARK: - EG-M upgrade nudge (#5748)

  private nonisolated static let egmUpgradeNudgeDismissedKey = "meetingEGMUpgradeNudgeDismissed"
  /// True once the user dismissed the 16 GB+ Apple Intelligence to EG-M upgrade card.
  public private(set) var egmUpgradeNudgeDismissed = false

  /// Permanently hides the EG-M upgrade card on this Mac.
  public func dismissEGMUpgradeNudge() {
    guard !egmUpgradeNudgeDismissed else { return }
    egmUpgradeNudgeDismissed = true
    defaults.set(true, forKey: Self.egmUpgradeNudgeDismissedKey)
  }

  /// #4017 O1: true once the user finished EnviousMeet's setup (consent and permissions). Every
  /// meeting Start is refused until then (`MeetingStartFlow`). Never reset by the app.
  public var meetingOnboardingComplete: Bool {
    didSet {
      // #5748: persist the fresh-install FaceTime-off default BEFORE writing completion, matching
      // #5076's `defaultPolishProvider` hand-off so the next launch never flips FaceTime back on.
      if meetingOnboardingComplete, defaults.object(forKey: "meetingCallAppsOff") == nil {
        defaults.set(meetingCallAppsOff, forKey: "meetingCallAppsOff")
      }
      defaults.set(meetingOnboardingComplete, forKey: "meetingOnboardingComplete")
      onChange?(.meetingOnboardingComplete)
    }
  }

  /// #4017 R5: name a meeting after the calendar event at its start time. Read when a meeting
  /// starts; it has an effect only while macOS allows full calendar access.
  /// #4017: "Name meetings from my calendar".
  public var meetingUseCalendarForNames: Bool {
    didSet {
      defaults.set(meetingUseCalendarForNames, forKey: "meetingUseCalendarForNames")
      onChange?(.meetingUseCalendarForNames)
    }
  }

  /// Optional display name used in meeting summaries when a calendar invite lacks one.
  public var meetingSummaryUserName: String {
    didSet {
      defaults.set(meetingSummaryUserName, forKey: "meetingSummaryUserName")
      onChange?(.meetingSummaryUserName)
    }
  }

  /// Optional role or company context for meeting summaries; calendar domain context takes priority.
  public var meetingSummaryUserContext: String {
    didSet {
      defaults.set(meetingSummaryUserContext, forKey: "meetingSummaryUserContext")
      onChange?(.meetingSummaryUserContext)
    }
  }

  /// #5747: JSON storage for user-defined section-based meeting summary templates.
  public var meetingSummaryCustomTemplatesJSON: String {
    didSet {
      defaults.set(meetingSummaryCustomTemplatesJSON, forKey: "meetingSummaryCustomTemplatesJSON")
    }
  }

  /// Typed access to custom meeting summary templates (#5747).
  public var meetingSummaryCustomTemplates: [MeetingSummaryCustomTemplate] {
    get { MeetingSummaryTemplatesCodec.decode(meetingSummaryCustomTemplatesJSON) }
    set { meetingSummaryCustomTemplatesJSON = MeetingSummaryTemplatesCodec.encode(newValue) }
  }

  /// Returns macOS full user name only when it looks like a real person's name (contains a space,
  /// letters, and no usernames/symbols/digits such as `m4pro_sv`).
  public nonisolated static func autoDetectedUserFullName(_ candidate: String = NSFullUserName())
    -> String?
  {
    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.contains(" "),
      !trimmed.contains("_"), !trimmed.contains("@"), !trimmed.contains("/"),
      trimmed.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }),
      !trimmed.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
    else { return nil }
    return String(trimmed.prefix(80))
  }

  /// #4012 D1: what EnviousMeet does when a call starts, a `CallDetectionPolicy.Mode` raw value
  /// ("ask", "start_by_itself", "off"). An unknown value reads as ask.
  public var meetingCallDetection: String {
    didSet {
      defaults.set(meetingCallDetection, forKey: "meetingCallDetection")
      onChange?(.meetingCallDetection)
    }
  }

  /// #5746: 3-mode live recording overlay (`maxStealth`, `floatingPill`, `notesOverlay`).
  public var meetingLiveOverlayMode: String {
    didSet {
      defaults.set(meetingLiveOverlayMode, forKey: "meetingLiveOverlayMode")
      onChange?(.meetingLiveOverlayMode)
    }
  }

  /// #5746: persisted floating overlay origin `"x,y"`, non-`SettingKey` (layout state only).
  public var meetingLiveOverlayOrigin: String {
    didSet {
      defaults.set(meetingLiveOverlayOrigin, forKey: "meetingLiveOverlayOrigin")
    }
  }

  /// #4012 D5: the app switches that are off, as `CallAppCatalog.switchID` values joined by
  /// commas ("zoom,browser"). Empty means every app asks.
  public var meetingCallAppsOff: String {
    didSet {
      defaults.set(meetingCallAppsOff, forKey: "meetingCallAppsOff")
      onChange?(.meetingCallAppsOff)
    }
  }

  /// #5750: user-added custom desktop call-app bundle IDs. Ask-only, never auto-start.
  public var meetingCustomCallApps: [String] {
    didSet {
      defaults.set(meetingCustomCallApps, forKey: "meetingCustomCallApps")
      onChange?(.meetingCustomCallApps)
    }
  }

  /// #4012 D6, #5748: rolling 14-day wall-clock dismissal timestamps per app switch
  /// ("zoom=1735500000|1735550000,browser=1735600000"). Replaces dateless `meetingCallNoCounts`.
  public var meetingCallNoTimestamps: String {
    didSet {
      defaults.set(meetingCallNoTimestamps, forKey: "meetingCallNoTimestamps")
      onChange?(.meetingCallNoTimestamps)
    }
  }

  /// #5748: single owner for updating a per-app call-detection switch and clearing its rolling
  /// dismissal history when re-enabled or explicitly cleared (prompt mute, custom-app removal).
  public func setCallAppEnabled(_ switchID: String, enabled: Bool, clearDismissals: Bool = false) {
    var off = CallAppCatalog.appsOff(from: meetingCallAppsOff)
    let changedOff = enabled ? (off.remove(switchID) != nil) : off.insert(switchID).inserted
    if enabled || clearDismissals {
      let cleaned = CallDismissalWindow.removing(switchID: switchID, from: meetingCallNoTimestamps)
      if cleaned != meetingCallNoTimestamps {
        meetingCallNoTimestamps = cleaned
      }
    }
    if changedOff {
      meetingCallAppsOff = CallAppCatalog.encodeAppsOff(off)
    }
  }

  /// #4012 D6: the first "you can turn off call prompts" tip was shown once.
  public var meetingCallFirstTipShown: Bool {
    didSet {
      defaults.set(meetingCallFirstTipShown, forKey: "meetingCallFirstTipShown")
      onChange?(.meetingCallFirstTipShown)
    }
  }

  /// #3973 (decision 16): the language EnviousMeet transcribes a meeting in, Auto by default.
  /// The meeting's own setting: never read from, migrated from or written with dictation's
  /// `languageMode`, `whisperKitLanguage` or `englishSpelling`. Persisted in `languageMode`'s
  /// shape; an absent, undecodable or unsupported value loads as Auto. #4105: a meeting reads it
  /// once at Start and stores it on its record, so processing, recovery and retry use that
  /// value and a later change belongs to the next meeting. Auto leaves the language to the
  /// engine. Live words never read it (they have `meetingLiveWordsEngine`/`Language`).
  public var meetingLanguageMode: LanguageMode {
    didSet {
      if let data = try? JSONEncoder().encode(meetingLanguageMode) {
        defaults.set(data, forKey: "meetingLanguageMode")
      }
      onChange?(.meetingLanguageMode)
    }
  }

  /// #3973 C3 (decision 19): the engine that writes a meeting's final transcript, Parakeet by
  /// default. A meeting reads it once at Start into its saved attempt, so a later change
  /// belongs to the next meeting (Transcribe again picks its own engine). The Models row
  /// selects Whisper only while its model is ready.
  public var meetingTranscriptEngine: MeetingEngineChoice {
    didSet {
      defaults.set(meetingTranscriptEngine.rawValue, forKey: "meetingTranscriptEngine")
      onChange?(.meetingTranscriptEngine)
    }
  }

  /// #4105 (decisions file item 18): the engine EnviousMeet's live words use, `.apple` for Apple's
  /// meeting module (`SpeechTranscriber`) or `.universal`. Nil until chosen: nothing is guessed
  /// into storage except by `MeetingLiveWordsChoice.Initializer`, which saves a guess only once it
  /// resolves to a ready engine. Every write, same value included, advances
  /// `meetingLiveWordsChoiceGeneration`.
  public var meetingLiveWordsEngine: LivePreviewEngineChoice? {
    didSet {
      if let meetingLiveWordsEngine {
        defaults.set(meetingLiveWordsEngine.rawValue, forKey: "meetingLiveWordsEngine")
      } else {
        defaults.removeObject(forKey: "meetingLiveWordsEngine")
      }
      meetingLiveWordsChoiceGeneration &+= 1
      if !isCommittingMeetingLiveWordsChoice { onChange?(.meetingLiveWordsEngine) }
    }
  }

  /// #4105: the language EnviousMeet's live words use, an exact BCP-47 tag for Apple (`en-US`) or
  /// a base code for Universal (`en`). Nil until chosen; never Auto. Separate from
  /// `meetingLanguageMode`, which is the transcript's language.
  public var meetingLiveWordsLanguage: String? {
    didSet {
      if let meetingLiveWordsLanguage {
        defaults.set(meetingLiveWordsLanguage, forKey: "meetingLiveWordsLanguage")
      } else {
        defaults.removeObject(forKey: "meetingLiveWordsLanguage")
      }
      meetingLiveWordsChoiceGeneration &+= 1
      if !isCommittingMeetingLiveWordsChoice { onChange?(.meetingLiveWordsLanguage) }
    }
  }

  /// Advances on every write to either live words choice key (#4105 R3), so a guess computed
  /// across a suspension can tell whether the user changed anything meanwhile. Not persisted.
  public private(set) var meetingLiveWordsChoiceGeneration: UInt64 = 0

  /// True only inside `commitMeetingLiveWordsChoice`, so observers never see half the pair.
  private var isCommittingMeetingLiveWordsChoice = false

  /// Writes both live words choice keys together, then notifies once per key, so no observer
  /// runs between the two writes (#4105 R3).
  public func commitMeetingLiveWordsChoice(engine: LivePreviewEngineChoice, language: String) {
    isCommittingMeetingLiveWordsChoice = true
    meetingLiveWordsEngine = engine
    meetingLiveWordsLanguage = language
    isCommittingMeetingLiveWordsChoice = false
    onChange?(.meetingLiveWordsEngine)
    onChange?(.meetingLiveWordsLanguage)
  }

  public var hotkeyEnabled: Bool {
    didSet {
      defaults.set(hotkeyEnabled, forKey: "hotkeyEnabled")
      onChange?(.hotkeyEnabled)
    }
  }

  public var vadAutoStop: Bool {
    didSet {
      defaults.set(vadAutoStop, forKey: "vadAutoStop")
      onChange?(.vadAutoStop)
    }
  }

  /// #4841: "Warn when the microphone is silent". Default on; a missing key
  /// reads `true`, so existing installs need no migration.
  public var silentMicWarnings: Bool {
    didSet {
      defaults.set(silentMicWarnings, forKey: "silentMicWarnings")
      onChange?(.silentMicWarnings)
    }
  }

  public var vadSilenceTimeout: Double {
    didSet {
      defaults.set(vadSilenceTimeout, forKey: "vadSilenceTimeout")
      onChange?(.vadSilenceTimeout)
    }
  }

  public var vadSensitivity: Float {
    didSet {
      defaults.set(vadSensitivity, forKey: "vadSensitivity")
      onChange?(.vadSensitivity)
    }
  }

  public var vadEnergyGate: Bool {
    didSet {
      defaults.set(vadEnergyGate, forKey: "vadEnergyGate")
      onChange?(.vadEnergyGate)
    }
  }

  public var onboardingState: OnboardingState {
    didSet {
      // #5076: the fresh-install default (`defaultPolishProvider`) is EG-1 only until onboarding
      // is complete, and a Setup pick equal to it writes nothing (`llmProvider` is set in init,
      // where `didSet` does not run). Without this write, the next launch reads the canonical
      // Apple Intelligence default instead of the engine the person kept in Setup. Only a first
      // completion: a Diagnostics restart must not turn an existing user's default into a choice.
      // Written BEFORE any completion key, so a quit between the two writes cannot leave a
      // completed install with no stored engine (it would then read Apple Intelligence).
      if onboardingState == .completed,
        !defaults.bool(forKey: Self.onboardingEverCompletedKey),
        defaults.object(forKey: "llmProvider") == nil
      {
        defaults.set(llmProvider.rawValue, forKey: "llmProvider")
      }
      if onboardingState == .completed,
        !defaults.bool(forKey: Self.onboardingEverCompletedKey),
        defaults.object(forKey: "meetingCallAppsOff") == nil
      {
        defaults.set(meetingCallAppsOff, forKey: "meetingCallAppsOff")
      }
      defaults.set(onboardingState.rawValue, forKey: "onboardingState")
      // Keep legacy key in sync so any existing observers see the right value.
      defaults.set(onboardingState == .completed, forKey: "hasCompletedOnboarding")
      // #1176: a durable "ever completed" flag (NEVER reset, unlike the legacy key
      // which a Diagnostics restart flips false). Lets onboarding telemetry label
      // `source` as first_run vs diagnostics_restart in the SHARED settings store.
      if onboardingState == .completed {
        defaults.set(true, forKey: Self.onboardingEverCompletedKey)
        // #4528: a finished Setup never resumes; deleting the checkpoint here means a leftover
        // `done` checkpoint can only mean interrupted completion (OnboardingRestore).
        defaults.removeObject(forKey: Self.onboardingCheckpointKey)
        // #4287: a fresh install maps its summary engine from the polish engine it just
        // picked; a no-op once a choice is stored.
        migrateMeetingSummaryEngineIfNeeded()
        migrateMeetingSummaryEGOneToEGMIfNeeded()
      }
      onChange?(.onboardingState)
    }
  }

  static let onboardingEverCompletedKey = "ew.onboarding.everCompleted"

  /// #4528: where the new Setup resumes. Opaque bytes owned by AppKit's `OnboardingCheckpoint`;
  /// same store as `onboardingState`, so the two can never come from different builds' stores.
  public nonisolated static let onboardingCheckpointKey = "ew.onboarding.checkpoint.v1"

  /// #4528: the one way to send Setup back to Welcome (Diagnostics "Restart Onboarding…", the
  /// DEBUG door). Deletes the checkpoint first so restore can never mistake a restart for an
  /// interrupted completion, and a mid-flow checkpoint cannot resume after a restart.
  public func restartOnboarding() {
    onboardingCheckpointData = nil
    onboardingState = .notStarted
  }

  /// The saved Setup checkpoint, or nil. Setting nil removes the key.
  public var onboardingCheckpointData: Data? {
    get { defaults.data(forKey: Self.onboardingCheckpointKey) }
    set {
      if let newValue {
        defaults.set(newValue, forKey: Self.onboardingCheckpointKey)
      } else {
        defaults.removeObject(forKey: Self.onboardingCheckpointKey)
      }
    }
  }

  /// The polish provider when none is stored (#4528 D1).
  ///
  /// A FRESH install (no provider key, onboarding never completed) starts on the provider Setup
  /// recommends (`SetupAdvice.recommendedPolishProvider`, EG-1 under the approved rules), so a Mac
  /// that cannot run Apple Intelligence is not left without AI polish (#1454: 109 users). Every
  /// other case keeps the canonical default: an install that completed onboarding before this
  /// release with no stored key, and an unreadable stored value (the key exists). Nothing is
  /// written here, so the value reads as a default while Setup runs; the first onboarding
  /// completion stores it (`onboardingState`, #5076), because once onboarding is complete this
  /// function no longer returns the fresh-install answer.
  static func defaultPolishProvider(
    providerKeyAbsent: Bool, everCompletedOnboarding: Bool, onboardingStateRaw: String?
  ) -> LLMProvider {
    let isFreshInstall =
      providerKeyAbsent && !everCompletedOnboarding
      && onboardingStateRaw != OnboardingState.completed.rawValue
    return isFreshInstall
      ? SetupAdvice.recommendedPolishProvider() : SettingsDefaultValues.llmProvider
  }

  /// #5748: fresh installs default FaceTime call prompts OFF ("facetime"); existing installs
  /// that already completed general onboarding or EnviousMeet setup keep FaceTime ON ("").
  static func defaultMeetingCallAppsOff(
    keyAbsent: Bool, everCompletedOnboarding: Bool, onboardingStateRaw: String?,
    meetingOnboardingComplete: Bool
  ) -> String {
    let isFreshInstall =
      keyAbsent && !everCompletedOnboarding
      && onboardingStateRaw != OnboardingState.completed.rawValue
      && !meetingOnboardingComplete
    return isFreshInstall
      ? CallAppFamily.facetime.rawValue : SettingsDefaultValues.meetingCallAppsOff
  }

  /// #1176: true once the user has EVER finished onboarding (durable; survives a
  /// Diagnostics restart). Read by the onboarding-abandon `source` label. Backfilled
  /// from the legacy completion key in `init` for users who completed before this key.
  public var onboardingEverCompleted: Bool {
    defaults.bool(forKey: Self.onboardingEverCompletedKey)
  }

  /// Backward-compat computed property — true when onboarding is fully complete.
  public var hasCompletedOnboarding: Bool {
    get { onboardingState == .completed }
    set {
      if newValue { onboardingState = .completed } else { restartOnboarding() }
    }
  }

  public var cancelKeyCode: UInt16 {
    didSet {
      defaults.set(Int(cancelKeyCode), forKey: "cancelKeyCode")
      onChange?(.cancelKeyCode)
    }
  }

  public var cancelModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(cancelModifiers.rawValue, forKey: "cancelModifiersRaw")
      onChange?(.cancelModifiers)
    }
  }

  /// Quick Add's key code (#2381). Same shape as its two siblings above: the `didSet` is the ONLY
  /// writer, so a change cannot reach defaults without also notifying, which is what stops an edit
  /// that persists and never registers.
  public var quickAddKeyCode: UInt16 {
    didSet {
      defaults.set(Int(quickAddKeyCode), forKey: "quickAddKeyCode")
      onChange?(.quickAddKeyCode)
    }
  }

  public var quickAddModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(quickAddModifiers.rawValue, forKey: "quickAddModifiersRaw")
      onChange?(.quickAddModifiers)
    }
  }

  /// Paste Last Dictation's key code (#3106). Same shape as Quick Add's: the `didSet` is the only
  /// writer, so a change cannot persist without notifying.
  public var pasteLastKeyCode: UInt16 {
    didSet {
      defaults.set(Int(pasteLastKeyCode), forKey: "pasteLastKeyCode")
      onChange?(.pasteLastKeyCode)
    }
  }

  public var pasteLastModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(pasteLastModifiers.rawValue, forKey: "pasteLastModifiersRaw")
      onChange?(.pasteLastModifiers)
    }
  }

  /// Copy Last Dictation's key code (#3106).
  public var copyLastKeyCode: UInt16 {
    didSet {
      defaults.set(Int(copyLastKeyCode), forKey: "copyLastKeyCode")
      onChange?(.copyLastKeyCode)
    }
  }

  public var copyLastModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(copyLastModifiers.rawValue, forKey: "copyLastModifiersRaw")
      onChange?(.copyLastModifiers)
    }
  }

  /// Optional second recording keybind that skips AI Polish for one take (#5109).
  /// Persisted atomically under one UserDefaults key (`recordUnpolishedBinding`) and removed when `.unbound`.
  package var recordUnpolishedBinding: ShortcutBinding {
    didSet {
      switch recordUnpolishedBinding {
      case .keyboard(let keyCode, let modifiers):
        defaults.set(
          ["keyCode": Int(keyCode), "modifiers": modifiers.rawValue],
          forKey: Self.recordUnpolishedBindingKey)
      case .unbound:
        defaults.removeObject(forKey: Self.recordUnpolishedBindingKey)
      }
      onChange?(.recordUnpolishedBinding)
    }
  }

  private nonisolated static let recordUnpolishedBindingKey = "recordUnpolishedBinding"

  /// Record and translate (#5005): optional record keybind whose take is translated into
  /// `translateKeyTarget`. Persisted atomically like `recordUnpolishedBinding` and removed when
  /// `.unbound`.
  package var recordTranslatedBinding: ShortcutBinding {
    didSet {
      switch recordTranslatedBinding {
      case .keyboard(let keyCode, let modifiers):
        defaults.set(
          ["keyCode": Int(keyCode), "modifiers": modifiers.rawValue],
          forKey: Self.recordTranslatedBindingKey)
      case .unbound:
        defaults.removeObject(forKey: Self.recordTranslatedBindingKey)
      }
      onChange?(.recordTranslatedBinding)
    }
  }

  private nonisolated static let recordTranslatedBindingKey = "recordTranslatedBinding"

  /// Start / Stop Meeting (#5746, ENVIOUSWISPR-88): optional global shortcut to toggle recording.
  package var toggleMeetingBinding: ShortcutBinding {
    didSet {
      switch toggleMeetingBinding {
      case .keyboard(let keyCode, let modifiers):
        defaults.set(
          ["keyCode": Int(keyCode), "modifiers": modifiers.rawValue],
          forKey: Self.toggleMeetingBindingKey)
      case .unbound:
        defaults.removeObject(forKey: Self.toggleMeetingBindingKey)
      }
      onChange?(.toggleMeetingBinding)
    }
  }

  private nonisolated static let toggleMeetingBindingKey = "toggleMeetingBinding"

  /// Decode an optional single-key shortcut dictionary from UserDefaults (#5109).
  /// Requires an integer `keyCode` in `0...UInt16.max` (preserving `0` = ANSI A); missing
  /// `modifiers` decodes as `0`; any present invalid/out-of-range `modifiers`, modifiers-only
  /// dictionary, or missing/invalid `keyCode` returns `.unbound`.
  private nonisolated static func decodeOptionalShortcutBinding(_ raw: Any?) -> ShortcutBinding {
    guard let dict = raw as? [String: Any],
      let keyCode = exactNonBoolUInt16(dict["keyCode"])
    else { return .unbound }
    let modifiersRaw: UInt
    if let rawModifiers = dict["modifiers"] {
      guard let decoded = exactNonBoolUInt(rawModifiers) else { return .unbound }
      modifiersRaw = decoded
    } else {
      modifiersRaw = 0
    }
    return ShortcutBinding.normalizedKeyboard(
      keyCode: keyCode, modifiers: NSEvent.ModifierFlags(rawValue: modifiersRaw))
  }

  private nonisolated static func exactNonBoolUInt16(_ raw: Any?) -> UInt16? {
    guard let value = exactNonBoolUInt(raw), value <= UInt(UInt16.max) else { return nil }
    return UInt16(value)
  }

  private nonisolated static func exactNonBoolUInt(_ raw: Any?) -> UInt? {
    guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    return UInt(exactly: number)
  }

  /// Every shortcut as the matcher reads it (#3106): the seven saved bindings, so the menu and
  /// Settings ask `ShortcutMatcher` about what the user configured.
  package var shortcutBindings: ShortcutBindings {
    ShortcutBindings(
      record: .keyboard(keyCode: toggleKeyCode, modifiers: toggleModifiers),
      cancel: .keyboard(keyCode: cancelKeyCode, modifiers: cancelModifiers),
      recordUnpolished: recordUnpolishedBinding,
      recordTranslated: recordTranslatedBinding,
      quickAdd: .keyboard(keyCode: quickAddKeyCode, modifiers: quickAddModifiers),
      pasteLast: .keyboard(keyCode: pasteLastKeyCode, modifiers: pasteLastModifiers),
      copyLast: .keyboard(keyCode: copyLastKeyCode, modifiers: copyLastModifiers),
      toggleMeeting: toggleMeetingBinding,
      stickyRecordTapEnabled: stickyKeysModifierTap && recordingMode == .toggle)
  }

  public var toggleKeyCode: UInt16 {
    didSet {
      defaults.set(Int(toggleKeyCode), forKey: "toggleKeyCode")
      onChange?(.toggleKeyCode)
    }
  }

  public var toggleModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(toggleModifiers.rawValue, forKey: "toggleModifiersRaw")
      onChange?(.toggleModifiers)
    }
  }

  public var pushToTalkKeyCode: UInt16 {
    didSet {
      defaults.set(Int(pushToTalkKeyCode), forKey: "pushToTalkKeyCode")
      onChange?(.pushToTalkKeyCode)
    }
  }

  public var pushToTalkModifiers: NSEvent.ModifierFlags {
    didSet {
      defaults.set(pushToTalkModifiers.rawValue, forKey: "pushToTalkModifiersRaw")
      onChange?(.pushToTalkModifiers)
    }
  }

  public var modelUnloadPolicy: ModelUnloadPolicy {
    didSet {
      defaults.set(modelUnloadPolicy.rawValue, forKey: "modelUnloadPolicy")
      onChange?(.modelUnloadPolicy)
    }
  }

  /// #3853: how long the bundled on-Mac polish helper (EG-1, S1-mini) may sit unused before it
  /// frees its model memory. Same choices as `modelUnloadPolicy`; Never keeps the model loaded.
  public var localPolishUnloadPolicy: ModelUnloadPolicy {
    didSet {
      defaults.set(localPolishUnloadPolicy.rawValue, forKey: "localPolishUnloadPolicy")
      onChange?(.localPolishUnloadPolicy)
    }
  }

  public var restoreClipboardAfterPaste: Bool {
    didSet {
      defaults.set(restoreClipboardAfterPaste, forKey: "restoreClipboardAfterPaste")
      onChange?(.restoreClipboardAfterPaste)
    }
  }

  /// Ask clipboard-history apps that follow the nspasteboard.org convention to skip the text we
  /// put on the clipboard for a moment while we paste, and the clipboard we give back (#3672).
  /// OFF by default, which is how released versions behave. Frozen per recording with the other
  /// paste settings (`DictationSessionConfig`); only has an effect while Restore clipboard is on,
  /// because with it off the dictation stays on the clipboard on purpose.
  public var keepDictationsOutOfClipboardHistory: Bool {
    didSet {
      defaults.set(
        keepDictationsOutOfClipboardHistory, forKey: "keepDictationsOutOfClipboardHistory")
      onChange?(.keepDictationsOutOfClipboardHistory)
    }
  }

  /// Opt-in shortcut for third-party remote desktop and VM clients (#1070).
  /// OFF by default (copy-only). Frozen per recording for dictation; read live for Undo,
  /// Paste Last, and History Paste.
  public var remoteDesktopPasteMode: RemoteDesktopPasteMode {
    didSet {
      defaults.set(remoteDesktopPasteMode.rawValue, forKey: "remoteDesktopPasteMode")
      onChange?(.remoteDesktopPasteMode)
    }
  }

  /// Whether Quick Add may briefly use the clipboard to read a selection an app will not share
  /// (#2465).
  ///
  /// **One global switch rather than a per-app list, and that narrowing is deliberate.** A per-app
  /// list needs a bundle roster, a UI to manage it, persistence and its own empty state, which is a
  /// settings feature riding inside a bug fix. The hard-coded keystroke-forwarding list in
  /// `SelectionAcquisition` already covers the apps such a list would most likely be used for. If
  /// telemetry shows users reaching for this toggle rather than living with it, the per-app list is
  /// the follow-up with evidence behind it.
  ///
  /// Takes effect on the next invocation. Nothing freezes it into a session, because Quick Add has
  /// no session to freeze it into.
  public var quickAddClipboardFallback: Bool {
    didSet {
      defaults.set(quickAddClipboardFallback, forKey: "quickAddClipboardFallback")
      onChange?(.quickAddClipboardFallback)
    }
  }

  /// Frozen into `DictationSessionConfig` at recording start, so a change made
  /// mid-dictation governs the NEXT recording rather than the one in flight.
  public var smartInsertion: Bool {
    didSet {
      defaults.set(smartInsertion, forKey: "smartInsertion")
      onChange?(.smartInsertion)
    }
  }

  /// #5556: the app may look at the text box and page being dictated into. Frozen into
  /// `DictationSessionConfig` like `smartInsertion`; turning it off also reaches a take in progress.
  public var screenAwareness: Bool {
    didSet {
      defaults.set(screenAwareness, forKey: "screenAwareness")
      onChange?(.screenAwareness)
    }
  }

  /// #5556: bundle ids of the apps the user told us never to look at.
  public var screenAwarenessSkippedApps: [String] {
    didSet {
      defaults.set(screenAwarenessSkippedApps, forKey: "screenAwarenessSkippedApps")
      onChange?(.screenAwarenessSkippedApps)
    }
  }

  /// Escape Recovery (#2087). Frozen into `DictationSessionConfig` at recording
  /// start for the same reason `smartInsertion` is: a change made mid-dictation
  /// governs the NEXT recording, never the one in flight.
  ///
  /// This setting decides whether pressing the cancel shortcut destroys the
  /// dictation or keeps it, so which value a recording uses is more visible to
  /// the user than a formatting toggle would be. The freeze buys predictability:
  /// the shortcut behaves the way it did when they started speaking.
  ///
  /// It does NOT make the destructive outcome safer — freezing keeps the text
  /// for a recording that started with the feature on, even if the user turns it
  /// off before pressing cancel. That is the accepted cost of not rewriting a
  /// recording's rules underneath it, and it is what "changes apply to your next
  /// recording" tells the user.
  public var escapeRecoveryEnabled: Bool {
    didSet {
      defaults.set(escapeRecoveryEnabled, forKey: "escapeRecoveryEnabled")
      onChange?(.escapeRecoveryEnabled)
    }
  }

  /// Sticky Keys single-modifier Toggle tap (#5060): opt-in, OFF by default. Live-synced to
  /// `HotkeyService.stickyKeysModifierTap` via `HotkeyController.install()` and
  /// `PipelineSettingsSync`.
  public var stickyKeysModifierTap: Bool {
    didSet {
      defaults.set(stickyKeysModifierTap, forKey: "stickyKeysModifierTap")
      onChange?(.stickyKeysModifierTap)
    }
  }

  public var wordCorrectionEnabled: Bool {
    didSet {
      defaults.set(wordCorrectionEnabled, forKey: "wordCorrectionEnabled")
      onChange?(.wordCorrectionEnabled)
    }
  }

  /// #5268: the person pressed Dismiss on the switching card on Your Words. Hidden for good: there
  /// is no "show again" (founder 2026-12-06, reversing #3034's permanent card); the page's Import
  /// button opens the same app picker.
  package var switchingCardHiddenOnYourWords: Bool {
    didSet {
      defaults.set(switchingCardHiddenOnYourWords, forKey: "switchingCardHiddenYourWords")
      onChange?(.switchingCardHiddenOnYourWords)
    }
  }

  /// #5268: the same for the Snippets page's card; each page decides alone.
  package var switchingCardHiddenOnSnippets: Bool {
    didSet {
      defaults.set(switchingCardHiddenOnSnippets, forKey: "switchingCardHiddenSnippets")
      onChange?(.switchingCardHiddenOnSnippets)
    }
  }

  /// #5634: whether the video stands above the words on Transcribe a File's Done page. Only a
  /// window too narrow for the column beside the words has the choice; the column always shows it.
  package var transcribeFileShowsVideo: Bool {
    didSet {
      defaults.set(transcribeFileShowsVideo, forKey: "transcribeFileShowsVideo")
      onChange?(.transcribeFileShowsVideo)
    }
  }

  public var fillerRemovalEnabled: Bool {
    didSet {
      defaults.set(fillerRemovalEnabled, forKey: "fillerRemovalEnabled")
      onChange?(.fillerRemovalEnabled)
    }
  }

  /// Opt-in: re-read Contacts on launch and add any new names (#636). Default
  /// OFF. Add-only — never updates or deletes existing terms. Limb: the launch
  /// path never awaits or blocks on it.
  public var contactsSyncOnLaunchEnabled: Bool {
    didSet {
      defaults.set(contactsSyncOnLaunchEnabled, forKey: "contactsSyncOnLaunchEnabled")
      onChange?(.contactsSyncOnLaunchEnabled)
    }
  }

  /// Spoken-emoji conversion toggle (#341). Default ON (#923, founder-ratified
  /// 2026-05-30): safe because the formatter fires only on explicit
  /// "<phrase> emoji" triggers, never sentiment inference. Canonical default in
  /// `SettingsDefaultValues.emojiFormatterEnabled`.
  public var emojiFormatterEnabled: Bool {
    didSet {
      defaults.set(emojiFormatterEnabled, forKey: "emojiFormatterEnabled")
      onChange?(.emojiFormatterEnabled)
    }
  }

  /// Casual mode (#3737): leave off the full stop at the very end of each dictation. Default OFF, so
  /// nobody sees a change unless they turn it on. Canonical default in
  /// `SettingsDefaultValues.casualModeEnabled`.
  public var casualModeEnabled: Bool {
    didSet {
      defaults.set(casualModeEnabled, forKey: "casualModeEnabled")
      onChange?(.casualModeEnabled)
    }
  }

  /// Spoken-punctuation commands (#1794, #2450) as ONE value: the switch plus the per-language start
  /// words the user changed. Default OFF, nothing customised — the only Text-cleanup toggle that
  /// ships off, because these rules compete with the punctuation both recognizers already add.
  /// Canonical defaults in `SettingsDefaultValues.spokenPunctuationEnabled` and
  /// `SettingsDefaultValues.spokenPunctuationStartWordOverrides`.
  ///
  /// Persisted as three keys: the existing `"spokenPunctuationEnabled"` Bool (user data already on
  /// disk, kept), a sparse `"spokenPunctuationStartWords"` dictionary that exists only while at
  /// least one language is customised, and `"spokenPunctuationEnglishPeriodWord"` (#4216; absent
  /// reads as `SettingsDefaultValues.spokenPunctuationEnglishPeriodWord`). Every write goes through `didSet`, so the pipeline sync sees
  /// one change whichever half moved. Change a start word through
  /// `commitSpokenPunctuationStartWord` / `resetSpokenPunctuationStartWord`, which validate; writing
  /// `startWordOverrides` directly bypasses that and is for tests and migrations only.
  public var spokenPunctuation: SpokenPunctuationSettings {
    didSet {
      defaults.set(spokenPunctuation.enabled, forKey: "spokenPunctuationEnabled")
      if spokenPunctuation.startWordOverrides.isEmpty {
        defaults.removeObject(forKey: "spokenPunctuationStartWords")
      } else {
        defaults.set(spokenPunctuation.startWordOverrides, forKey: "spokenPunctuationStartWords")
      }
      defaults.set(
        spokenPunctuation.englishPeriodWord, forKey: "spokenPunctuationEnglishPeriodWord")
      onChange?(.spokenPunctuation)
    }
  }

  /// The one entry point a Settings control uses to change a start word (#2450). Validates with
  /// `SpokenPunctuationStartWord.validate` against the language's complete command forms and stores
  /// the accepted NFC word, or REFUSES and leaves the stored value untouched. A word that equals
  /// the language's default (ignoring case) is stored as no override, so the override map stays
  /// sparse and "customised" means what it says. A blank `raw` stores `""`, the choice of no start
  /// word, and returns `.accepted("")`. Returns the validator's outcome so the control can show why a
  /// word was refused.
  @discardableResult
  public func commitSpokenPunctuationStartWord(_ raw: String, language: String)
    -> SpokenPunctuationStartWord.Outcome
  {
    guard let code = LanguageNormalizer.baseCode(language),
      let forms = SpokenPunctuationRules.startWordForms(for: code)
    else { return .refused(.unsupportedLanguage) }
    // A blank field is the user's choice of NO start word: stored as `""`, accepted, and never
    // equal to a default. The matcher then reads the language's command words bare.
    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      // English's default already IS no start word, so a blank there is "not customised": no override.
      if SpokenPunctuationRules.startWordDefault(for: code) == "" {
        if spokenPunctuation.startWordOverrides[code] != nil {
          spokenPunctuation.startWordOverrides.removeValue(forKey: code)
        }
      } else if spokenPunctuation.startWordOverrides[code] != "" {
        spokenPunctuation.startWordOverrides[code] = ""
      }
      return .accepted("")
    }
    let outcome = SpokenPunctuationStartWord.validate(raw, language: code, spokenForms: forms)
    guard case .accepted(let word) = outcome else { return outcome }
    var overrides = spokenPunctuation.startWordOverrides
    let defaultWord = SpokenPunctuationRules.startWordDefault(for: code)
    if let defaultWord, word.lowercased() == defaultWord.lowercased() {
      overrides.removeValue(forKey: code)
    } else {
      overrides[code] = word
    }
    if overrides != spokenPunctuation.startWordOverrides {
      spokenPunctuation.startWordOverrides = overrides
    }
    return outcome
  }

  /// Remove a language's override so its default applies again. No-op when none is stored.
  public func resetSpokenPunctuationStartWord(language: String) {
    guard let code = LanguageNormalizer.baseCode(language),
      spokenPunctuation.startWordOverrides[code] != nil
    else { return }
    spokenPunctuation.startWordOverrides.removeValue(forKey: code)
  }

  /// Rebuild the persisted overrides from whatever `UserDefaults` holds (#2450). A value that is not a
  /// dictionary, and any entry whose value is not a string, are dropped; the rest go through
  /// `SpokenPunctuationRules.validatedStartWords`, which drops each invalid entry on its own and keeps
  /// the file sparse. One bad entry never discards a good one, and never the switch.
  nonisolated static func validatedStartWordOverrides(_ stored: Any?) -> [String: String] {
    guard let dictionary = stored as? [String: Any] else {
      return SettingsDefaultValues.spokenPunctuationStartWordOverrides
    }
    var strings: [String: String] = [:]
    for (key, value) in dictionary {
      if let word = value as? String { strings[key] = word }
    }
    return SpokenPunctuationRules.validatedStartWords(strings, dropDefaults: true)
  }

  /// Crash-recovery audio safety copy (#1063). Default ON. When on, every
  /// recording is streamed to an encrypted spool that is deleted on a clean
  /// stop and replayed into History after an abnormal exit; off means audio is
  /// never persisted.
  public var crashRecoveryEnabled: Bool {
    didSet {
      defaults.set(crashRecoveryEnabled, forKey: "crashRecoveryEnabled")
      onChange?(.crashRecoveryEnabled)
    }
  }

  /// #3269 "Share usage metrics" (PostHog). Default ON; the user opts out. An absent
  /// key reads as ON and is not written until the user changes it.
  public var shareUsageMetrics: Bool {
    didSet {
      defaults.set(shareUsageMetrics, forKey: "shareUsageMetrics")
      onChange?(.shareUsageMetrics)
    }
  }

  /// #3269 "Send crash reports" (Sentry crashes and errors). Default ON; the user opts
  /// out. Unrelated to `crashRecoveryEnabled`, which is the local audio spool. An absent
  /// key reads as ON and is not written until the user changes it.
  public var sendCrashReports: Bool {
    didSet {
      defaults.set(sendCrashReports, forKey: "sendCrashReports")
      onChange?(.sendCrashReports)
    }
  }

  /// #996 learn from edits (plan §3.9). Default ON: nothing is saved without a
  /// click, so the persona harm that argued for OFF is gone. Read live by the
  /// App watcher at each paste; a change applies to the next paste. The key is
  /// written at first launch ONLY when absent, so an explicit earlier choice
  /// survives upgrades and a default flip in a later build.
  public var learnFromEdits: Bool {
    didSet {
      defaults.set(learnFromEdits, forKey: "learnFromEdits")
      onChange?(.learnFromEdits)
    }
  }

  /// The saved preference for applying learned corrections. Enable Dictionary
  /// can pause corrections without changing this choice.
  public var fixLearnedWords: Bool {
    didSet {
      defaults.set(fixLearnedWords, forKey: "fixLearnedWords")
      onChange?(.fixLearnedWords)
    }
  }

  /// #3147 D1: save a compressed recording of each new dictation. Read once when a take is
  /// accepted (the kernel freezes it for that take). Off affects new dictations only: existing
  /// recordings stay, keep their expiry, still play and still count toward storage.
  public var saveDictationRecordings: Bool {
    didSet {
      defaults.set(saveDictationRecordings, forKey: "saveDictationRecordings")
      onChange?(.saveDictationRecordings)
    }
  }

  /// #3147 D2: how long a dictation's recording is kept. Read by `RecordingRetention` at each
  /// sweep and again inside each removal. A shorter value reaches here only after the Settings
  /// page's count preview and Undo (`RecordingRetention.stage`), never on a bare picker change.
  public var dictationRecordingRetention: DictationRecordingRetention {
    didSet {
      defaults.set(dictationRecordingRetention.rawValue, forKey: "dictationRecordingRetention")
      onChange?(.dictationRecordingRetention)
    }
  }

  /// #3147 D3: how long a finished meeting's audio is kept; text, notes and summary stay.
  public var meetingRecordingRetention: MeetingRecordingRetention {
    didSet {
      defaults.set(meetingRecordingRetention.rawValue, forKey: "meetingRecordingRetention")
      onChange?(.meetingRecordingRetention)
    }
  }

  /// #3147 D3: the recording storage size that raises a warning (never a hard limit).
  public var recordingStorageWarningThreshold: RecordingStorageWarningThreshold {
    didSet {
      defaults.set(
        recordingStorageWarningThreshold.rawValue, forKey: "recordingStorageWarningThreshold")
      onChange?(.recordingStorageWarningThreshold)
    }
  }

  /// #3147 D3: warn only, or remove the oldest unpinned dictation recordings, past the threshold.
  public var recordingThresholdBehavior: RecordingThresholdBehavior {
    didSet {
      defaults.set(recordingThresholdBehavior.rawValue, forKey: "recordingThresholdBehavior")
      onChange?(.recordingThresholdBehavior)
    }
  }

  /// #3809: eligibility of the selected settings, not readiness of the active engine.
  /// Whisper must commit to a language before streaming; an early guess can spoil a take.
  /// Parakeet streams in Auto too. Keep this choice shared between both engines.
  public var canUseStreamingASR: Bool {
    switch selectedBackend {
    case .parakeet:
      return true
    case .whisper:
      if case .locked = Self.validatedLanguageMode(languageMode) { return true }
      return false
    case .cohere:
      // #5414: Cohere decodes after the recording only.
      return false
    }
  }

  private func normalizeStreamingPreference() {
    if useStreamingASR && !canUseStreamingASR { useStreamingASR = false }
  }

  public var useStreamingASR: Bool {
    didSet {
      if useStreamingASR && !canUseStreamingASR {
        // #3809: measured Observation re-entry; the nested false write owns the persist/notify tail.
        useStreamingASR = false
        return
      }
      defaults.set(useStreamingASR, forKey: "useStreamingASR")
      onChange?(.useStreamingASR)
    }
  }

  /// #1988: live preview in the recording pill. Display only — the pasted text is
  /// unaffected by this setting, which is why it carries no accuracy trade the way
  /// `useStreamingASR` does.
  public var livePreviewEnabled: Bool {
    didSet {
      defaults.set(livePreviewEnabled, forKey: "livePreviewEnabled")
      onChange?(.livePreviewEnabled)
    }
  }

  /// #2123: which engine draws the preview. Read by nothing yet — chunk A
  /// establishes the value so later chunks have one source of truth to read.
  public var livePreviewEngine: LivePreviewEngineChoice {
    didSet {
      // The ONLY no-op guard among this type's 47 `didSet`s, and deliberately so
      // (#2123 whole-diff review). The picker's card is a Button, so tapping the
      // ALREADY-selected engine still assigns, and Swift runs `didSet` on a
      // same-value assignment. Every other setting's handler is idempotent, so
      // the redundant notification costs nothing; this one's is not. It reaches
      // `releaseForEngineChange()`, which tears the preview down unconditionally
      // — correctly, since a real engine change means the preview is still ON and
      // only the engine beneath it moved, so a toggle guard would be wrong there.
      // That reasoning cannot tell a real change from a re-tap, so the guard has
      // to be here: without it, tapping the selected card mid-recording stops the
      // preview for the rest of that recording.
      guard livePreviewEngine != oldValue else { return }
      defaults.set(livePreviewEngine.rawValue, forKey: "livePreviewEngine")
      onChange?(.livePreviewEngine)
    }
  }

  public var warmEnginePolicy: WarmEnginePolicy {
    didSet {
      defaults.set(warmEnginePolicy.rawValue, forKey: "warmEnginePolicy")
      onChange?(.warmEnginePolicy)
    }
  }

  /// Window-appearance preference. UI-only — the app shell applies it to
  /// `NSApp.appearance`; pipeline sync treats `.appearance` as a no-op.
  public var appearancePreference: AppearancePreference {
    didSet {
      defaults.set(appearancePreference.rawValue, forKey: "appearancePreference")
      onChange?(.appearance)
    }
  }

  /// #1341: where the recording pill and status notices appear on screen.
  /// UI-only — read once at fresh-panel-creation time by `RecordingOverlayPanel`,
  /// never live-patched into an already-showing panel; pipeline sync is a no-op.
  public var overlayPillPosition: OverlayPillPosition {
    didSet {
      defaults.set(overlayPillPosition.rawValue, forKey: "overlayPillPosition")
      onChange?(.overlayPillPosition)
    }
  }

  /// #2376: which recording pill is drawn when the machine cannot show words as
  /// you speak, and when it can.
  ///
  /// **TWO keys rather than one, and that is the feature rather than an
  /// implementation detail.** Without words the choice is cosmetic; with words the
  /// pill has to be able to hold them, so the two states are genuinely different
  /// products. Persisting them separately is what lets a user turn Live Preview
  /// off and back on and get the pill they last chose on that side, instead of
  /// whichever one a single shared key happened to hold.
  ///
  /// Nothing is written on a capability flip: `PillCatalog` reads whichever side
  /// the capability selects. A value that has somehow crossed groups — a
  /// hand-edited plist, a downgrade — cannot render wrong, because
  /// `PillDesignSelections.resolve` fails closed in both directions.
  ///
  /// UI-only: read at the start of each FRESH recording through the director's
  /// selections closure, never live-patched into a pill already on screen.
  package var recordingPillDesignWithoutWords: RecordingPillDesign {
    didSet {
      defaults.set(
        recordingPillDesignWithoutWords.rawValue, forKey: "recordingPillDesignWithoutWords")
      onChange?(.recordingPillDesignWithoutWords)
    }
  }

  package var recordingPillDesignWithWords: RecordingPillDesign {
    didSet {
      defaults.set(recordingPillDesignWithWords.rawValue, forKey: "recordingPillDesignWithWords")
      onChange?(.recordingPillDesignWithWords)
    }
  }

  /// #5416: only enrolled microphones have entries. Keep their names locally so a
  /// disconnected device can still be identified and turned off in Settings.
  package private(set) var fastBluetoothByDeviceUID: [String: String] {
    didSet {
      defaults.set(fastBluetoothByDeviceUID, forKey: "fastBluetoothByDeviceUID")
      onChange?(.fastBluetoothByDeviceUID)
    }
  }

  package func setFastBluetooth(_ enabled: Bool, for uid: String, name: String) {
    guard !uid.isEmpty, enabled != (fastBluetoothByDeviceUID[uid] != nil),
      !enabled || !name.isEmpty
    else { return }
    fastBluetoothByDeviceUID[uid] = enabled ? name : nil
  }

  /// #1480: show the once-per-launch Bluetooth cold-start education popover.
  /// UI-only — no pipeline sync; `BluetoothAwarenessPresenter` reads it via the
  /// injected `tipsEnabled` closure and reconciles a visible card off when it
  /// flips to false. Default ON (`SettingsDefaultValues.showBluetoothTips`).
  public var showBluetoothTips: Bool {
    didSet {
      defaults.set(showBluetoothTips, forKey: "showBluetoothTips")
      onChange?(.showBluetoothTips)
    }
  }

  /// #2480: whether the app keeps its Dock icon (and app menu, Cmd-Tab entry) for
  /// the whole run. Off: the Dock icon appears only while one of our windows is
  /// open. The menu bar icon is always present either way. Applied by
  /// `AppWindowCoordinator`, reached through the settings onChange route. Default:
  /// `SettingsDefaultValues.showInDock`.
  public var showInDock: Bool {
    didSet {
      defaults.set(showInDock, forKey: "showInDock")
      onChange?(.showInDock)
    }
  }

  /// #3441: whether the menu bar icon shows the gold update wave while an update waits. Off:
  /// the icon stays plain; the update still shows in the menu bar menu and the What's New gift.
  /// Read by `MenuBarController.iconState`, reached through the settings onChange route.
  /// Default: `SettingsDefaultValues.showMenuBarUpdateAlert`.
  public var showMenuBarUpdateAlert: Bool {
    didSet {
      defaults.set(showMenuBarUpdateAlert, forKey: "showMenuBarUpdateAlert")
      onChange?(.showMenuBarUpdateAlert)
    }
  }

  /// #1342: play a short sound when recording starts and stops. UI-only —
  /// no pipeline sync; read live by `RecordingSoundCue` at each cue moment.
  /// Default: `SettingsDefaultValues.playRecordingSounds`, named rather than
  /// restated. A doc comment carrying the VALUE is a second source of truth with
  /// nothing linking the two edits, so it goes stale the first time the default
  /// moves — as this one did on 2026-09-01.
  public var playRecordingSounds: Bool {
    didSet {
      defaults.set(playRecordingSounds, forKey: "playRecordingSounds")
      onChange?(.playRecordingSounds)
    }
  }

  /// Which sound pairing plays for the recording start/stop cue. UI-only —
  /// no pipeline sync; snapshotted per-recording by `RecordingSoundCue`,
  /// not read live mid-recording.
  public var recordingSoundPairing: RecordingSoundPairing {
    didSet {
      defaults.set(recordingSoundPairing.rawValue, forKey: "recordingSoundPairing")
      onChange?(.recordingSoundPairing)
    }
  }

  /// #1413: what happens to other audio while a dictation records. UI-only —
  /// no pipeline sync; snapshotted per-recording by `OtherAudioHold` at the
  /// `.recording` transition, so a change mid-take applies to the NEXT take.
  public var otherAudioWhileDictating: OtherAudioWhileDictating {
    didSet {
      defaults.set(otherAudioWhileDictating.rawValue, forKey: "otherAudioWhileDictating")
      onChange?(.otherAudioWhileDictating)
    }
  }

  public var isDebugModeEnabled: Bool {
    didSet {
      defaults.set(isDebugModeEnabled, forKey: "isDebugModeEnabled")
      onChange?(.isDebugModeEnabled)
    }
  }

  public var debugLogLevel: DebugLogLevel {
    didSet {
      defaults.set(debugLogLevel.rawValue, forKey: "debugLogLevel")
      onChange?(.debugLogLevel)
    }
  }

  /// Legacy WhisperKit language code (ISO 639-1), kept for the W2 `languageMode` migration.
  /// EN, DE, TA supported. "en" is default.
  /// Deprecated: superseded by `languageMode` (Multilingual v1). Retained for
  /// one-time migration and will be removed in a later stream.
  public var whisperKitLanguage: String {
    didSet {
      defaults.set(whisperKitLanguage, forKey: "whisperKitLanguage")
      onChange?(.whisperKitLanguage)
    }
  }

  /// Language detection mode (Multilingual v1).
  /// `.auto` is the default. `.locked("xx")` pins to an ISO 639-1 code and
  /// short-circuits the `LanguageDetector`.
  public var languageMode: LanguageMode {
    didSet {
      if let data = try? JSONEncoder().encode(languageMode) {
        defaults.set(data, forKey: "languageMode")
      }
      normalizeStreamingPreference()
      onChange?(.languageMode)
    }
  }

  /// #3124: which spelling English dictation is delivered in. A PREFERENCE: it is in force only
  /// while `languageMode` is locked to English (`EnglishSpelling.effective`), so choosing another
  /// language never has to clear it and choosing English (UK) again restores it. Persisted as its
  /// raw value; absent or unknown loads as `.american`.
  public var englishSpelling: EnglishSpelling {
    didSet {
      defaults.set(englishSpelling.rawValue, forKey: "englishSpelling")
      onChange?(.englishSpelling)
    }
  }

  /// The language a Record and translate take is translated into (#5005). Only takes started by
  /// that key read it (`RecordingStarter.makeSessionConfig`, frozen per take); normal takes never
  /// translate. Persisted as its raw code under the v2.6.2 key `dictationTranslationTarget`;
  /// absent or invalid reads English and is not written back. Provider switches leave it intact.
  package var translateKeyTarget: DictationTranslationTarget {
    didSet {
      defaults.set(translateKeyTarget.rawValue, forKey: Self.translateKeyTargetKey)
      onChange?(.translateKeyTarget)
    }
  }

  /// #4473 (plan §3.1.1 S3 to S5): the EG-1 size the user prefers, for future work on every
  /// surface. nil only between the start of the app and `resolveEGOneSizeIfNeeded`, which runs
  /// once at launch before anything reads a size. After that it changes only when the user
  /// picks a size or removes the preferred one: never on a language change, a provider change
  /// or onboarding.
  public private(set) var egOneSize: EGOneSize? {
    didSet {
      guard oldValue != egOneSize, let egOneSize else { return }
      defaults.set(egOneSize.rawValue, forKey: Self.egOneSizeKey)
      onChange?(.egOneSize)
    }
  }

  static let egOneSizeKey = "egOneSize"

  /// The exact polish model a NEW piece of work freezes for `provider` (#4473 plan §3.1.1 S6):
  /// a dictation at its start, a recovery snapshot, a file import, a meeting summary. Every
  /// freeze point asks here, once; nothing in flight asks again.
  ///
  /// EG-1 is frozen at the saved size preference. Until the first resolution has run (a
  /// moment at launch, before anything freezes work) there is no preference, and the answer
  /// is the full size: the one EG-1 that existed before sizes.
  public func polishModelID(for provider: LLMProvider) -> LocalPolishModelID {
    provider == .egOne ? .egOne(preferredEGOneSize) : .singleModel(for: provider)
  }

  /// The EG-1 size every surface uses for new work and judges setup by. The full size until
  /// the first resolution has run (a moment at launch).
  public var preferredEGOneSize: EGOneSize { egOneSize ?? .full }

  /// The user picked a size. The only way the preference changes after first resolution,
  /// apart from removing the preferred size (plan §3.1.1 S5, S9).
  public func selectEGOneSize(_ size: EGOneSize) {
    egOneSize = size
  }

  /// Sets the size preference the first time, by `EGOneSizeResolution`. Does nothing when a
  /// known size is already stored. `hasEGOneInstallRecord` is model delivery's answer about its
  /// own install records; this type does not read them.
  public func resolveEGOneSizeIfNeeded(hasEGOneInstallRecord: Bool, recommendation: EGOneSize) {
    guard egOneSize == nil else { return }
    let stored: EGOneSizeResolution.Stored =
      defaults.object(forKey: Self.egOneSizeKey) == nil ? .absent : .unknown
    egOneSize = EGOneSizeResolution.resolve(
      stored: stored, hasPriorEGOneUse: storedChoiceSelectsEGOne || hasEGOneInstallRecord,
      recommendation: recommendation)
  }

  /// EG-1 was CHOSEN and stored on a surface (dictation, file import or meeting summaries). Prior
  /// EG-1 use is a stored choice, never a default: since #4528 D1 a fresh install's dictation
  /// default is EG-1, and reading the in-memory value would treat every new user as an existing
  /// EG-1 user and seed the full size even on an 8 GB Mac.
  var storedChoiceSelectsEGOne: Bool {
    let egOne = LLMProvider.egOne.rawValue
    return defaults.string(forKey: "llmProvider") == egOne
      || defaults.string(forKey: "fileImportLLMProvider") == egOne
      || defaults.string(forKey: Self.meetingSummaryProviderKey) == egOne
  }

  public var selectedInputDeviceUID: String {
    didSet {
      defaults.set(selectedInputDeviceUID, forKey: "selectedInputDeviceUID")
      onChange?(.selectedInputDeviceUID)
    }
  }

  /// User override for input device. Empty string means "Auto" (smart selection).
  public var preferredInputDeviceIDOverride: String {
    didSet {
      defaults.set(
        preferredInputDeviceIDOverride, forKey: "preferredInputDeviceIDOverride")
      onChange?(.preferredInputDeviceIDOverride)
    }
  }

  /// The user's microphone choice (#3454), from Settings or the menu bar: a device UID, or "" for
  /// Auto. Writes both keys, override first, because the reconciler re-pins an empty override to
  /// a connected `selectedInputDeviceUID`: choosing Auto must clear the remembered device too, or
  /// the old device comes back on the next hardware change. A user write, so it never sets
  /// `isApplyingSystemWrite`.
  public func chooseInputDevice(uid: String) {
    preferredInputDeviceIDOverride = uid
    selectedInputDeviceUID = uid
  }

  /// #2664: which input of a multi-input audio interface the microphone is on,
  /// per device UID, stored 0-based (the UI shows `Input \(index + 1)`). A
  /// missing UID means channel 0, today's behaviour. Persisted as JSON `Data`
  /// under one key, the `languageMode` shape above; an undecodable or absent
  /// value loads as `[:]` (no earlier shape exists to migrate from). Keyed by
  /// UID rather than `AudioDeviceID` because a replug recycles the numeric
  /// handle and keeps the UID.
  public var inputChannelByDeviceUID: [String: Int] {
    didSet {
      if let data = try? JSONEncoder().encode(inputChannelByDeviceUID) {
        defaults.set(data, forKey: "inputChannelByDeviceUID")
      }
      onChange?(.inputChannelByDeviceUID)
    }
  }

  #if DEBUG
    /// DEV-ONLY per-build knob (AFM adapter PoC): when ON and EW_AFM_ADAPTER_PATH
    /// is set, on-device Apple Intelligence polish runs through the local
    /// `.fmadapter`. Lets the founder A/B adapter↔stock live on dev builds.
    /// PER-BUILD EXCEPTION (#923): persisted to
    /// `UserDefaults.standard` (the build's own store), excluded from
    /// `unifiedDefaultsKeys` + the #923 migration, NOT in the `SettingKey` enum
    /// (no onChange/telemetry — the connector reads it fresh per dictation).
    /// Compiled out of release entirely.
    public var devAdapterPolishEnabled: Bool {
      didSet {
        UserDefaults.standard.set(devAdapterPolishEnabled, forKey: "devAdapterPolishEnabled")
      }
    }
  #endif

  // MARK: - What's New

  public var lastSeenWhatsNewVersion: String {
    didSet {
      defaults.set(
        lastSeenWhatsNewVersion, forKey: WhatsNewConstants.lastSeenVersionDefaultsKey)
      hasUnreadWhatsNew = (lastSeenWhatsNewVersion != WhatsNewConstants.currentContentVersion)
    }
  }

  public private(set) var hasUnreadWhatsNew: Bool

  // MARK: - History

  /// The History tab opened last (#3147 §3.3). Absent or unknown reads as Dictations; loading
  /// never writes it.
  public var lastHistoryTab: HistoryTab {
    didSet { defaults.set(lastHistoryTab.rawValue, forKey: Self.lastHistoryTabKey) }
  }

  public func markWhatsNewSeen() {
    guard hasUnreadWhatsNew else { return }
    lastSeenWhatsNewVersion = WhatsNewConstants.currentContentVersion
  }

  // MARK: - Computed Configurations

  public var activePolishInstructions: PolishInstructions { .default }

  /// The model the runtime actually uses for the current provider — the SINGLE
  /// source of truth (#1173). Apple Intelligence is a fixed literal; Ollama reads
  /// `ollamaModel` (its picker-mirrored / discovery-resolved local model); cloud
  /// providers read `llmModel`. `DictationSessionConfigFactory` and the settings
  /// telemetry projection both read THIS, so neither re-derives the model from
  /// raw fields that lag during a provider switch.
  public var effectiveLLMModel: String {
    Self.model(for: llmProvider, cloudModel: llmModel, ollamaModel: ollamaModel)
  }

  /// Which of a surface's two model fields a provider actually READS. Distinct from
  /// `normalizedModel`, which decides whether that field's value is legitimate.
  ///
  /// **One policy, two callers** (#2772): dictation's `effectiveLLMModel` and the import's
  /// `effectiveFileImportLLMModel`. A second copy is how the two surfaces would come to
  /// disagree about where an Ollama model id lives, which is the defect §3.3 records.
  public static func model(
    for provider: LLMProvider, cloudModel: String, ollamaModel: String
  ) -> String {
    switch provider {
    case .appleIntelligence: return "apple-intelligence"
    // #1271: fixed literal, the apple-intelligence pattern — Services cannot
    // import the LLM-module manifest; version detail rides eg1.* telemetry.
    case .egOne: return LLMProvider.egOneModelName
    case .egM: return LLMProvider.egMModelName
    // #2649: same fixed-literal pattern. The value is deliberately NOT the
    // Ollama route's id, so polish telemetry can tell the managed path from a
    // model the user pulled themselves.
    case .s1Mini: return LLMProvider.s1MiniModelName
    case .ollama: return ollamaModel
    case .openAI, .gemini, .claude, .none: return cloudModel
    }
  }

  public var isPushToTalk: Bool {
    get { recordingMode == .pushToTalk }
    set { recordingMode = newValue ? .pushToTalk : .toggle }
  }

  /// - Parameter defaults: the store backing all preferences. Pass `nil` (the
  ///   default) to resolve `SettingsDefaults.store`; tests inject a private suite.
  ///   Resolving `nil` internally keeps Core's package-only accessor out of the
  ///   public initializer's default argument.
  /// #2664: decode the per-device socket map, or `[:]` when the key is absent
  /// or undecodable. Fails OPEN to the default on purpose: a corrupt blob must
  /// cost the user one re-pick, never a launch that cannot read its settings.
  nonisolated static func loadInputChannelByDeviceUID(from defaults: UserDefaults) -> [String: Int]
  {
    guard let data = defaults.data(forKey: "inputChannelByDeviceUID"),
      let decoded = try? JSONDecoder().decode([String: Int].self, from: data)
    else { return SettingsDefaultValues.inputChannelByDeviceUID }
    return decoded
  }

  /// The two stored telemetry switches (#3269), read through ONE definition shared by
  /// `init(defaults:)` and the launch pre-flight, which needs them before any `SettingsManager`
  /// exists (#3252, plan 3.5). A nil `defaults` resolves to `SettingsDefaults.store`, exactly as
  /// the initializer does; an absent key reads as the shipped default.
  package struct StoredTelemetrySwitches: Equatable, Sendable {
    package let usageMetrics: Bool
    package let crashReports: Bool
  }

  package static func storedTelemetrySwitches(defaults: UserDefaults? = nil)
    -> StoredTelemetrySwitches
  {
    let defaults = defaults ?? SettingsDefaults.store
    return StoredTelemetrySwitches(
      usageMetrics: defaults.object(forKey: "shareUsageMetrics") as? Bool
        ?? SettingsDefaultValues.shareUsageMetrics,
      crashReports: defaults.object(forKey: "sendCrashReports") as? Bool
        ?? SettingsDefaultValues.sendCrashReports)
  }

  public init(
    defaults: UserDefaults? = nil,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) {
    let defaults = defaults ?? SettingsDefaults.store
    self.defaults = defaults
    self.physicalMemoryBytes = physicalMemoryBytes
    let seededAuth = Self.seededOpenAIAuthMode(defaults: defaults)
    openAIAuthMode = seededAuth
    defaults.set(seededAuth.rawValue, forKey: Self.openAIAuthModeKey)
    // #5005 §3.4: the translation language as stored, read and decoded ONCE, before anything below
    // can write a target. Runs after bootstrap's shared-defaults migration, which precedes every
    // `SettingsManager`. A valid stored code is a language chosen in the old AI Polish picker:
    // it becomes the Record and translate key's language and puts this install in the banner
    // cohort, decided once and never recalculated from a later choice.
    let storedTranslateKeyTarget = defaults.string(forKey: Self.translateKeyTargetKey)
      .flatMap(DictationTranslationTarget.init(rawValue:))
    if defaults.object(forKey: Self.translationMovedNoticeCohortKey) == nil {
      defaults.set(storedTranslateKeyTarget != nil, forKey: Self.translationMovedNoticeCohortKey)
    }
    isTranslationMovedNoticeCohort = defaults.bool(forKey: Self.translationMovedNoticeCohortKey)
    translationMovedNoticeAcknowledged = defaults.bool(
      forKey: Self.translationMovedNoticeAcknowledgedKey)
    chatGPTPlanNoticeAcknowledged = defaults.bool(forKey: Self.chatGPTPlanNoticeAcknowledgedKey)
    // #1176: backfill the durable everCompleted flag for users who completed
    // onboarding before it existed — runs at launch, BEFORE any Diagnostics restart
    // resets the legacy key, so their first restart still reads diagnostics_restart.
    if !defaults.bool(forKey: Self.onboardingEverCompletedKey),
      defaults.bool(forKey: "hasCompletedOnboarding")
    {
      defaults.set(true, forKey: Self.onboardingEverCompletedKey)
    }
    selectedSpeechModel =
      SpeechModelID(stored: defaults.string(forKey: "selectedBackend") ?? "")
      ?? SettingsDefaultValues.selectedSpeechModel
    recordingMode =
      RecordingMode(rawValue: defaults.string(forKey: "recordingMode") ?? "")
      ?? SettingsDefaultValues.recordingMode
    let resolvedProvider =
      LLMProvider(rawValue: defaults.string(forKey: "llmProvider") ?? "")
      ?? Self.defaultPolishProvider(
        providerKeyAbsent: defaults.object(forKey: "llmProvider") == nil,
        everCompletedOnboarding: defaults.bool(forKey: Self.onboardingEverCompletedKey),
        onboardingStateRaw: defaults.string(forKey: "onboardingState"))
    llmProvider = resolvedProvider
    // Seed the remembered engine. If the key is already stored, honor it.
    // Otherwise seed from the resolved provider (existing users keep their
    // engine as the restore target) or the default when that is off. Write
    // through explicitly: `didSet` does not fire on init assignment, so
    // without this an upgrading user who toggles off then quits before ever
    // switching engines would lose their remembered engine (#1285).
    let seededLastProvider =
      LLMProvider(rawValue: defaults.string(forKey: "lastLLMProvider") ?? "")
      ?? (resolvedProvider != .none ? resolvedProvider : SettingsDefaultValues.lastLLMProvider)
    lastLLMProvider = seededLastProvider
    defaults.set(seededLastProvider.rawValue, forKey: "lastLLMProvider")
    // #4353 D1: the RAW stored models, captured before any fallback is inserted, so the
    // one-time memory seed never mistakes an init default for a user's selection.
    let rawLLMModel = defaults.string(forKey: "llmModel")
    let rawFileImportLLMModel = defaults.string(forKey: "fileImportLLMModel")
    let rawMeetingSummaryLLMModel = defaults.string(forKey: "meetingSummaryLLMModel")
    dictationCloudModelMemory =
      Self.loadCloudModelMemory(key: Self.dictationCloudModelMemoryKey, from: defaults)
      ?? CloudModelMemory()
    fileImportCloudModelMemory =
      Self.loadCloudModelMemory(key: Self.fileImportCloudModelMemoryKey, from: defaults)
      ?? CloudModelMemory()
    meetingSummaryCloudModelMemory =
      Self.loadCloudModelMemory(key: Self.meetingSummaryCloudModelMemoryKey, from: defaults)
      ?? CloudModelMemory()
    // #4353 D2: an absent cloud field is no choice, never a preselected default.
    llmModel = rawLLMModel ?? ""
    ollamaModel = defaults.string(forKey: "ollamaModel") ?? SettingsDefaultValues.ollamaModel
    // #2772: ABSENT means follow dictation, so the key genuinely not being there is the
    // default and `nil` must survive the round trip. `object(forKey:)` distinguishes an
    // absent key from a stored `.none`; `string(forKey:) ?? default` could not.
    // An UNRECOGNISED value (a provider a later build added, read after a downgrade) is
    // also "follow", never `.none`: `.none` is the user's explicit "no AI polish for
    // imports", and a downgrade must not turn polish off on their behalf. Found by the
    // cloud review of PR #2786.
    fileImportLLMProvider = (defaults.object(forKey: "fileImportLLMProvider") as? String)
      .flatMap { LLMProvider(rawValue: $0) }
    fileImportLLMModel =
      defaults.string(forKey: "fileImportLLMModel") ?? ""
    fileImportOllamaModel =
      defaults.string(forKey: "fileImportOllamaModel") ?? SettingsDefaultValues.ollamaModel
    // #4287: an unknown stored value (a later build's provider) reads as nil, which readers
    // treat as no engine; migration never runs over it because the key is present.
    meetingSummaryLLMProvider = (defaults.object(forKey: Self.meetingSummaryProviderKey) as? String)
      .flatMap { LLMProvider(rawValue: $0) }
    meetingSummaryLLMModel =
      defaults.string(forKey: "meetingSummaryLLMModel") ?? ""
    meetingSummaryOllamaModel =
      defaults.string(forKey: "meetingSummaryOllamaModel") ?? SettingsDefaultValues.ollamaModel
    automaticDictationPasteEnabled =
      defaults.object(forKey: "automaticDictationPasteEnabled") as? Bool
      ?? SettingsDefaultValues.automaticDictationPasteEnabled
    autoCopyToClipboard =
      defaults.object(forKey: "autoCopyToClipboard") as? Bool
      ?? SettingsDefaultValues.autoCopyToClipboard
    fasterPolishOpenAI =
      defaults.object(forKey: "fasterPolishOpenAI") as? Bool ?? SettingsDefaultValues.fasterPolish
    fasterPolishClaude =
      defaults.object(forKey: "fasterPolishClaude") as? Bool ?? SettingsDefaultValues.fasterPolish
    meetingCaptureCallSound =
      defaults.object(forKey: "meetingCaptureCallSound") as? Bool
      ?? SettingsDefaultValues.meetingCaptureCallSound
    meetingCallSoundExplained =
      defaults.object(forKey: "meetingCallSoundExplained") as? Bool
      ?? SettingsDefaultValues.meetingCallSoundExplained
    meetingWriteSummary =
      defaults.object(forKey: "meetingWriteSummary") as? Bool
      ?? SettingsDefaultValues.meetingWriteSummary
    meetingTurnsOffDictation =
      defaults.object(forKey: "meetingTurnsOffDictation") as? Bool
      ?? SettingsDefaultValues.meetingTurnsOffDictation
    meetingFollowsCallMute =
      defaults.object(forKey: "meetingFollowsCallMute") as? Bool
      ?? SettingsDefaultValues.meetingFollowsCallMute
    let resolvedMeetingOnboardingComplete =
      defaults.object(forKey: "meetingOnboardingComplete") as? Bool
      ?? SettingsDefaultValues.meetingOnboardingComplete
    meetingOnboardingComplete = resolvedMeetingOnboardingComplete
    meetingUseCalendarForNames =
      defaults.object(forKey: "meetingUseCalendarForNames") as? Bool
      ?? SettingsDefaultValues.meetingUseCalendarForNames
    meetingSummaryUserName =
      defaults.string(forKey: "meetingSummaryUserName")
      ?? SettingsDefaultValues.meetingSummaryUserName
    meetingSummaryUserContext =
      defaults.string(forKey: "meetingSummaryUserContext")
      ?? SettingsDefaultValues.meetingSummaryUserContext
    meetingSummaryCustomTemplatesJSON =
      defaults.string(forKey: "meetingSummaryCustomTemplatesJSON")
      ?? SettingsDefaultValues.meetingSummaryCustomTemplatesJSON
    meetingCallDetection =
      defaults.string(forKey: "meetingCallDetection") ?? SettingsDefaultValues.meetingCallDetection
    meetingLiveOverlayMode =
      defaults.string(forKey: "meetingLiveOverlayMode")
      ?? SettingsDefaultValues.meetingLiveOverlayMode
    meetingLiveOverlayOrigin =
      defaults.string(forKey: "meetingLiveOverlayOrigin")
      ?? SettingsDefaultValues.meetingLiveOverlayOrigin
    meetingCallAppsOff =
      defaults.string(forKey: "meetingCallAppsOff")
      ?? Self.defaultMeetingCallAppsOff(
        keyAbsent: defaults.object(forKey: "meetingCallAppsOff") == nil,
        everCompletedOnboarding: defaults.bool(forKey: Self.onboardingEverCompletedKey),
        onboardingStateRaw: defaults.string(forKey: "onboardingState"),
        meetingOnboardingComplete: resolvedMeetingOnboardingComplete)
    meetingCustomCallApps =
      defaults.stringArray(forKey: "meetingCustomCallApps")
      ?? SettingsDefaultValues.meetingCustomCallApps
    meetingCallNoTimestamps =
      defaults.string(forKey: "meetingCallNoTimestamps")
      ?? SettingsDefaultValues.meetingCallNoTimestamps
    egmUpgradeNudgeDismissed = defaults.bool(forKey: Self.egmUpgradeNudgeDismissedKey)
    meetingCallFirstTipShown =
      defaults.object(forKey: "meetingCallFirstTipShown") as? Bool
      ?? SettingsDefaultValues.meetingCallFirstTipShown
    // #3973: its own key only, validated like `languageMode`; nothing is written on load.
    meetingLanguageMode =
      defaults.data(forKey: "meetingLanguageMode")
      .flatMap { try? JSONDecoder().decode(LanguageMode.self, from: $0) }
      .map(Self.validatedLanguageMode) ?? SettingsDefaultValues.meetingLanguageMode
    // #3973 C3: absent or unknown values load as the default; nothing is written on load.
    meetingTranscriptEngine =
      defaults.string(forKey: "meetingTranscriptEngine").flatMap(MeetingEngineChoice.init)
      ?? SettingsDefaultValues.meetingTranscriptEngine
    // #4105: absent or unknown values load as unset; nothing is written on load.
    meetingLiveWordsEngine =
      defaults.string(forKey: "meetingLiveWordsEngine").flatMap(LivePreviewEngineChoice.init)
      ?? SettingsDefaultValues.meetingLiveWordsEngine
    meetingLiveWordsLanguage =
      defaults.string(forKey: "meetingLiveWordsLanguage").flatMap { $0.isEmpty ? nil : $0 }
      ?? SettingsDefaultValues.meetingLiveWordsLanguage
    hotkeyEnabled = SettingsDefaultValues.hotkeyEnabled  // toggle removed; always enabled
    vadAutoStop =
      defaults.object(forKey: "vadAutoStop") as? Bool ?? SettingsDefaultValues.vadAutoStop
    silentMicWarnings =
      defaults.object(forKey: "silentMicWarnings") as? Bool
      ?? SettingsDefaultValues.silentMicWarnings
    vadSilenceTimeout =
      defaults.object(forKey: "vadSilenceTimeout") as? Double
      ?? SettingsDefaultValues.vadSilenceTimeout
    vadSensitivity =
      defaults.object(forKey: "vadSensitivity") as? Float ?? SettingsDefaultValues.vadSensitivity
    vadEnergyGate =
      defaults.object(forKey: "vadEnergyGate") as? Bool ?? SettingsDefaultValues.vadEnergyGate
    // Migrate legacy hasCompletedOnboarding Bool → OnboardingState enum.
    // If the new "onboardingState" key exists, use it directly.
    // Otherwise, fall back to the old Bool (existing users → .completed).
    if let rawState = defaults.string(forKey: "onboardingState"),
      let state = OnboardingState(rawValue: rawState)
    {
      onboardingState = state
    } else if defaults.object(forKey: "hasCompletedOnboarding") as? Bool == true {
      onboardingState = .completed
    } else {
      onboardingState = .notStarted
    }

    let savedCancelKeyCode = defaults.object(forKey: "cancelKeyCode") as? Int
    cancelKeyCode = UInt16(savedCancelKeyCode ?? SettingsDefaultValues.cancelKeyCode)

    let savedCancelModRaw = defaults.object(forKey: "cancelModifiersRaw") as? UInt
    cancelModifiers = NSEvent.ModifierFlags(
      rawValue: savedCancelModRaw ?? SettingsDefaultValues.cancelModifiersRaw)

    recordUnpolishedBinding = Self.decodeOptionalShortcutBinding(
      defaults.object(forKey: Self.recordUnpolishedBindingKey))
    recordTranslatedBinding = Self.decodeOptionalShortcutBinding(
      defaults.object(forKey: Self.recordTranslatedBindingKey))
    toggleMeetingBinding = Self.decodeOptionalShortcutBinding(
      defaults.object(forKey: Self.toggleMeetingBindingKey))

    let savedQuickAddKeyCode = defaults.object(forKey: "quickAddKeyCode") as? Int
    quickAddKeyCode = UInt16(savedQuickAddKeyCode ?? SettingsDefaultValues.quickAddKeyCode)

    let savedQuickAddModRaw = defaults.object(forKey: "quickAddModifiersRaw") as? UInt
    quickAddModifiers = NSEvent.ModifierFlags(
      rawValue: savedQuickAddModRaw ?? SettingsDefaultValues.quickAddModifiersRaw)

    let savedPasteLastKeyCode = defaults.object(forKey: "pasteLastKeyCode") as? Int
    pasteLastKeyCode = UInt16(savedPasteLastKeyCode ?? SettingsDefaultValues.pasteLastKeyCode)

    let savedPasteLastModRaw = defaults.object(forKey: "pasteLastModifiersRaw") as? UInt
    pasteLastModifiers = NSEvent.ModifierFlags(
      rawValue: savedPasteLastModRaw ?? SettingsDefaultValues.pasteLastModifiersRaw)

    let savedCopyLastKeyCode = defaults.object(forKey: "copyLastKeyCode") as? Int
    copyLastKeyCode = UInt16(savedCopyLastKeyCode ?? SettingsDefaultValues.copyLastKeyCode)

    let savedCopyLastModRaw = defaults.object(forKey: "copyLastModifiersRaw") as? UInt
    copyLastModifiers = NSEvent.ModifierFlags(
      rawValue: savedCopyLastModRaw ?? SettingsDefaultValues.copyLastModifiersRaw)

    let savedToggleKeyCode = defaults.object(forKey: "toggleKeyCode") as? Int
    toggleKeyCode = UInt16(savedToggleKeyCode ?? SettingsDefaultValues.toggleKeyCode)

    let savedToggleModRaw = defaults.object(forKey: "toggleModifiersRaw") as? UInt
    toggleModifiers = NSEvent.ModifierFlags(
      rawValue: savedToggleModRaw ?? SettingsDefaultValues.toggleModifiersRaw)

    // PTT migration: old modifier-only → new key+modifier format
    let legacyPTTModRaw = defaults.object(forKey: "pushToTalkModifierRaw") as? UInt
    if let legacyMod = legacyPTTModRaw, defaults.object(forKey: "pushToTalkKeyCode") == nil {
      // Migrate old-style modifier-only PTT to modifier+Space
      pushToTalkKeyCode = UInt16(SettingsDefaultValues.pushToTalkKeyCode)  // Space
      pushToTalkModifiers = NSEvent.ModifierFlags(rawValue: legacyMod)
      defaults.set(SettingsDefaultValues.pushToTalkKeyCode, forKey: "pushToTalkKeyCode")
      defaults.set(legacyMod, forKey: "pushToTalkModifiersRaw")
      defaults.removeObject(forKey: "pushToTalkModifierRaw")
      defaults.removeObject(forKey: "pushToTalkModifierKeyCode")
    } else {
      let savedPTTKeyCode = defaults.object(forKey: "pushToTalkKeyCode") as? Int
      pushToTalkKeyCode = UInt16(savedPTTKeyCode ?? SettingsDefaultValues.pushToTalkKeyCode)
      let savedPTTModRaw = defaults.object(forKey: "pushToTalkModifiersRaw") as? UInt
      pushToTalkModifiers = NSEvent.ModifierFlags(
        rawValue: savedPTTModRaw ?? SettingsDefaultValues.pushToTalkModifiersRaw)
    }

    modelUnloadPolicy =
      ModelUnloadPolicy(
        rawValue: defaults.string(forKey: "modelUnloadPolicy") ?? ""
      ) ?? SettingsDefaultValues.modelUnloadPolicy
    localPolishUnloadPolicy =
      ModelUnloadPolicy(
        rawValue: defaults.string(forKey: "localPolishUnloadPolicy") ?? ""
      ) ?? SettingsDefaultValues.localPolishUnloadPolicy
    restoreClipboardAfterPaste =
      defaults.object(forKey: "restoreClipboardAfterPaste") as? Bool
      ?? SettingsDefaultValues.restoreClipboardAfterPaste
    keepDictationsOutOfClipboardHistory =
      defaults.object(forKey: "keepDictationsOutOfClipboardHistory") as? Bool
      ?? SettingsDefaultValues.keepDictationsOutOfClipboardHistory
    remoteDesktopPasteMode =
      defaults.string(forKey: "remoteDesktopPasteMode").flatMap(
        RemoteDesktopPasteMode.init(rawValue:))
      ?? SettingsDefaultValues.remoteDesktopPasteMode
    quickAddClipboardFallback =
      defaults.object(forKey: "quickAddClipboardFallback") as? Bool
      ?? SettingsDefaultValues.quickAddClipboardFallback
    smartInsertion =
      defaults.object(forKey: "smartInsertion") as? Bool
      ?? SettingsDefaultValues.smartInsertion
    screenAwareness =
      defaults.object(forKey: "screenAwareness") as? Bool ?? SettingsDefaultValues.screenAwareness
    screenAwarenessSkippedApps =
      defaults.stringArray(forKey: "screenAwarenessSkippedApps")
      ?? SettingsDefaultValues.screenAwarenessSkippedApps
    escapeRecoveryEnabled =
      defaults.object(forKey: "escapeRecoveryEnabled") as? Bool
      ?? SettingsDefaultValues.escapeRecoveryEnabled
    stickyKeysModifierTap =
      defaults.object(forKey: "stickyKeysModifierTap") as? Bool
      ?? SettingsDefaultValues.stickyKeysModifierTap
    wordCorrectionEnabled =
      defaults.object(forKey: "wordCorrectionEnabled") as? Bool
      ?? SettingsDefaultValues.wordCorrectionEnabled
    switchingCardHiddenOnYourWords =
      defaults.object(forKey: "switchingCardHiddenYourWords") as? Bool
      ?? SettingsDefaultValues.switchingCardHiddenOnYourWords
    switchingCardHiddenOnSnippets =
      defaults.object(forKey: "switchingCardHiddenSnippets") as? Bool
      ?? SettingsDefaultValues.switchingCardHiddenOnSnippets
    transcribeFileShowsVideo =
      defaults.object(forKey: "transcribeFileShowsVideo") as? Bool
      ?? SettingsDefaultValues.transcribeFileShowsVideo
    fillerRemovalEnabled =
      defaults.object(forKey: "fillerRemovalEnabled") as? Bool
      ?? SettingsDefaultValues.fillerRemovalEnabled
    contactsSyncOnLaunchEnabled =
      defaults.object(forKey: "contactsSyncOnLaunchEnabled") as? Bool
      ?? SettingsDefaultValues.contactsSyncOnLaunchEnabled
    emojiFormatterEnabled =
      defaults.object(forKey: "emojiFormatterEnabled") as? Bool
      ?? SettingsDefaultValues.emojiFormatterEnabled
    casualModeEnabled =
      defaults.object(forKey: "casualModeEnabled") as? Bool
      ?? SettingsDefaultValues.casualModeEnabled
    spokenPunctuation = SpokenPunctuationSettings(
      enabled: defaults.object(forKey: "spokenPunctuationEnabled") as? Bool
        ?? SettingsDefaultValues.spokenPunctuationEnabled,
      startWordOverrides: Self.validatedStartWordOverrides(
        defaults.object(forKey: "spokenPunctuationStartWords")),
      englishPeriodWord: defaults.object(forKey: "spokenPunctuationEnglishPeriodWord") as? Bool
        ?? SettingsDefaultValues.spokenPunctuationEnglishPeriodWord)
    crashRecoveryEnabled =
      defaults.object(forKey: "crashRecoveryEnabled") as? Bool
      ?? SettingsDefaultValues.crashRecoveryEnabled
    let telemetrySwitches = Self.storedTelemetrySwitches(defaults: defaults)
    shareUsageMetrics = telemetrySwitches.usageMetrics
    sendCrashReports = telemetrySwitches.crashReports
    // #996: `object(forKey:)` tells an absent key from an explicit false; only
    // the absent case is written, so an upgrade never overwrites a choice.
    if let stored = defaults.object(forKey: "learnFromEdits") as? Bool {
      learnFromEdits = stored
    } else {
      learnFromEdits = SettingsDefaultValues.learnFromEdits
      defaults.set(SettingsDefaultValues.learnFromEdits, forKey: "learnFromEdits")
    }

    fixLearnedWords =
      defaults.object(forKey: "fixLearnedWords") as? Bool
      ?? SettingsDefaultValues.fixLearnedWords
    // #3147: absent or unknown values resolve to the canonical defaults, never seeded, so an
    // unreadable value cannot turn on deletion.
    saveDictationRecordings =
      defaults.object(forKey: "saveDictationRecordings") as? Bool
      ?? SettingsDefaultValues.saveDictationRecordings
    dictationRecordingRetention =
      DictationRecordingRetention(
        rawValue: defaults.string(forKey: "dictationRecordingRetention") ?? ""
      ) ?? SettingsDefaultValues.dictationRecordingRetention
    meetingRecordingRetention =
      MeetingRecordingRetention(
        rawValue: defaults.string(forKey: "meetingRecordingRetention") ?? ""
      ) ?? SettingsDefaultValues.meetingRecordingRetention
    recordingStorageWarningThreshold =
      RecordingStorageWarningThreshold(
        rawValue: defaults.string(forKey: "recordingStorageWarningThreshold") ?? ""
      ) ?? SettingsDefaultValues.recordingStorageWarningThreshold
    recordingThresholdBehavior =
      RecordingThresholdBehavior(
        rawValue: defaults.string(forKey: "recordingThresholdBehavior") ?? ""
      ) ?? SettingsDefaultValues.recordingThresholdBehavior
    isDebugModeEnabled =
      defaults.object(forKey: "isDebugModeEnabled") as? Bool
      ?? SettingsDefaultValues.isDebugModeEnabled
    debugLogLevel =
      DebugLogLevel(
        rawValue: defaults.string(forKey: "debugLogLevel") ?? ""
      ) ?? SettingsDefaultValues.debugLogLevel
    whisperKitLanguage =
      defaults.string(forKey: "whisperKitLanguage") ?? SettingsDefaultValues.whisperKitLanguage
    // Load languageMode, or migrate from whisperKitLanguage on first launch
    // (Multilingual v1). Both paths normalize (lowercase) and validate against
    // the accepted-code set in `LanguageTypes`; unsupported, empty, or case-variant
    // codes fall back to .auto so a stale or bogus persisted value cannot
    // lock the user into a non-existent language.
    let resolvedLanguageMode: LanguageMode = {
      if let data = defaults.data(forKey: "languageMode"),
        let decoded = try? JSONDecoder().decode(LanguageMode.self, from: data)
      {
        return Self.validatedLanguageMode(decoded)
      }
      let legacy = (defaults.string(forKey: "whisperKitLanguage") ?? "en").lowercased()
      let migrated: LanguageMode
      if legacy.isEmpty || legacy == "en" || !LanguageTypes.isSupported(legacy) {
        migrated = .auto
      } else {
        migrated = .locked(legacy)
      }
      if let encoded = try? JSONEncoder().encode(migrated) {
        defaults.set(encoded, forKey: "languageMode")
      }
      return migrated
    }()
    languageMode = resolvedLanguageMode
    englishSpelling =
      EnglishSpelling(rawValue: defaults.string(forKey: "englishSpelling") ?? "")
      ?? SettingsDefaultValues.englishSpelling
    // Not written back: an absent or invalid stored code keeps reading English (#5005 §3.4).
    translateKeyTarget = storedTranslateKeyTarget ?? SettingsDefaultValues.translateKeyTarget
    // #4473: no default here. Absent, and a value this build does not know, both load as nil
    // and are told apart at first resolution.
    egOneSize = defaults.string(forKey: Self.egOneSizeKey).flatMap(EGOneSize.init(rawValue:))
    selectedInputDeviceUID =
      defaults.string(forKey: "selectedInputDeviceUID")
      ?? SettingsDefaultValues.selectedInputDeviceUID
    preferredInputDeviceIDOverride =
      defaults.string(forKey: "preferredInputDeviceIDOverride")
      ?? SettingsDefaultValues.preferredInputDeviceIDOverride
    inputChannelByDeviceUID = Self.loadInputChannelByDeviceUID(from: defaults)
    fastBluetoothByDeviceUID =
      (defaults.dictionary(forKey: "fastBluetoothByDeviceUID") as? [String: String])?
      .filter { !$0.key.isEmpty && !$0.value.isEmpty }
      ?? SettingsDefaultValues.fastBluetoothByDeviceUID
    #if DEBUG
      // PER-BUILD EXCEPTION (#923): AFM adapter PoC dev knob, read from the
      // build's own store, default ON. Stays out of unifiedDefaultsKeys + the
      // migration. Compiled out of release.
      devAdapterPolishEnabled =
        UserDefaults.standard.object(forKey: "devAdapterPolishEnabled") as? Bool ?? true
    #endif

    // Migration (issue #614, 2026-05-04): the Formal/Standard/Friendly preset axis and the
    // hidden custom-prompt path were removed. Drop their orphaned UserDefaults keys so the
    // next load is clean. Idempotent: removeObject on an absent key is a no-op.
    defaults.removeObject(forKey: "writingStylePreset")
    defaults.removeObject(forKey: "customSystemPrompt")
    // Migration (issue #734, 2026-05-15): noise-suppression toggle removed. Apple Voice
    // Processing was hostile to dictation accuracy and engine stability. Drop the persisted
    // key so existing users with `noiseSuppression=true` are migrated to raw audio on first
    // launch after upgrade. Idempotent: removeObject on an absent key is a no-op.
    defaults.removeObject(forKey: "noiseSuppression")
    // Migration (issue #1831, 2026-08-23): Deep-reasoning toggle removed. #1832
    // measured it on 100 topic_shift cases against the shipped Gemini model and
    // found no quality difference distinguishable from chance (McNemar exact
    // p=0.42) at 2.83x the p90 latency, so each model now always sends the value
    // this toggle sent in its default OFF position. Scope and caveats are owned
    // by the Seed provenance notes in `LLMModelCapabilities.swift` (#4353 D6); do not restate them. Drop the persisted key: a user who had it ON is migrated to the
    // value everyone else already received. Idempotent: removeObject on an
    // absent key is a no-op.
    defaults.removeObject(forKey: "useExtendedThinking")
    useStreamingASR =
      defaults.object(forKey: "useStreamingASR") as? Bool ?? SettingsDefaultValues.useStreamingASR
    livePreviewEnabled =
      defaults.object(forKey: "livePreviewEnabled") as? Bool
      ?? SettingsDefaultValues.livePreviewEnabled
    // Unknown raw value resolves to Apple rather than trapping: a defaults file
    // written by a newer build (or by hand) must not disable the preview.
    livePreviewEngine =
      LivePreviewEngineChoice(
        rawValue: defaults.string(forKey: "livePreviewEngine") ?? ""
      ) ?? SettingsDefaultValues.livePreviewEngine
    warmEnginePolicy =
      WarmEnginePolicy(
        rawValue: defaults.string(forKey: "warmEnginePolicy") ?? ""
      ) ?? SettingsDefaultValues.warmEnginePolicy
    s1MiniStyling =
      S1Styling(rawValue: defaults.string(forKey: "s1MiniStyling") ?? "")
      ?? SettingsDefaultValues.s1Control.styling
    s1MiniStructure =
      S1Structure(rawValue: defaults.string(forKey: "s1MiniStructure") ?? "")
      ?? SettingsDefaultValues.s1Control.structure
    s1MiniContext =
      S1Context(rawValue: defaults.string(forKey: "s1MiniContext") ?? "")
      ?? SettingsDefaultValues.s1Control.context

    appearancePreference =
      AppearancePreference(
        rawValue: defaults.string(forKey: "appearancePreference") ?? ""
      ) ?? SettingsDefaultValues.appearancePreference

    overlayPillPosition =
      OverlayPillPosition(
        rawValue: defaults.string(forKey: "overlayPillPosition") ?? ""
      ) ?? SettingsDefaultValues.overlayPillPosition

    recordingPillDesignWithoutWords =
      RecordingPillDesign(
        rawValue: defaults.string(forKey: "recordingPillDesignWithoutWords") ?? ""
      ) ?? SettingsDefaultValues.recordingPillDesignWithoutWords

    recordingPillDesignWithWords =
      RecordingPillDesign(
        rawValue: defaults.string(forKey: "recordingPillDesignWithWords") ?? ""
      ) ?? SettingsDefaultValues.recordingPillDesignWithWords

    showBluetoothTips =
      defaults.object(forKey: "showBluetoothTips") as? Bool
      ?? SettingsDefaultValues.showBluetoothTips

    showInDock =
      defaults.object(forKey: "showInDock") as? Bool
      ?? SettingsDefaultValues.showInDock

    showMenuBarUpdateAlert =
      defaults.object(forKey: "showMenuBarUpdateAlert") as? Bool
      ?? SettingsDefaultValues.showMenuBarUpdateAlert

    playRecordingSounds =
      defaults.object(forKey: "playRecordingSounds") as? Bool
      ?? SettingsDefaultValues.playRecordingSounds

    recordingSoundPairing =
      RecordingSoundPairing(
        rawValue: defaults.string(forKey: "recordingSoundPairing") ?? ""
      ) ?? SettingsDefaultValues.recordingSoundPairing

    otherAudioWhileDictating =
      OtherAudioWhileDictating(
        rawValue: defaults.string(forKey: "otherAudioWhileDictating") ?? ""
      ) ?? SettingsDefaultValues.otherAudioWhileDictating

    // What's New: fresh install (nil) defaults to current version so new users aren't badged.
    let storedWhatsNew =
      defaults.string(forKey: WhatsNewConstants.lastSeenVersionDefaultsKey)
      ?? WhatsNewConstants.currentContentVersion
    lastSeenWhatsNewVersion = storedWhatsNew
    hasUnreadWhatsNew = (storedWhatsNew != WhatsNewConstants.currentContentVersion)

    lastHistoryTab =
      HistoryTab(rawValue: defaults.string(forKey: Self.lastHistoryTabKey) ?? "")
      ?? SettingsDefaultValues.lastHistoryTab

    // #4353 D1: seed each absent memory from raw stored values, run the summary migration on
    // the still-raw dictation model, seed the summary memory, and only then canonicalize.
    // Dictation turned off keeps its pick under the engine the on/off toggle restores.
    seedCloudModelMemoryIfAbsent(
      \.dictationCloudModelMemory, key: Self.dictationCloudModelMemoryKey,
      rawModel: rawLLMModel, provider: llmProvider == .none ? lastLLMProvider : llmProvider)
    // A follower's import fields are dormant, never a selection.
    seedCloudModelMemoryIfAbsent(
      \.fileImportCloudModelMemory, key: Self.fileImportCloudModelMemoryKey,
      rawModel: rawFileImportLLMModel, provider: fileImportLLMProvider)
    let migratedSummary = migrateMeetingSummaryEngineIfNeeded()
    migrateMeetingSummaryEGOneToEGMIfNeeded()
    seedCloudModelMemoryIfAbsent(
      \.meetingSummaryCloudModelMemory, key: Self.meetingSummaryCloudModelMemoryKey,
      rawModel: migratedSummary ? rawLLMModel : rawMeetingSummaryLLMModel,
      provider: meetingSummaryLLMProvider)
    // Canonicalize provider-coupled model names after all properties are loaded.
    canonicalizeLLMModelForProvider()
    // #2772: the IMPORT's fields need the same launch-time repair. A model id retired by a
    // later version, or one left behind by a provider the user has since changed, survives
    // in `defaults` and no discovery runs at launch to fix it. The helper skips a follower,
    // whose fields are dictation's and already repaired one line up.
    canonicalizeFileImportLLMModelForProvider()
    // #4287: the same launch-time repair for the summary fields (the one-time summary
    // migration ran above, before any canonicalization; #4353 D1).
    canonicalizeMeetingSummaryLLMModelForProvider()
    // #3147 C9: decide the recording disclosure cohort once, before onboarding can complete.
    loadRecordingDisclosure()
    // Initial assignments bypass didSet; repair old incompatible ON values once loaded.
    normalizeStreamingPreference()
  }

  /// Apply discovered models from async discovery. SettingsManager decides whether to update.
  /// - Parameters:
  ///   - models: Models returned by the provider's API.
  ///   - provider: The provider these models belong to. Stale results (user already switched) are dropped.
  /// What a discovery result asks one surface to change about its stored model fields.
  ///
  /// #2772 chunk 3. `nil` means LEAVE IT ALONE, which is a different instruction from `""`
  /// (arm nothing) and the distinction is load-bearing in both directions: the empty-catalog
  /// path deliberately keeps the remembered Ollama name, and the all-hosted path
  /// deliberately discards it.
  public struct DiscoveredModelRepair: Equatable, Sendable {
    public var cloudModel: String?
    public var ollamaModel: String?
  }

  /// The repair itself, as a pure decision over ONE surface's three coupled values.
  ///
  /// #2772 chunk 3 lifted this out of `applyDiscoveredModels`, which had the policy welded
  /// to dictation's stored properties. Chunk 2 recorded why the obvious alternative is
  /// wrong: swapping the import's fields into the dictation ones and back fires
  /// `llmProvider`'s `didSet`, which emits a provider-changed event that never happened and
  /// re-canonicalizes dictation's model on the way past. Widening the caller's
  /// `provider == llmProvider` guard is worse, because that guard IS its contract.
  ///
  /// Pure and static, so `FileImportDiscoveryRepairTests` can walk the grid, and so
  /// the two surfaces cannot come to disagree about what a catalog means.
  ///
  /// #4353 D2: a cloud catalog never writes a selection, in any branch and whatever it holds
  /// (empty, locked, inconclusive or pruned rows): the user's choice stands, an empty one stays
  /// empty, and a model that stopped working fails at request time instead.
  public static func discoveredModelRepair(
    for models: [LLMModelInfo], provider: LLMProvider,
    cloudModel: String, ollamaModel: String
  ) -> DiscoveredModelRepair {
    switch provider {
    case .openAI, .gemini, .claude: return DiscoveredModelRepair()
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: break
    }
    if models.isEmpty {
      // #1305: for Ollama, empty discovery means NOTHING is installed (or, since #2884,
      // only models that cannot generate, so a remembered embedder can still pass the
      // runtime's installed-model probe) — arming
      // the remembered `ollamaModel` name here was the root cause of the
      // phantom-model bug (a picker selection and dictation model no /api/tags
      // list contains). "" is the explicit "nothing armed" state the picker
      // already renders as "No models found". `ollamaModel` (the remembered
      // preference) DELIBERATELY stays untouched — it powers the
      // Download-suggestion copy, and although `effectiveLLMModel` keeps
      // returning it for dictation configs, every polish attempt is guarded by
      // the readiness preflight in `LLMPolishStep` (a stale name probes as
      // model-missing and skips instantly); dictation-time truth is owned by
      // that gate, not by clearing this field. The bundled engines keep their fixed name.
      return DiscoveredModelRepair(
        cloudModel: provider == .ollama
          ? "" : LLMProvider.localModel(for: provider, ollamaModel: ollamaModel) ?? "",
        ollamaModel: nil)
    }
    // #1914 (PR #1949 cloud review): for Ollama the ARMED model is
    // `ollamaModel`, not the cloud field — `effectiveLLMModel` reads it, and
    // `canonicalizeLLMModelForProvider` deliberately does NOT refill the cloud
    // field from it (#1305: refilling at launch re-armed a picker selection
    // discovery had cleared).
    //
    // So switching provider away from Ollama and back leaves the cloud field
    // holding the OTHER provider's id while `ollamaModel` still holds the user's
    // Ollama pick. Testing the cloud field here made that remembered pick look
    // UNARMED, so the repair below ran — and because the repair excludes hosted
    // rows, a deliberately chosen HOSTED model was replaced by a local one, or
    // cleared outright on a hosted-only install, purely from visiting another
    // provider and coming back. That is the "existing selections are LEFT ALONE"
    // founder decision below being violated by the very branch that documents it.
    //
    // Test what is actually armed.
    //
    // Matched CANONICALLY for Ollama, because the runtime does. The readiness
    // preflight treats an untagged name and its `:latest` spelling as the same model, and a user
    // can have stored either while the daemon reports the other (`llama3.2` stored,
    // `llama3.2:latest` discovered) — so an exact compare here would call an installed
    // model missing and repair away a selection that works. One rule, in Core,
    // because this module cannot import the Ollama one (PR #1949).
    let armedModel = provider == .ollama ? ollamaModel : cloudModel
    let armedRow = models.first { candidate in
      guard candidate.isAvailable else { return false }
      return provider == .ollama
        ? LLMModelInfo.canonicalOllamaName(candidate.id)
          == LLMModelInfo.canonicalOllamaName(armedModel)
        : candidate.id == armedModel
    }
    if let armedRow {
      // Armed and available: this is the user's selection and it stands. Re-sync
      // the picker field, which binds the surface's cloud model, so the UI shows
      // the model the runtime will actually use instead of the previous
      // provider's leftover id.
      //
      // This does NOT resurrect #1305. That bug refilled the cloud field from a
      // REMEMBERED name with no availability check, re-arming a model discovery
      // had just cleared. This runs only when discovery itself has just proven
      // the model is present and available, and it never invents a name: on the
      // all-hosted path below, `ollamaModel` is cleared to "" and no available
      // row can match it.
      // Sync to the DISCOVERED id, not the remembered spelling: a canonical
      // match can differ by `:latest`, and the picker lists discovered rows, so
      // storing `llama3.2` against a `llama3.2:latest` row would leave the
      // picker showing nothing selected.
      guard provider == .ollama else { return DiscoveredModelRepair() }
      return DiscoveredModelRepair(cloudModel: armedRow.id, ollamaModel: armedRow.id)
    }
    // Prefer the provider's own model (the remembered Ollama name, or a bundled engine's fixed
    // name), as an exact id or as that id with an eight-digit dated suffix
    // (`work-model:stable` vs. discovered `work-model:stable-20261103`), over the plain
    // first-available pick. Cloud providers returned above and are never repaired (#4353 D2).
    let defaultID = LLMProvider.localModel(for: provider, ollamaModel: ollamaModel) ?? ""
    let datedSnapshotPrefix = "\(defaultID)-"

    // #1914 (founder decision 2026-08-04): this repair branch may arm a model
    // automatically, so its candidates exclude hosted Ollama models. It is the
    // only site that can do so — verified by enumerating every writer of the
    // two fields.
    //
    // An available model already armed before this call bypasses the branch.
    // The stored fields carry no provenance, so that existing selection may
    // have come from either a manual pick or the pre-Chunk-4 automatic
    // fallback (`4b668907`, `models.first(where: \.isAvailable)`), whose
    // result is byte-identical to a manual pick. The same is true of the
    // remembered `ollamaModel` the launch-time canonicalization reads.
    //
    // FOUNDER DECISION 2026-08-04: existing selections are LEFT ALONE. No
    // one-time migration clears a pre-existing hosted selection.
    //
    // The reason is this branch's own behaviour, not the population size. An
    // armed, available model never reaches here, so this change PRESERVES its
    // current selection — for identified users and unidentified ones alike.
    // Chunk 2 separately improves thinking-model request behaviour without
    // changing that selection. Note what is NOT claimed: availability in
    // discovery does not prove usable cloud access, so a preserved hosted
    // model may still fail at inference (ENVIOUSWISPR-4M's is paid-tier and
    // 403s). A forced unselect would be the only action that REMOVES a
    // selection someone may have made deliberately.
    //
    // Do NOT re-derive the population from telemetry and reach a different
    // conclusion: it CANNOT answer the question. We record model names, not
    // the daemon's `remote_host`, and hosted models do not reliably carry a
    // `-cloud` suffix — §3 Decision 1 rejects that suffix as a classifier for
    // exactly this reason. A 2026-08-04 query matching plan-documented
    // cloud-only names found one person (`deepseek-v4-flash:latest`, the
    // ENVIOUSWISPR-4M user) out of 16 Ollama users in 365 days. That is a
    // LOWER BOUND from a name list, not a count. An earlier revision of this
    // comment claimed the population was "measured EMPTY" by grepping for
    // `-cloud`; that classifier is the one the plan forbids, and the claim
    // was false.
    //
    // Reopen only if provenance-bearing evidence shows that a pre-Chunk-4
    // automatic hosted selection survived the upgrade and harmed a user.
    // Chunk 7's remoteness field alone CANNOT do this: it says where a model
    // runs, never who chose it, and those are different questions.
    let eligible = models.filter { model in
      guard model.isAvailable else { return false }
      return provider == .ollama ? !model.isRemote : true
    }
    let preferredDefault = eligible.first { model in
      if model.id == defaultID { return true }
      guard model.id.hasPrefix(datedSnapshotPrefix) else { return false }
      let snapshotSuffix = model.id.dropFirst(datedSnapshotPrefix.count)
      return snapshotSuffix.count == 8 && snapshotSuffix.allSatisfy(\.isNumber)
    }
    if let fallback = preferredDefault ?? eligible.first {
      return DiscoveredModelRepair(
        cloudModel: fallback.id, ollamaModel: provider == .ollama ? fallback.id : nil)
    }
    guard provider == .ollama else { return DiscoveredModelRepair() }
    // Every available model is hosted. Arm NOTHING rather than pick one.
    //
    // BOTH fields, and that is the whole point: `effectiveLLMModel` reads
    // `ollamaModel` for this provider, not the cloud field, so clearing only the
    // picker field would leave the runtime still armed to whatever was
    // remembered and the refusal would be cosmetic. Clearing both is what
    // makes the readiness preflight see an empty model, classify it
    // `.noModelSelected`, and show the user the pill.
    //
    // This is the one place the remembered preference is deliberately
    // discarded. The empty-catalog branch above keeps it on purpose (it
    // powers the Download-suggestion copy and nothing is installed to
    // contradict it); here models DO exist and every one offered is hosted,
    // a model we must not choose, so a remembered name would resurrect the exact
    // silent arming this refuses.
    return DiscoveredModelRepair(cloudModel: "", ollamaModel: "")
  }

  /// Apply discovered models from async discovery to DICTATION's fields.
  /// - Parameters:
  ///   - models: Models returned by the provider's API.
  ///   - provider: The provider these models belong to. Stale results (user already switched) are dropped.
  public func applyDiscoveredModels(_ models: [LLMModelInfo], for provider: LLMProvider) {
    guard provider == llmProvider else { return }
    // System write (#1173): the model/ollamaModel mutations below are an
    // auto-correction, not a user pick — tag their deltas `source=system`. The
    // flag covers the full body via `defer`.
    isApplyingSystemWrite = true
    defer { isApplyingSystemWrite = false }
    let repair = Self.discoveredModelRepair(
      for: models, provider: provider, cloudModel: llmModel, ollamaModel: ollamaModel)
    // The lifted policy preserves every model-value decision; the branch-by-branch
    // comparison against the pre-lift body is in the chunk 3 review record.
    //
    // Equal-value writes are intentionally suppressed, where before the lift only the
    // already-armed Ollama branch guarded them. So they no longer invoke
    // `SettingsManager.onChange` or rewrite `UserDefaults`. `SettingsChangeTelemetry`
    // suppresses unchanged logical values, which is not by itself proof that every
    // reconciliation side effect is equivalent — `PipelineSettingsSync` also mirrors and
    // reconciles eviction on these keys. No behavioural difference was found; the claim is
    // scoped to that rather than to "unobservable". Narrowed by Codex.
    if let newCloud = repair.cloudModel, llmModel != newCloud { llmModel = newCloud }
    if let newOllama = repair.ollamaModel, ollamaModel != newOllama { ollamaModel = newOllama }
  }

  /// Apply discovered models to the FILE IMPORT's fields (#2772 chunk 3).
  ///
  /// The same policy over the import's own three values, which is what the lift above
  /// exists for. A FOLLOWER has no fields of its own — its provider and model ARE
  /// dictation's — so it is routed to the dictation applier rather than given a private copy
  /// that would immediately be stale.
  /// #4287: the same repair over the summary surface's own fields. Unlike an import
  /// follower, the summary surface never borrows dictation's fields: an unmigrated (nil)
  /// choice has no engine, so a catalog for any provider is not about it.
  public func applyDiscoveredModelsForMeetingSummary(
    _ models: [LLMModelInfo], for provider: LLMProvider
  ) {
    guard let chosen = meetingSummaryLLMProvider, provider == chosen else { return }
    isApplyingSystemWrite = true
    defer { isApplyingSystemWrite = false }
    let repair = Self.discoveredModelRepair(
      for: models, provider: provider,
      cloudModel: meetingSummaryLLMModel, ollamaModel: meetingSummaryOllamaModel)
    if let newCloud = repair.cloudModel, meetingSummaryLLMModel != newCloud {
      meetingSummaryLLMModel = newCloud
    }
    if let newOllama = repair.ollamaModel, meetingSummaryOllamaModel != newOllama {
      meetingSummaryOllamaModel = newOllama
    }
  }

  public func applyDiscoveredModelsForFileImport(
    _ models: [LLMModelInfo], for provider: LLMProvider
  ) {
    guard fileImportLLMProvider != nil else {
      applyDiscoveredModels(models, for: provider)
      return
    }
    guard provider == effectiveFileImportLLMProvider else { return }
    isApplyingSystemWrite = true
    defer { isApplyingSystemWrite = false }
    let repair = Self.discoveredModelRepair(
      for: models, provider: provider,
      cloudModel: fileImportLLMModel, ollamaModel: fileImportOllamaModel)
    if let newCloud = repair.cloudModel, fileImportLLMModel != newCloud {
      fileImportLLMModel = newCloud
    }
    if let newOllama = repair.ollamaModel, fileImportOllamaModel != newOllama {
      fileImportOllamaModel = newOllama
    }
  }
}
