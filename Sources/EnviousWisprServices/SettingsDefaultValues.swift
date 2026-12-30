import AppKit
import EnviousWisprCore

/// Canonical shipped defaults — the single source of truth for what a fresh
/// install (or any uncustomized key) resolves to. Founder-ratified 2026-05-30
/// (#923). `SettingsManager.init` reads every simple-literal fallback from here;
/// logic-bearing fallbacks (legacy-key migrations, languageMode validation,
/// What's-New nil-handling) stay as code in the initializer.
///
/// Human-readable enumeration of the full set lives in the canonical-defaults
/// knowledge doc; this enum is the machine source. Keep the two in sync.
enum SettingsDefaultValues {
  static let selectedSpeechModel: SpeechModelID = .parakeet
  static let recordingMode: RecordingMode = .pushToTalk

  /// Default appearance follows the macOS system setting.
  static let appearancePreference: AppearancePreference = .system

  // #1341: recording pill / status notices default to the top of the screen,
  // matching the fixed position every existing install already sees.
  static let overlayPillPosition: OverlayPillPosition = .top
  /// #2376: which recording pill a user sees when the machine cannot show words
  /// as they speak. The shipped capsule, so nobody's pill changes on upgrade.
  static let recordingPillDesignWithoutWords: RecordingPillDesign = .classic
  /// #2376: and when it can. The reading well, likewise unchanged.
  ///
  /// **These two are asserted to equal `PillDesignSelections.shipped`**, which is
  /// the frozen pair every overlay test measures against. One production
  /// authority, one frozen reference, and a test saying they agree — rather than
  /// two constants that happen to match on the day they were written.
  static let recordingPillDesignWithWords: RecordingPillDesign = .readingWell

  // #923: AI polish is ON by default, Apple Intelligence. Previously the cold
  // fallback was `.none` and onboarding wrote `.appleIntelligence` separately,
  // which made the real default ambiguous. Apple Intelligence is on-device; on
  // machines without it the polish limb degrades to raw text (heart path safe).
  static let llmProvider: LLMProvider = .appleIntelligence
  // The engine restored when the AI Polish on/off toggle is turned back on and
  // no engine was ever remembered (#1285). Mirrors the default engine so a
  // fresh install that toggles off then on lands on Apple Intelligence.
  static let lastLLMProvider: LLMProvider = llmProvider
  // #1950: the measured local-model default. This applies only when no choice is stored;
  // SettingsManager preserves an existing ollamaModel value.
  static let ollamaModel = "qwen2.5:3b"
  /// #2649: S1-mini's control-line picks. The type's own default IS the shipped
  /// value set, read here rather than restated so the two cannot drift.
  static let s1Control: S1ControlSettings = .default

  static let automaticDictationPasteEnabled = true
  static let autoCopyToClipboard = true
  /// #5393: Faster polish is off until the user turns it on (it costs about twice as much).
  static let fasterPolish = false
  /// #3972: EnviousMeet records the call sound unless the user turns it off.
  static let meetingCaptureCallSound = true
  /// #3972: the call-sound explainer has not been read yet.
  static let meetingCallSoundExplained = false
  /// #3972 R39: a summary is written when a meeting ends unless the user turns it off.
  static let meetingWriteSummary = true
  /// #4069: dictation keeps working during meetings unless the user turns this on.
  static let meetingTurnsOffDictation = false
  /// #4248: on by default; the user's microphone is left out while muted in the call app.
  static let meetingFollowsCallMute = true
  /// #4017 O1: EnviousMeet starts locked until its setup is finished.
  static let meetingOnboardingComplete = false
  /// #4017 R5: calendar names are off until the user allows calendar access.
  static let meetingUseCalendarForNames = false
  /// Optional user name and company/role context for meeting summaries.
  static let meetingSummaryUserName = ""
  static let meetingSummaryUserContext = ""
  /// #5747: JSON-encoded list of user-defined meeting summary templates.
  static let meetingSummaryCustomTemplatesJSON = ""
  /// #4012 D1: ask "Record this call?" by default.
  static let meetingCallDetection = "ask"
  /// #4012 D5: every app asks.
  static let meetingCallAppsOff = ""
  /// #5750: user-added custom desktop call-app bundle IDs (lowercased).
  static let meetingCustomCallApps: [String] = []
  static let meetingCallNoTimestamps = ""
  static let meetingCallFirstTipShown = false
  /// #3973 (decision 16): the language EnviousMeet transcribes a meeting in, Auto (the engine
  /// decides) until the user picks one. #4105: frozen on each meeting's record at Start.
  static let meetingLanguageMode: LanguageMode = .auto
  /// #3973 C3: Parakeet writes meeting transcripts until the user picks Whisper.
  static let meetingTranscriptEngine: MeetingEngineChoice = .parakeet
  /// #4105: meeting live words have no engine and no language until chosen or a ready guess is
  /// saved (decisions file item 18).
  static let meetingLiveWordsEngine: LivePreviewEngineChoice? = nil
  static let meetingLiveWordsLanguage: String? = nil
  static let hotkeyEnabled = true

  static let vadAutoStop = false
  /// #4841: founder decision 2026-11-22, on by default.
  static let silentMicWarnings = true
  static let vadSilenceTimeout: Double = 1.5
  static let vadSensitivity: Float = 0.5
  static let vadEnergyGate = true

  // The shortcut defaults are OWNED by `ShortcutRole.defaultBinding` and read here, rather
  // than written here and repeated in the service and in each Settings row. See that extension for
  // why: three unlinked copies of one value, whose drift symptom is a Reset button that takes the
  // user somewhere no fresh install goes.
  static let cancelKeyCode: Int = Int(ShortcutRole.cancel.defaultKeyCode)
  static let cancelModifiersRaw: UInt = ShortcutRole.cancel.defaultModifiers.rawValue
  static let quickAddKeyCode: Int = Int(ShortcutRole.quickAdd.defaultKeyCode)
  static let quickAddModifiersRaw: UInt = ShortcutRole.quickAdd.defaultModifiers.rawValue
  static let pasteLastKeyCode: Int = Int(ShortcutRole.pasteLast.defaultKeyCode)
  static let pasteLastModifiersRaw: UInt = ShortcutRole.pasteLast.defaultModifiers.rawValue
  static let copyLastKeyCode: Int = Int(ShortcutRole.copyLast.defaultKeyCode)
  static let copyLastModifiersRaw: UInt = ShortcutRole.copyLast.defaultModifiers.rawValue
  static let toggleKeyCode: Int = Int(ShortcutRole.record.defaultKeyCode)
  static let toggleModifiersRaw: UInt = ShortcutRole.record.defaultModifiers.rawValue
  static let pushToTalkKeyCode: Int = 49  // Space
  static let pushToTalkModifiersRaw: UInt = NSEvent.ModifierFlags.option.rawValue

  /// Meeting live recording overlay mode (#5746): defaults to Max Stealth (menu bar icon only).
  static let meetingLiveOverlayMode = "maxStealth"
  /// Persisted overlay origin `"x,y"` (#5746); empty means default screen placement.
  static let meetingLiveOverlayOrigin = ""

  static let modelUnloadPolicy: ModelUnloadPolicy = .never
  /// #3853: the on-Mac polish helper stays loaded unless the user picks a time.
  static let localPolishUnloadPolicy: ModelUnloadPolicy = .never
  static let restoreClipboardAfterPaste = true
  /// #3672: OFF, the released behavior; ON adds the nspasteboard.org transient marker.
  static let keepDictationsOutOfClipboardHistory = false
  /// #1070: OFF by default so third-party remote desktop / VM clients stay safe clipboard-only
  /// until the user opts in to Ctrl+V or Cmd+V.
  static let remoteDesktopPasteMode: RemoteDesktopPasteMode = .off
  /// Quick Add's clipboard fallback (#2465). Default ON, because the whole point is that the
  /// feature stops silently failing in the apps people actually chat in, and a fallback nobody
  /// turns on is a fallback that does not exist.
  static let quickAddClipboardFallback = true
  /// Smart insertion: adjust spacing and capitalisation to the text around the
  /// caret. Default ON — the repair only ever fires where it is positively safe,
  /// and an unrecognised word simply keeps today's behaviour.
  static let smartInsertion = true
  static let screenAwareness = true
  static let screenAwarenessSkippedApps: [String] = []

  /// Escape Recovery (#2087): keep a dictation the user cancelled with their
  /// cancel shortcut, instead of discarding it. Default ON (founder, 2026-09-01),
  /// superseding the opt-in-by-persona-consensus default this key shipped with.
  ///
  /// The cost of ON is unchanged and is accepted rather than unrecognised: a
  /// cancel stops being destructive, the transcription engine runs on text the
  /// user tried to throw away, a new recording cannot start until that finishes,
  /// and a BYOK user pays their provider for the polish. The founder's reading is
  /// that losing a dictation you meant to keep is the more expensive mistake, and
  /// the pill offers the recovery rather than performing it.
  static let escapeRecoveryEnabled = true
  /// Sticky Keys single-modifier Toggle tap (#5060): opt-in, OFF by default so standard
  /// Push-to-Talk and Toggle users see zero change in listener mask or modifier handling.
  static let stickyKeysModifierTap = false

  static let wordCorrectionEnabled = true
  static let switchingCardHiddenOnYourWords = false
  static let switchingCardHiddenOnSnippets = false
  static let transcribeFileShowsVideo = true
  static let fillerRemovalEnabled = true
  // #636: opt-in launch re-scan of Contacts (add-only). Default OFF — the
  // feature only runs when the user enables both import and this sub-toggle.
  static let contactsSyncOnLaunchEnabled = false
  // #923: spoken-emoji conversion ON by default. Safe — the formatter fires
  // ONLY on explicit "<phrase> emoji" triggers; it never infers emoji from
  // sentiment (personas.md emoji-control-current), so uncustomized users see no
  // surprise emoji, just gain the explicit-trigger capability.
  static let emojiFormatterEnabled = true
  // #1794: spoken-punctuation commands ("comma" -> ",") OFF by default — the only
  // Text-cleanup toggle that ships off. These rules shipped always-on as a rider on
  // #145 and #1367 measured them: they fight the punctuation both recognizers already
  // add, and they fire on content words ("the grace period expires"). Founder
  // direction 2026-07-25: off for everyone, opt in from Settings.
  static let spokenPunctuationEnabled = false
  // #3737: Casual mode (leave off the final full stop) OFF by default. Founder 2026-10-13: an Engine
  // switch the user opts into; off is the released behavior byte for byte.
  static let casualModeEnabled = false
  /// Nothing customised: every language uses its default start word (#2450).
  static let spokenPunctuationStartWordOverrides: [String: String] = [:]
  /// #4216: English "period" stays a punctuation command until the user turns it off in Configure.
  static let spokenPunctuationEnglishPeriodWord = true

  // #1063: crash-recovery audio safety copy. Default ON — every recording is
  // protected by an encrypted, auto-deleted-on-success spool. Off means never
  // persist audio (the privacy-strict choice).
  static let crashRecoveryEnabled = true

  // #3269: the two Settings > Permissions privacy switches. Both ON by default
  // (founder 2026-09-28): users opt out themselves, nothing is opt-in.
  // `shareUsageMetrics` gates PostHog; `sendCrashReports` gates Sentry crash and
  // error reports (not `crashRecoveryEnabled`, the local audio spool above).
  static let shareUsageMetrics = true
  static let sendCrashReports = true

  // #996: learn from edits. ON by default (founder 2026-09-18): the card only
  // asks, nothing is remembered without a click. See `SettingsManager.learnFromEdits`.
  static let learnFromEdits = true
  static let fixLearnedWords = true

  // #3147 Gate 2 (founder 2026-11-12): recordings are kept until the user deletes them (D2:
  // no automatic seven-day removal); meeting audio likewise; warn at 2 GB and ask (D3).
  /// D1: every new dictation keeps a recording unless the user turns this off.
  static let saveDictationRecordings = true
  static let dictationRecordingRetention: DictationRecordingRetention = .forever
  static let meetingRecordingRetention: MeetingRecordingRetention = .forever
  static let recordingStorageWarningThreshold: RecordingStorageWarningThreshold = .gb2
  static let recordingThresholdBehavior: RecordingThresholdBehavior = .ask
  /// #3147 §3.3: History opens on Dictations until the user picks another tab.
  static let lastHistoryTab: HistoryTab = .dictations

  static let isDebugModeEnabled = false
  static let debugLogLevel: DebugLogLevel = .info

  static let whisperKitLanguage = "en"
  // #3124: American spelling unless the user picks English (UK); only in force with an English lock.
  static let englishSpelling: EnglishSpelling = .american
  // #5005: the Record and translate key's language on a fresh install; never "none".
  static let translateKeyTarget: DictationTranslationTarget = .english

  static let selectedInputDeviceUID = ""
  static let preferredInputDeviceIDOverride = ""
  /// #2664: no per-device socket choice on a fresh install; every device
  /// records from its first input, as before.
  static let inputChannelByDeviceUID: [String: Int] = [:]
  static let fastBluetoothByDeviceUID: [String: String] = [:]

  static let useStreamingASR = false
  static let warmEnginePolicy: WarmEnginePolicy = .seconds30

  // #1988: show the words in the recording pill while the user is still speaking.
  // ON by default (founder, 2026-09-01), superseding the shipped OFF.
  //
  // The older-Mac objection that argued for OFF is answered by machinery that did
  // not exist when this key was written: `LivePreviewCoordinator` resolves an
  // EFFECTIVE enabled value per recording, so where no engine can run the app
  // behaves exactly as if the switch were off — ordinary pill, no message, nothing
  // to escape from. That is the only exception to this default, and it is
  // automatic rather than a second stored value.
  //
  // The screen-attention objection stands and is answered by the toggle. Display
  // only: the pasted text never comes from the preview.
  static let livePreviewEnabled = true
  /// #2123: Apple first. The universal engine is opt-in, never a default toll.
  static let livePreviewEngine: LivePreviewEngineChoice = .apple

  // #1480: show the once-per-launch Bluetooth cold-start education popover when
  // the configured input is a Bluetooth mic. Default ON — it is light, dismissable,
  // and only appears for Bluetooth users; the toggle is the annoyance escape hatch.
  // The permanent Microphone-settings guide stays regardless of this flag.
  static let showBluetoothTips = true

  // #2480 (founder, 2026-09-24, choosing Wispr Flow's design): a normal Dock app
  // by default, so the window opens in front with the app menu and a Cmd-Tab
  // entry. Off is for people who want a menu-bar-only utility; the Dock icon then
  // appears only while a window is open.
  static let showInDock = true

  // #3441 (founder, 2026-10-04): the gold update wave stays on by default; a user who finds it
  // distracting can turn it off and still find the update in the menu and What's New.
  static let showMenuBarUpdateAlert = true

  // Recording start/stop sounds default ON, paired to Whisper Tick (founder,
  // 2026-09-01), superseding the shipped OFF. Start and stop are the two moments
  // a user most needs confirmed without looking at the pill. Whisper Tick was
  // already the fresh-install pairing (#1618) and is unchanged here; only the
  // on/off default moved. The toggle is the escape hatch for anyone in a shared
  // room. No migration is owed to the prior Air Glint pairing default: no
  // tagged release has ever shipped recording sound cues (v2.3.1 predates #1342
  // merging), so no installed base has an implicit old pairing to protect.
  static let playRecordingSounds = true
  static let recordingSoundPairing: RecordingSoundPairing = .whisperTick
  /// #1413: off by default — nobody's Mac changes until they pick a mode.
  static let otherAudioWhileDictating: OtherAudioWhileDictating = .nothing
}
