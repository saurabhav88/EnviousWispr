import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices

/// #3142: Settings shell and everyday-control copy that is localized where it is authored keeps its
/// English bytes. Expected strings were taken from the pre-localization source, not from the code
/// under test. Unit tests run outside the app bundle, so they read English.
@Suite("Settings shell English", .tags(.productOutcome))
struct SettingsShellEnglishTests {

  @Test("every Settings page keeps its sidebar name")
  func pages() {
    #expect(SettingsPage.history.label == "History")
    #expect(SettingsPage.appSettings.label == "App Settings")
    #expect(SettingsPage.history.group == nil)
    #expect(SettingsPage.meetings.label == "EnviousMeet")
    #expect(SettingsPage.dictation.label == "Dictation Settings")
    #expect(SettingsPage.transcribeFile.label == "Transcribe a File")
    #expect(SettingsPage.keybinds.label == "Keybinds")
    #expect(SettingsPage.aiPolish.label == "AI Polish")
    #expect(SettingsPage.dictionary.label == "Dictionary")
    #expect(SettingsPage.snippets.label == "Snippets")
    // #3385: the per-page description lines went with the page headers (tracker A5);
    // Dictionary's moved to its Enable row's "?" (`dictionaryEnableRow`).
    #expect(SettingsGroup.allCases.map(\.rawValue) == ["RECORD", "PROCESS", "SYSTEM"])
    #expect(SettingsGroup.allCases.map(\.heading) == SettingsGroup.allCases.map(\.rawValue))
    #expect(SettingsGroup.record.sections == [.dictation, .keybinds, .transcribeFile, .meetings])
    #expect(SettingsGroup.process.sections == [.aiPolish, .dictionary, .snippets])
    #if DEBUG
      #expect(SettingsGroup.system.sections == [.appSettings, .diagnostics])
    #else
      #expect(SettingsGroup.system.sections == [.appSettings])
    #endif
  }

  /// #3385: the six Dictation Settings tabs, in order, with the founder's 2026-10-02 names.
  @Test("the Dictation Settings tabs keep their names and order")
  func dictationTabs() {
    #expect(
      DictationTab.allCases.map { String(localized: $0.label) } == [
        "Engine", "Microphone", "Live Preview", "Recording Pill", "Chimes", "Clipboard",
      ])
    #expect(SettingsCopy.notSelectedValue == "Not selected")
  }

  @Test("App Settings tabs keep their names and order")
  func appTabs() {
    #expect(
      AppSettingsTab.allCases.map { String(localized: $0.label) }
        == ["Appearance", "Permissions", "Privacy", "Recordings", "Licenses"])
    #expect(
      AppSettingsTab.allCases.map(\.icon)
        == ["circle.lefthalf.filled", "hand.raised", "lock.shield", "waveform", "doc.text"])
  }

  /// #3385: the Enable Dictionary row (on Your Words since founder 2026-12-07). The "?" keeps
  /// the sentence the page header showed under "Dictionary", typed here from the pre-#3385 source.
  @Test("the Enable Dictionary row keeps its approved English")
  func dictionaryEnableRow() {
    typealias Copy = SettingsShellCopy.Dictionary
    #expect(String(localized: Copy.enableTitle) == "Enable Dictionary")
    #expect(
      String(localized: Copy.enableHelp) == "Improve recognition with your words and vocabulary.")
  }

  /// #3385: a sidebar row says whether it is selected AND what is running there, from one
  /// activity value, so a Dictionary dot is never announced as a file import.
  @Test("a sidebar row's spoken value covers all six states")
  func sidebarValues() {
    typealias Copy = SettingsShellCopy
    let cases: [(Bool, Copy.SidebarActivity, String)] = [
      (false, .none, "Not selected"),
      (true, .none, "Selected"),
      (false, .dictionaryEnrichment, "Not selected. Dictionary enrichment in progress"),
      (true, .dictionaryEnrichment, "Selected. Dictionary enrichment in progress"),
      (false, .fileImport, "Not selected. Importing in progress"),
      (true, .fileImport, "Selected. Importing in progress"),
    ]
    for (selected, activity, english) in cases {
      #expect(Copy.sidebarValue(isSelected: selected, activity: activity) == english)
    }
  }

  @Test("the shared notices and the spoken selected value keep their English")
  func sharedCopy() {
    #expect(SettingsCopy.frozenPerRecording == "Changes apply to the next recording")
    #expect(SettingsCopy.selectedValue == "Selected")
  }

  @Test("media-during-dictation choices keep their English")
  func mediaDuringDictation() {
    #expect(
      OtherAudioSettingsPanel.footnote(for: .nothing)
        == "Music and other audio keep playing as they are.")
    #expect(
      OtherAudioSettingsPanel.footnote(for: .turnDown)
        == "Lowers what plays through your current speakers or headphones to about half while you dictate, then puts it back. If you change the volume during a take, your new level stays."
    )
    #expect(
      OtherAudioSettingsPanel.footnote(for: .mute)
        == "Silences your current speakers or headphones while you dictate, including calls and spoken feedback, then puts the volume back. If you change the volume during a take, your new level stays."
    )
    #expect(
      OtherAudioSettingsPanel.footnote(for: .pauseMusic)
        == "Pauses whatever is playing (music, a video, a podcast), then resumes it when you stop. If you switch to something else during a take, what we paused stays paused."
    )
    #expect(
      OtherAudioSettingsPanel.pauseAnythingUnavailableNote
        == "On this Mac only Music and Spotify can be paused. macOS may ask for permission the first time; a take that needs permission is not paused."
    )
  }

  /// #3385: each Microphone row gains one short line; its full explanation moves behind "?"
  /// with the English it had before. Expected strings typed from the pre-#3385 source.
  @Test("Microphone rows keep their explanations and gain a short line")
  func microphoneRowCopy() {
    typealias Copy = DictationSettingsCopy.Microphone
    #expect(String(localized: Copy.sectionHeading) == "INPUT & BEHAVIOR")
    #expect(String(localized: Copy.inputDeviceTitle) == "Input device")
    #expect(
      String(localized: Copy.inputDeviceShort) == "Choose the microphone used for recording.")
    #expect(
      String(localized: Copy.inputDeviceHelp)
        == "Select which microphone to use for recording. \"Auto\" follows the input device selected in macOS. If that device turns out not to be a real microphone, recording uses an available microphone instead."
    )
    #expect(String(localized: Copy.mediaTitle) == "Media during dictation")
    #expect(
      String(localized: Copy.mediaShort) == "What music and video do while you dictate.")
    #expect(String(localized: Copy.readinessTitle) == "Microphone readiness")
    #expect(
      String(localized: Copy.readinessShort) == "How long the mic stays ready after recording.")
    #expect(
      String(localized: Copy.readinessHelp)
        == "Keeps the microphone ready for a short time after dictation, so your next recording starts instantly and catches your first words. While it is ready, macOS may show its microphone indicator and your Mac uses a little more power. Always keeps it ready between every recording."
    )
    #expect(
      String(localized: Copy.readinessBenefit)
        == "A ready microphone starts your next recording instantly.")
    #expect(
      String(localized: Copy.silentMicNoStop) == "The warning does not stop your recording.")
    // #3385 chunk 5: the socket and Bluetooth rows.
    #expect(
      String(localized: Copy.socketShort) == "Choose the socket your microphone is plugged into.")
    #expect(
      String(localized: Copy.socketHelp)
        == "Pick the input your microphone uses. The choice is remembered for this device.")
    #expect(
      String(localized: Copy.bluetoothShort)
        == "Keeping your mic ready reduces Bluetooth startup delay.")
    #expect(
      String(localized: Copy.bluetoothTipsShort) == "Show the Bluetooth reminder once per launch.")
    #expect(
      String(localized: Copy.bluetoothTipsHelp)
        == "Shows the reminder popover once per launch. This guide always stays.")
    #expect(String(localized: InputSocketCopy.labelResource) == "Mic is on")
    for short in [
      Copy.inputDeviceShort, Copy.mediaShort, Copy.readinessShort, Copy.socketShort,
      Copy.bluetoothShort, Copy.bluetoothTipsShort,
    ] {
      #expect(String(localized: short).count <= 60)
    }
  }

  @Test("the Globe key tip keeps its English")
  func globeKeyTip() {
    #expect(GlobeKeyCopy.title == "Free up the Globe key")
    #expect(
      GlobeKeyCopy.body
        == "macOS may already use the Globe key to switch keyboard languages, open the emoji picker, or start its own dictation. If that happens while you dictate, you can turn it off:"
    )
    #expect(
      GlobeKeyCopy.reassurance
        == "Your Globe key is set as your dictation keybind either way. This only stops macOS doing its own thing at the same time."
    )
    #expect(GlobeKeyCopy.dismissButton == "Got it")
    #expect(GlobeKeyCopy.accessibilityLabel == "Free up the Globe key. Setup tip.")
    #expect(
      GlobeKeyCopy.steps == [
        "Open System Settings, then Keyboard", "Click the \"Press 🌐 key to\" menu",
        "Choose \"Do Nothing\"",
      ])
  }

  /// The old warning spliced a keybind name into a frame; each role now has its own sentence. The
  /// oracle rebuilds the OLD composition from the names that frame used, typed out here, so the
  /// English must match it byte for byte.
  @Test("each keybind conflict warning is the sentence the old frame produced")
  func keybindConflicts() {
    let names: [ShortcutRole: String] = [
      .record: "the recording keybind", .cancel: "the cancel keybind",
      .recordUnpolished: "Record without AI Polish", .recordTranslated: "Record and translate",
      .quickAdd: "the add-a-word keybind", .pasteLast: "Paste last dictation",
      .copyLast: "Copy last dictation",
      .toggleMeeting: "Start / stop meeting",
    ]
    #expect(Set(names.keys) == Set(ShortcutRole.allCases))
    for role in ShortcutRole.allCases {
      let who = names[role] ?? "missing"
      let expected =
        role == .cancel
        ? "Works only when you are not recording: \(who) (Right ⌘) uses these keys while you record."
        : "Not active: \(who) (Right ⌘) uses these keys. Choose another."
      #expect(KeybindConflictCopy.notActive(taker: role, keys: "Right ⌘") == expected, "\(role)")
    }
  }

  @Test("the input socket control keeps its English")
  func inputSocket() {
    #expect(String(localized: InputSocketCopy.labelResource) == "Mic is on")
    #expect(InputSocketCopy.optionLabel(index: 0) == "Input 1")
    #expect(InputSocketCopy.helper(deviceName: "Studio") == "Remembered for Studio.")
  }

  /// #5005: the Record and translate row, its language line, the greyed reason and the History
  /// banner, plus the keybind's capture, conflict and refusal sentences. English typed out here;
  /// German, Spanish and French must each have a translated catalog entry, and no new copy may
  /// carry an em or en dash.
  static let recordTranslateEnglish: [String] = [
    "Record and translate",
    "Optional. Translates one dictation into the language you choose.",
    "Starts and stops dictation using your Recording mode above, then translates that dictation into the language you choose. Needs a cloud AI model in AI Polish. The key does nothing until then. Very short dictations stay in the spoken language. Leave unset if you do not need it.",
    "Translate into",
    "To turn this on, choose a cloud model in [AI Polish](enviouswispr://settings/ai-polish).",
    "Change translation language, %@",
    "Translation moved to Keybinds",
    "Your normal record key no longer translates. To translate one dictation, set a key for Record and translate in Keybinds. Your language, %@, is already chosen.",
    "Open Keybinds",
    "Record and translate keybind",
    "Not active: Record and translate (%@) uses these keys. Choose another.",
    "Record and translate (%@) isn't working. macOS says this key combination is already taken. Choose another.",
    "Already used by Record and translate. Choose another.",
    "Clashes with Record and translate: one needs a key the other uses on its own.",
  ]

  @Test("Record and translate copy keeps its English and has German, Spanish and French")
  func recordTranslateCopy() throws {
    #expect(
      String(localized: KeybindsSettingsCopy.recordTranslatedTitle)
        == Self.recordTranslateEnglish[0])
    #expect(
      String(localized: KeybindsSettingsCopy.recordTranslatedShort)
        == Self.recordTranslateEnglish[1])
    #expect(
      String(localized: KeybindsSettingsCopy.recordTranslatedHelp) == Self.recordTranslateEnglish[2]
    )
    #expect(
      String(localized: KeybindsSettingsCopy.translateIntoLabel) == Self.recordTranslateEnglish[3])
    #expect(
      String(localized: KeybindsSettingsCopy.translateUnavailable) == Self.recordTranslateEnglish[4]
    )
    #expect(
      KeybindsSettingsCopy.changeTranslateLanguage("Spanish")
        == "Change translation language, Spanish")
    #expect(String(localized: KeybindsSettingsCopy.translateIntoChange) == "Change")
    let url = RepoRoot.sourceURL("Sources/EnviousWispr/Resources/Localizable.xcstrings")
    let catalog = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let strings = try #require(catalog["strings"] as? [String: Any])
    #expect(strings.count > 1000, "positive control: the catalog was read")
    for key in Self.recordTranslateEnglish {
      #expect(!key.contains("\u{2014}") && !key.contains("\u{2013}"), "dash in \(key)")
      let entry = strings[key] as? [String: Any]
      let localizations = entry?["localizations"] as? [String: Any]
      for language in ["de", "es", "fr"] {
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        let value = unit?["value"] as? String ?? ""
        #expect(unit?["state"] as? String == "translated" && !value.isEmpty, "\(language): \(key)")
        #expect(
          !value.contains("\u{2014}") && !value.contains("\u{2013}"), "dash in \(language): \(key)")
        #expect(
          key.contains("%@") == value.contains("%@"), "placeholder lost in \(language): \(key)")
        if key == Self.recordTranslateEnglish[4] {
          // The link target survives translation: exactly one link, to the AI Polish page.
          #expect(
            value.contains("(enviouswispr://settings/ai-polish)"), "link target lost in \(language)"
          )
          let parsed = try? AttributedString(markdown: value)
          let links = parsed?.runs.compactMap(\.link) ?? []
          #expect(
            links.map(\.absoluteString) == ["enviouswispr://settings/ai-polish"],
            "\(language): \(value)")
        }
      }
    }
    // The removed AI Polish picker's strings left the catalog with it.
    for gone in ["Dictation output language", "Same as spoken"] {
      #expect(strings[gone] == nil, "\(gone) is still in the catalog")
    }
  }
}
