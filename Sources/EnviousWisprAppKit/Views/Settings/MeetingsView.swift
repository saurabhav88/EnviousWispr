import AVFoundation
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import SwiftUI

/// The EnviousMeet page (#3972 §3.8, R34, founder F18): EnviousMeet's settings, in tabs since
/// #4058. Recordings live in History (Meetings), and recording is managed from the menu bar and
/// History, so this page never shows a recording. It still shows the call-sound explainer, because a first
/// call-sound Start from the menu brings this page forward to explain it.
struct MeetingsView: View {
  @Binding var selection: MeetingsTab
  var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  @Environment(MeetingCoordinator.self) private var meetings
  @Environment(MeetingStartFlow.self) private var startFlow
  @Environment(TranscriptCoordinator.self) private var transcripts
  @Environment(NavigationCoordinator.self) private var navigation
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    if settings.meetingOnboardingComplete {
      settingsPage
    } else {
      // #4017 O1: EnviousMeet is locked until its setup is finished. The setup sits in the
      // same page frame and panel surface as every settings page; #4346 §18 Q2: its own logo
      // heading replaces the panel's eyebrow and description.
      SettingsContentView {
        // #4346 UX pass: the panel hugs the setup's 760-point content (plus the chrome's 18
        // points each side) so a wide window shows no empty half inside the card.
        MeetingOnboardingView().brandedPanelChrome()
          .frame(maxWidth: 796, alignment: .leading)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }

  /// #4058: the settings in tabs (#3973 PR B added Models), drawn like Dictation Settings and App Settings. The
  /// call-sound explainer and the notice banner sit above the tab strip, so they show on every
  /// tab (the banner can carry the microphone fix).
  private var settingsPage: some View {
    GeometryReader { pane in
      VStack(spacing: 0) {
        if startFlow.pendingExplainer != nil || meetings.notice != nil {
          VStack(alignment: .leading, spacing: 10) {
            if startFlow.pendingExplainer != nil {
              MeetingCallSoundExplainer()
            }
            if let notice = meetings.notice {
              MeetingNoticeBanner(notice: notice)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, SettingsLayout.contentH)
          .padding(.top, SettingsLayout.contentTop)
        }
        // #5469: no page title above the tabs, like every other tabbed page; the sidebar row
        // keeps the BETA badge.
        SettingsTabStrip(
          items: MeetingsTab.allCases.map {
            SettingsTabItem(id: $0, icon: $0.icon, label: $0.label, map: $0.mapID)
          }, selection: $selection
        )
        .frame(width: max(0, pane.size.width - 2 * (SettingsLayout.contentH - 4)))
        .padding(.horizontal, SettingsLayout.contentH - 4)
        .padding(.top, SettingsLayout.contentTop - 6)
        // Each tab keeps its own scroll view, so no outer one here.
        tabContent.frame(width: pane.size.width)
          // #3545: the tab drawn here, carried by every control inside it.
          .environment(
            \.settingsArrivalContent,
            SettingsArrivalContent(page: .meetings, meetingsTab: selection))
      }
      .frame(width: pane.size.width, height: pane.size.height)
    }
    .sunlitBackground(.page, base: .stPageBg)
    .environment(\.settingsPR1Density, true)
  }

  @ViewBuilder
  private var tabContent: some View {
    switch selection {
    case .general: generalTab
    case .models: modelsTab
    case .summaries: MeetingSummariesTab(physicalMemoryBytes: physicalMemoryBytes)
    case .callApps: callAppsTab
    case .noteApps: NoteAppsTab()
    case .permissions: permissionsTab
    }
  }

  private var generalTab: some View {
    SettingsContentView {
      VStack(alignment: .leading, spacing: 16) {
        BrandedSection {
          BrandedRow { MeetingCallDetectionRow() }
          BrandedRow { MeetingLiveOverlayRow() }
          BrandedRow { MeetingCallSoundRow() }
          BrandedRow { MeetingTurnsOffDictationRow() }
          BrandedRow { MeetingFollowsCallMuteRow() }
          BrandedRow(showDivider: false) { MeetingCalendarNamesRow() }
        }
        VStack(alignment: .leading, spacing: 8) {
          MeetingAudioKeptLine()
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(MeetingsCopy.whereRecordingsLive)
              .font(.stHelper)
              .foregroundStyle(.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
              transcripts.browser.showMeetings()
              navigation.request(.history)
            } label: {
              Text(MeetingsCopy.showRecordings)
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("meetings.showRecordings")
          }
          MeetingConsentNote()
          // R48: true for every provider. Audio never leaves the Mac; a summary by a cloud model
          // (OpenAI, Gemini, Claude, or an Ollama hosted model) sends its provider the transcript,
          // notes and the meeting details of #4286's facts block.
          Text(
            "Works with any headphones. Recordings stay on your Mac. A summary written by a cloud model sends the transcript, your notes and meeting details to its provider.",
            comment:
              "EnviousMeet page: the footnote. Recordings are kept on the Mac; a cloud model's provider receives the text of a summary."
          )
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
      }
    }
  }

  /// #3973 PR B: the speech model choices (founder 2026-10-27). #4287 PR 2: engine cards like
  /// dictation's Live Preview and Engine tabs; summaries have their own tab.
  private var modelsTab: some View { MeetingModelsTab() }

  private var callAppsTab: some View {
    SettingsContentView {
      BrandedSection {
        BrandedRow(showDivider: false) { MeetingCallAppsRow() }
      }
    }
  }

  private var permissionsTab: some View {
    SettingsContentView {
      BrandedSection {
        BrandedRow { microphonePermissionRow }
        BrandedRow { callSoundPermissionRow }
        BrandedRow { calendarPermissionRow }
        BrandedRow(showDivider: false) { accessibilityPermissionRow }
      }
    }
  }
}

extension MeetingsView {
  /// #5470: the microphone row, drawn like App Settings → Permissions. A status line (R34), not
  /// a setting: search does not land on it.
  fileprivate var microphonePermissionRow: some View {
    SettingsRow(
      notInSettingsMap: .statusLine, icon: "mic",
      title: LocalizedStringResource(
        "Microphone", comment: "EnviousMeet page: the microphone permission row's title."),
      short: LocalizedStringResource(
        "Needed to record your voice in meetings.",
        comment: "EnviousMeet page: what the microphone permission is for."),
      help: LocalizedStringResource(
        "EnviousMeet records your voice with the microphone you dictate with.",
        comment: "EnviousMeet page: help for the microphone permission row.")
    ) {
      MicrophoneRowControl(host: .enviousMeet)
    }
    .rowStatus {
      MicrophoneRowStatus()
    }
  }

  /// #5470: macOS's answer for recording the call sound, read when the row shows.
  fileprivate var callSoundPermissionRow: some View {
    MeetingCallSoundPermissionRow()
  }

  /// #5470: the calendar row. Request Access on a never-asked calendar turns on Name meetings from
  /// my calendar and asks macOS in one click; a refusal leaves the switch off. A status line.
  fileprivate var calendarPermissionRow: some View {
    MeetingCalendarPermissionRow()
  }

  /// #4012: call detection reads which call or meeting page is open through Accessibility, the
  /// permission paste already uses. #5470: the same states and button as App Settings. A status
  /// line.
  fileprivate var accessibilityPermissionRow: some View {
    let control = PermissionsPageControls.accessibility(permissions)
    return SettingsRow(
      notInSettingsMap: .statusLine, icon: "hand.raised",
      title: LocalizedStringResource(
        "Accessibility", comment: "EnviousMeet page: the Accessibility permission row's title."),
      short: LocalizedStringResource(
        "Needed to notice when a call starts.",
        comment: "EnviousMeet page: what the Accessibility permission is for."),
      help: LocalizedStringResource(
        "EnviousMeet uses Accessibility to see whether a call window or meeting page is open when an app starts using your microphone. In Zoom, Teams and Meet calls, it also reads who is talking, so a meeting can show people's names instead of numbered speakers when it can tell them apart. It also sees when you're muted in those calls. It reads this on your Mac and never sends it to Envious Labs. Allow it before a call starts. Pasting your dictation uses the same permission.",
        comment: "EnviousMeet page: help for the Accessibility permission row.")
    ) {
      AccessibilityRowControl(control: control, host: .enviousMeet)
    }
    .rowStatus {
      AccessibilityRowStatus(control: control, host: .enviousMeet)
    }
  }
}

/// #5470: the call sound row. macOS gives no public way to read this permission, so it is read
/// through `SystemAudioPermission` (the private TCC functions EnviousMeet setup uses) each time
/// the row shows and each time the app comes back to the front, off the main thread.
private struct MeetingCallSoundPermissionRow: View {
  static let requestSpoken = LocalizedStringResource(
    "Request call sound access",
    comment: "EnviousMeet page: what VoiceOver says for the call sound's Request Access button.")
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings
  @State private var status: SystemAudioPermission.Status?
  @State private var asking = false

  private var supported: Bool { CallMicrophoneWatcher.isSupported }

  var body: some View {
    let state = PermissionsPageControls.callSound(
      supported: supported, captureOn: settings.meetingCaptureCallSound,
      canAsk: SystemAudioPermission.isAvailable, status: status)
    SettingsRow(
      notInSettingsMap: .statusLine, icon: "speaker.wave.2.circle",
      title: LocalizedStringResource(
        "Call sound",
        comment: "EnviousMeet page: the permission row for recording the sound the Mac plays."),
      short: LocalizedStringResource(
        "Needed to record the other people on a call.",
        comment: "EnviousMeet page: what the call sound permission is for."),
      help: LocalizedStringResource(
        "Only the sound is recorded, never your screen.",
        comment: "EnviousMeet page: help for the call sound permission row.")
    ) {
      switch state {
      case .granted:
        PermissionAllowedBadge(
          spoken: LocalizedStringResource(
            "Call sound access granted",
            comment: "EnviousMeet page: status when the call sound permission is granted."))
      case .request:
        PermissionRequestButton(spoken: Self.requestSpoken) { ask() }
          .disabled(asking)
          .settingsArrivalWithoutInheritedPlace()
      case .denied, .cannotAsk:
        PermissionRequestButton(spoken: Self.requestSpoken) {
          permissions.openSystemAudioRecordingSettings()
        }
        .settingsArrivalWithoutInheritedPlace()
      case .notUsed, .olderMac:
        EmptyView()
      }
    }
    .rowStatus {
      switch state {
      case .denied:
        Text(
          "Call sound access denied",
          comment: "EnviousMeet page: macOS does not let EnviousWispr record the call sound."
        ).settingsHelperCopy()
      case .cannotAsk:
        Text(
          "macOS asks the first time you record the call sound.",
          comment: "EnviousMeet page: the call sound permission cannot be read on this Mac."
        ).settingsHelperCopy()
      case .notUsed:
        Text(
          "Not used while Record only my voice is on.",
          comment:
            "EnviousMeet page: the call sound is not recorded, so its permission is not needed."
        ).settingsHelperCopy()
      case .olderMac:
        Text(
          "Needs macOS 14.2 or later.",
          comment: "EnviousMeet page: this Mac cannot record the call sound."
        ).settingsHelperCopy()
      case .granted, .request:
        EmptyView()
      }
    }
    .task(id: settings.meetingCaptureCallSound) { await refresh() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      Task { await refresh() }
    }
  }

  private func refresh() async {
    guard supported, settings.meetingCaptureCallSound else { return }
    status = await Self.readStatus()
  }

  /// The TCC preflight is a synchronous call into another process; it never runs on main.
  @concurrent private static func readStatus() async -> SystemAudioPermission.Status {
    SystemAudioPermission.status()
  }

  /// Makes macOS ask. A refusal shows the denied row at once; only the next click opens System
  /// Settings. An answer counts as the call sound explained, as in EnviousMeet setup.
  private func ask() {
    guard !asking else { return }
    asking = true
    Task {
      let answer = await SystemAudioPermission.request()
      if answer != .unknown { settings.meetingCallSoundExplained = true }
      status = answer
      asking = false
    }
  }
}

/// #5470: the calendar row; its never-asked Request Access shares `MeetingCalendarNames.turnOn`
/// with the Name meetings from my calendar switch.
private struct MeetingCalendarPermissionRow: View {
  static let requestSpoken = LocalizedStringResource(
    "Request calendar access",
    comment: "EnviousMeet page: what VoiceOver says for the calendar's Request Access button.")
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings
  @Environment(MeetingOnboardingModel.self) private var onboarding: MeetingOnboardingModel?
  @State private var asking = false

  var body: some View {
    let access = PermissionsPageControls.calendar(permissions.calendarStatus)
    SettingsRow(
      notInSettingsMap: .statusLine, icon: "calendar",
      resolvedTitle: String(
        localized: "Calendar", comment: "EnviousMeet page: the calendar permission row's title."),
      resolvedShort: String(
        localized: "Needed to name meetings after your calendar events.",
        comment: "EnviousMeet page: what the calendar permission is for."),
      // The button here turns on calendar names, so the help says what the switch's help says.
      resolvedHelp: String(
        localized:
          "macOS asks for full calendar access. EnviousMeet reads the event at the time a meeting starts to name it and to note who was invited, and never changes your calendar.",
        comment: "EnviousMeet page: help for the calendar permission row.")
        + " " + String(localized: MeetingsCopy.calendarNamesHelp)
    ) {
      switch access {
      case .granted:
        PermissionAllowedBadge(
          spoken: LocalizedStringResource(
            "Calendar access granted",
            comment: "EnviousMeet page: status when calendar access is granted."))
      case .request:
        PermissionRequestButton(spoken: Self.requestSpoken) {
          guard !asking else { return }
          onboarding?.noteCalendarNamesChoice()
          asking = true
          Task {
            await MeetingCalendarNames.turnOn(settings: settings, permissions: permissions)
            asking = false
          }
        }
        .disabled(asking)
        .settingsArrivalWithoutInheritedPlace()
      case .denied:
        PermissionRequestButton(spoken: Self.requestSpoken) { permissions.openCalendarSettings() }
          .settingsArrivalWithoutInheritedPlace()
      case .unavailable:
        EmptyView()
      }
    }
    .rowStatus {
      switch access {
      case .denied:
        Text(
          "Calendar access denied",
          comment: "EnviousMeet page: macOS does not let EnviousWispr read the calendar."
        ).settingsHelperCopy()
      case .unavailable: PermissionUnavailableLine()
      case .granted, .request: EmptyView()
      }
    }
  }
}

/// General: how long meeting audio is kept, read from the saved Recordings setting (never a
/// staged, unapplied choice), with a route to where it is changed. The review before a shorter
/// period lives on Recordings, so this line only links there.
private struct MeetingAudioKeptLine: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(\.settingsNavigate) private var navigate

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(MeetingsCopy.audioKept(settings.meetingRecordingRetention))
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      Button {
        navigate(.appSettings(.recordings))
      } label: {
        Text(MeetingsCopy.changeKeepPeriod)
      }
      .buttonStyle(.link)
      .accessibilityIdentifier("meetings.changeKeepPeriod")
    }
  }
}

/// EnviousMeet copy that the Settings Map also reads, so the page and its search entries share
/// one owner (#3482 title ownership).
enum MeetingsCopy {
  static let startRecording = LocalizedStringResource(
    "Record a meeting", comment: "EnviousMeet: the button that starts a meeting recording.")
  static let whereRecordingsLive = LocalizedStringResource(
    "Start and stop a recording from the menu bar. Your recordings are in History.",
    comment: "EnviousMeet page: where recording is controlled and where recordings are.")
  /// The saved Recordings keep period for meeting audio (App Settings > Recordings), in words.
  static func audioKept(_ retention: MeetingRecordingRetention) -> LocalizedStringResource {
    switch retention {
    case .day30:
      LocalizedStringResource(
        "Meeting audio is kept for 30 days, then removed. The transcript stays. A recording still in use may be kept longer.",
        comment:
          "EnviousMeet page: how long meeting audio is kept when Recordings is set to 30 days.")
    case .day90:
      LocalizedStringResource(
        "Meeting audio is kept for 90 days, then removed. The transcript stays. A recording still in use may be kept longer.",
        comment:
          "EnviousMeet page: how long meeting audio is kept when Recordings is set to 90 days.")
    case .forever: keptUntilDeleted
    }
  }
  static let changeKeepPeriod = LocalizedStringResource(
    "Change in Recordings",
    comment:
      "EnviousMeet page: opens App Settings, Recordings, where the meeting audio keep period is set."
  )
  static let keptUntilDeleted = LocalizedStringResource(
    "Each recording keeps its audio until you delete it. Delete the audio alone to keep the transcript.",
    comment: "EnviousMeet page: how long recordings and their audio are kept.")
  static let showRecordings = LocalizedStringResource(
    "Show recordings",
    comment: "EnviousMeet page: opens History with the Meetings filter.")
  static let callSoundTitle = LocalizedStringResource(
    "Record only my voice",
    comment:
      "EnviousMeet page: switch that leaves out what the Mac plays, like a call, and records only the microphone."
  )
  static let callSoundShort = LocalizedStringResource(
    "Leaves out the sound your Mac plays, like the other people on a call.",
    comment: "EnviousMeet page: the short line under Record only my voice.")
  static let writeSummaryTitle = LocalizedStringResource(
    "Write a summary when a meeting ends",
    comment: "EnviousMeet page: switch that writes a summary of each meeting automatically.")
  static let writeSummaryShort = LocalizedStringResource(
    "The summary engine on this tab writes a summary of each meeting.",
    comment: "EnviousMeet page: the short line under Write a summary when a meeting ends.")
  static let writeSummaryHelp = LocalizedStringResource(
    "The summary engine on this tab uses the transcript, your notes, your name, any role or company you entered, and meeting details such as the start time, call app, calendar event title and invitees. If you leave your name blank, it can come from the invite or your Mac account. If you choose OpenAI, it receives this information through your ChatGPT plan or API key. If you choose Gemini or Claude, that service receives it through your API key. An Ollama hosted model sends it to Ollama's servers. EG-M, Apple Intelligence and Ollama models on this Mac keep it on your Mac. Turning this off does not stop a summary that has already started. In History you can write a summary for any meeting that has a transcript.",
    comment: "EnviousMeet page: help for Write a summary when a meeting ends.")
  // #4287: the Summaries tab's engine card.
  static let summaryEngineTitle = LocalizedStringResource(
    "Summary engine",
    comment:
      "EnviousMeet Summaries tab: the card that picks the AI engine that writes meeting summaries.")
  static let summaryEngineShort = LocalizedStringResource(
    "The AI that writes your meeting summaries. Separate from AI Polish for dictation.",
    comment: "EnviousMeet Summaries tab: the line under Summary engine.")
  static let summaryEngineNone = LocalizedStringResource(
    "No summary engine chosen",
    comment: "EnviousMeet Summaries tab: no engine is picked, so no summary is written.")
  static let summaryEngineNoneShort = LocalizedStringResource(
    "Choose an engine when you are ready. Meetings are not summarized until then.",
    comment: "EnviousMeet Summaries tab: the line under No summary engine chosen.")
  static let chooseSummaryEngine = LocalizedStringResource(
    "Choose summary model",
    comment:
      "EnviousMeet Summaries tab: VoiceOver name of the Choose model button while no summary engine is chosen."
  )
  static let changeSummaryEngine = LocalizedStringResource(
    "Change summary engine",
    comment:
      "EnviousMeet Summaries tab: VoiceOver name of the Change button for the summary engine.")
  static let keepCurrentSummaryEngine = LocalizedStringResource(
    "Keep current summary engine",
    comment: "EnviousMeet Summaries tab: closes the engine choices without changing the engine.")
  // #4287 PR 2: the Models tab's engine cards.
  static let changeLiveWordsEngine = LocalizedStringResource(
    "Change Live Preview engine",
    comment:
      "EnviousMeet Models tab: VoiceOver name of the Change button for the Live Preview engine.")
  static let liveWordsAppleTagline = LocalizedStringResource(
    "Uses Apple's speech recognition. Some languages need an Apple language download. Needs macOS 26.",
    comment:
      "EnviousMeet Models tab, Live Preview: the Apple engine card's line. Apple is a product name."
  )
  static let liveWordsUniversalTagline = LocalizedStringResource(
    "Works on macOS 14 and later, in more languages. Needs a download before first use.",
    comment:
      "EnviousMeet Models tab, Live Preview: the Universal engine card's line. Universal is the engine's name."
  )
  static let liveWordsAppleNeedsMacOS = LocalizedStringResource(
    "Not on this Mac. Needs macOS 26.",
    comment:
      "EnviousMeet Models tab, Live Preview: the Apple engine card when this Mac cannot run it.")
  static let engineComingSoon = LocalizedStringResource(
    "Coming soon",
    comment:
      "EnviousMeet Summaries and Models tabs: an engine card that is not ready yet and cannot be picked."
  )
  static let engineRequires16GBMemory = LocalizedStringResource(
    "Requires 16 GB memory",
    comment:
      "EnviousMeet Summaries tab: shown on the EG-M engine card on Macs with less than 16 GB of memory."
  )
  static let summaryEngineCantSummarize = LocalizedStringResource(
    "Can't write summaries",
    comment:
      "EnviousMeet Summaries tab: status of a chosen engine or model that cannot write summaries.")
  static let turnsOffDictationTitle = LocalizedStringResource(
    "Turn off dictation during meetings",
    comment:
      "EnviousMeet page: switch that makes the dictation key record nothing while a meeting records."
  )
  static let turnsOffDictationShort = LocalizedStringResource(
    "The dictation key records nothing while a meeting is recording.",
    comment: "EnviousMeet page: the short line under Turn off dictation during meetings.")
  static let turnsOffDictationHelp = LocalizedStringResource(
    "Dictation is off during meetings. Turn it back on in EnviousMeet settings. A dictation that already started before the meeting finishes normally.",
    comment:
      "EnviousMeet page: help for Turn off dictation during meetings. The founder's sentence (#4069)."
  )
  // #4248: follow the call app's mute button.
  static let followsCallMuteTitle = LocalizedStringResource(
    "Leave my voice out when I'm muted",
    comment:
      "EnviousMeet page: switch that leaves the user's microphone out of the meeting while the call app shows them muted."
  )
  static let followsCallMuteShort = LocalizedStringResource(
    "Follows the mute button in supported Zoom, Teams and Google Meet calls.",
    comment: "EnviousMeet page: the short line under Leave my voice out when I'm muted.")
  static let followsCallMuteHelp = LocalizedStringResource(
    "Follows the mute button in supported Zoom, Teams and Google Meet calls. Brief audio around mute changes may be kept or omitted. While EnviousMeet checks your mute state, or cannot read it, your voice is recorded as usual.",
    comment:
      "EnviousMeet page: help for Leave my voice out when I'm muted (#4248 plan section 3.4).")
  // #4105: Live words and Transcript language.
  static let liveWordsTitle = LocalizedStringResource(
    "Live Preview",
    comment:
      "EnviousMeet page: row that picks the engine and language for the words shown while a meeting records. German: Live-Vorschau."
  )
  static let liveWordsShort = LocalizedStringResource(
    "The engine and language for words shown while a meeting records.",
    comment: "EnviousMeet page: the short line under Live Preview.")
  static let liveWordsHelp = LocalizedStringResource(
    "Live Preview shows what is said into your microphone and in the call while a meeting records. Apple uses this Mac's speech recognition and needs macOS 26 and a download for each language. Universal works on any supported Mac and needs one download, which starts when you choose it. Apple downloads cannot start while a meeting records or is being transcribed. Start the download again after the meeting. A Universal download asked for during a meeting starts by itself when the meeting ends. The full transcript is written after the meeting and does not depend on Live Preview.",
    comment: "EnviousMeet page: help for Live Preview.")
  static let chooseEngine = LocalizedStringResource(
    "Choose an engine",
    comment: "EnviousMeet page, Live Preview: the engine menu before an engine is chosen.")
  static let appleNotOnThisMac = LocalizedStringResource(
    "Apple (not on this Mac)",
    comment:
      "EnviousMeet page, Live Preview: the Apple engine in the engine menu when this Mac cannot run it (macOS 26 needed). Apple is a product name."
  )
  static let liveWordsChooseEngine = LocalizedStringResource(
    "Choose an engine to see words while a meeting records.",
    comment:
      "EnviousMeet Transcription tab, Live Preview: the one line that asks for an engine when none is chosen."
  )
  static let liveLanguageNeedsEngine = LocalizedStringResource(
    "Choose a Live Preview engine first.",
    comment:
      "EnviousMeet Transcription tab, Live Preview language: why Change is unavailable when no engine is chosen."
  )
  static let liveLanguageChecking = LocalizedStringResource(
    "Available once the engine has checked its languages.",
    comment:
      "EnviousMeet Transcription tab, Live Preview language: why Change is unavailable while the engine's languages are not known yet."
  )
  static let chooseLanguage = LocalizedStringResource(
    "Choose a language",
    comment: "EnviousMeet page, Live Preview: the language menu before a language is chosen.")
  static let liveWordsChecking = LocalizedStringResource(
    "Checking",
    comment: "EnviousMeet page, Live Preview: while the app reads which languages this Mac has.")
  /// #4320: the status chip when no live engine and language are chosen.
  static let liveStatusNotSetUp = LocalizedStringResource(
    "Not set up",
    comment:
      "EnviousMeet Models tab, live engine status chip: no engine and language are chosen yet.")
  /// #4320: the Apple live engine card's Download size: Apple downloads each language itself.
  static let liveSpecAppleDownload = LocalizedStringResource(
    "Language download from Apple",
    comment:
      "EnviousMeet Models tab, Apple live engine card, Download size row: each language is downloaded by macOS from Apple, so there is no single size."
  )
  /// #4320: a live engine card's Languages row. The placeholder is a count of languages.
  static func liveSpecLanguages(_ count: Int) -> String {
    String(
      localized: "\(count) languages",
      comment:
        "EnviousMeet Models tab, live engine card, Languages row: how many languages the engine can show. The placeholder is a number."
    )
  }
  static func liveWordsSuggested(_ language: String) -> String {
    String(
      localized: "Not set up yet. Download \(language) to start.",
      comment:
        "EnviousMeet page, Live Preview: nothing chosen yet; the placeholder is the language the app suggests from dictation's language."
    )
  }
  static func liveWordsNotDownloaded(_ language: String) -> String {
    String(
      localized: "\(language) is not downloaded.",
      comment:
        "EnviousMeet page, Live Preview: the chosen language's model is not on this Mac. The placeholder is a language name."
    )
  }
  static func liveWordsDownloading(_ language: String) -> String {
    String(
      localized: "Downloading \(language)",
      comment:
        "EnviousMeet page, Live Preview: the chosen language's model is downloading. The placeholder is a language name."
    )
  }
  static let liveWordsFailed = LocalizedStringResource(
    "The download did not finish.",
    comment:
      "EnviousMeet page, Live Preview: the last download of the chosen language failed; Try Again is beside it."
  )
  static let liveWordsDownloadUnavailable = LocalizedStringResource(
    "Download is not available right now.",
    comment:
      "EnviousMeet page, Live Preview: the Universal engine download could not start (it is turned off for this version)."
  )
  static let liveWordsAppleUnavailable = LocalizedStringResource(
    "Apple's meeting speech is not available on this Mac. Choose Universal.",
    comment:
      "EnviousMeet page, Live Preview: Apple was chosen but this Mac cannot run it (macOS 26 needed)."
  )
  static let transcriptLanguageTitle = LocalizedStringResource(
    "Transcript language",
    comment: "EnviousMeet page: row that picks the language of the full meeting transcript.")
  static let transcriptLanguageShort = LocalizedStringResource(
    "The language of the full transcript written after a meeting.",
    comment: "EnviousMeet page: the short line under Transcript language.")
  static let transcriptLanguageHelp = LocalizedStringResource(
    "Choose a language when your meetings are always in it. Transcribe again also uses this language.",
    comment:
      "EnviousMeet page: help for Transcript language. Transcribe again is the menu item on a meeting's page that writes its transcript again."
  )

  // MARK: #3973 C3: Transcript engine

  static let transcriptEngineTitle = LocalizedStringResource(
    "Transcription model",
    comment:
      "EnviousMeet page, Transcription tab: row that picks the speech model (Parakeet or Whisper) that writes the full meeting transcript."
  )
  static let transcriptEngineShort = LocalizedStringResource(
    "The model that writes the full transcript after a meeting.",
    comment: "EnviousMeet page: the short line under Transcription model.")
  /// #5414: why another model than the one chosen wrote this transcript, from the saved record.
  /// `language` is the meeting's language when `requested` did not know it; a record without it
  /// says the model was unavailable.
  static func fallbackNote(
    used: MeetingEngineChoice, requested: MeetingEngineChoice,
    reason: MeetingTranscriptFallbackReason, language: String?
  ) -> String {
    // The family names: the record does not say which Parakeet wrote it.
    let used = used.modelID.displayName
    let requested = requested.modelID.displayName
    switch reason {
    case .notDownloaded:
      return String(
        localized: "Used \(used) because \(requested) was not on this Mac.",
        comment:
          "History meeting: note under the facts. 1: model used, 2: model chosen for meetings.")
    case .languageNotSupported:
      guard let language else { return unavailableNote(used: used, requested: requested) }
      let name = LanguageCatalog.entry(for: language).nameInSentence
      return String(
        localized: "Used \(used) because \(requested) does not know \(name).",
        comment:
          "History meeting: note under the facts. 1: model used, 2: model chosen for meetings, 3: language name."
      )
    case .deliveryDisabled, .modelUnavailable:
      return unavailableNote(used: used, requested: requested)
    }
  }

  private static func unavailableNote(used: String, requested: String) -> String {
    String(
      localized: "Used \(used) because \(requested) was unavailable.",
      comment:
        "History meeting: note under the facts; the chosen model was turned off or could not run. 1: model used, 2: model chosen for meetings."
    )
  }

  /// #4320: the Live Preview language row (its own Settings Map place) and its window's title.
  static let liveLanguageTitle = LocalizedStringResource(
    "Live Preview language",
    comment:
      "EnviousMeet Models tab: row that picks the language live text is shown in while a meeting records; also the title of its language window."
  )
  static let liveLanguageShort = LocalizedStringResource(
    "The language Live Preview listens for during a meeting.",
    comment: "EnviousMeet Models tab: the short line under Live Preview language.")
  /// #4320: the heading over the Live Preview language window's list.
  static let liveLanguageListHeading = LocalizedStringResource(
    "AVAILABLE FOR LIVE PREVIEW",
    comment:
      "EnviousMeet Models tab, Live Preview language window: heading over the languages the chosen live engine can show."
  )
  static let calendarNamesTitle = LocalizedStringResource(
    "Name meetings from my calendar",
    comment: "EnviousMeet page: switch that names a meeting after the calendar event at its start.")
  static let calendarNamesShort = LocalizedStringResource(
    "Uses the title of the calendar event at the time the meeting starts.",
    comment: "EnviousMeet page: the short line under Name meetings from my calendar.")
  static let calendarNamesHelp = LocalizedStringResource(
    "When a meeting starts, EnviousMeet looks for the calendar event at that time and uses its title. If several events overlap, it prefers one with a meeting link or a place, and otherwise keeps the date as the name. Who was invited is saved with the meeting on your Mac and helps write its summary, so it goes to the summary provider you chose and never to Envious Labs. If you send notes to a notes app, it also helps find the client's folder, and the names are in the note. Turning this off stops reading your calendar; what a meeting already saved stays until you delete the meeting. Your calendar is read on your Mac and never changed. You can rename any meeting in History.",
    comment: "EnviousMeet page: help for Name meetings from my calendar.")
  static let callDetectionTitle = LocalizedStringResource(
    "When a call starts",
    comment: "EnviousMeet page: the choice of what happens when a call app starts a call.")
  static let callDetectionShort = LocalizedStringResource(
    "EnviousMeet can ask to record when a call app starts using your microphone.",
    comment: "EnviousMeet page: the short line under When a call starts.")
  static let callDetectionHelp = LocalizedStringResource(
    "Ask offers to record when a call app uses the microphone. Start by itself can record without asking. Calling sites in a browser, like Google Voice, HubSpot and Aircall, always ask first. Off disables call prompts and automatic recording. A recording you start manually can still be linked to an already detected call. Confirmed endings in the native Zoom or Teams app show a 10-second countdown with Keep recording. For uncertain browser endings, recording continues unless you choose Stop recording. Call detection never auto-stops an unlinked recording.",
    comment: "EnviousMeet page: help for When a call starts.")
  static func callDetectionChoice(_ mode: CallDetectionPolicy.Mode) -> LocalizedStringResource {
    switch mode {
    case .ask:
      LocalizedStringResource(
        "Ask", comment: "EnviousMeet page: When a call starts, ask to record.")
    case .startByItself:
      LocalizedStringResource(
        "Start by itself",
        comment: "EnviousMeet page: When a call starts, start recording without asking.")
    case .off:
      LocalizedStringResource("Off", comment: "EnviousMeet page: When a call starts, do nothing.")
    }
  }
  static let callDetectionNeedsNewerMacOS = LocalizedStringResource(
    "Noticing calls needs macOS 14.2 or later. You can still start recordings from the menu bar.",
    comment: "EnviousMeet page: below macOS 14.2 call detection cannot run.")
  static let liveOverlayTitle = LocalizedStringResource(
    "Live recording overlay",
    comment: "EnviousMeet page: 3-mode visibility choice while recording a meeting.")
  static let liveOverlayShort = LocalizedStringResource(
    "Asks macOS to leave the overlay out of screen shares. A full-screen share can still show it. Use Max Stealth when sharing your whole screen.",
    comment:
      "EnviousMeet page: short helper line under Live recording overlay disclosing best-effort screen-share behavior."
  )
  static let liveOverlayHelp = LocalizedStringResource(
    "Max Stealth shows only the animated menu bar icon. Floating Pill shows a draggable timer pill with Notes, Stop, and Hide. Notes Overlay shows a draggable notes card while recording. Both floating modes ask macOS to stay out of screen shares, though a full-screen share can still show them depending on the call app. Use Max Stealth when sharing your whole screen.",
    comment: "EnviousMeet page: help for Live recording overlay.")
  static func liveOverlayChoice(_ mode: MeetingLiveOverlayMode) -> LocalizedStringResource {
    switch mode {
    case .maxStealth:
      LocalizedStringResource(
        "Max Stealth",
        comment: "EnviousMeet page: Live recording overlay choice showing only the menu bar icon.")
    case .floatingPill:
      LocalizedStringResource(
        "Floating Pill",
        comment: "EnviousMeet page: Live recording overlay choice showing a compact timer pill.")
    case .notesOverlay:
      LocalizedStringResource(
        "Notes Overlay",
        comment: "EnviousMeet page: Live recording overlay choice showing a floating notes card.")
    }
  }
  static let callAppsTitle = LocalizedStringResource(
    "Notice calls in",
    comment: "EnviousMeet page: the list of call apps EnviousMeet watches, each with a switch.")
  static let callAppsShort = LocalizedStringResource(
    "Turn off an app to never be asked about its calls.",
    comment: "EnviousMeet page: the short line under Notice calls in.")
  static let callAppsHelp = LocalizedStringResource(
    "EnviousMeet checks which app uses your microphone and whether a call window or meeting page is open. It checks on your Mac and never sends this anywhere. Added apps are watched by microphone use without needing Accessibility window inspection, and they always ask before recording. Meetings in a browser covers Google Meet, Zoom, Microsoft Teams, Webex, Whereby, Jitsi and Slack huddles, plus calling sites like Google Voice, HubSpot and Aircall, and Ktalk room pages, in Chrome, Safari, Arc, Dia, Edge, Brave, Opera, Vivaldi, Zen, Comet, ChatGPT Atlas and Yab.",
    comment: "EnviousMeet page: help for Notice calls in. App and browser names are not translated."
  )
  static let customCallAppAdd = LocalizedStringResource(
    "Add app...",
    comment: "EnviousMeet Call Apps tab: opens a picker to add a desktop calling app.")
  static let customCallAppRemove = LocalizedStringResource(
    "Remove",
    comment: "EnviousMeet Call Apps tab: removes a user-added calling app from the list.")
  static let customCallAppDetail = LocalizedStringResource(
    "Always asks before recording. Detects calls by microphone use.",
    comment: "EnviousMeet Call Apps tab: short line under a user-added calling app.")
  static let customCallAppNoBundleID = LocalizedStringResource(
    "Couldn't read that app's identifier.",
    comment:
      "EnviousMeet Call Apps tab: inline error when the selected app has no bundle identifier.")
  static let customCallAppSelfError = LocalizedStringResource(
    "EnviousWispr can't be added as a call app.",
    comment: "EnviousMeet Call Apps tab: inline error when the user picks EnviousWispr itself.")
  static let customCallAppBuiltInError = LocalizedStringResource(
    "That app is already in the list above.",
    comment: "EnviousMeet Call Apps tab: inline error when the user picks a built-in call app.")
  static let browserMeetings = LocalizedStringResource(
    "Meetings in a browser",
    comment:
      "EnviousMeet page: the switch for meetings in any web browser, like Google Meet in Chrome.")
  static let browserMeetingsDetail = LocalizedStringResource(
    "Google Meet, Zoom, Teams, Webex and more, in Chrome, Safari, Arc and other browsers.",
    comment:
      "EnviousMeet Call Apps tab: the grey line under Meetings in a browser. App and browser names are not translated."
  )
  static let callAppsPausedByGeneral = LocalizedStringResource(
    "Call detection is off, so these switches are paused. Your choices are kept.",
    comment:
      "EnviousMeet Call Apps tab: why every app switch is disabled; call detection is Off on the General tab."
  )
  static let openGeneral = LocalizedStringResource(
    "Open General",
    comment:
      "EnviousMeet Call Apps tab: goes to the General tab, where call detection is set. It changes nothing."
  )
  static let callAppsPrivacy = LocalizedStringResource(
    "EnviousMeet checks for calls on your Mac and never sends this anywhere.",
    comment: "EnviousMeet Call Apps tab: the privacy line under the list of call apps.")
  static let callSoundHelp = LocalizedStringResource(
    "Off records your microphone and the sound your Mac plays, so the other people on a call are in the transcript. On records only your microphone. Without headphones, your microphone still hears the call through your speakers. The choice applies to the next meeting you start.",
    comment: "EnviousMeet page: help for Record only my voice.")
  /// #4058: the order the call choices are shown in. Display only; stored values keep the
  /// `CallDetectionPolicy.Mode` raw values.
  static let callDetectionDisplayOrder: [CallDetectionPolicy.Mode] = [.off, .ask, .startByItself]
}
