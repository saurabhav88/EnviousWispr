import AppKit
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprServices
import SwiftUI

/// EnviousMeet's shared controls (#3972 §3.8, R34): the call-sound explainer (coverage C5), the
/// live recording panel, the after-recording progress, the notice banner and the call-sound
/// switch. The EnviousMeet page (settings) and History's Meetings tab use the same views, so the
/// two can never say a recording differently. Every Start goes through `MeetingStartFlow`, the
/// route the menu bar uses; Stop goes straight to `MeetingCoordinator`.

/// Shown before the first Start that records the call sound, before macOS asks.
struct MeetingCallSoundExplainer: View {
  @Environment(MeetingStartFlow.self) private var startFlow

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(
        "macOS will ask to let EnviousWispr record the sound your Mac plays. Only the sound is recorded, never your screen.",
        comment:
          "EnviousMeet: shown once before the first meeting that records the call sound, before the macOS permission prompt."
      )
      .font(.stBody)
      .foregroundStyle(.stTextPrimary)
      .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 10) {
        Button {
          Task { await startFlow.continueAfterExplainer() }
        } label: {
          EnviousButtonLabel(
            LocalizedStringResource(
              "Continue",
              comment: "EnviousMeet: starts the recording after the call-sound explanation."))
        }
        .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
        .accessibilityIdentifier("meetings.explainer.continue")
        Button {
          startFlow.cancelExplainer()
        } label: {
          EnviousButtonLabel(
            LocalizedStringResource(
              "Cancel",
              comment: "EnviousMeet: closes the call-sound explanation without recording."))
        }
        .settingsButton(.quiet, isEnabled: true, shortcut: .cancelAction)
        .accessibilityIdentifier("meetings.explainer.cancel")
      }
    }
    .padding(12)
    .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: 10))
  }
}

/// The recording as it happens: elapsed time, input status, recovery controls and Stop.
struct MeetingLivePanel: View {
  let meetingID: UUID
  let startedAt: Date
  let callApp: CallAppFamily?
  let microphoneAvailable: Bool
  @Environment(MeetingCoordinator.self) private var meetings
  @Environment(PermissionsService.self) private var permissions
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.md) {
          recordingLabel
          Spacer(minLength: DesignSpacing.md)
          HStack(spacing: DesignSpacing.md) { inputStatus }
            .fixedSize()
          stopButton
        }
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          HStack {
            recordingLabel
            Spacer(minLength: DesignSpacing.md)
            stopButton
          }
          WrappingHStack(spacing: DesignSpacing.md) { inputStatus }
        }
      }
      if let line = MeetingsPresentation.muteLine(meetings.muteState, callApp: meetings.muteCallApp)
      {
        Text(line)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("meetings.muteLine")
      }
      if let line = MeetingsPresentation.callSoundLine(meetings.callSoundStatus) {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
          Text(line)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          if MeetingsPresentation.offersCallSoundFix(meetings.callSoundStatus) {
            Button {
              permissions.openSystemAudioRecordingSettings()
            } label: {
              EnviousButtonLabel(
                LocalizedStringResource(
                  "Open System Settings",
                  comment:
                    "EnviousMeet: opens the macOS privacy setting for recording the Mac's sound."))
            }
            .settingsButton(.quiet, isEnabled: true)
            .accessibilityIdentifier("meetings.callSoundFix")
          }
        }
        .font(.stHelper)
      }
      if settings.meetingTurnsOffDictation {
        Text(DictationNarrator.copy(for: .dictationOffDuringMeeting))
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      } else {
        Text(
          "You can keep dictating while EnviousMeet records.",
          comment: "EnviousMeet: while a meeting records."
        )
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
      }
    }
    .padding(SettingsLayout.rowPaddingH)
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: DesignRadius.xl))
    .overlay {
      RoundedRectangle(cornerRadius: DesignRadius.xl)
        .strokeBorder(Color.stError.opacity(0.45))
        .allowsHitTesting(false)
    }
  }

  private var recordingLabel: some View {
    HStack(spacing: DesignSpacing.md) {
      Image(systemName: "record.circle.fill")
        .foregroundStyle(.stError)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
          let elapsed = MeetingsPresentation.elapsed(from: startedAt, to: context.date)
          Text("Recording · \(elapsed)", comment: "Meeting recording status with elapsed time.")
            .font(.stRowLabel.monospacedDigit())
            .accessibilityLabel(
              Text(
                "Recording for \(elapsed)",
                comment: "EnviousMeet, VoiceOver: how long the meeting has been recording."))
        }
        if let callApp {
          Text(verbatim: callApp.displayName)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
      }
    }
  }

  private var stopButton: some View {
    Button(role: .destructive) {
      Task {
        guard case .recording(let id, _) = meetings.phase, id == meetingID else { return }
        await meetings.stop(reason: .user)
      }
    } label: {
      EnviousButtonLabel(
        LocalizedStringResource(
          "Stop Recording",
          comment: "EnviousMeet: the button that stops the meeting recording."),
        size: .medium, systemImage: "stop.circle")
    }
    .settingsButton(size: .medium, isEnabled: true)
    .accessibilityIdentifier("meetings.stop")
  }

  @ViewBuilder private var inputStatus: some View {
    if !microphoneAvailable {
      Label("Microphone unavailable", systemImage: "mic.slash")
        .font(.stHelper)
        .foregroundStyle(.stError)
    } else if meetings.muteState != .muted {
      Label("Microphone on", systemImage: "mic")
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
    }
    if meetings.callSoundStatus == .captured {
      Label("Call audio on", systemImage: "speaker.wave.2")
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .help(
          Text("Call sound", comment: "EnviousMeet: the level meter for the sound the Mac plays."))
    }
  }
}

/// The after-recording work, the way Transcribe a File shows its own (#3972 R36, R40): the
/// stage, a progress bar, and why it waits when a dictation is running.
struct MeetingProcessingPanel: View {
  let processing: MeetingCoordinator.Processing
  @Environment(MeetingCoordinator.self) private var meetings

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        MeetingsPresentation.stage(processing, waitingOnSummary: meetings.passWaitsOnSummary)
      )
      .font(.stRowTitle)
      .foregroundStyle(.stTextPrimary)
      if let fraction = MeetingsPresentation.progress(processing) {
        ProgressView(value: fraction)
      } else {
        ProgressView().progressViewStyle(.linear)
      }
      Text(
        "Meeting work never slows your dictation: it waits while you dictate.",
        comment: "EnviousMeet: under the transcript progress bar."
      )
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
    }
    .padding(14)
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 12))
    .accessibilityElement(children: .combine)
  }
}

/// Why the last Start or recording needs attention, with its fix where one exists.
struct MeetingNoticeBanner: View {
  let notice: MeetingCoordinator.Notice
  @Environment(MeetingCoordinator.self) private var meetings
  @Environment(MeetingStartFlow.self) private var startFlow
  @Environment(\.openURL) private var openURL

  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "exclamationmark.circle")
        .foregroundStyle(.stWarning)
        .accessibilityHidden(true)
      Text(MeetingsPresentation.notice(notice))
        .font(.stBody)
        .foregroundStyle(.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      if MeetingsPresentation.offersMicrophoneFix(notice) {
        Button {
          Task { await startFlow.fixMicrophone() }
        } label: {
          EnviousButtonLabel(
            LocalizedStringResource(
              "Allow Microphone",
              comment:
                "EnviousMeet: asks macOS for microphone access, or opens System Settings if it was refused."
            ))
        }
        .settingsButton(isEnabled: true)
        .settingsArrivalWithoutInheritedPlace()
        .accessibilityIdentifier("meetings.allowMicrophone")
      }
      if MeetingsPresentation.offersMicrophoneHelp(notice) {
        Button {
          openURL(DictationNarrator.microphoneNotRespondingHelpURL)
        } label: {
          EnviousButtonLabel(verbatim: DictationNarrator.microphoneHelpButtonLabel)
        }
        .settingsButton(isEnabled: true)
        .settingsArrivalWithoutInheritedPlace()
        .accessibilityLabel(Text(verbatim: DictationNarrator.microphoneHelpAccessibilityLabel))
        .accessibilityIdentifier("meetings.microphoneHelp")
      }
      Button {
        meetings.dismissNotice()
      } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        Text("Dismiss", comment: "EnviousMeet: closes a notice about the last recording."))
    }
    .padding(12)
    .background(Color.stWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    .accessibilityElement(children: .contain)
  }
}

/// "Record only my voice" (#4058): `meetingCaptureCallSound` shown the other way round, so on
/// means the call sound is left out. Always on the General tab, so search can always land on it;
/// read when the next meeting starts.
struct MeetingCallSoundRow: View {
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsRow(
      map: .id(.meetingCaptureCallSound), icon: "speaker.wave.2",
      help: MeetingsCopy.callSoundHelp
    ) {
      Toggle(
        "",
        isOn: Binding(
          get: { !settings.meetingCaptureCallSound },
          set: { settings.meetingCaptureCallSound = !$0 })
      )
      .labelsHidden()
      .toggleStyle(BrandedToggleStyle())
      .fixedSize()
      .accessibilityLabel(Text(MeetingsCopy.callSoundTitle))
    }
  }
}

/// "Write a summary when a meeting ends" (#3972 R39): read when each meeting becomes ready.
struct MeetingWriteSummaryRow: View {
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsRow(
      map: .id(.meetingWriteSummary), icon: "list.bullet.rectangle",
      help: MeetingsCopy.writeSummaryHelp
    ) {
      Toggle("", isOn: $settings.meetingWriteSummary)
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .accessibilityLabel(Text(MeetingsCopy.writeSummaryTitle))
    }
  }
}

/// "Leave my voice out when I'm muted" (#4248): applies to a recording in progress at once.
struct MeetingFollowsCallMuteRow: View {
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsRow(
      map: .id(.meetingFollowsCallMute), icon: "mic.slash.circle",
      help: MeetingsCopy.followsCallMuteHelp
    ) {
      Toggle("", isOn: $settings.meetingFollowsCallMute)
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .accessibilityLabel(Text(MeetingsCopy.followsCallMuteTitle))
    }
  }
}

/// "Turn off dictation during meetings" (#4069): read at each dictation start press.
struct MeetingTurnsOffDictationRow: View {
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    @Bindable var settings = settings
    SettingsRow(
      map: .id(.meetingTurnsOffDictation), icon: "mic.slash",
      help: MeetingsCopy.turnsOffDictationHelp
    ) {
      Toggle("", isOn: $settings.meetingTurnsOffDictation)
        .labelsHidden()
        .toggleStyle(BrandedToggleStyle())
        .fixedSize()
        .accessibilityLabel(Text(MeetingsCopy.turnsOffDictationTitle))
    }
  }
}

/// #5470: the one way calendar names are turned on, from the switch below and from the
/// EnviousMeet Calendar permission row's Request Access. It asks macOS; the switch stays on only
/// when macOS allows it. A cancelled or unanswered ask changes nothing.
enum MeetingCalendarNames {
  @MainActor
  static func turnOn(settings: SettingsManager, permissions: PermissionsService) async {
    let outcome = await permissions.requestCalendarAccess()
    if case .value(let status) = outcome {
      settings.meetingUseCalendarForNames = status == .granted
    }
  }
}

/// "Name meetings from my calendar" (#4017 R5): read when a meeting starts. Turning it on asks
/// macOS for calendar access when it was never asked; a refusal leaves it off.
struct MeetingCalendarNamesRow: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(PermissionsService.self) private var permissions
  /// Optional: a screen without EnviousMeet's setup (a test render) still shows the switch.
  @Environment(MeetingOnboardingModel.self) private var onboarding: MeetingOnboardingModel?
  @State private var asking = false

  var body: some View {
    SettingsRow(
      map: .id(.meetingUseCalendarForNames), icon: "calendar.badge.clock",
      help: MeetingsCopy.calendarNamesHelp
    ) {
      Toggle(
        "",
        isOn: Binding(
          get: { settings.meetingUseCalendarForNames },
          set: { on in
            onboarding?.noteCalendarNamesChoice()
            guard on else {
              settings.meetingUseCalendarForNames = false
              return
            }
            guard !asking else { return }
            asking = true
            Task {
              await MeetingCalendarNames.turnOn(settings: settings, permissions: permissions)
              asking = false
            }
          })
      )
      .labelsHidden()
      .toggleStyle(BrandedToggleStyle())
      .fixedSize()
      .disabled(asking)
      .accessibilityLabel(Text(MeetingsCopy.calendarNamesTitle))
    }
  }
}

/// The consent text on the EnviousMeet page (#4017 O4), the same words the setup shows.
struct MeetingConsentNote: View {
  var body: some View {
    HStack(alignment: .top, spacing: 10) {
      Image(systemName: "checkmark.shield")
        .foregroundStyle(.stAccent)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(MeetingConsentCopy.paragraphs.indices, id: \.self) { index in
          Text(MeetingConsentCopy.paragraphs[index])
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: 10))
    .accessibilityElement(children: .combine)
  }
}

/// The recording meeting's live words (#3973): blocks headed You, Speaker N or Speaker (#4355 PR C) as people speak, words
/// still changing and words the engine was unsure of shown lighter. The status lines say when
/// a track has no live words and why. The full transcript, with speakers, comes after the
/// meeting.
struct MeetingLiveWordsView: View {
  let transcript: MeetingLiveWords.Transcript
  /// After Stop, until the transcript replaces them: greyed, and the copy says the recording
  /// ended.
  var superseded = false
  var addQuote: ((MeetingsPresentation.LiveBlock.Run) -> Void)?
  @State private var followsLive = true
  @State private var liveEnd = UUID()
  @State private var hoveredSegmentID: String?
  @FocusState private var focusedQuoteID: String?
  @Environment(SettingsManager.self) private var settings
  @Environment(LiveRecordingState.self) private var dictation
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.enviousButtonShape) private var buttonShape
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// Maps a live speaker key to its `DESIGN.md` speaker color index (`Color.speakerColor(forIndex:)`).
  /// You stays on 0 (`stSpeaker1`), remote Speaker N takes index N (wrapping mod 6 in `speakerColor`),
  /// and unresolved call words carry no rail (`nil`).
  static func speakerColorIndex(for speaker: LiveWordsAssembler.LiveSpeakerKey) -> Int? {
    switch speaker {
    case .you:
      return 0
    case .remote(let number):
      guard let value = Int(number), value >= 1 else { return nil }
      return value
    case .unresolved:
      return nil
    }
  }

  static func speakerRailColor(
    for speaker: LiveWordsAssembler.LiveSpeakerKey, superseded: Bool = false
  ) -> Color? {
    speakerColorIndex(for: speaker).map {
      Color.speakerColor(forIndex: $0).opacity(superseded ? 0.45 : 1)
    }
  }

  /// Rail color for a compact (`addQuote == nil`) live row. Only single-speaker rows carry a
  /// rail so one speaker's color never runs beside another speaker's words after a mid-line switch.
  static func rowRailColor(
    for row: MeetingsPresentation.LiveRow, superseded: Bool = false
  ) -> Color? {
    guard row.segments.count == 1, let speaker = row.segments.first?.run.speaker else { return nil }
    return speakerRailColor(for: speaker, superseded: superseded)
  }

  /// Speaker header color per `DESIGN.md`: dark mode uses the speaker color, while light mode
  /// keeps `stTextPrimary` for 4.5:1 contrast on Sunlit cards (#5452).
  static func speakerNameColor(
    for speaker: LiveWordsAssembler.LiveSpeakerKey, colorScheme: ColorScheme,
    superseded: Bool = false
  ) -> Color {
    guard !superseded, let index = speakerColorIndex(for: speaker) else { return .stTextSecondary }
    return colorScheme == .dark ? Color.speakerColor(forIndex: index) : .stTextPrimary
  }

  private func showsQuoteButton(for segmentID: String) -> Bool {
    hoveredSegmentID == segmentID || focusedQuoteID == segmentID
  }

  private var catchingUp: Bool {
    addQuote != nil && transcript.usesUniversal
      && transcript.tracks.values.contains { $0.status == .running }
      && WhisperPreviewDeliveryWiring.meetingDecodeMustWait(
        settings: settings, dictationActive: dictation.isDictationActive)
  }

  private func liveHeaderText(_ header: MeetingsPresentation.LiveRow.Header) -> Text {
    let speaker = MeetingsPresentation.liveSpeakerHeader(
      header.speaker, names: transcript.speakerLabels.names)
    let time = MeetingsPresentation.clock(ms: header.startMs)
    return Text(verbatim: speaker)
      .font(.stRowLabel)
      .foregroundColor(
        Self.speakerNameColor(
          for: header.speaker, colorScheme: colorScheme, superseded: superseded))
      + Text(verbatim: " · \(time)")
      .font(.stHelper.monospacedDigit())
      .foregroundColor(.stTextSecondary)
  }

  /// One line's text; a speaker change inside it starts a new paragraph under its own header.
  private func liveText(_ row: MeetingsPresentation.LiveRow) -> Text {
    row.segments.enumerated().reduce(Text(verbatim: "")) { text, item in
      let (index, segment) = item
      guard index > 0 else { return text + Text(segment.text) }
      guard let header = segment.header else { return text + Text(" " + segment.text) }
      return text + Text(verbatim: "\n\n") + liveHeaderText(header) + Text(verbatim: "\n")
        + Text(segment.text)
    }
  }

  var body: some View {
    let rows = MeetingsPresentation.liveRows(
      MeetingsPresentation.liveBlocks(transcript.lines, labels: transcript.speakerLabels))
    VStack(alignment: .leading, spacing: 8) {
      if addQuote != nil {
        Text("Live transcript")
          .font(.stRowTitle)
          .accessibilityAddTraits(.isHeader)
      }
      if catchingUp {
        Text("Live transcript catching up")
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }
      ForEach(
        MeetingsPresentation.liveStatusLines(
          transcript, recordingEnded: superseded),
        id: \.self
      ) {
        line in
        Text(line)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if transcript.lines.isEmpty {
        if let empty = MeetingsPresentation.emptyLiveWords(transcript, recordingEnded: superseded) {
          Text(empty)
            .font(.stBody)
            .foregroundStyle(.stTextSecondary)
        }
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: DesignSpacing.xxs) {
              // #4355 PR C: speaker blocks, after each piece was assigned, drawn as one row per
              // live line keyed by the line's identity. Regrouping changes headers only: a line's
              // text is never removed or reparented, so selection and focus stay with it. A
              // speaker change inside a line is a header inside that line's text.
              ForEach(rows) { row in
                if let addQuote {
                  VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
                    ForEach(row.segments, id: \.run.id) { segment in
                      let segmentHeader =
                        segment.header
                        ?? (segment.run.id == row.segments.first?.run.id ? row.header : nil)
                      liveSegmentRow(
                        segment, header: segmentHeader, kind: row.kind, addQuote: addQuote,
                        topPadding: segmentHeader != nil ? 8 : 0)
                    }
                  }
                } else {
                  let railColor = Self.rowRailColor(for: row, superseded: superseded)
                  VStack(alignment: .leading, spacing: 2) {
                    if let header = row.header {
                      liveHeaderText(header)
                        .accessibilityAddTraits(.isHeader)
                    }
                    styledLiveText(liveText(row), kind: row.kind)
                  }
                  .padding(.leading, railColor == nil ? 0 : DesignSpacing.lg)
                  .overlay(alignment: .leading) {
                    speakerRail(railColor)
                  }
                  // The gap between blocks the nested layout had (10 points around a 2-point run gap).
                  .padding(.top, row.header != nil ? 8 : 0)
                }
              }
              Color.clear.frame(height: 1).id(liveEnd).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .meetingUserScroll {
            if addQuote != nil { followsLive = false }
          }
          .onChange(of: transcript.lines.last, initial: true) {
            if followsLive { proxy.scrollTo(liveEnd, anchor: .bottom) }
          }
          .onChange(of: followsLive) {
            if followsLive { proxy.scrollTo(liveEnd, anchor: .bottom) }
          }
          .safeAreaInset(edge: .bottom, spacing: 0) {
            jumpToLiveOverlay
          }
          .animation(reduceMotion ? nil : DesignMotion.quick, value: followsLive)
        }
        .frame(minHeight: 160, maxHeight: addQuote == nil ? 420 : .infinity)
      }
    }
    .padding(14)
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 12))
    // #4355 PR C: one announcement per applied batch that moved text under a speaker, never
    // per model update, and never a claim about who is talking now.
    .onChange(of: transcript.speakerLabels.revision) { old, new in
      guard new > old, !superseded else { return }
      AccessibilityNotification.Announcement(MeetingsPresentation.liveSpeakersUpdated).post()
    }
  }

  @ViewBuilder
  private var jumpToLiveOverlay: some View {
    if addQuote != nil, !followsLive {
      withFloatingSurface(
        Button {
          followsLive = true
        } label: {
          EnviousButtonLabel("Jump to live", size: .medium, systemImage: "arrow.down")
        }
        .settingsButton(.quiet, size: .medium, isEnabled: true)
        .fixedSize()
      )
      .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
      .padding(.top, DesignSpacing.sm)
      .padding(.bottom, DesignSpacing.xs)
      .allowsHitTesting(true)
      .transition(.opacity)
    }
  }

  @ViewBuilder
  private func liveSegmentRow(
    _ segment: MeetingsPresentation.LiveRow.Segment,
    header: MeetingsPresentation.LiveRow.Header?,
    kind: LiveWordsAssembler.Line.Kind,
    addQuote: @escaping (MeetingsPresentation.LiveBlock.Run) -> Void,
    topPadding: CGFloat
  ) -> some View {
    let railColor = Self.speakerRailColor(for: segment.run.speaker, superseded: superseded)
    let showsQuote = showsQuoteButton(for: segment.run.id)
    HStack(alignment: .top, spacing: DesignSpacing.sm) {
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        if let header {
          liveHeaderText(header)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
        }
        styledLiveText(Text(verbatim: segment.text), kind: kind)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if let quote = segment.quote {
        Button {
          addQuote(quote)
        } label: {
          EnviousButtonLabel("Add quote", size: .regular, systemImage: "quote.bubble")
        }
        .settingsButton(.quiet, size: .regular, isEnabled: true)
        .fixedSize()
        .focused($focusedQuoteID, equals: segment.run.id)
        .opacity(showsQuote ? 1 : 0)
        .allowsHitTesting(showsQuote)
      }
    }
    .padding(.leading, railColor == nil ? 0 : DesignSpacing.lg)
    .padding(.vertical, DesignSpacing.xxs)
    .overlay(alignment: .leading) {
      speakerRail(railColor)
    }
    .padding(.top, topPadding)
    .contentShape(Rectangle())
    .onHover { hovering in
      if hovering {
        hoveredSegmentID = segment.run.id
      } else if hoveredSegmentID == segment.run.id {
        hoveredSegmentID = nil
      }
    }
  }

  @ViewBuilder
  private func speakerRail(_ color: Color?) -> some View {
    if let color {
      Capsule()
        .fill(color)
        .frame(width: 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder
  private func withFloatingSurface<Content: View>(_ content: Content) -> some View {
    switch buttonShape {
    case .capsule:
      content.background(Color.stSectionBg, in: Capsule())
    case .roundedRect:
      content.background(Color.stSectionBg, in: EnviousButtonFace.roundedRectangle)
    }
  }

  private func styledLiveText(
    _ text: Text, kind: LiveWordsAssembler.Line.Kind
  ) -> some View {
    text
      .font(.stBody)
      .italic(kind == .uncertain)
      .foregroundStyle(
        superseded || kind != .confirmed ? Color.stTextSecondary : Color.stTextPrimary
      )
      .textSelection(.enabled)
  }
}

/// #4012 D1: what EnviousMeet does when a call starts: ask, start by itself, or nothing.
struct MeetingCallDetectionRow: View {
  @Environment(SettingsManager.self) private var settings

  var body: some View {
    SettingsRow(
      map: .id(.meetingCallDetection), icon: "phone.badge.waveform",
      help: MeetingsCopy.callDetectionHelp
    ) {
      BrandedSegmentedPicker(
        options: MeetingsCopy.callDetectionDisplayOrder.map {
          (String(localized: MeetingsCopy.callDetectionChoice($0)), nil, $0)
        },
        selection: Binding(
          get: { CallDetectionPolicy.Mode(rawValue: settings.meetingCallDetection) ?? .ask },
          set: { settings.meetingCallDetection = $0.rawValue })
      )
      .fixedSize()
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text(MeetingsCopy.callDetectionTitle))
      // The watcher needs macOS 14.2 (r3 F8): below it the choice cannot do anything.
      .disabled(!CallMicrophoneWatcher.isSupported)
    }
    .rowStatus {
      if !CallMicrophoneWatcher.isSupported {
        Text(MeetingsCopy.callDetectionNeedsNewerMacOS)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

/// #4012 D5: a switch per call app on this Mac, plus one for every browser, all on by default.
/// Switching one off stores its id in `meetingCallAppsOff`.
/// #4284: each switch sits in its own row with the app's real logo (`CallAppIdentityTile`, the
/// same pictures the call cards use), rows divided like the rest of Settings, and a privacy line.
/// The list sits under the title row rather than inside it, so the title row's icon stays
/// beside the title instead of centering on the whole list. Outside the row it no longer inherits
/// the row's arrival place, so it names the same place itself: a Settings search arrival still
/// focuses the first switch, as before (`BrandedToggleStyle` reads `settingsArrivalRegisteredID`).
struct MeetingCallAppsRow: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(\.settingsNavigate) private var navigate
  @State private var installed: [CallAppFamily] = []
  /// The browser whose logo stands for "Meetings in a browser"; nil shows a globe.
  @State private var browserBundleID: String?
  @State private var customAppError: LocalizedStringResource?
  @State private var isPickingCustomApp = false

  private static let tileSize: CGFloat = 30

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SettingsRow(
        map: .id(.meetingCallApps), icon: "app.badge.checkmark", help: MeetingsCopy.callAppsHelp
      ) {
        EmptyView()
      }
      pausedReason
      VStack(alignment: .leading, spacing: 0) {
        ForEach(installed, id: \.self) { family in
          appSwitch(id: family.rawValue, name: family.displayName, detail: nil) {
            CallAppIdentityTile(identity: .app(family, bundleID: nil), size: Self.tileSize)
          }
          rowDivider
        }
        appSwitch(
          id: CallAppCatalog.browserSwitchID, name: String(localized: MeetingsCopy.browserMeetings),
          detail: MeetingsCopy.browserMeetingsDetail
        ) {
          browserTile
        }
        ForEach(customApps, id: \.self) { bundleID in
          rowDivider
          customAppRow(bundleID: bundleID)
        }
      }
      .disabled(
        settings.meetingCallDetection == CallDetectionPolicy.Mode.off.rawValue
          || !CallMicrophoneWatcher.isSupported
      )
      .environment(\.settingsArrivalRegisteredID, SettingsMapID.meetingCallApps)
      addCustomAppControls
      Label {
        Text(MeetingsCopy.callAppsPrivacy)
      } icon: {
        Image(systemName: "lock")
      }
      .font(.stRowHelper)
      .foregroundStyle(.stTextSecondary)
      .padding(.top, 2)
    }
    .onAppear {
      installed = CallAppCatalog.installedNativeApps {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
      }
      browserBundleID = Self.browserForLogo()
    }
  }

  /// Why every switch is disabled, with the way out: General's call choice when it is Off, or
  /// the macOS version when this Mac cannot watch for calls. Opening General changes nothing.
  @ViewBuilder private var pausedReason: some View {
    if !CallMicrophoneWatcher.isSupported {
      Text(MeetingsCopy.callDetectionNeedsNewerMacOS)
        .font(.stRowHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    } else if settings.meetingCallDetection == CallDetectionPolicy.Mode.off.rawValue {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(MeetingsCopy.callAppsPausedByGeneral)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Button {
          navigate(.meetings(.general))
        } label: {
          EnviousButtonLabel(MeetingsCopy.openGeneral, size: .medium)
        }
        .fixedSize()
        .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
        .settingsArrivalWithoutInheritedPlace()
        .accessibilityIdentifier("meetings.callApps.openGeneral")
      }
    }
  }

  private var rowDivider: some View {
    Rectangle()
      .fill(Color.stDivider)
      .frame(height: 1)
      .padding(.leading, Self.tileSize + 12)
  }

  @ViewBuilder private var browserTile: some View {
    if let image = browserBundleID.flatMap(CallAppIcon.icon) {
      Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
        .frame(width: Self.tileSize, height: Self.tileSize)
        .accessibilityHidden(true)
    } else {
      Image(systemName: "globe")
        .font(.system(size: Self.tileSize * 0.5, weight: .medium))
        .foregroundStyle(Color.stAccent)
        .frame(width: Self.tileSize, height: Self.tileSize)
        .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: Self.tileSize * 0.25))
        .accessibilityHidden(true)
    }
  }

  /// The default browser when EnviousMeet supports it, else the first supported browser on this
  /// Mac, so the logo never shows a browser whose meetings are not noticed (Firefox).
  private static func browserForLogo() -> String? {
    let supported = CallAppCatalog.Browser.allCases.flatMap(\.appBundleIDs)
    if let url = URL(string: "https://example.com"),
      let app = NSWorkspace.shared.urlForApplication(toOpen: url),
      let id = Bundle(url: app)?.bundleIdentifier?.lowercased(), supported.contains(id)
    {
      return id
    }
    return supported.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
  }

  private func appSwitch<Tile: View>(
    id: String, name: String, detail: LocalizedStringResource?, @ViewBuilder tile: () -> Tile
  ) -> some View {
    HStack(spacing: 12) {
      tile()
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: name)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
        if let detail {
          Text(detail)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      Toggle(
        "",
        isOn: Binding(
          get: { !CallAppCatalog.appsOff(from: settings.meetingCallAppsOff).contains(id) },
          set: { on in
            var off = CallAppCatalog.appsOff(from: settings.meetingCallAppsOff)
            if on { off.remove(id) } else { off.insert(id) }
            settings.meetingCallAppsOff = CallAppCatalog.encodeAppsOff(off)
          })
      )
      .labelsHidden()
      .toggleStyle(BrandedToggleStyle())
      .fixedSize()
      .accessibilityLabel(Text(verbatim: name))
    }
    .padding(.vertical, 9)
    .accessibilityIdentifier("meetings.callApps.\(id)")
  }

  private var customApps: [String] {
    CallAppCatalog.normalizedCustomBundleIDs(
      settings.meetingCustomCallApps, ownBundleID: Bundle.main.bundleIdentifier)
  }

  private func customAppRow(bundleID: String) -> some View {
    let switchID = CallAppCatalog.customSwitchID(for: bundleID)
    let name = SkippedApps.name(of: bundleID)
    return HStack(spacing: 12) {
      customAppTile(bundleID: bundleID)
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: name)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
        Text(MeetingsCopy.customCallAppDetail)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      Button {
        removeCustomApp(bundleID)
      } label: {
        EnviousButtonLabel(MeetingsCopy.customCallAppRemove, size: .medium)
      }
      .fixedSize()
      .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .accessibilityLabel(Text(MeetingsCopy.customCallAppRemove))
      .accessibilityIdentifier("meetings.callApps.remove.\(bundleID)")
      Toggle(
        "",
        isOn: Binding(
          get: { !CallAppCatalog.appsOff(from: settings.meetingCallAppsOff).contains(switchID) },
          set: { on in
            var off = CallAppCatalog.appsOff(from: settings.meetingCallAppsOff)
            if on { off.remove(switchID) } else { off.insert(switchID) }
            settings.meetingCallAppsOff = CallAppCatalog.encodeAppsOff(off)
          })
      )
      .labelsHidden()
      .toggleStyle(BrandedToggleStyle())
      .fixedSize()
      .accessibilityLabel(Text(verbatim: name))
    }
    .padding(.vertical, 9)
    .accessibilityIdentifier("meetings.callApps.\(switchID)")
  }

  @ViewBuilder private func customAppTile(bundleID: String) -> some View {
    if let image = CallAppIcon.icon(bundleID: bundleID) {
      Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
        .frame(width: Self.tileSize, height: Self.tileSize)
        .accessibilityHidden(true)
    } else {
      Image(systemName: "app.dashed")
        .font(.system(size: Self.tileSize * 0.5, weight: .medium))
        .foregroundStyle(Color.stAccent)
        .frame(width: Self.tileSize, height: Self.tileSize)
        .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: Self.tileSize * 0.25))
        .accessibilityHidden(true)
    }
  }

  private var addCustomAppControls: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button {
          pickCustomApp()
        } label: {
          EnviousButtonLabel(MeetingsCopy.customCallAppAdd, size: .medium, systemImage: "plus")
        }
        .fixedSize()
        .settingsButton(
          .outlined, shape: .roundedRect, size: .medium,
          isEnabled: !isPickingCustomApp && CallMicrophoneWatcher.isSupported
        )
        .settingsArrivalWithoutInheritedPlace()
        .accessibilityIdentifier("meetings.callApps.addApp")
        Spacer(minLength: 0)
      }
      if let customAppError {
        Text(customAppError)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.top, 2)
    .onDisappear { customAppError = nil }
  }

  private func pickCustomApp() {
    guard !isPickingCustomApp else { return }
    isPickingCustomApp = true
    Task { @MainActor in
      defer { isPickingCustomApp = false }
      let picked = await MainRunLoopModal.runPanel {
        let panel = NSOpenPanel()
        panel.prompt = String(localized: MeetingsCopy.customCallAppAdd)
        panel.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return (
          panel,
          { response -> Result<String, CustomAppPickError>? in
            guard response == .OK else { return nil }
            guard let id = panel.url.flatMap({ Bundle(url: $0)?.bundleIdentifier }) else {
              return .failure(.noBundleID)
            }
            return .success(id)
          }
        )
      }
      guard let picked else { return }
      switch picked {
      case .failure(.noBundleID):
        customAppError = MeetingsCopy.customCallAppNoBundleID
      case .success(let raw):
        addCustomApp(raw)
      }
    }
  }

  private enum CustomAppPickError: Error { case noBundleID }

  private func addCustomApp(_ raw: String) {
    let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !id.isEmpty, !id.contains(","), id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    else {
      customAppError = MeetingsCopy.customCallAppNoBundleID
      return
    }
    if let own = Bundle.main.bundleIdentifier?.lowercased(), id == own {
      customAppError = MeetingsCopy.customCallAppSelfError
      return
    }
    if CallAppCatalog.rule(forBundleID: id) != nil {
      customAppError = MeetingsCopy.customCallAppBuiltInError
      return
    }
    customAppError = nil
    var updated = customApps
    if !updated.contains(id) {
      updated.append(id)
      settings.meetingCustomCallApps = updated
    }
    let switchID = CallAppCatalog.customSwitchID(for: id)
    var off = CallAppCatalog.appsOff(from: settings.meetingCallAppsOff)
    if off.remove(switchID) != nil {
      settings.meetingCallAppsOff = CallAppCatalog.encodeAppsOff(off)
    }
  }

  private func removeCustomApp(_ bundleID: String) {
    let id = bundleID.lowercased()
    let switchID = CallAppCatalog.customSwitchID(for: id)
    settings.meetingCustomCallApps = settings.meetingCustomCallApps.filter {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != id
    }
    var off = CallAppCatalog.appsOff(from: settings.meetingCallAppsOff)
    if off.remove(switchID) != nil {
      settings.meetingCallAppsOff = CallAppCatalog.encodeAppsOff(off)
    }
    var counts = CallDetectionCoordinator.counts(settings.meetingCallNoCounts)
    if counts.removeValue(forKey: switchID) != nil {
      settings.meetingCallNoCounts = CallDetectionCoordinator.encode(counts)
    }
  }
}
