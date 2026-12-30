import AppKit
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprServices

/// #923 — canonical defaults, store routing, exclusions, and the one-time
/// effective-state migration. Every test uses an ephemeral suite so nothing
/// touches the host process or the real `com.enviouswispr.app` store.
@MainActor
@Suite("SettingsDefaults (#923)")
struct SettingsDefaultsRoutingTests {
  init() { _ = NSApplication.shared }  // @MainActor AppKit-touching SUT (swift-patterns)

  private static func freshSuite() -> UserDefaults {
    let name = "ew.settingsDefaultsTest." + UUID().uuidString
    let d = TestDefaults.suite(name)!
    d.removePersistentDomain(forName: name)
    return d
  }

  // MARK: - Canonical defaults (piece 0)

  /// #5005 §3.4: the Record and translate key's language keeps the v2.6.2 key. Absent and
  /// invalid read English and write nothing; a stored language survives; English chosen on purpose
  /// is stored.
  @Test(
    "The translate key's language reads English when absent or invalid, keeps a stored language, and stores an explicit English"
  )
  func translateKeyTargetReadsStoresAndKeeps() {
    let key = "dictationTranslationTarget"
    #expect(SettingsManager.unifiedDefaultsKeys.contains(key))

    let absent = Self.freshSuite()
    #expect(SettingsManager(defaults: absent).translateKeyTarget == .english)
    #expect(absent.object(forKey: key) == nil, "a fallback is never written back")

    let invalid = Self.freshSuite()
    invalid.set("unknown", forKey: key)
    #expect(SettingsManager(defaults: invalid).translateKeyTarget == .english)
    #expect(invalid.string(forKey: key) == "unknown", "an invalid code is read, not rewritten")

    let german = Self.freshSuite()
    german.set("de", forKey: key)
    #expect(SettingsManager(defaults: german).translateKeyTarget == .german)
    #expect(SettingsManager(defaults: german).translateKeyTarget == .german, "survives a relaunch")

    let settings = SettingsManager(defaults: absent)
    settings.translateKeyTarget = .hindi
    #expect(SettingsManager(defaults: absent).translateKeyTarget == .hindi)
    settings.translateKeyTarget = .english
    #expect(absent.string(forKey: key) == "en", "an explicit English is stored")
  }

  /// #5005 §3.4: the translation-moved banner's cohort is decided once from the language stored
  /// before translation moved, and its dismissal is stored separately.
  @Test(
    "Only an install with a stored translation language joins the moved-notice cohort, once; dismissal is separate"
  )
  func translationMovedNoticeCohortIsStampedOnce() {
    let key = "dictationTranslationTarget"
    let upgrade = Self.freshSuite()
    upgrade.set("de", forKey: key)
    let upgraded = SettingsManager(defaults: upgrade)
    #expect(upgraded.isTranslationMovedNoticeCohort && upgraded.showsTranslationMovedNotice)
    upgraded.acknowledgeTranslationMovedNotice()
    #expect(!upgraded.showsTranslationMovedNotice)
    let relaunched = SettingsManager(defaults: upgrade)
    #expect(relaunched.isTranslationMovedNoticeCohort, "the cohort outlives the dismissal")
    #expect(
      relaunched.translationMovedNoticeAcknowledged && !relaunched.showsTranslationMovedNotice)

    let invalid = Self.freshSuite()
    invalid.set("unknown", forKey: key)
    #expect(!SettingsManager(defaults: invalid).isTranslationMovedNoticeCohort)

    let fresh = Self.freshSuite()
    let first = SettingsManager(defaults: fresh)
    #expect(!first.isTranslationMovedNoticeCohort && !first.showsTranslationMovedNotice)
    first.translateKeyTarget = .german
    let later = SettingsManager(defaults: fresh)
    #expect(!later.isTranslationMovedNoticeCohort, "a language chosen later never joins the cohort")
    #expect(!later.translationMovedNoticeAcknowledged)
  }

  @Test("fresh install yields the founder-ratified canonical defaults")
  func canonicalDefaults() {
    let defaults = Self.freshSuite()
    let settings = SettingsManager(defaults: defaults)
    // The two #923 corrections:
    #expect(settings.emojiFormatterEnabled == true)
    // #1794: the ONE Text-cleanup toggle that ships OFF.
    #expect(settings.spokenPunctuation == SpokenPunctuationSettings.off)
    // #4528 D1 (unreleased, pending founder review): a FRESH install starts on the provider Setup
    // recommends (EG-1); the canonical Apple Intelligence default remains for installs that
    // completed onboarding (SetupAdviceConsumerTests).
    #expect(settings.llmProvider == .egOne)
    #expect(SettingsDefaultValues.llmProvider == .appleIntelligence)
    // Unchanged canonical values (lock them so an accidental flip fails here):
    #expect(settings.recordingMode == .pushToTalk)
    #expect(settings.toggleKeyCode == ModifierKeyCodes.rightOption)
    #expect(settings.cancelKeyCode == 53)
    #expect(settings.selectedBackend == .parakeet)
    #expect(settings.wordCorrectionEnabled == true)
    #expect(settings.fillerRemovalEnabled == true)
    #expect(settings.automaticDictationPasteEnabled == true)
    #expect(defaults.object(forKey: "automaticDictationPasteEnabled") == nil)
    #expect(settings.autoCopyToClipboard == true)
    #expect(settings.meetingCaptureCallSound == true)
    #expect(settings.meetingCallSoundExplained == false)
    #expect(settings.meetingWriteSummary == true)
    // #4069: dictation keeps working during meetings unless the user turns this on.
    #expect(settings.meetingTurnsOffDictation == false)
    // #4248: the user's voice is left out while muted in the call app, unless they turn this off.
    #expect(settings.meetingFollowsCallMute == true)
    // #4017: EnviousMeet starts locked, calendar names off.
    #expect(settings.meetingOnboardingComplete == false)
    #expect(settings.meetingUseCalendarForNames == false)
    // #5748: fresh installs default FaceTime call prompts OFF until toggled back on.
    #expect(settings.meetingCallAppsOff == CallAppFamily.facetime.rawValue)
    #expect(settings.restoreClipboardAfterPaste == true)
    // Smart insertion ships ON: the repair only fires where it is positively
    // safe, and an unrecognised word keeps today's behaviour, so the default
    // costs nothing and the feature is invisible until it helps.
    #expect(settings.smartInsertion == true)
    // #2465. Ships ON because the whole point is that Quick Add stops silently failing in the apps
    // people actually chat in, and a fallback nobody turns on is a fallback that does not exist. It
    // costs a clipboard round trip ONLY in apps that publish no selection; everywhere else the
    // Accessibility path answers and the clipboard is never touched.
    #expect(settings.quickAddClipboardFallback == true)
    #expect(settings.vadAutoStop == false)
    #expect(settings.vadSilenceTimeout == 1.5)
    #expect(settings.languageMode == .auto)
    #expect(settings.warmEnginePolicy == .seconds30)
    #expect(settings.useStreamingASR == false)
    // #1950: lock the exact shipped value here because a default change must update the settings
    // authority, Core fallback, canonical-defaults test, knowledge mirror, and What's New together.
    #expect(settings.ollamaModel == "qwen2.5:3b")
    // #2480: a normal Dock app by default, so the window opens in front with the app menu.
    #expect(settings.showInDock == true)
    // #3441: the menu bar update alert stays on by default.
    #expect(settings.showMenuBarUpdateAlert == true)
    // #3973: EnviousMeet's own language detects until the user picks one.
    #expect(settings.meetingLanguageMode == .auto)
    // #4105: meeting live words have no engine or language until chosen or a ready guess is saved.
    #expect(settings.meetingLiveWordsEngine == nil)
    #expect(settings.meetingLiveWordsLanguage == nil)
  }

  @Test("a model the user already chose survives the default move")
  func storedOllamaModelSurvives() {
    // Deliberately neither the old nor the new default, so this cannot pass by coincidence if the
    // stored value were being ignored and a default substituted.
    let suite = Self.freshSuite()
    suite.set("someones-own-finetune:13b", forKey: "ollamaModel")

    let settings = SettingsManager(defaults: suite)

    #expect(settings.ollamaModel == "someones-own-finetune:13b")
  }

  @Test(
    "#5748: fresh install defaults FaceTime off across onboarding completion and preserves explicit empty override"
  )
  func freshInstallFaceTimeOffPersistsAcrossCompletionAndExplicitOverride() {
    let viaGeneral = Self.freshSuite()
    let generalSettings = SettingsManager(defaults: viaGeneral)
    #expect(generalSettings.meetingCallAppsOff == CallAppFamily.facetime.rawValue)
    #expect(viaGeneral.object(forKey: "meetingCallAppsOff") == nil)
    generalSettings.onboardingState = .completed
    #expect(viaGeneral.string(forKey: "meetingCallAppsOff") == CallAppFamily.facetime.rawValue)
    #expect(
      SettingsManager(defaults: viaGeneral).meetingCallAppsOff == CallAppFamily.facetime.rawValue)

    let viaMeeting = Self.freshSuite()
    let meetingSettings = SettingsManager(defaults: viaMeeting)
    #expect(meetingSettings.meetingCallAppsOff == CallAppFamily.facetime.rawValue)
    meetingSettings.meetingOnboardingComplete = true
    #expect(viaMeeting.string(forKey: "meetingCallAppsOff") == CallAppFamily.facetime.rawValue)
    #expect(
      SettingsManager(defaults: viaMeeting).meetingCallAppsOff == CallAppFamily.facetime.rawValue)

    let explicitOn = Self.freshSuite()
    explicitOn.set("", forKey: "meetingCallAppsOff")
    let explicitSettings = SettingsManager(defaults: explicitOn)
    #expect(explicitSettings.meetingCallAppsOff == "")
    explicitSettings.onboardingState = .completed
    explicitSettings.meetingOnboardingComplete = true
    #expect(SettingsManager(defaults: explicitOn).meetingCallAppsOff == "")
  }

  // MARK: - Routing

  @Test(
    "#3672: keeping dictations out of clipboard history apps is OFF on a fresh install, persists ON, and is unified"
  )
  func keepOutOfClipboardHistoryDefaultsOffAndPersistsOn() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.keepDictationsOutOfClipboardHistory == false)
    #expect(suite.object(forKey: "keepDictationsOutOfClipboardHistory") == nil)

    settings.keepDictationsOutOfClipboardHistory = true

    #expect(suite.object(forKey: "keepDictationsOutOfClipboardHistory") as? Bool == true)
    #expect(SettingsManager(defaults: suite).keepDictationsOutOfClipboardHistory == true)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "keepDictationsOutOfClipboardHistory" }
        .count == 1)
  }

  @Test(
    "#4069: Turn off dictation during meetings is OFF on a fresh install, persists both ways, notifies once, and is unified"
  )
  func meetingTurnsOffDictationDefaultsOffAndPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.meetingTurnsOffDictation == false)
    #expect(suite.object(forKey: "meetingTurnsOffDictation") == nil)

    var seen: [SettingsManager.SettingKey] = []
    settings.onChange = { seen.append($0) }
    settings.meetingTurnsOffDictation = true

    #expect(seen == [.meetingTurnsOffDictation])
    #expect(suite.object(forKey: "meetingTurnsOffDictation") as? Bool == true)
    #expect(SettingsManager(defaults: suite).meetingTurnsOffDictation == true)
    settings.meetingTurnsOffDictation = false
    #expect(SettingsManager(defaults: suite).meetingTurnsOffDictation == false)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "meetingTurnsOffDictation" }.count == 1)
  }

  @Test(
    "#4248: Leave my voice out when I'm muted is ON on a fresh install without seeding, persists OFF across a reload, notifies once, and is unified"
  )
  func meetingFollowsCallMuteDefaultsOnAndPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.meetingFollowsCallMute == true)
    #expect(suite.object(forKey: "meetingFollowsCallMute") == nil, "the default is not seeded")

    var seen: [SettingsManager.SettingKey] = []
    settings.onChange = { seen.append($0) }
    settings.meetingFollowsCallMute = false

    #expect(seen == [.meetingFollowsCallMute])
    #expect(suite.object(forKey: "meetingFollowsCallMute") as? Bool == false)
    #expect(
      SettingsManager(defaults: suite).meetingFollowsCallMute == false,
      "a stored off survives reload")
    settings.meetingFollowsCallMute = true
    #expect(SettingsManager(defaults: suite).meetingFollowsCallMute == true)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "meetingFollowsCallMute" }.count == 1)
  }

  @Test("#3737: Casual mode is OFF on a fresh install, persists ON, notifies once, and is unified")
  func casualModeDefaultsOffAndPersistsOn() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.casualModeEnabled == false)
    #expect(suite.object(forKey: "casualModeEnabled") == nil)

    var seen: [SettingsManager.SettingKey] = []
    settings.onChange = { seen.append($0) }
    settings.casualModeEnabled = true

    #expect(seen == [.casualModeEnabled])
    #expect(suite.object(forKey: "casualModeEnabled") as? Bool == true)
    #expect(SettingsManager(defaults: suite).casualModeEnabled == true)
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "casualModeEnabled" }.count == 1)
  }

  @Test("#3672: the clipboard-history switch emits its SettingKey exactly once")
  func keepOutOfClipboardHistoryNotifies() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    var seen: [SettingsManager.SettingKey] = []
    settings.onChange = { seen.append($0) }
    settings.keepDictationsOutOfClipboardHistory = true
    #expect(seen == [.keepDictationsOutOfClipboardHistory])
  }

  @Test(
    "#1070: Remote desktop paste defaults to off, persists valid choices, falls back on unknown values, notifies once, and is unified"
  )
  func remoteDesktopPasteModeDefaultsOffAndPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.remoteDesktopPasteMode == .off)
    #expect(suite.object(forKey: "remoteDesktopPasteMode") == nil)

    var seen: [SettingsManager.SettingKey] = []
    settings.onChange = { seen.append($0) }
    settings.remoteDesktopPasteMode = .controlV
    #expect(seen == [.remoteDesktopPasteMode])
    #expect(suite.string(forKey: "remoteDesktopPasteMode") == "control_v")
    #expect(SettingsManager(defaults: suite).remoteDesktopPasteMode == .controlV)

    suite.set("unknown_future_mode", forKey: "remoteDesktopPasteMode")
    #expect(SettingsManager(defaults: suite).remoteDesktopPasteMode == .off)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "remoteDesktopPasteMode" }.count == 1)
  }

  @Test("Smart insertion persists OFF and belongs to unified defaults")
  func smartInsertionPersistsOff() {
    // The default alone proves nothing about an explicit choice surviving.
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)

    settings.smartInsertion = false

    #expect(suite.object(forKey: "smartInsertion") as? Bool == false)
    #expect(SettingsManager(defaults: suite).smartInsertion == false)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "smartInsertion" }.count == 1)
  }

  /// #2087, default flipped to ON 2026-09-01. Tested in the OFF direction
  /// because ON is now the default: writing the default proves nothing about
  /// persistence, since a store that dropped the write entirely would still read
  /// back the default.
  @Test("Escape Recovery persists OFF and belongs to unified defaults")
  func escapeRecoveryPersistsOff() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)

    #expect(settings.escapeRecoveryEnabled == true, "ships ON — the product decision")

    settings.escapeRecoveryEnabled = false

    #expect(suite.object(forKey: "escapeRecoveryEnabled") as? Bool == false)
    #expect(SettingsManager(defaults: suite).escapeRecoveryEnabled == false)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "escapeRecoveryEnabled" }.count == 1,
      "missing from unified keys means it never migrates to the shared suite (#923)")
  }

  @Test("Escape Recovery change emits its SettingKey exactly once")
  func escapeRecoveryNotifies() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    var matchingChanges = 0

    settings.onChange = { key in
      if case .escapeRecoveryEnabled = key { matchingChanges += 1 }
    }

    settings.escapeRecoveryEnabled = false
    #expect(matchingChanges == 1)
  }

  @Test("Sticky Keys Toggle tap defaults OFF, persists ON, notifies, and belongs to unified keys")
  func stickyKeysModifierTapDefaultsAndPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.stickyKeysModifierTap == false)
    #expect(suite.object(forKey: "stickyKeysModifierTap") == nil)
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "stickyKeysModifierTap" }.count == 1)
    var changes = 0
    settings.onChange = { if case .stickyKeysModifierTap = $0 { changes += 1 } }
    settings.stickyKeysModifierTap = true
    #expect(changes == 1)
    #expect(suite.object(forKey: "stickyKeysModifierTap") as? Bool == true)
    #expect(SettingsManager(defaults: suite).stickyKeysModifierTap == true)
  }

  @Test("Faster polish defaults off per provider, persists, notifies once and is unified (#5393)")
  func fasterPolishDefaultsAndPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    let all: [LLMProvider] = [
      .openAI, .claude, .gemini, .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none,
    ]
    #expect(all.allSatisfy { settings.fasterPolish(for: $0) == false })
    for key in ["fasterPolishOpenAI", "fasterPolishClaude"] {
      #expect(suite.object(forKey: key) == nil)
      #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == key }.count == 1)
    }
    var changes: [String] = []
    settings.onChange = {
      switch $0 {
      case .fasterPolishOpenAI: changes.append("openAI")
      case .fasterPolishClaude: changes.append("claude")
      default: break
      }
    }
    settings.fasterPolishClaude = true
    settings.fasterPolishClaude = true  // no change, no notification
    #expect(changes == ["claude"])
    #expect(settings.fasterPolish(for: .claude) && !settings.fasterPolish(for: .openAI))
    #expect(suite.object(forKey: "fasterPolishClaude") as? Bool == true)
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.fasterPolishClaude && !reloaded.fasterPolishOpenAI)
    settings.fasterPolishOpenAI = true
    #expect(changes == ["claude", "openAI"])
    // Only OpenAI and Claude have the switch.
    #expect(all.filter { settings.fasterPolish(for: $0) } == [.openAI, .claude])
  }

  // MARK: - Privacy switches (#3269)

  /// Both switches ship ON and the user opts out (founder 2026-09-28). A fresh install
  /// must read ON without writing either key, so a later default change could still
  /// reach an install that never touched the switch.
  @Test("Both privacy switches read ON on a fresh install and write nothing")
  func privacySwitchesDefaultOnWithoutWriting() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)

    #expect(settings.shareUsageMetrics == true)
    #expect(settings.sendCrashReports == true)
    #expect(suite.object(forKey: "shareUsageMetrics") == nil)
    #expect(suite.object(forKey: "sendCrashReports") == nil)
  }

  /// Tested OFF then back ON: ON is the default, so an ON write alone would pass even if
  /// the store dropped it.
  @Test(
    "Each privacy switch persists OFF and back ON across a relaunch, alone",
    arguments: ["shareUsageMetrics", "sendCrashReports"])
  func privacySwitchPersistsAlone(key: String) {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    let otherKey = key == "shareUsageMetrics" ? "sendCrashReports" : "shareUsageMetrics"

    Self.setPrivacySwitch(key, to: false, on: settings)
    #expect(suite.object(forKey: key) as? Bool == false)
    #expect(Self.privacySwitch(key, on: SettingsManager(defaults: suite)) == false)
    #expect(Self.privacySwitch(otherKey, on: SettingsManager(defaults: suite)) == true)
    #expect(suite.object(forKey: otherKey) == nil)

    Self.setPrivacySwitch(key, to: true, on: settings)
    #expect(suite.object(forKey: key) as? Bool == true)
    #expect(Self.privacySwitch(key, on: SettingsManager(defaults: suite)) == true)
  }

  @Test("Each privacy switch key appears exactly once in the unified key set")
  func privacySwitchKeysAreUnified() {
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "shareUsageMetrics" }.count == 1)
    #expect(SettingsManager.unifiedDefaultsKeys.filter { $0 == "sendCrashReports" }.count == 1)
  }

  /// The callback must see the value already on disk: chunk 3 reads the stored switch when
  /// it applies it to PostHog and Sentry.
  @Test(
    "Each privacy switch change emits only its own SettingKey, once, after the write",
    arguments: ["shareUsageMetrics", "sendCrashReports"])
  func privacySwitchNotifiesAfterPersisting(key: String) {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    var seen: [String] = []
    var storedAtCallback: [Bool?] = []
    settings.onChange = { changed in
      switch changed {
      case .shareUsageMetrics:
        seen.append("shareUsageMetrics")
        storedAtCallback.append(suite.object(forKey: "shareUsageMetrics") as? Bool)
      case .sendCrashReports:
        seen.append("sendCrashReports")
        storedAtCallback.append(suite.object(forKey: "sendCrashReports") as? Bool)
      default:
        seen.append("other")
      }
    }

    Self.setPrivacySwitch(key, to: false, on: settings)

    #expect(seen == [key])
    #expect(storedAtCallback == [false])
  }

  @Test("Dev migration carries an explicit privacy OFF into the shared store")
  func migrationCarriesPrivacyOff() {
    let dev = Self.freshSuite()
    let shared = Self.freshSuite()
    dev.set(false, forKey: "shareUsageMetrics")
    dev.set(false, forKey: "sendCrashReports")

    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)

    #expect(shared.object(forKey: "shareUsageMetrics") as? Bool == false)
    #expect(shared.object(forKey: "sendCrashReports") as? Bool == false)
  }

  private static func setPrivacySwitch(_ key: String, to value: Bool, on settings: SettingsManager)
  {
    if key == "shareUsageMetrics" {
      settings.shareUsageMetrics = value
    } else {
      settings.sendCrashReports = value
    }
  }

  private static func privacySwitch(_ key: String, on settings: SettingsManager) -> Bool {
    key == "shareUsageMetrics" ? settings.shareUsageMetrics : settings.sendCrashReports
  }

  // MARK: - Quick Add's shortcut (#2381)

  @Test("Quick Add ships on Control-Shift-W and belongs to unified defaults")
  func quickAddShortcutDefaults() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)

    // W (13), not a modifier: the default is deliberately a CHORD, so it takes the Carbon path and
    // nobody who has never heard of the feature reaches it by accident.
    #expect(settings.quickAddKeyCode == 13)
    #expect(settings.quickAddModifiers == [.control, .shift])
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "quickAddKeyCode" }.count == 1,
      "missing from unified keys means it never migrates to the shared suite (#923)")
    #expect(
      SettingsManager.unifiedDefaultsKeys.filter { $0 == "quickAddModifiersRaw" }.count == 1)
  }

  @Test("A rebound Quick Add shortcut survives a relaunch")
  func quickAddShortcutPersists() {
    // The requirement nothing else covers: rebinding is the whole point for a one-handed user, and
    // a binding that works until quit is indistinguishable from one that works.
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)

    settings.quickAddKeyCode = 2  // D
    settings.quickAddModifiers = [.command, .shift]

    #expect(suite.object(forKey: "quickAddKeyCode") as? Int == 2)
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.quickAddKeyCode == 2)
    #expect(reloaded.quickAddModifiers == [.command, .shift])
  }

  @Test("Each half of the Quick Add binding emits its own SettingKey exactly once")
  func quickAddShortcutNotifies() {
    // Without the notification the value persists and never reaches registration — a shortcut that
    // is stored, displayed, and inert (#1991).
    let settings = SettingsManager(defaults: Self.freshSuite())
    var keyCodeChanges = 0
    var modifierChanges = 0

    settings.onChange = { key in
      if case .quickAddKeyCode = key { keyCodeChanges += 1 }
      if case .quickAddModifiers = key { modifierChanges += 1 }
    }

    settings.quickAddKeyCode = 2
    settings.quickAddModifiers = [.command]

    #expect(keyCodeChanges == 1)
    #expect(modifierChanges == 1)
  }

  // MARK: - Paste and Copy Last Dictation shortcuts (#3106)

  @Test("Paste Last and Copy Last ship on Control-Command-V/C and belong to unified defaults")
  func lastDictationShortcutDefaults() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    #expect(settings.pasteLastKeyCode == 9)
    #expect(settings.pasteLastModifiers == [.control, .command])
    #expect(settings.copyLastKeyCode == 8)
    #expect(settings.copyLastModifiers == [.control, .command])
    for key in [
      "pasteLastKeyCode", "pasteLastModifiersRaw", "copyLastKeyCode", "copyLastModifiersRaw",
    ] {
      #expect(
        SettingsManager.unifiedDefaultsKeys.filter { $0 == key }.count == 1,
        "\(key): missing from unified keys means it never migrates to the shared suite (#923)")
    }
  }

  @Test("Rebound Paste Last and Copy Last shortcuts survive a relaunch")
  func lastDictationShortcutsPersist() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.pasteLastKeyCode = 2  // D
    settings.pasteLastModifiers = [.command, .shift]
    settings.copyLastKeyCode = 3  // F
    settings.copyLastModifiers = [.option]

    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.pasteLastKeyCode == 2)
    #expect(reloaded.pasteLastModifiers == [.command, .shift])
    #expect(reloaded.copyLastKeyCode == 3)
    #expect(reloaded.copyLastModifiers == [.option])
  }

  @Test("Each half of each new binding emits its own SettingKey exactly once")
  func lastDictationShortcutsNotify() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    var counts: [String: Int] = [:]
    settings.onChange = { key in
      switch key {
      case .pasteLastKeyCode, .pasteLastModifiers, .copyLastKeyCode, .copyLastModifiers:
        counts["\(key)", default: 0] += 1
      default: break
      }
    }
    settings.pasteLastKeyCode = 2
    settings.pasteLastModifiers = [.command]
    settings.copyLastKeyCode = 3
    settings.copyLastModifiers = [.command]
    #expect(
      counts == [
        "pasteLastKeyCode": 1, "pasteLastModifiers": 1, "copyLastKeyCode": 1,
        "copyLastModifiers": 1,
      ])
  }

  @Test("Smart insertion change emits its SettingKey exactly once")
  func smartInsertionNotifies() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    var matchingChanges = 0

    settings.onChange = { key in
      if case .smartInsertion = key { matchingChanges += 1 }
    }

    settings.smartInsertion = false
    #expect(matchingChanges == 1)
  }

  @Test("writes land in the injected store, not .standard")
  func writesRouteToInjectedStore() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.toggleKeyCode = 99
    settings.emojiFormatterEnabled = false
    settings.spokenPunctuation.enabled = true
    #expect(suite.object(forKey: "toggleKeyCode") as? Int == 99)
    #expect(suite.object(forKey: "emojiFormatterEnabled") as? Bool == false)
    #expect(suite.object(forKey: "spokenPunctuationEnabled") as? Bool == true)
    // Reconstructing from the same suite round-trips the explicit values.
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.toggleKeyCode == 99)
    #expect(reloaded.emojiFormatterEnabled == false)
    #expect(reloaded.spokenPunctuation.enabled == true)
  }

  // MARK: - Exclusions (adversarial — these MUST stay per-build)

  @Test("unifiedDefaultsKeys excludes per-build knobs")
  func exclusionsHold() {
    let keys = Set(SettingsManager.unifiedDefaultsKeys)
    // #1908: `useXPCASRService` is retired — `WisprBootstrapper` no longer
    // reads it at all, so asserting its absence from the unified-key set no
    // longer describes anything real. Removed rather than left as a
    // pointless-but-harmless assertion about a deleted key.
    #expect(!keys.contains("accessibilityWarningDismissed"))
    // Removed setting (#734/#1533): the legacy `noiseSuppression` key is
    // migration-stripped on load, never part of the unified set.
    #expect(!keys.contains("noiseSuppression"))
    #expect(!keys.contains("sessionLanguagePriors"))
  }

  /// #1831 removed the Deep-reasoning toggle. `exclusionsHold` above asserts
  /// only that a retired key is absent from the unified set — the half the
  /// #734 `noiseSuppression` precedent covers. This adds the half it does not:
  /// that a key already ON DISK from a previous build is actively stripped.
  ///
  /// The two are different failures. A key left in the unified set would sync
  /// a dead value between machines; a key left on disk is inert today and
  /// becomes a live setting again the moment anyone reuses the name.
  @Test("a persisted useExtendedThinking key from a previous build is stripped")
  func retiredReasoningKeyIsStripped() {
    let suite = Self.freshSuite()
    suite.set(true, forKey: "useExtendedThinking")
    // Positive control: prove the seed landed, or this test passes vacuously
    // against a suite that never had the key at all.
    #expect(suite.object(forKey: "useExtendedThinking") as? Bool == true)

    _ = SettingsManager(defaults: suite)

    #expect(
      suite.object(forKey: "useExtendedThinking") == nil,
      "constructing SettingsManager must strip the retired key, not just ignore it")
    #expect(!Set(SettingsManager.unifiedDefaultsKeys).contains("useExtendedThinking"))
  }

  // MARK: - Appearance preference (#1047)

  @Test("appearance defaults to .system on a fresh install")
  func appearanceDefaultsToSystem() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    #expect(settings.appearancePreference == .system)
  }

  @Test("appearance persists to the injected store and is in the unified key set")
  func appearancePersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.appearancePreference = .dark
    #expect(suite.string(forKey: "appearancePreference") == "dark")
    // Reload from the same store → the choice survives.
    #expect(SettingsManager(defaults: suite).appearancePreference == .dark)
    #expect(SettingsManager.unifiedDefaultsKeys.contains("appearancePreference"))
  }

  @Test("an unparseable stored appearance value falls back to .system")
  func appearanceUnparseableFallsBack() {
    let suite = Self.freshSuite()
    suite.set("solarized", forKey: "appearancePreference")
    #expect(SettingsManager(defaults: suite).appearancePreference == .system)
  }

  // MARK: - Overlay pill position (#1341)

  @Test("overlay pill position defaults to .top on a fresh install")
  func overlayPillPositionDefaultsToTop() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    #expect(settings.overlayPillPosition == .top)
  }

  @Test("overlay pill position persists to the injected store and is in the unified key set")
  func overlayPillPositionPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.overlayPillPosition = .bottom
    #expect(suite.string(forKey: "overlayPillPosition") == "bottom")
    // Reload from the same store → the choice survives.
    #expect(SettingsManager(defaults: suite).overlayPillPosition == .bottom)
    #expect(SettingsManager.unifiedDefaultsKeys.contains("overlayPillPosition"))
  }

  @Test("an unparseable stored overlay pill position falls back to .top")
  func overlayPillPositionUnparseableFallsBack() {
    let suite = Self.freshSuite()
    suite.set("sideways", forKey: "overlayPillPosition")
    #expect(SettingsManager(defaults: suite).overlayPillPosition == .top)
  }

  // MARK: - Recording keep periods and storage warning (#3147 Gate 2, D2/D3)

  @Test("recordings are kept until deleted, warned at 2 GB, and nothing is removed by default")
  func recordingRetentionDefaults() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    #expect(settings.saveDictationRecordings, "D1: new dictations are recorded")
    #expect(settings.dictationRecordingRetention == .forever, "D2: no automatic seven-day removal")
    #expect(settings.meetingRecordingRetention == .forever)
    #expect(settings.recordingStorageWarningThreshold == .gb2)
    #expect(settings.recordingThresholdBehavior == .ask, "D3: past the threshold, only ask")
    for key in [
      "saveDictationRecordings", "dictationRecordingRetention", "meetingRecordingRetention",
      "recordingStorageWarningThreshold", "recordingThresholdBehavior",
    ] {
      #expect(suite.object(forKey: key) == nil, "\(key) is never seeded")
      #expect(SettingsManager.unifiedDefaultsKeys.contains(key))
    }
  }

  @Test("unknown stored recording policies load as the defaults, never as a deletion")
  func recordingRetentionUnknownValuesFallBack() {
    let suite = Self.freshSuite()
    suite.set("day0", forKey: "dictationRecordingRetention")
    suite.set("hour1", forKey: "meetingRecordingRetention")
    suite.set("gb0", forKey: "recordingStorageWarningThreshold")
    suite.set("removeEverything", forKey: "recordingThresholdBehavior")
    let settings = SettingsManager(defaults: suite)
    #expect(settings.dictationRecordingRetention == .forever)
    #expect(settings.meetingRecordingRetention == .forever)
    #expect(settings.recordingStorageWarningThreshold == .gb2)
    #expect(settings.recordingThresholdBehavior == .ask)
  }

  @Test("recording policies persist and reload")
  func recordingRetentionPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.saveDictationRecordings = false
    settings.dictationRecordingRetention = .day7
    settings.meetingRecordingRetention = .day90
    settings.recordingStorageWarningThreshold = .none
    settings.recordingThresholdBehavior = .removeOldestDictations
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.saveDictationRecordings == false)
    #expect(reloaded.dictationRecordingRetention == .day7)
    #expect(reloaded.meetingRecordingRetention == .day90)
    #expect(reloaded.recordingStorageWarningThreshold == .none)
    #expect(reloaded.recordingThresholdBehavior == .removeOldestDictations)
  }

  // MARK: - What an UPGRADE does to the three 2026-09-01 defaults

  /// The founder's question, asserted rather than reasoned about: does an
  /// existing user get the new default, and does their own choice survive?
  ///
  /// **Both halves in one row per setting, because either alone is satisfiable
  /// by a broken store.** A store that ignored every write would pass the
  /// "new default reaches an untouched install" half; a store that never applied
  /// defaults would pass the "a user's choice survives" half.
  ///
  /// The absent key IS the upgrade case. Nothing in the app writes any of these
  /// keys unless a person changes something, so a user who never opened the
  /// setting arrives at a new version with no stored value and resolves to
  /// whatever `SettingsDefaultValues` now says.
  /// Keyed by the DEFAULTS KEY NAME rather than by `SettingKey`, which is not
  /// `Sendable` and so cannot cross into a parameterised test. The name is also
  /// the thing the store is actually addressed by, which is what this row is
  /// about.
  @Test(
    "an untouched install takes the new default; a stored choice survives a reload",
    arguments: ["escapeRecoveryEnabled", "livePreviewEnabled", "playRecordingSounds"])
  func upgradeTakesTheDefaultButNeverOverridesAChoice(_ name: String) {
    let shipped: Bool
    let read: (SettingsManager) -> Bool
    let write: (SettingsManager, Bool) -> Void
    switch name {
    case "escapeRecoveryEnabled":
      shipped = SettingsDefaultValues.escapeRecoveryEnabled
      read = { $0.escapeRecoveryEnabled }
      write = { $0.escapeRecoveryEnabled = $1 }
    case "livePreviewEnabled":
      shipped = SettingsDefaultValues.livePreviewEnabled
      read = { $0.livePreviewEnabled }
      write = { $0.livePreviewEnabled = $1 }
    default:
      shipped = SettingsDefaultValues.playRecordingSounds
      read = { $0.playRecordingSounds }
      write = { $0.playRecordingSounds = $1 }
    }

    // 1. The upgrade case: no stored value, so the shipped default applies.
    let upgraded = Self.freshSuite()
    #expect(upgraded.object(forKey: name) == nil, "the upgrade case IS the absent key")
    #expect(read(SettingsManager(defaults: upgraded)) == shipped)
    #expect(shipped, "all three ship ON as of 2026-09-01")

    // 2. The user's own choice, written to the value the default is NOT, and
    //    read back through a SECOND manager — which is what a relaunch is.
    let chosen = Self.freshSuite()
    write(SettingsManager(defaults: chosen), !shipped)
    #expect(
      read(SettingsManager(defaults: chosen)) == !shipped,
      "a stored choice outranks the default")
  }

  // MARK: - Recording sound cues (#1342)

  @Test("recording sounds default to on, whisperTick pairing, on a fresh install")
  func recordingSoundsDefaults() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    #expect(settings.playRecordingSounds == true)
    #expect(settings.recordingSoundPairing == .whisperTick)
  }

  @Test("recording sound settings persist to the injected store and are in the unified key set")
  func recordingSoundsPersist() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    // Written to the NON-default value: sounds now ship ON, so writing `true`
    // would read back identically from a store that dropped the write entirely.
    settings.playRecordingSounds = false
    settings.recordingSoundPairing = .cloudPop
    #expect(suite.object(forKey: "playRecordingSounds") as? Bool == false)
    #expect(suite.string(forKey: "recordingSoundPairing") == "cloudPop")
    // Reload from the same store → the choice survives.
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.playRecordingSounds == false)
    #expect(reloaded.recordingSoundPairing == .cloudPop)
    #expect(SettingsManager.unifiedDefaultsKeys.contains("playRecordingSounds"))
    #expect(SettingsManager.unifiedDefaultsKeys.contains("recordingSoundPairing"))
  }

  @Test("an unparseable stored recording sound pairing falls back to .whisperTick")
  func recordingSoundPairingUnparseableFallsBack() {
    let suite = Self.freshSuite()
    suite.set("nonexistentPairing", forKey: "recordingSoundPairing")
    #expect(SettingsManager(defaults: suite).recordingSoundPairing == .whisperTick)
  }

  // MARK: - Other audio while dictating (#1413)

  @Test("other audio while dictating defaults to nothing on a fresh install")
  func otherAudioDefaultsToNothing() {
    let settings = SettingsManager(defaults: Self.freshSuite())
    #expect(settings.otherAudioWhileDictating == .nothing)
  }

  @Test("other audio while dictating persists by rawValue and is in the unified key set")
  func otherAudioPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.otherAudioWhileDictating = .mute
    #expect(suite.string(forKey: "otherAudioWhileDictating") == "mute")
    let reloaded = SettingsManager(defaults: suite)
    #expect(reloaded.otherAudioWhileDictating == .mute)
    #expect(SettingsManager.unifiedDefaultsKeys.contains("otherAudioWhileDictating"))
  }

  @Test("an unparseable stored other-audio mode falls back to .nothing")
  func otherAudioUnparseableFallsBack() {
    let suite = Self.freshSuite()
    suite.set("duckEverything", forKey: "otherAudioWhileDictating")
    #expect(SettingsManager(defaults: suite).otherAudioWhileDictating == .nothing)
  }

  @Test("the other-audio picker order is Nothing, Turn down, Mute, Pause music")
  func otherAudioCatalogOrder() {
    #expect(
      OtherAudioWhileDictating.allCases.map(\.rawValue)
        == ["nothing", "turnDown", "mute", "pauseMusic"])
  }

  #if DEBUG
    // AFM adapter PoC dev knob — a per-build contract: writes to .standard (not
    // the injected store) and stays out of the unified key set. DEBUG-gated
    // because the property only exists in DEBUG builds.
    @Test("devAdapterPolishEnabled writes to .standard and stays out of unified defaults")
    func devAdapterStaysPerBuild() {
      let suite = Self.freshSuite()
      let settings = SettingsManager(defaults: suite)
      settings.devAdapterPolishEnabled = false
      // The per-build knob must NOT land in the injected (shared) suite.
      #expect(suite.object(forKey: "devAdapterPolishEnabled") == nil)
      #expect(UserDefaults.standard.object(forKey: "devAdapterPolishEnabled") as? Bool == false)
      // And it must never join the unified key set.
      #expect(Set(SettingsManager.unifiedDefaultsKeys).contains("devAdapterPolishEnabled") == false)
      UserDefaults.standard.removeObject(forKey: "devAdapterPolishEnabled")  // cleanup
    }
  #endif

  // MARK: - lastLLMProvider (#1285 AI Polish on/off toggle memory)

  @Test("lastLLMProvider persists to the injected store and is in the unified key set")
  func lastLLMProviderPersists() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    settings.llmProvider = .openAI
    #expect(suite.string(forKey: "lastLLMProvider") == LLMProvider.openAI.rawValue)
    // Reload from the same store → the remembered engine survives.
    #expect(SettingsManager(defaults: suite).lastLLMProvider == .openAI)
    #expect(SettingsManager.unifiedDefaultsKeys.contains("lastLLMProvider"))
  }

  @Test("fresh install seeds lastLLMProvider to the default engine and writes it through")
  func lastLLMProviderFreshSeed() {
    let suite = Self.freshSuite()
    let settings = SettingsManager(defaults: suite)
    // #4528 D1: the fresh-install engine is the Setup recommendation (EG-1), and the remembered
    // engine is seeded from it, as it is from any resolved provider.
    #expect(settings.lastLLMProvider == settings.llmProvider)
    #expect(settings.lastLLMProvider == .egOne)
    // Write-through: init must persist the seed even though didSet does not fire
    // on init assignment (the upgrade-toggle-off-then-quit data-loss guard).
    #expect(suite.string(forKey: "lastLLMProvider") == LLMProvider.egOne.rawValue)
  }

  // MARK: - Migration (effective-state, dev-store sentinel)

  @Test("dev migration copies explicit values, clears stale shared, sets dev sentinel")
  func migrationEffectiveState() {
    let dev = Self.freshSuite()
    let shared = Self.freshSuite()
    // dev explicitly chose a record key; shared holds a STALE value dev never set.
    dev.set(99, forKey: "toggleKeyCode")
    shared.set(100, forKey: "emojiFormatterEnabled")  // stale-only-in-shared (the F8-class ghost)

    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)

    // explicit dev value carried over:
    #expect(shared.object(forKey: "toggleKeyCode") as? Int == 99)
    // stale shared value (absent in dev) cleared so the canonical default re-applies:
    #expect(shared.object(forKey: "emojiFormatterEnabled") == nil)
    // sentinel lives in the DEV store, not shared:
    #expect(dev.bool(forKey: SettingsDefaultsMigration.devSentinelKey) == true)
    #expect(shared.object(forKey: SettingsDefaultsMigration.devSentinelKey) == nil)
  }

  @Test("release build is a no-op (no writes, no sentinel)")
  func migrationReleaseNoOp() {
    let dev = Self.freshSuite()
    let shared = Self.freshSuite()
    dev.set(99, forKey: "toggleKeyCode")

    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app", devStore: dev, shared: shared)

    #expect(shared.object(forKey: "toggleKeyCode") == nil)
    #expect(dev.bool(forKey: SettingsDefaultsMigration.devSentinelKey) == false)
  }

  @Test("idempotent: second run with sentinel set is a no-op")
  func migrationIdempotent() {
    let dev = Self.freshSuite()
    let shared = Self.freshSuite()
    dev.set(99, forKey: "toggleKeyCode")
    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)
    // Change dev AFTER first migration; second run must not re-copy.
    dev.set(55, forKey: "toggleKeyCode")
    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)
    #expect(shared.object(forKey: "toggleKeyCode") as? Int == 99)  // not 55
  }

  @Test("dev-store sentinel survives a shared-store wipe (no resurrection)")
  func sentinelSurvivesSharedWipe() {
    let dev = Self.freshSuite()
    let shared = Self.freshSuite()
    dev.set(99, forKey: "toggleKeyCode")
    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)
    // Simulate `defaults delete com.enviouswispr.app` (wipe the shared store).
    shared.removeObject(forKey: "toggleKeyCode")
    // Next dev launch: sentinel is in the DEV store (untouched), so NO re-copy.
    SettingsDefaultsMigration.migrateIfNeeded(
      bundleID: "com.enviouswispr.app.dev", devStore: dev, shared: shared)
    #expect(shared.object(forKey: "toggleKeyCode") == nil)  // stale dev value NOT resurrected
  }

  // MARK: - #1987 Globe key guidance claim

  /// A separate installation is unaffected by another store's claim. Without this,
  /// a claim keyed on something process-wide rather than on the defaults store
  /// would pass every other test in this file.
  @Test("A fresh store gets its own claim")
  func guidanceClaimIsPerStore() {
    let suiteA = TestDefaults.suite("GlobeClaimA-\(UUID().uuidString)")!
    let suiteB = TestDefaults.suite("GlobeClaimB-\(UUID().uuidString)")!
    #expect(
      SettingsManager(defaults: suiteA).claimGlobeKeyGuidancePresentation(
        for: ModifierKeyCodes.globe))
    #expect(
      SettingsManager(defaults: suiteB).claimGlobeKeyGuidancePresentation(
        for: ModifierKeyCodes.globe))
  }

  /// The claim must survive a relaunch, or the explanation reappears forever.
  @Test("The claim persists across a new SettingsManager on the same store")
  func guidanceClaimPersists() {
    let suite = TestDefaults.suite("GlobeClaimPersist-\(UUID().uuidString)")!
    #expect(
      SettingsManager(defaults: suite).claimGlobeKeyGuidancePresentation(
        for: ModifierKeyCodes.globe))
    // A second manager over the same store is what a relaunch looks like.
    #expect(
      !SettingsManager(defaults: suite).claimGlobeKeyGuidancePresentation(
        for: ModifierKeyCodes.globe))
  }

  /// Binding a non-Globe key must NOT consume the claim, or a user who picks Right
  /// Option first would never see the explanation when they later choose Globe.
  @Test("A non-Globe bind does not consume the claim")
  func nonGlobeBindDoesNotConsumeTheClaim() {
    let suite = TestDefaults.suite("GlobeClaimOther-\(UUID().uuidString)")!
    let settings = SettingsManager(defaults: suite)

    #expect(!settings.claimGlobeKeyGuidancePresentation(for: ModifierKeyCodes.rightOption))
    #expect(!settings.claimGlobeKeyGuidancePresentation(for: 0))
    // The claim is still available.
    #expect(settings.claimGlobeKeyGuidancePresentation(for: ModifierKeyCodes.globe))
  }

  /// Two separate claims, because asserting only the first leaves the gap that
  /// prompted this test: the list could name one key while the claim wrote another,
  /// and the claim would silently fall outside build unification. Reading the store
  /// after a real claim ties the registered name to the key actually persisted.
  ///
  /// The production constant is `private`, so this asserts the literal deliberately.
  /// That is the point: the string is what survives an app update, and changing it
  /// re-shows the explanation to every existing user.
  @Test("The key the claim actually writes is the one registered for unification")
  func claimKeyIsRegisteredAndIsTheKeyWritten() {
    #expect(SettingsManager.unifiedDefaultsKeys.contains("hasClaimedGlobeKeyGuidance"))

    let suite = TestDefaults.suite("GlobeClaimKeyName-\(UUID().uuidString)")!
    #expect(suite.object(forKey: "hasClaimedGlobeKeyGuidance") == nil)
    #expect(
      SettingsManager(defaults: suite).claimGlobeKeyGuidancePresentation(
        for: ModifierKeyCodes.globe))
    #expect(suite.bool(forKey: "hasClaimedGlobeKeyGuidance"))
  }

  // MARK: - Domain routing by bundle (#4596)

  // Pure decision, no preference writes: only the dev build opens the shared production domain
  // by name; Release uses its own (identical) standard domain; every other bundle stays on its
  // own standard domain, so a test runner or a renamed measurement copy never touches the
  // production preferences.
  @Test(
    "only the dev bundle opens the shared domain by name",
    arguments: [
      ("com.enviouswispr.app.dev", "com.enviouswispr.app"),
      ("com.enviouswispr.app", nil),
      ("com.enviouswispr.app.historyspeed", nil),
      ("com.apple.dt.xctest.tool", nil),
    ] as [(String, String?)])
  func domainRouting(bundle: String, expected: String?) {
    #expect(SettingsDefaults.domainName(forBundle: bundle) == expected)
  }

  @Test("a process without a bundle identifier stays on its standard domain")
  func domainRoutingWithoutBundle() {
    #expect(SettingsDefaults.domainName(forBundle: nil) == nil)
  }
}
