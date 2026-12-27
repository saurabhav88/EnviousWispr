import EnviousWisprCore
import Foundation

/// Copy home for the Dictation Settings rows (#3385): each row's short grey
/// line and, where the row owns it, its full "?" explanation. The full
/// explanations are today's sentences, moved behind "?" unchanged; only the
/// short lines are new. Dynamic explanations stay with the view that chooses
/// them (`OtherAudioSettingsPanel.footnote(for:)`).
enum DictationSettingsCopy {
  enum Microphone {
    static let sectionHeading = LocalizedStringResource(
      "INPUT & BEHAVIOR",
      comment: "Microphone settings: section heading above the microphone rows, shown in capitals."
    )

    static let inputDeviceTitle = LocalizedStringResource(
      "Input device", comment: "Microphone settings: row title.")
    static let inputDeviceShort = LocalizedStringResource(
      "Choose the microphone used for recording.",
      comment: "Microphone settings: short line under the Input device row title.")
    static let inputDeviceHelp = LocalizedStringResource(
      "Select which microphone to use for recording. \"Auto\" follows the input device selected in macOS. If that device turns out not to be a real microphone, recording uses an available microphone instead.",
      comment:
        "Microphone settings: explains the input device choice. Auto is the name of the first option."
    )

    static let mediaTitle = LocalizedStringResource(
      "Media during dictation",
      comment:
        "Microphone settings, media during dictation: row title for what happens to music and other audio."
    )
    static let mediaShort = LocalizedStringResource(
      "What music and video do while you dictate.",
      comment: "Microphone settings: short line under the Media during dictation row title.")

    static let readinessTitle = LocalizedStringResource(
      "Microphone readiness", comment: "Microphone settings: row title.")
    static let readinessShort = LocalizedStringResource(
      "How long the mic stays ready after recording.",
      comment: "Microphone settings: short line under the Microphone readiness row title.")
    static let socketShort = LocalizedStringResource(
      "Choose the socket your microphone is plugged into.",
      comment: "Microphone settings: short line under the input socket row.")
    static let socketHelp = LocalizedStringResource(
      "Pick the input your microphone uses. The choice is remembered for this device.",
      comment: "Microphone settings: explains the input socket choice.")
    static let bluetoothSectionHeading = LocalizedStringResource("Bluetooth")
    static let bluetoothChooseHeadset = LocalizedStringResource(
      "Choose a compatible headset for both input and output in macOS.",
      comment: "Microphone settings: how to make the Fast Bluetooth Mode switch available.")
    static let bluetoothShort = LocalizedStringResource(
      "Keeping your mic ready reduces Bluetooth startup delay.",
      comment: "Microphone settings: short line under the Bluetooth guide row.")
    static let bluetoothTipsShort = LocalizedStringResource(
      "Show the Bluetooth reminder once per launch.",
      comment: "Microphone settings, Bluetooth guide: short line under Show Bluetooth tips.")
    static let bluetoothTipsHelp = LocalizedStringResource(
      "Shows the reminder popover once per launch. This guide always stays.")

    static let fastBluetoothReadiness = LocalizedStringResource(
      "Fast Bluetooth Mode closes this mic after each dictation. Microphone readiness still applies to other mics.",
      comment: "Microphone settings: explains why this headset ignores the usual readiness duration.")
    static let readinessHelp = LocalizedStringResource(
      "Keeps the microphone ready for a short time after dictation, so your next recording starts instantly and catches your first words. While it is ready, macOS may show its microphone indicator and your Mac uses a little more power. Always keeps it ready between every recording.",
      comment: "Microphone settings: explains microphone readiness. States the benefit and the cost.")
    static let readinessBenefit = LocalizedStringResource(
      "A ready microphone starts your next recording instantly.",
      comment: "Microphone settings: the benefit, shown under the Microphone readiness row.")
    static let silentMicNoStop = LocalizedStringResource(
      "The warning does not stop your recording.",
      comment: "Microphone settings: shown under Warn when the microphone is silent; recording continues when the warning appears.")
    // #4841: the silent-mic notice switch.
    static let silentMicTitle = LocalizedStringResource(
      "Warn when the microphone is silent",
      comment: "Microphone settings: title of the switch that shows a notice on the recording pill when the microphone sends no sound.")
    static let silentMicShort = LocalizedStringResource(
      "Shows a notice on the pill when no sound arrives.",
      comment: "Microphone settings: short line under Warn when the microphone is silent.")
    static let silentMicHelp = LocalizedStringResource(
      "If your microphone sends only silence while you dictate, the pill shows a notice after a few seconds, and a stronger one after 15 seconds. Dictation keeps recording either way; to stop recording when you pause, use Stop recording on silence.",
      comment: "Microphone settings: explains the silent-microphone notice. Names the separate auto-stop setting by its English title; translate that title exactly as the app's own label for it.")
  }

  /// The Engine tab (#3385). Short lines from the approved copy table; every
  /// full explanation behind "?" is the sentence the page showed before.
  enum Engine {
    static let sectionHeading = LocalizedStringResource(
      "SPEECH MODEL",
      comment: "Dictation Settings, Engine: section heading above the model card, in capitals.")
    static let nextRecordingNote = LocalizedStringResource(
      "Changes apply to the next recording",
      comment:
        "Speech engine settings: note beside the heading; a change made while recording applies next time."
    )
    static let sharedHeading = LocalizedStringResource(
      "APPLIES TO ALL MODELS",
      comment:
        "Dictation Settings, Engine: heading over settings that work the same on every model, in capitals."
    )
    /// #5414: the open model list's Close button (`SpeechModelPage.Copy.close`, same key).
    static let keepCurrent = LocalizedStringResource(
      "Close", comment: "Speech model list: closes the open list.")
    static let changeEngine = LocalizedStringResource(
      "Change speech engine",
      comment: "Speech engine settings: VoiceOver name of the Change button for the engine.")
    static let changeLanguage = LocalizedStringResource(
      "Change dictation language",
      comment: "Speech engine settings: VoiceOver name of the Change button for the locked language.")

    static let modelSetupHelp = LocalizedStringResource(
      "Whisper needs an 886 MB model download. It runs fully on your Mac, no internet needed after setup."
    )

    static let fasterFastShort = LocalizedStringResource(
      "Works during recording; may miss the last words.",
      comment: "Speech engine settings: short line under Faster Transcription on the fast engine.")
    static let fasterMultilingualShort = LocalizedStringResource(
      "Works during recording with a selected language.",
      comment:
        "Speech engine settings: short line under Faster Transcription on the multilingual engine.")

    static let fasterPausesPreview = LocalizedStringResource(
      "Turning this off lets Live Preview show words while you speak.",
      comment: "Speech engine settings: line under Faster Transcription while it is pausing Live Preview. Live Preview is a setting.")
    static let fasterCohereHelp = LocalizedStringResource(
      "Cohere models transcribe after you stop recording, so Faster Transcription is not available with them. To transcribe while you speak, use Parakeet, or Whisper with a language selected. To see words on screen while you speak, use Live Preview.",
      comment: "Speech engine settings: help behind the question mark on Faster Transcription when a Cohere model is selected. Parakeet, Whisper and Live Preview are names.")

    static let stopOnSilenceTitle = LocalizedStringResource("Stop recording on silence")
    static let stopOnSilenceShort = LocalizedStringResource(
      "Ends recording after you stop speaking.",
      comment: "Speech engine settings: short line under Stop recording on silence.")
    static let stopOnSilenceHelp = LocalizedStringResource(
      "Stops recording when the silence reaches your chosen pause duration.",
      comment: "Speech engine settings: explains Stop recording on silence.")

    static let pauseShort = LocalizedStringResource(
      "How long a pause ends the recording.",
      comment: "Speech engine settings: short line under Pause duration.")
    static let pauseHelp = LocalizedStringResource(
      "How long to wait after you stop speaking before ending the recording.")

    static let fillerTitle = LocalizedStringResource(
      "Remove filler words", comment: "Speech engine settings: the filler word switch's name.")
    static let fillerShort = LocalizedStringResource(
      "Drops um, uh and hmm from your text.",
      comment: "Speech engine settings: short line under Remove filler words. um, uh and hmm are the English filler sounds it removes; keep them as written, in quotes if your language needs them.")

    static let emojiTitle = LocalizedStringResource(
      "Spoken emoji", comment: "Speech engine settings: the spoken emoji switch's name.")
    static let emojiShort = LocalizedStringResource(
      "Say \"thumbs up emoji\" to type 👍.",
      comment: "Speech engine settings: short line under the spoken emoji row.")
    static let emojiHelp = LocalizedStringResource(
      "Say \"thumbs up emoji\" to get 👍. The word \"emoji\" must follow the phrase; say the phrase alone to keep the words.",
      comment: "Speech engine settings: help behind the question mark on the spoken emoji row. The quoted phrase is a spoken example.")

    static let punctuationShort = LocalizedStringResource(
      "Say comma or new paragraph to insert it.",
      comment: "Speech engine settings: short line under the spoken punctuation row.")

    /// #3737. "Casual mode" is the founder's name for the switch (2026-10-13).
    static let casualTitle = LocalizedStringResource(
      "Casual mode",
      comment:
        "Speech engine settings: name of the switch that leaves off the full stop at the end of each dictation."
    )
    static let casualShort = LocalizedStringResource(
      "Leave off the full stop at the end of each dictation.",
      comment: "Speech engine settings: short line under the Casual mode row.")
    static let casualHelp = LocalizedStringResource(
      "Only the last full stop goes. Question marks, exclamation marks and full stops inside the text stay. Casual mode keeps a spoken full stop when EnviousWispr recognizes and converts its command. If your speech engine already turned the command into a dot, Casual mode may remove it. Transcribe a File is not changed.",
      comment: "Speech engine settings: help behind the question mark on the Casual mode row.")

    static let unloadTitle = LocalizedStringResource("Unload model after")
    static let unloadShort = LocalizedStringResource(
      "Frees memory when you are not dictating.",
      comment: "Speech engine settings: short line under the unload model row.")
    static let unloadHelp = LocalizedStringResource(
      "The ASR model will be unloaded from RAM after the selected idle period. The next recording will reload it (~2-5 s)."
    )
  }

  /// The Live Preview tab (#3385). Short lines from the approved copy table; the
  /// full explanations are the sentences the page already carried.
  enum Preview {
    static let privacyNote = LocalizedStringResource(
      "Runs on this Mac. Nothing you say is sent anywhere.",
      comment:
        "Live Preview settings: note beside the Live Preview heading. Describes the on-screen preview only, not dictation or AI Polish."
    )
    static let toggleShort = LocalizedStringResource(
      "See words before you finish your dictation.",
      comment: "Live Preview settings: short line under Show words while you speak.")
    static let toggleHelp = LocalizedStringResource(
      "The preview stays on your Mac, disappears when recording ends, and does not change pasted text.",
      comment: "Live Preview settings: explains Show words while you speak.")
    static let showFasterTranscription = LocalizedStringResource(
      "Show Faster Transcription",
      comment: "Live Preview settings: button beside the Paused status that opens the Engine tab, where the Faster Transcription switch is. Faster Transcription is a setting name.")
    static let languageTitle = LocalizedStringResource(
      "Spoken language", comment: "Live Preview settings: language shared with dictation.")
    static let languageShort = LocalizedStringResource(
      "Applies to dictation and Live Preview.",
      comment: "Live Preview settings: consequence of changing the spoken language.")
    static let languagePickerHint = LocalizedStringResource(
      "This changes dictation too, not just the preview.",
      comment: "Live Preview settings: hover text on the language button.")
    static let manageUniversal = String(
      localized: "Manage Universal", comment: "Live Preview: menu for the installed Universal model.")
    static let appleSummary = LocalizedStringResource(
      "Uses language packs supplied by macOS.",
      comment: "Live Preview settings: short line under the Apple preview engine's name.")
    static let universalSummary = LocalizedStringResource(
      "Uses one downloaded model for supported languages.",
      comment: "Live Preview settings: short line under the Universal preview engine's name.")
    static let engineShort = LocalizedStringResource(
      "Choose which engine shows words while you speak.",
      comment: "Live Preview settings: short line under the Preview engine heading.")
    static let engineHelp = LocalizedStringResource(
      "Choosing Universal downloads its model if needed, even when Live Preview is off. During a meeting, the download waits until the meeting ends.",
      comment: "Live Preview settings: explains the preview engine choice.")
    static let installShort = LocalizedStringResource(
      "Download a language from macOS to preview it.",
      comment: "Live Preview settings: short line under Install new languages.")
    static let changeEngine = LocalizedStringResource(
      "Change preview engine",
      comment: "Live Preview settings: VoiceOver name of the Change button for the preview engine.")
    static let keepCurrent = LocalizedStringResource(
      "Keep current preview engine",
      comment: "Live Preview settings: closes the preview engine choices without changing them.")
  }

  /// The Recording Pill tab (#3385). The design names, the refusal sentences,
  /// Configure Live Preview and the Top / Bottom labels already exist and are
  /// reused; these are the two rows' lines and each design's short visible line.
  /// `RecordingPillDesign.summary` stays the longer sentence a screen reader hears.
  enum Pill {
    static let positionTitle = LocalizedStringResource(
      "Position on screen",
      comment: "Recording Pill settings: row title for where the recording pill appears.")
    static let positionShort = LocalizedStringResource(
      "Where the pill floats while you dictate.",
      comment: "Recording Pill settings: short line under Position on screen.")
    static let positionHelp = LocalizedStringResource(
      "Choose Top or Bottom for the recording pill.",
      comment:
        "Recording Pill settings: explains Position on screen. Top and Bottom are the two choices.")

    static let styleTitle = LocalizedStringResource(
      "Style", comment: "Recording Pill settings: row title above the recording pill designs.")
    static let styleShort = LocalizedStringResource(
      "What the floating pill shows while you record.",
      comment: "Recording Pill settings: short line under Style.")
    static let styleHelp = LocalizedStringResource(
      "Capsule and Level Rail show volume. Reading Well shows words and turns Live Preview on.",
      comment:
        "Recording Pill settings: explains Style. Capsule, Level Rail and Reading Well are the design names; Live Preview is a setting."
    )

    static let capsuleShort = LocalizedStringResource(
      "A compact pill with the rainbow mark and a timer.",
      comment: "Recording Pill settings: short line under the Capsule design's name.")
    static let levelRailShort = LocalizedStringResource(
      "A slim rail that follows your volume.",
      comment: "Recording Pill settings: short line under the Level Rail design's name.")
    static let readingWellShort = LocalizedStringResource(
      "Shows words as you speak. Turns Live Preview on.",
      comment:
        "Recording Pill settings: short line under the Reading Well design's name. Live Preview is a setting."
    )

    static let turnsPreviewOff = LocalizedStringResource(
      "Turns Live Preview off.",
      comment: "Recording Pill settings: line under the Capsule and Level Rail designs. Choosing either switches the Live Preview setting off.")

    /// What choosing a design does to Live Preview, for the two designs that switch it off.
    /// Reading Well says it on its own line already.
    static func previewOutcome(for design: RecordingPillDesign) -> LocalizedStringResource? {
      switch design {
      case .classic, .levelRail: return turnsPreviewOff
      case .readingWell: return nil
      }
    }

    static let blockedMacOS26 = LocalizedStringResource(
      "Apple's preview needs macOS 26, so Reading Well is unavailable.",
      comment: "Recording Pill settings: why Reading Well is unavailable when the Apple preview engine is selected on a Mac older than macOS 26.")
    static let openLivePreview = LocalizedStringResource(
      "Open Live Preview",
      comment: "Recording Pill settings: button that opens the Live Preview tab so the preview engine can be changed.")

    /// One short line per design, exhaustive so a new design cannot ship without one.
    static func shortDescription(for design: RecordingPillDesign) -> LocalizedStringResource {
      switch design {
      case .classic: return capsuleShort
      case .levelRail: return levelRailShort
      case .readingWell: return readingWellShort
      }
    }
  }

  /// The Chimes tab (#3385). The twelve chime names and descriptions, "Preview"
  /// and its VoiceOver template stay with `RecordingChimeCatalog` and the card.
  enum Chimes {
    static let sectionHeading = LocalizedStringResource(
      "Choose a sound", comment: "Chimes settings, heading above the sound list.")
    static let toggleTitle = LocalizedStringResource(
      "Recording chimes", comment: "Chimes settings, switch for recording sounds.")
    static let toggleHelp = LocalizedStringResource(
      "Plays a short sound when recording starts and stops. People nearby may hear it.",
      comment: "Chimes settings: explains Play recording chimes.")
    static let previewExplanation = LocalizedStringResource(
      "Play a sound to hear both cues. Select its name to save it.",
      comment: "Chimes settings, how the two controls differ.")
    static let choiceHelp = LocalizedStringResource(
      "You can preview and choose sounds even when recording chimes are off. Only the checked sound plays during recording.",
      comment: "Chimes settings, help beside the sound list.")
    static let previewUnavailable = LocalizedStringResource(
      "Preview is unavailable while a recording is in progress.",
      comment: "Chimes settings: why the play buttons are disabled while dictating.")

    static func status(enabled: Bool, name: String) -> String {
      enabled
        ? String(localized: "Plays \(name) when recording starts and stops.",
                 comment: "Chimes settings, enabled. %@ is the chime name.")
        : String(localized: "Off. \(name) is saved for next time.",
                 comment: "Chimes settings, disabled. %@ is the chime name.")
    }

    static func summary(previewing: Bool, name: String) -> String {
      previewing
        ? String(localized: "Previewing \(name)", comment: "Chimes settings, playing a sample.")
        : String(localized: "Selected \(name)", comment: "Chimes settings, saved sound.")
    }

    static func stopPreview(name: String) -> String {
      String(localized: "Stop previewing \(name)", comment: "Chimes settings, cancel playback.")
    }
  }

  /// The Clipboard tab (#3385). Titles and headings keep their existing keys; the
  /// Restore, Smart insertion and Quick Add explanations are the sentences the page
  /// showed before, now behind "?".
  enum Clipboard {
    static let automaticPasteTitle = LocalizedStringResource(
      "Paste dictations automatically", comment: "Clipboard settings: automatic paste switch title.")
    static let automaticPasteShort = LocalizedStringResource(
      "Turn this off to keep your latest dictation on the clipboard for manual paste.",
      comment: "Clipboard settings: explains what happens when automatic paste is off.")

    static let autoCopyTitle = LocalizedStringResource(
      "Auto-copy to clipboard", comment: "Clipboard settings: switch title.")
    static let autoCopyShort = LocalizedStringResource(
      "Copies dictation when automatic pasting is skipped.",
      comment: "Clipboard settings: short line under Auto-copy to clipboard.")
    static let autoCopyHelp = LocalizedStringResource(
      "Copies your dictation to the clipboard when automatic pasting is skipped. After an automatic paste, Restore clipboard after paste controls whether your earlier clipboard contents return.",
      comment: "Clipboard settings: explains Auto-copy to clipboard.")

    static let autoCopyLocked = LocalizedStringResource(
      "Always on while automatic paste is off.",
      comment: "Clipboard settings: reason under Auto-copy to clipboard while automatic paste is off and the switch cannot be changed.")

    static let restoreTitle = LocalizedStringResource(
      "Restore clipboard after paste", comment: "Clipboard settings: switch title.")
    static let restoreShort = LocalizedStringResource(
      "Puts back what was on your clipboard before pasting.",
      comment: "Clipboard settings: short line under Restore clipboard after paste.")
    static let restoreHelp = LocalizedStringResource(
      "Saves and restores whatever was on your clipboard before pasting your dictation.",
      comment: "Clipboard settings: explains Restore clipboard after paste.")

    static let keepOutOfHistoryTitle = LocalizedStringResource(
      "Hide dictations from clipboard manager apps",
      comment: "Clipboard settings: switch title.")
    static let keepOutOfHistoryShort = LocalizedStringResource(
      "For apps like Raycast and Maccy.",
      comment: "Clipboard settings: short line under Hide dictations from clipboard manager apps.")
    static let keepOutOfHistoryHelp = LocalizedStringResource(
      "Clipboard manager apps such as Raycast, Maccy, Paste, Pastebot, Clipy and Flycut save everything you copy. When this is on, they skip the text EnviousWispr puts on your clipboard while it pastes, and the clipboard it puts back. Other apps, such as Alfred, may still save it. This does not change your Mac clipboard, Cmd+C or Cmd+V. If EnviousWispr leaves a dictation on your clipboard after a missed paste, these apps can save it. Needs Restore clipboard after paste to be on.",
      comment: "Clipboard settings: explains Hide dictations from clipboard manager apps.")

    static let keepOutOfHistoryLocked = LocalizedStringResource(
      "Turn on Restore clipboard after paste first.",
      comment: "Clipboard settings: reason under Hide dictations from clipboard manager apps while Restore clipboard after paste is off and the switch cannot be changed.")

    static let remoteDesktopPasteTitle = LocalizedStringResource(
      "Remote desktop paste",
      comment: "Clipboard settings: menu picker title for pasting into third-party remote desktop and virtual machine apps.")
    static let remoteDesktopPasteShort = LocalizedStringResource(
      "Paste into virtual machines and remote desktops.",
      comment: "Clipboard settings: short line under Remote desktop paste.")
    static let remoteDesktopPasteHelp = LocalizedStringResource(
      "Apple Screen Sharing pastes automatically when Shared Clipboard is turned on. Other remote desktop and virtual machine apps stay copy-only until you pick Ctrl+V or Cmd+V here, and they need guest clipboard sharing turned on (such as SPICE tools in a Linux VM). Dictations stay on your clipboard after pasting into a remote window. Paste Last and History Paste use your current choice right away.",
      comment: "Clipboard settings: explains Remote desktop paste.")

    static func remoteDesktopPasteLabel(_ mode: RemoteDesktopPasteMode) -> String {
      switch mode {
      case .off:
        return String(
          localized: "Off (copy only)",
          comment: "Clipboard settings, Remote desktop paste option: do not send paste shortcut in third-party remote apps.")
      case .controlV:
        return String(
          localized: "Ctrl+V (Windows / Linux)",
          comment: "Clipboard settings, Remote desktop paste option: send Ctrl+V for Windows or Linux remote sessions.")
      case .commandV:
        return String(
          localized: "Cmd+V (Mac)",
          comment: "Clipboard settings, Remote desktop paste option: send Cmd+V for Mac remote sessions.")
      }
    }

    static let smartInsertionTitle = LocalizedStringResource(
      "Smart insertion", comment: "Clipboard settings: switch title.")
    static let smartInsertionShort = LocalizedStringResource(
      "Fits text to the spacing and capitals around your cursor.",
      comment: "Clipboard settings: short line under Smart insertion.")
    static let smartInsertionHelp = LocalizedStringResource(
      "Matches spacing and capitalisation to the text around your cursor when you dictate into the middle of a sentence.",
      comment: "Clipboard settings: explains Smart insertion.")

    static let screenAwarenessTitle = LocalizedStringResource(
      "Use what’s on screen", comment: "Clipboard settings: switch title.")
    static let screenAwarenessShort = LocalizedStringResource(
      "Lays out emails. Spells names as shown on screen.",
      comment: "Clipboard settings: short line under Use what’s on screen.")
    static let screenAwarenessHelp = LocalizedStringResource(
      "When you start a dictation, EnviousWispr checks the text box you are in and, in a browser, the address of the page. If it is an email, your greeting and sign-off go on their own lines. This works in English, German, French and Spanish. It also reads the visible text in the window. When you dictate in English, it uses that text to spell the names of people, companies and products. When it fixes a misspelled name and “Learn new words” is on, it can save the name in your Dictionary. A file name is spelled the way your screen shows it when you say its ending, such as “settings dot json”. In code editors, terminals and coding agent apps, names from your code are also written the way your screen shows them, such as “retryCount” when you say “retry count”. All of this needs AI polish to be on. It never sends what it reads to us, and it deletes the rest after each dictation. It takes no pictures of your screen.",
      comment: "Clipboard settings: explains Use what’s on screen.")
    static let skippedAppsTitle = LocalizedStringResource(
      "Apps to skip", comment: "Clipboard settings, Use what’s on screen: heading of the list of apps EnviousWispr never looks at.")
    static let skippedAppsLine = LocalizedStringResource(
      "Password boxes and password apps are always skipped.",
      comment: "Clipboard settings, Use what’s on screen: line under Apps to skip.")
    static let skippedAppsAdd = LocalizedStringResource(
      "clipboard.skippedApps.add", defaultValue: "Add app",
      comment: "Clipboard settings, Apps to skip: button that opens a file picker to choose an app.")
    static let skippedAppsPanel = LocalizedStringResource(
      "Choose an app to skip", comment: "Clipboard settings, Apps to skip: title of the file picker.")
    static let skippedAppsRemove = LocalizedStringResource(
      "clipboard.skippedApps.remove", defaultValue: "Remove",
      comment: "Clipboard settings, Apps to skip: button beside an app that takes it off the list.")

    static func skippedAppsRemoveLabel(_ app: String) -> String {
      String(
        localized: "Remove \(app) from Apps to skip",
        comment: "Clipboard settings, Apps to skip: VoiceOver name of the Remove button. %@ is an app name.")
    }

    static let quickAddTitle = LocalizedStringResource(
      "Read selections through the clipboard",
      comment: "Clipboard settings, Quick Add: switch title.")
    static let quickAddShort = LocalizedStringResource(
      "Reads hidden selections and restores your clipboard.",
      comment: "Clipboard settings, Quick Add: short line under Read selections through the clipboard.")
    static let quickAddHelp = LocalizedStringResource(
      "Some apps will not tell other apps what you have highlighted. In those, adding a word from your selection briefly copies it and then puts your clipboard back.",
      comment: "Clipboard settings, Quick Add: explains Read selections through the clipboard.")

    static let clipboardHeading = LocalizedStringResource(
      "Clipboard", comment: "Clipboard settings: section heading, shown in capitals.")
    static let quickAddHeading = LocalizedStringResource(
      "Quick Add", comment: "Clipboard settings: section heading for Quick Add, shown in capitals.")
  }
}
