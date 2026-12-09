import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// #4105 / #4320 / #5282: AFTER THE CALL's Transcript language row, under the transcription
/// model. One control: Change opens the language window (`LanguagePickerContent.meetingTranscript`)
/// whose first row is Auto (no language set), then the languages the model writes, then (on
/// Parakeet) the languages that need Whisper. A change applies to the next meeting. One note under
/// the row, first match: a locked language the model cannot write (with Switch to Whisper and Use
/// Auto), else the bridge to Live Preview's language. Neither blocks a choice, and nothing but the
/// user's press writes Live Preview's language.
struct MeetingTranscriptLanguageRow: View {
  @Environment(MeetingLiveWordsRowModel.self) private var model
  /// #3973 C3: the language list and its unsupported note follow the transcription model.
  @Environment(MeetingTranscriptEngineRowModel.self) private var engine
  @State private var showLanguages = false

  var body: some View {
    BrandedRow(showDivider: false) {
      SettingsRow(
        map: .id(.meetingTranscriptLanguage), icon: "text.bubble",
        help: MeetingsCopy.transcriptLanguageHelp
      ) {
        HStack(spacing: 10) {
          Text(languageName)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
          Button {
            showLanguages = true
          } label: {
            EnviousButtonLabel(SettingsItemCopy.Engine.lockedLanguageChange)
          }
          // #3142 Spanish walkthrough: the button keeps its own width.
          .fixedSize()
          .settingsButton(isEnabled: true)
          .accessibilityLabel(String(localized: MeetingsCopy.transcriptLanguageTitle))
        }
      }
      .rowStatus { note }
    }
    .sheet(isPresented: $showLanguages) {
      LanguageLockSheet { query, dismiss in
        LanguagePickerContent.meetingTranscript(
          model: model, engineModel: engine, query: query, dismiss: dismiss)
      }
    }
  }

  @ViewBuilder private var note: some View {
    if let code = engine.unsupportedTranscriptLanguage {
      VStack(alignment: .leading, spacing: 6) {
        // The Engine tab's colour for a lock its engine cannot honour.
        Text(
          MeetingsCopy.transcriptLanguageUnsupported(
            language: LanguageCatalog.entry(for: code).displayName,
            engine: engine.selectedEngine.backendType.displayName)
        )
        .font(.stRowHelper)
        .foregroundStyle(.stWarning)
        .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
          Button {
            engine.switchToWhisper()
          } label: {
            EnviousButtonLabel(
              engine.whisperDownloadStartsOnSwitch
                ? MeetingTranscriptionCopy.switchToWhisperAndDownload
                : MeetingTranscriptionCopy.switchToWhisper, size: .medium)
          }
          .settingsButton(
            .quiet, shape: .roundedRect, size: .medium, isEnabled: engine.canSwitchToWhisper)
          .settingsArrivalWithoutInheritedPlace()
          Button {
            model.transcriptLanguage = .auto
          } label: {
            EnviousButtonLabel(MeetingTranscriptionCopy.useAuto, size: .medium)
          }
          .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
          .settingsArrivalWithoutInheritedPlace()
        }
      }
    } else if model.liveDiffersFromTranscript, let live = liveLanguageName {
      // The line shows whenever the languages differ; the button only when a switch exists.
      VStack(alignment: .leading, spacing: 6) {
        Text(MeetingTranscriptionCopy.liveIsSetTo(live))
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        if let bridge = model.bridge {
          Button {
            Task { await model.applyBridge(bridge) }
          } label: {
            EnviousButtonLabel(
              verbatim: Self.bridgeTitle(bridge, downloads: model.bridgeDownloads(bridge)),
              size: .medium)
          }
          .settingsButton(
            .quiet, shape: .roundedRect, size: .medium, isEnabled: model.bridgeCanStart(bridge))
          .settingsArrivalWithoutInheritedPlace()
        }
      }
    }
  }

  /// `downloads`: the press also starts (or queues) a download, so the title says so first.
  static func bridgeTitle(_ bridge: MeetingLiveWordsRowModel.Bridge, downloads: Bool = false)
    -> String
  {
    switch bridge {
    case .useSame(let code, _):
      let name = LanguageCatalog.entry(for: code).displayName
      return downloads
        ? MeetingTranscriptionCopy.useForLiveAndDownload(name)
        : MeetingTranscriptionCopy.useForLiveToo(name)
    case .useUniversal:
      return String(
        localized: downloads
          ? MeetingTranscriptionCopy.useUniversalForLiveAndDownload
          : MeetingTranscriptionCopy.useUniversalForLive)
    }
  }

  private var liveLanguageName: String? {
    guard let engine = model.selectedEngine, let code = model.selectedLanguage else { return nil }
    return model.languageName(engine: engine, code: code)
  }

  /// "Auto", or the saved language (shown even when the model cannot write it; the note says so).
  private var languageName: String {
    guard case .locked(let code) = model.transcriptLanguage else {
      return String(localized: MeetingsCopy.transcriptLanguageAuto)
    }
    return LanguageCatalog.entry(for: code).displayName
  }
}

/// #5282: the Transcription tab's new words: its three headings, the language windows' sections
/// and offers, the bridge line and the notes' buttons.
enum MeetingTranscriptionCopy {
  static let duringTheCall = LocalizedStringResource(
    "During the call",
    comment: "EnviousMeet Transcription tab: heading over Live Preview, the words shown while a meeting records.")
  static let afterTheCall = LocalizedStringResource(
    "After the call",
    comment: "EnviousMeet Transcription tab: heading over the model and language of the full transcript written after a meeting.")
  static let whoSaidWhat = LocalizedStringResource(
    "Who said what",
    comment: "EnviousMeet Transcription tab: heading over Speaker labels.")
  static let autoTitle = LocalizedStringResource(
    "Auto",
    comment: "EnviousMeet Transcript language window: the first row, which sets no language.")
  static let autoSubtitle = LocalizedStringResource(
    "No language is set. The transcription model uses its default.",
    comment: "EnviousMeet Transcript language window: the line under Auto.")
  static let needsWhisperHeading = LocalizedStringResource(
    "Needs Whisper",
    comment: "EnviousMeet Transcript language window: heading over languages Parakeet cannot write.")
  static let needsWhisperRow = LocalizedStringResource(
    "Choosing it switches the transcription model to Whisper.",
    comment: "EnviousMeet Transcript language window: the line under a language that needs Whisper.")
  static let needsWhisperRowDownloads = LocalizedStringResource(
    "Choosing it switches the transcription model to Whisper and starts its download.",
    comment: "EnviousMeet Transcript language window, Whisper not downloaded: the line under a language that needs Whisper; choosing it also starts Whisper's download.")
  static let downloadsUniversalWhenChosen = LocalizedStringResource(
    "Choosing it also downloads the Universal model.",
    comment: "EnviousMeet Live Preview language window (Universal, not downloaded): the line under each language; the first choice starts the Universal model's download.")
  static let needsWhisperAfterMeeting = LocalizedStringResource(
    "Choosing it switches to Whisper; download Whisper after the meeting.",
    comment: "EnviousMeet Transcript language window, during a meeting with Whisper not downloaded: the line under a language that needs Whisper.")
  static let waitsForCurrentDownload = LocalizedStringResource(
    "Another language is downloading. Download this one when it ends.",
    comment: "EnviousMeet Live Preview row: the chosen Apple language waits because another Apple language is downloading.")
  static let downloadSlotBusy = LocalizedStringResource(
    "A language download is already running. Try again when it ends.",
    comment: "EnviousMeet Live Preview row: macOS refused this Apple download because a language download (this one or another, maybe started in Dictation) is already running.")
  static let onThisMacHeading = LocalizedStringResource(
    "Select your language",
    comment: "EnviousMeet Live Preview language window (Apple): heading over the languages ready to pick now.")
  static let needsDownloadHeading = LocalizedStringResource(
    "Needs a download",
    comment: "EnviousMeet Live Preview language window (Apple): heading over languages Apple downloads when chosen.")
  static let downloadsWhenChosen = LocalizedStringResource(
    "Choosing it starts its download.",
    comment: "EnviousMeet Live Preview language window (Apple): the line under a language that needs a download.")
  static let downloadsAfterMeeting = LocalizedStringResource(
    "Choose it now; download it after the meeting.",
    comment: "EnviousMeet Live Preview language window (Apple), during a meeting: the line under a language that needs a download.")
  static let downloadsAfterCurrent = LocalizedStringResource(
    "Choose it now; download it when the current download ends.",
    comment: "EnviousMeet Live Preview language window (Apple), while another Apple language downloads: the line under a language that needs a download.")
  static let removeKeptFirst = LocalizedStringResource(
    "Remove an installed language above before this one can download.",
    comment: "EnviousMeet Live Preview language window (Apple): the kept-language list is full.")
  static let readyForMeetings = LocalizedStringResource(
    "Ready for meetings",
    comment: "EnviousMeet Live Preview language window, Installed list: this language is downloaded for meetings.")
  static let keptNotForMeetings = LocalizedStringResource(
    "Downloaded for dictation only",
    comment: "EnviousMeet Live Preview language window, Installed list: kept, but not downloaded for meetings.")
  static let keptMeetingsCannotUse = LocalizedStringResource(
    "Dictation only. Meetings cannot use it.",
    comment: "EnviousMeet Live Preview language window, Installed list: Apple's meeting speech does not offer this language.")
  static let confirmRemove = LocalizedStringResource(
    "Dictation uses this list too. Remove it?",
    comment: "EnviousMeet Live Preview language window: asks before removing a kept Apple language, which dictation shares.")
  static let downloadForMeetings = LocalizedStringResource(
    "Use and download",
    comment: "EnviousMeet Live Preview language window, Installed list: chooses a kept language for Live Preview and downloads it for meetings.")
  static let remove = LocalizedStringResource(
    "Remove", comment: "EnviousMeet Live Preview language window: removes a kept Apple language.")
  static let removing = LocalizedStringResource(
    "Removing...", comment: "EnviousMeet Live Preview language window: a Remove is running.")
  static let cancel = LocalizedStringResource(
    "Cancel", comment: "EnviousMeet Live Preview language window: keeps the language instead of removing it.")
  static let removeRefused = LocalizedStringResource(
    "This language could not be removed right now. Try again later.",
    comment: "EnviousMeet Live Preview language window: the Remove was not saved; the language stays kept until Remove is pressed again.")
  static let removePending = LocalizedStringResource(
    "macOS kept this language for now. EnviousWispr asks again later.",
    comment: "EnviousMeet Live Preview language window: the removal was saved but macOS has not let go of the language yet; it is removed later.")
  static let removeNotKept = LocalizedStringResource(
    "This language was no longer kept.",
    comment: "EnviousMeet Live Preview language window: the language was already removed elsewhere.")
  static let useUniversal = LocalizedStringResource(
    "Use Universal",
    comment: "EnviousMeet Live Preview language window: switches Live Preview to the Universal engine.")
  static let switchToWhisper = LocalizedStringResource(
    "Switch to Whisper",
    comment: "EnviousMeet Transcript language note: makes Whisper the transcription model.")
  static let switchToWhisperAndDownload = LocalizedStringResource(
    "Switch to Whisper and download",
    comment: "EnviousMeet Transcript language note: makes Whisper the transcription model and starts its download.")
  static let chooseUniversalLanguage = LocalizedStringResource(
    "Choose a Universal language",
    comment: "EnviousMeet Live Preview language window (Apple): switches to Universal, which cannot keep the current language (Cantonese), and shows Universal's languages to choose one.")
  static let universalSwitchRefused = LocalizedStringResource(
    "Universal could not start its download, so Live Preview stays as it was.",
    comment: "EnviousMeet Live Preview row: a switch to Universal was undone because its download was refused.")
  static let setUpAndUse = LocalizedStringResource(
    "Set up and use for meetings",
    comment: "EnviousMeet Transcription model window: on a card that is not the meetings' model, downloads it and makes it the model future meeting transcripts use.")
  static let resumeAndUse = LocalizedStringResource(
    "Resume and use for meetings",
    comment: "EnviousMeet Transcription model window: on a card that is not the meetings' model, resumes its paused download and makes it the model future meeting transcripts use.")
  static let useUniversalAndDownload = LocalizedStringResource(
    "Use Universal and download",
    comment: "EnviousMeet Live Preview language window: switches Live Preview to the Universal engine, which is not downloaded yet; its download follows.")
  static let useUniversalForLiveAndDownload = LocalizedStringResource(
    "Use Universal for Live Preview and download",
    comment: "EnviousMeet Transcript language: switches Live Preview to Universal and starts its download.")
  static let useAuto = LocalizedStringResource(
    "Use Auto",
    comment: "EnviousMeet Transcript language note: sets the transcript language back to Auto.")
  static let useUniversalForLive = LocalizedStringResource(
    "Use Universal for Live Preview",
    comment: "EnviousMeet Transcript language: switches Live Preview to Universal, which can listen for the transcript language.")

  static func keptHeading(_ count: Int, _ limit: Int) -> String {
    String(
      localized: "Installed (\(count) of \(limit))",
      comment: "EnviousMeet Live Preview language window: heading over the Apple languages installed for EnviousWispr, shared with dictation, such as 2 of 4.")
  }

  static func universalOffer(_ count: Int) -> String {
    String(
      localized: "Need another language? Universal listens for \(count) languages.",
      comment: "EnviousMeet Live Preview language window (Apple): offers the Universal engine. The number is how many languages Universal has.")
  }

  static func liveIsSetTo(_ language: String) -> String {
    String(
      localized: "Live Preview is set to \(language).",
      comment: "EnviousMeet Transcript language: Live Preview listens for another language than the transcript's. The placeholder is that language.")
  }

  static func useForLiveToo(_ language: String) -> String {
    String(
      localized: "Use \(language) for Live Preview too",
      comment: "EnviousMeet Transcript language: sets Live Preview to the transcript's language. The placeholder is that language.")
  }

  static func useForLiveAndDownload(_ language: String) -> String {
    String(
      localized: "Use \(language) for Live Preview and download",
      comment: "EnviousMeet Transcript language: sets Live Preview to the transcript's language and starts its download. The placeholder is that language.")
  }

  static func removeName(_ language: String) -> String {
    String(
      localized: "Remove \(language)",
      comment: "EnviousMeet Live Preview language window, VoiceOver: the Remove button of one kept language.")
  }

  static func downloadName(_ language: String) -> String {
    String(
      localized: "Use and download \(language) for meetings",
      comment: "EnviousMeet Live Preview language window, VoiceOver: the Use and download button of one kept language.")
  }
}
