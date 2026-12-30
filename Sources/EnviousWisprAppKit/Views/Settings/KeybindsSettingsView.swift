import AppKit
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// Single visibility predicate shared by `KeybindsSettingsView` and `SettingsMap` (#5060).
@MainActor
enum KeybindsSettingsVisibility {
  enum StickyTapNote: Equatable {
    case suggestEnable
    case needsToggleMode
    case needsBareOptionOrControl
    case stickyKeysCurrentlyOff
  }

  static func showsStickyKeysTap(settings: SettingsManager, stickyKeysOn: Bool) -> Bool {
    settings.stickyKeysModifierTap
      || (stickyKeysOn
        && settings.recordingMode == .toggle
        && StickyKeysModifierPolicy.isSupportedBareModifier(settings.shortcutBindings.record))
  }

  static func stickyTapNote(settings: SettingsManager, stickyKeysOn: Bool) -> StickyTapNote? {
    if !settings.stickyKeysModifierTap {
      return stickyKeysOn ? .suggestEnable : nil
    }
    if settings.recordingMode != .toggle {
      return .needsToggleMode
    }
    if !StickyKeysModifierPolicy.isSupportedBareModifier(settings.shortcutBindings.record) {
      return .needsBareOptionOrControl
    }
    return stickyKeysOn ? nil : .stickyKeysCurrentlyOff
  }
}

/// Two compact sections; shortcut persistence and capture remain with their existing owners.
struct KeybindsSettingsView: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(DictationRuntime.self) private var dictationRuntime
  private let stickyKeysReader: @Sendable () -> Bool
  @State private var stickyKeysOn: Bool

  init(stickyKeysReader: @escaping @Sendable () -> Bool = { StickyKeysStatus.isOn }) {
    self.stickyKeysReader = stickyKeysReader
    self._stickyKeysOn = State(initialValue: stickyKeysReader())
  }

  var body: some View {
    @Bindable var settings = settings
    SettingsContentView {
      SettingsSectionHeading(map: .id(.sectionKeybindsRecording))
      BrandedSection {
        BrandedRow {
          SettingsRow(
            map: .id(.recordingMode),
            icon: "hand.tap"
          ) {
            // Only armed roles: an ineligible Record and translate key is not live (#5005).
            RecordingModeHelpPanel(
              isPushToTalk: settings.isPushToTalk,
              bindings: settings.shortcutBindings.active(
                recordTranslatedEligible: dictationRuntime.recordTranslatedEligible))
          } control: {
            BrandedSegmentedPicker(
              options: SettingsChoicePresentation.recordingMode.map(\.pickerOption),
              selection: $settings.recordingMode
            )
            // As wide as the keybind fields below, two equal halves (founder, 2026-10-03).
            .frame(width: HotkeyRecorderView.Style.prominent.fieldWidth)
            // A group, so each option keeps its own name for VoiceOver; a label on the
            // picker itself replaced every option's name with this one.
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(KeybindsSettingsCopy.modeTitle))
          }
          // One line on this page: the Start / stop recording row names the mode and the key.
          .hidesShortLine()
        }
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.recordKeybind), icon: "mic",
            help: KeybindsSettingsCopy.recordHelp,
            role: .record
          )
        }
        if KeybindsSettingsVisibility.showsStickyKeysTap(
          settings: settings, stickyKeysOn: stickyKeysOn)
        {
          BrandedRow {
            SettingsRow(
              map: .id(.stickyKeysRecordTap),
              icon: "accessibility",
              help: KeybindsSettingsCopy.stickyTapHelp
            ) {
              Toggle("", isOn: $settings.stickyKeysModifierTap)
                .labelsHidden()
                .toggleStyle(BrandedToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(KeybindsSettingsCopy.stickyTapTitle))
            }
            .rowStatus {
              if let note = KeybindsSettingsVisibility.stickyTapNote(
                settings: settings, stickyKeysOn: stickyKeysOn)
              {
                StickyKeysTapStatusLine(note: note)
              }
            }
          }
        }
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.recordUnpolishedKeybind), icon: "waveform",
            help: KeybindsSettingsCopy.recordUnpolishedHelp,
            role: .recordUnpolished
          )
        }
        BrandedRow {
          // #5374: while the selected AI Polish model cannot translate, the row shows only its
          // note; the key field and language line appear once it can (#5005 §3.9 eligibility).
          KeybindSettingsRow(
            map: .id(.recordTranslatedKeybind), icon: "character.bubble",
            help: KeybindsSettingsCopy.recordTranslatedHelp,
            role: .recordTranslated
          )
        }
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.cancelKeybind), icon: "xmark",
            help: KeybindsSettingsCopy.cancelHelp,
            role: .cancel
          )
        }
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.escapeRecovery),
            icon: "arrow.uturn.backward",
            help: KeybindsSettingsCopy.recoveryHelp
          ) {
            Toggle("", isOn: $settings.escapeRecoveryEnabled)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(KeybindsSettingsCopy.recoveryTitle))
          }
        }
      }
      SettingsSectionHeading(map: .id(.sectionKeybindsShortcuts))
      BrandedSection {
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.quickAddKeybind), icon: "character.book.closed",
            help: KeybindsSettingsCopy.addHelp,
            role: .quickAdd
          )
        }
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.pasteLastKeybind), icon: "clipboard",
            help: KeybindsSettingsCopy.pasteHelp,
            role: .pasteLast
          )
        }
        BrandedRow {
          KeybindSettingsRow(
            map: .id(.copyLastKeybind), icon: "doc.on.doc",
            help: KeybindsSettingsCopy.copyHelp,
            role: .copyLast
          )
        }
        BrandedRow(showDivider: false) {
          KeybindSettingsRow(
            map: .id(.toggleMeetingKeybind), icon: "record.circle",
            help: KeybindsSettingsCopy.toggleMeetingHelp,
            role: .toggleMeeting
          )
        }
      }
    }
    .environment(\.settingsPR1Density, true)
    .onAppear { stickyKeysOn = stickyKeysReader() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      stickyKeysOn = stickyKeysReader()
    }
    .onReceive(
      DistributedNotificationCenter.default().publisher(
        for: Notification.Name("UniversalAccessDomainChangedNotification"))
    ) { _ in
      stickyKeysOn = stickyKeysReader()
    }
  }
}

private struct StickyKeysTapStatusLine: View {
  let note: KeybindsSettingsVisibility.StickyTapNote

  var body: some View {
    switch note {
    case .suggestEnable:
      Text(KeybindsSettingsCopy.stickyTapSuggestEnable)
        .font(.stRowHelper).foregroundStyle(.stAccent)
        .fixedSize(horizontal: false, vertical: true)
    case .needsToggleMode:
      Text(KeybindsSettingsCopy.stickyTapNeedsToggle)
        .font(.stRowHelper).foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    case .needsBareOptionOrControl:
      Text(KeybindsSettingsCopy.stickyTapNeedsBareModifier)
        .font(.stRowHelper).foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    case .stickyKeysCurrentlyOff:
      Text(KeybindsSettingsCopy.stickyTapStickyKeysOff)
        .font(.stRowHelper).foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// Localized copy shared by the page and its row help.
enum KeybindsSettingsCopy {
  static let modeTitle: LocalizedStringResource = "Recording mode"
  static let modeShort: LocalizedStringResource =
    "Hold to talk, or press once to start and again to stop."
  static let recordTitle: LocalizedStringResource = "Start / stop recording"
  static let recordShort: LocalizedStringResource = "Click Change to choose the keys you use."
  static let recordHelp: LocalizedStringResource = "This keybind starts and stops recording."
  static let stickyTapTitle: LocalizedStringResource = "Sticky Keys: one tap starts and stops"
  static let stickyTapShort: LocalizedStringResource =
    "Use a single Option or Control key in Toggle mode with macOS Sticky Keys."
  static let stickyTapHelp: LocalizedStringResource =
    "Lets a bare Option or Control key work with macOS Sticky Keys when Recording mode is Toggle and Start / stop recording is set to Option or Control. While this switch is on, both the left and right keys of that modifier act as your recording key, so another shortcut on the opposite side becomes inactive. If Option or Control was already latched or locked before EnviousWispr started listening, tap it once or twice to clear it first."
  static let stickyTapSuggestEnable: LocalizedStringResource =
    "macOS Sticky Keys is on. Turn this on so one tap starts and stops recording."
  static let stickyTapNeedsToggle: LocalizedStringResource =
    "Standing by: switch Recording mode above to Toggle to use this."
  static let stickyTapNeedsBareModifier: LocalizedStringResource =
    "Standing by: set Start / stop recording above to a single Option or Control key to use this."
  static let stickyTapStickyKeysOff: LocalizedStringResource =
    "macOS Sticky Keys is currently off. Both sides of your recording key still start and stop recording while this switch is on."
  static let recordUnpolishedTitle: LocalizedStringResource = "Record without AI Polish"
  static let recordUnpolishedShort: LocalizedStringResource =
    "Optional. Skips AI Polish for one dictation."
  static let recordUnpolishedHelp: LocalizedStringResource =
    "Starts and stops dictation using your Recording mode above, skipping AI Polish and AI translation for that take. Filler removal, custom words, and formatting still run. Leave unset if you do not need a second keybind."
  static let recordTranslatedTitle: LocalizedStringResource = "Record and translate"
  static let recordTranslatedShort: LocalizedStringResource =
    "Optional. Translates one dictation into the language you choose."
  static let recordTranslatedHelp: LocalizedStringResource =
    "Starts and stops dictation using your Recording mode above, then translates that dictation into the language you choose. Needs a cloud AI model in AI Polish. The key does nothing until then. Very short dictations stay in the spoken language. Leave unset if you do not need it."
  static let translateIntoLabel = LocalizedStringResource(
    "Translate into",
    comment:
      "Keybinds, Record and translate: the label before the chosen language, and the title of the language window."
  )
  static let translateIntoChange = LocalizedStringResource(
    "Change", comment: "Settings: button that opens the other choices for a setting.")
  /// The greyed row's reason, as Markdown: "AI Polish" is an inline link to that Settings page.
  static let translateUnavailable = LocalizedStringResource(
    "To turn this on, choose a cloud model in [AI Polish](enviouswispr://settings/ai-polish).",
    comment:
      "Keybinds, Record and translate: why the keybind is greyed out. Markdown: keep the link target in parentheses exactly as written and translate only the words in square brackets, which are the name of a Settings page."
  )
  static func changeTranslateLanguage(_ language: String) -> String {
    String(
      localized: "Change translation language, \(language)",
      comment:
        "Keybinds, Record and translate, VoiceOver: the button that opens the language window. %@ is the chosen language, such as Spanish."
    )
  }
  static let toggleMeetingTitle: LocalizedStringResource = "Start / stop meeting"
  static let toggleMeetingShort: LocalizedStringResource =
    "Optional. Starts or stops EnviousMeet recording from any app."
  static let toggleMeetingHelp: LocalizedStringResource =
    "Starts or stops an EnviousMeet recording from any app when call detection misses a meeting. Leave unset if you do not need it."
  static let cancelTitle: LocalizedStringResource = "Cancel recording"
  static let cancelShort: LocalizedStringResource = "Cancels the current recording."
  // The setting is frozen at recording start, so the help never tracks the live toggle.
  static let cancelHelp: LocalizedStringResource =
    "Press to cancel the current recording. Escape Recovery below applies from the next recording you start."
  static let recoveryTitle: LocalizedStringResource = "Escape Recovery"
  static let recoveryShort: LocalizedStringResource =
    "Keeps cancelled dictations in History for 24 hours."
  // Preserve the full disclosure: configurable cancel key, processing, API use and retention.
  static let recoveryHelp: LocalizedStringResource = """
    When you use your cancel keybind, Escape by default, EnviousWispr keeps the \
    dictation instead of discarding it. It finishes transcribing and polishing, then \
    offers to paste it. Another recording cannot start until that finishes, the same \
    as after any dictation. AI polish runs as usual, which uses your own API key or \
    ChatGPT plan when configured. The audio is deleted once the text is saved; the text stays in \
    History for 24 hours unless you Keep it. The Cancel button still discards \
    immediately.
    """
  static let addTitle: LocalizedStringResource = "Add selected word to Dictionary"
  static let addShort: LocalizedStringResource = "Select a misheard word, then press these keys."
  static let addHelp: LocalizedStringResource =
    "Select a misheard word anywhere, then press this to add it to Your Words. Terminal windows do not share their selection, so it will not work there."
  static let pasteTitle: LocalizedStringResource = "Paste last dictation"
  static let pasteShort: LocalizedStringResource = "Pastes your last dictation."
  static let pasteHelp: LocalizedStringResource = "Paste the last thing you dictated"
  static let copyTitle: LocalizedStringResource = "Copy last dictation"
  static let copyShort: LocalizedStringResource = "Copies your last dictation."
  static let copyHelp: LocalizedStringResource = "Copy the last thing you dictated"
}

/// Role owns Reset defaults; warnings remain visible below the short line.
private struct KeybindSettingsRow: View {
  /// The row's Settings Map identity; its title comes from the map node (#3482).
  let map: SettingsMapRef
  let icon: String
  let help: LocalizedStringResource
  /// Which shortcut this row edits, and so which two stored fields (`ShortcutSettings`). **The row derives its Reset default from this rather than being
  /// handed one**, so no call site has a default to get wrong.
  ///
  /// Three review rounds found the same defect one member at a time — a hard-coded number, then the
  /// same number surviving in a full-line comment, then in a trailing one — because a guard over
  /// source text is a DESCRIPTION of a set and the next counterexample always exists.
  ///
  /// Precisely what this buys, since "unwriteable" would be an overclaim: a literal is still
  /// writeable HERE, in the two accessors below. What is gone is a literal at each of three CALL
  /// SITES, where it applies to one row, reads as ordinary, and drifts alone. One here would apply
  /// to every row at once, which is the difference between a quiet wrong default and an obvious one.
  let role: ShortcutRole

  @Environment(SettingsManager.self) private var settings
  @Environment(DictationRuntime.self) private var dictationRuntime
  @State private var showGlobeGuidance = false
  @AccessibilityFocusState private var guidanceReturnFocus: Bool
  @FocusState private var recordingKeybindFocused: Bool

  /// The capture field's VoiceOver name, word for word as on main (founder, 2026-10-03).
  private var captureLabel: String {
    switch role {
    case .record: return String(localized: "Recording keybind")
    case .cancel: return String(localized: "Cancel keybind")
    case .recordUnpolished: return String(localized: "Record without AI Polish keybind")
    case .recordTranslated: return String(localized: "Record and translate keybind")
    case .quickAdd: return String(localized: "Add-a-word keybind")
    case .pasteLast: return String(localized: "Paste last dictation keybind")
    case .copyLast: return String(localized: "Copy last dictation keybind")
    case .toggleMeeting: return String(localized: "Start / stop meeting keybind")
    }
  }

  private var binding: Binding<ShortcutBinding> {
    Binding(
      get: { ShortcutSettings.binding(for: role, in: settings) },
      set: { ShortcutSettings.write($0, to: role, in: settings) })
  }

  private var defaultBinding: ShortcutBinding { role.defaultBinding }

  /// "Not active: the recording keybind (Right ⌘) uses these keys. Choose another."
  ///
  /// Cancel listens only while recording, so a row it displaces still works the rest of the time
  /// (registration gives the chord back when Cancel disarms); the sentence says exactly that.
  static func notActiveMessage(taker: ShortcutRole, bindings: ShortcutBindings) -> String {
    guard case .keyboard(let code, let modifiers) = bindings[taker] else { return "" }
    return KeybindConflictCopy.notActive(
      taker: taker,
      keys: KeySymbols.format(keyCode: code, modifiers: modifiers))
  }

  private func dismissGlobeGuidance() {
    showGlobeGuidance = false
    recordingKeybindFocused = true
    guidanceReturnFocus = true
  }

  /// The key field. Drawn only while `captureEnabled` is true (#5374); while it is false a search
  /// arrival lands on the row itself.
  private var recorder: some View {
    HotkeyRecorderView(
      binding: binding,
      defaultBinding: defaultBinding,
      label: captureLabel,
      style: .prominent,
      onBindingAccepted: { code, _ in
        if role.isRecordRole, settings.claimGlobeKeyGuidancePresentation(for: code) {
          showGlobeGuidance = true
        }
      },
      validate: { [role, settings] proposed in
        ShortcutSettings.refusal(assigning: proposed, to: role, in: settings)
      },
      keyboardFocus: $recordingKeybindFocused,
      accessibilityFocus: $guidanceReturnFocus
    )
    .frame(width: HotkeyRecorderView.Style.prominent.fieldWidth)
    // A search arrival lands in the recorder through the focus states it already owns.
    .settingsArrivalFocusControl(voiceOver: false, textEntry: true) {
      recordingKeybindFocused = true
      if NSWorkspace.shared.isVoiceOverEnabled { guidanceReturnFocus = true }
    }
    .popover(isPresented: $showGlobeGuidance, arrowEdge: .bottom) {
      GlobeGuidancePopover(onDismiss: dismissGlobeGuidance)
        .onExitCommand(perform: dismissGlobeGuidance)
        .sunlitPopoverBackground()
    }
  }

  /// Whether this row's key field can capture now: false only for Record and translate while the
  /// published eligibility is false (#5005 §3.9).
  private var captureEnabled: Bool {
    KeybindRowAvailability.captureEnabled(
      role: role, recordTranslatedEligible: dictationRuntime.recordTranslatedEligible)
  }

  var body: some View {
    SettingsRow(map: map, icon: icon, help: help) {
      VStack(alignment: .leading, spacing: DesignSpacing.lg) {
        // Leaving the view tree mid-capture ends the capture and resumes hotkeys (`onDisappear`).
        if captureEnabled { recorder }
        if role == .recordTranslated {
          // Mounted in both states so its language window survives an eligibility change.
          TranslateKeyLanguageAccessory(isEligible: captureEnabled)
        }
      }
    }
    // Start / stop recording: the key sentence REPLACES the row's usual line (controls item 11),
    // so the row reads one line. The map keeps the usual line for search.
    .stateShortLine(recordGuideLine)
    .rowStatus {
      // An ineligible Record and translate key is unarmed, so it displaces no other row (#5005).
      let armedBindings = settings.shortcutBindings.active(
        recordTranslatedEligible: dictationRuntime.recordTranslatedEligible)
      if let taker = ShortcutMatcher.displacingRole(of: role, in: armedBindings) {
        Text(Self.notActiveMessage(taker: taker, bindings: armedBindings))
          .font(.stRowHelper).foregroundStyle(.stAccent)
          .fixedSize(horizontal: false, vertical: true)
      } else if showsExternalConflict,
        case .keyboard(let code, let modifiers) = binding.wrappedValue
      {
        // Internal displacement cannot see Carbon's refusal of the saved chord.
        Text(
          ExternalConflictCopy.notWorking(
            role: role,
            keys: KeySymbols.format(keyCode: code, modifiers: modifiers))
        )
        .font(.stRowHelper).foregroundStyle(.stAccent)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// Another app refused this row's saved chord (Carbon), and the row is live enough to say so.
  /// The one place the row asks the service.
  private var showsExternalConflict: Bool {
    KeybindRowAvailability.showsExternalConflict(
      role: role, recordTranslatedEligible: dictationRuntime.recordTranslatedEligible,
      isCurrentBindingConflicted: dictationRuntime.isCurrentBindingConflicted(role))
  }

  /// The Start / stop recording row's one line: the ACTIVE mode and the real saved key, shown in
  /// place of the row's usual line. nil (the usual line) for other rows, a non-keyboard binding,
  /// or while a conflict message takes the status slot.
  private var recordGuideLine: String? {
    guard role == .record, case .keyboard(let code, let modifiers) = binding.wrappedValue else {
      return nil
    }
    let armedBindings = settings.shortcutBindings.active(
      recordTranslatedEligible: dictationRuntime.recordTranslatedEligible)
    if ShortcutMatcher.displacingRole(of: role, in: armedBindings) != nil { return nil }
    if showsExternalConflict { return nil }
    return RecordingGuideCopy.sentence(
      isPushToTalk: settings.isPushToTalk,
      keys: KeySymbols.format(keyCode: code, modifiers: modifiers))
  }
}

/// The one plain-language line under Start / stop recording: the ACTIVE recording mode and the
/// shortcut actually saved, e.g. "Hold Right ⌥ to record. Release to stop." One whole sentence per
/// mode so each language keeps its own grammar around the key name.
enum RecordingGuideCopy {
  static func sentence(isPushToTalk: Bool, keys: String) -> String {
    if isPushToTalk {
      return String(
        localized: "Hold \(keys) to record. Release to stop.",
        comment:
          "Keybinds, Start / stop recording: guidance in Push to Talk mode. %@ is the saved key combination, such as Right ⌥."
      )
    }
    return String(
      localized: "Press \(keys) to start recording. Press again to stop.",
      comment:
        "Keybinds, Start / stop recording: guidance in Toggle mode. %@ is the saved key combination, such as Right ⌥."
    )
  }
}

/// Which key fields can capture now (#5005 §3.9). Every row can, except Record and translate while
/// the published eligibility (`DictationRuntime.recordTranslatedEligible`, the value the hotkey
/// service arms on) is false. The view never recomputes eligibility from settings. Whether the key
/// field, the language line or the reason note shows is read from here (#5374).
enum KeybindRowAvailability {
  static func captureEnabled(role: ShortcutRole, recordTranslatedEligible: Bool) -> Bool {
    role != .recordTranslated || recordTranslatedEligible
  }

  /// Whether the Record and translate row shows its "choose a cloud model" note.
  static func showsTranslateUnavailableNote(recordTranslatedEligible: Bool) -> Bool {
    !captureEnabled(role: .recordTranslated, recordTranslatedEligible: recordTranslatedEligible)
  }

  /// Whether the row says macOS refused its saved chord ("taken by another app, choose another").
  /// Never while the field is greyed: an ineligible Record and translate key is not registered, so
  /// a refusal remembered from before is stale advice about a key that is not trying to work.
  /// Registration checks the chord again when the key comes back, and the row follows that answer.
  static func showsExternalConflict(
    role: ShortcutRole, recordTranslatedEligible: Bool, isCurrentBindingConflicted: Bool
  ) -> Bool {
    isCurrentBindingConflicted
      && captureEnabled(role: role, recordTranslatedEligible: recordTranslatedEligible)
  }
}

/// Everything the Record and translate accessory shows and does, decided in one place so the
/// view only binds to it (#5005 §3.5 E1-E2): the reason note while the key cannot be used, the
/// language line otherwise (#5374).
struct TranslateKeyAccessoryModel {
  /// The row's eligibility (`KeybindRowAvailability.captureEnabled`), never recomputed here.
  let isEligible: Bool
  /// The key's saved language, such as Spanish.
  let languageName: String

  var showsReason: Bool {
    KeybindRowAvailability.showsTranslateUnavailableNote(recordTranslatedEligible: isEligible)
  }

  /// The reason as Markdown, for the note that draws "AI Polish" as an inline link.
  var reasonMarkdown: String { String(localized: KeybindsSettingsCopy.translateUnavailable) }

  /// Change's VoiceOver name: distinct from the key field's "Record and translate keybind".
  var changeAccessibilityLabel: String {
    KeybindsSettingsCopy.changeTranslateLanguage(languageName)
  }

  /// Focus returns to Change when the language window closes, unless the key became unusable
  /// meanwhile and Change is no longer drawn.
  var returnsFocusToChange: Bool { !showsReason }

  /// The reason note's link: open the AI Polish page.
  @MainActor
  static func openAIPolish(_ navigation: NavigationCoordinator?) {
    navigation?.request(.aiPolish)
  }
}

/// The Record and translate row's language line (#5005 §3.5): "Translate into", the chosen
/// language and a Change button that opens the searchable language window. While the key cannot
/// be used, only the reason note shows instead, at the key field's width, with its AI Polish link
/// (#5374).
struct TranslateKeyLanguageAccessory: View {
  /// The row's eligibility, handed down by `KeybindSettingsRow` (never recomputed here).
  let isEligible: Bool

  @Environment(SettingsManager.self) private var settings
  /// Optional so the page still draws where no navigation is installed (render harnesses).
  @Environment(NavigationCoordinator.self) private var navigation: NavigationCoordinator?
  @State private var showsLanguageWindow = false
  @FocusState private var changeFocused: Bool
  @AccessibilityFocusState private var changeVoiceOverFocused: Bool

  private var model: TranslateKeyAccessoryModel {
    TranslateKeyAccessoryModel(
      isEligible: isEligible,
      languageName: LanguageCatalog.entry(for: settings.translateKeyTarget.rawValue).displayName)
  }

  /// Focus goes back to Change after a choice or a dismissal (§3.5 E1-E2).
  private func returnFocusToChange() {
    guard model.returnsFocusToChange else { return }
    changeFocused = true
    changeVoiceOverFocused = true
  }

  var body: some View {
    let model = model
    Group {
      if model.showsReason {
        InsetNotice(linkedMarkdown: model.reasonMarkdown) {
          TranslateKeyAccessoryModel.openAIPolish(navigation)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: HotkeyRecorderView.Style.prominent.fieldWidth, alignment: .leading)
      } else {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.lg) {
          Text(KeybindsSettingsCopy.translateIntoLabel)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .accessibilityHidden(true)
          Text(verbatim: model.languageName)
            .font(.stRowLabel)
            .foregroundStyle(Color.stTextPrimary)
            .accessibilityHidden(true)
          Button {
            showsLanguageWindow = true
          } label: {
            EnviousButtonLabel(KeybindsSettingsCopy.translateIntoChange, size: .regular)
          }
          // .regular is the smallest button size (12 pt), the Dictation page's language Change.
          .settingsButton(.quiet, size: .regular, isEnabled: true)
          .focused($changeFocused)
          .accessibilityFocused($changeVoiceOverFocused)
          .accessibilityLabel(Text(verbatim: model.changeAccessibilityLabel))
          .accessibilityIdentifier("keybinds.recordTranslated.changeLanguage")
        }
      }
    }
    // Neither Change nor the link stands for the row's place: a search arrival lands on the key
    // field, or on the row itself while the key is greyed.
    .settingsArrivalWithoutInheritedPlace()
    .sheet(isPresented: $showsLanguageWindow, onDismiss: returnFocusToChange) {
      LanguageLockSheet { query, dismiss in
        LanguagePickerContent.translateKey(
          query: query, selected: settings.translateKeyTarget
        ) { target in
          LanguagePickerContent.commitTranslateKey(target, to: settings, dismiss: dismiss)
        }
      }
    }
  }
}

// MARK: - Globe key guidance (#1987)

/// The one-time "free up the Globe key" explanation, shared by Settings and
/// onboarding so both surfaces render identical copy.
///
/// Accessibility is load-bearing here, not decoration: the persona this feature
/// exists for is an RSI user whose card demands no modals. Shipping an
/// ergonomics feature behind a pointer-only dialog would be self-defeating. So the
/// dismiss control is a real focusable `Button`, the container carries one spoken
/// label, and the decorative step numbers are hidden from VoiceOver so it reads
/// the instructions rather than the bullets.
///
/// Escape is handled EXPLICITLY by each host through `.onExitCommand`, not by
/// AppKit's default popover dismissal. The default closes the popover and leaves
/// focus wherever it had taken it, so a keyboard user is dropped nowhere; the
/// hosts route both Escape and the button through one dismissal that restores
/// focus to the keybind control.
struct GlobeGuidancePopover: View {
  let onDismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(GlobeKeyCopy.title)
        .font(.stRowTitle)
        .foregroundStyle(.stTextPrimary)

      Text(GlobeKeyCopy.body)
        .settingsReadingCopy()

      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(GlobeKeyCopy.steps.enumerated()), id: \.offset) { index, step in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(index + 1).")
              .foregroundStyle(.stTextTertiary)
              .accessibilityHidden(true)
            Text(step).settingsReadingCopy()
          }
        }
      }

      Text(GlobeKeyCopy.reassurance)
        .settingsReadingCopy()

      HStack {
        Spacer()
        Button(action: onDismiss) {
          EnviousButtonLabel(verbatim: GlobeKeyCopy.dismissButton)
        }
        .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
        .settingsArrivalWithoutInheritedPlace()
      }
    }
    .padding(18)
    .frame(width: 340)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(GlobeKeyCopy.accessibilityLabel)
  }
}

/// The warning under a keybind whose keys another keybind has taken (#3142).
///
/// One whole sentence per keybind rather than a role phrase spliced into a frame, because the
/// phrase's grammar changes with the sentence around it in other languages. `keys` is the key
/// combination, such as Right ⌘.
enum KeybindConflictCopy {
  static func notActive(taker: ShortcutRole, keys: String) -> String {
    switch taker {
    case .cancel:
      return String(
        localized:
          "Works only when you are not recording: the cancel keybind (\(keys)) uses these keys while you record.",
        comment: "Keybinds settings: a conflict warning. %@ is a key combination, such as Right ⌘.")
    case .record:
      return String(
        localized: "Not active: the recording keybind (\(keys)) uses these keys. Choose another.",
        comment: "Keybinds settings: a conflict warning. %@ is a key combination, such as Right ⌘.")
    case .recordUnpolished:
      return String(
        localized:
          "Not active: Record without AI Polish (\(keys)) uses these keys. Choose another.",
        comment:
          "Keybinds settings: a conflict warning. Record without AI Polish is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .recordTranslated:
      return String(
        localized: "Not active: Record and translate (\(keys)) uses these keys. Choose another.",
        comment:
          "Keybinds settings: a conflict warning. Record and translate is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .quickAdd:
      return String(
        localized: "Not active: the add-a-word keybind (\(keys)) uses these keys. Choose another.",
        comment: "Keybinds settings: a conflict warning. %@ is a key combination, such as Right ⌘.")
    case .pasteLast:
      return String(
        localized: "Not active: Paste last dictation (\(keys)) uses these keys. Choose another.",
        comment:
          "Keybinds settings: a conflict warning. Paste last dictation is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .copyLast:
      return String(
        localized: "Not active: Copy last dictation (\(keys)) uses these keys. Choose another.",
        comment:
          "Keybinds settings: a conflict warning. Copy last dictation is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .toggleMeeting:
      return String(
        localized: "Not active: Start / stop meeting (\(keys)) uses these keys. Choose another.",
        comment:
          "Keybinds settings: a conflict warning. Start / stop meeting is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    }
  }
}

/// The warning under a keybind that Carbon refused to register with -9878 (#3273, issue #3266).
/// The cause is unknown: a live check on macOS 27.2 found a second process registering the same
/// chord accepted, so this does not claim another program or macOS holds it.
///
/// This is a DIFFERENT concern from `KeybindConflictCopy` above: that one compares our own 5
/// roles against each other and can always name the taker; this one is a live OS refusal, and we
/// can never name what holds the combo — macOS exposes no such query, and we do not record the
/// actual keys for any purpose beyond this row (`TelemetryService.swift`, "Metadata only — never
/// the key codes"). One whole sentence per role for the same reason `KeybindConflictCopy` gives:
/// grammar and the role's own name do not splice cleanly across languages.
enum ExternalConflictCopy {
  static func notWorking(role: ShortcutRole, keys: String) -> String {
    switch role {
    case .record:
      return String(
        localized:
          "The recording keybind (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. %@ is a key combination, such as Right ⌘."
      )
    case .cancel:
      return String(
        localized:
          "The cancel keybind (\(keys)) isn't working while you're recording. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. %@ is a key combination, such as Right ⌘."
      )
    case .recordUnpolished:
      return String(
        localized:
          "Record without AI Polish (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. Record without AI Polish is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .recordTranslated:
      return String(
        localized:
          "Record and translate (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. Record and translate is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .quickAdd:
      return String(
        localized:
          "The add-a-word keybind (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. %@ is a key combination, such as Right ⌘."
      )
    case .pasteLast:
      return String(
        localized:
          "Paste last dictation (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. Paste last dictation is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .copyLast:
      return String(
        localized:
          "Copy last dictation (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. Copy last dictation is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    case .toggleMeeting:
      return String(
        localized:
          "Start / stop meeting (\(keys)) isn't working. macOS says this key combination is already taken. Choose another.",
        comment:
          "Keybinds settings: an external conflict warning. Start / stop meeting is the name of a keybind. %@ is a key combination, such as Right ⌘."
      )
    }
  }
}
