import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprServices
import SwiftUI

/// #5282: EnviousMeet's Transcription tab (was Models), in the order a meeting runs: During the
/// call (Live Preview's engine and language), After the call (the transcription model and the
/// transcript's language), Who said what (Speaker labels). Live Preview's engine choices open in a
/// window, the transcription model's in its card; every
/// choice, status and download still comes from the app-owned row models, so closing Settings
/// never drops a download and nothing here keeps a setting of its own.
struct MeetingModelsTab: View {
  var body: some View {
    // The page's scroll, for the model card (`SpeechModelCardScroll`).
    ScrollViewReader { reader in
      SettingsContentView {
        VStack(alignment: .leading, spacing: 20) {
          MeetingLiveWordsCard()
          MeetingTranscriptEngineCard(reader: reader)
          MeetingSpeakerLabelsCard()
        }
      }
    }
  }
}

/// #5282: the window an engine's Change opens: the engine cards, a title and a close X (the
/// language window's chrome). A pick saves at once and closes it.
struct MeetingEngineSheet<Cards: View>: View {
  let title: String
  @ViewBuilder let cards: (_ dismiss: @escaping () -> Void) -> Cards
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        Text(title)
          .font(LanguageWindowFonts.title)
          .foregroundStyle(Color.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
        Spacer(minLength: 12)
        Button {
          dismiss()
        } label: {
          EnviousCloseGlyph()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          String(
            localized: "Close",
            comment: "EnviousMeet engine window: VoiceOver name of the close button.")
        )
        .keyboardShortcut(.cancelAction)
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      Divider().overlay(Color.stDivider)
      ScrollView {
        cards({ dismiss() })
          .padding(16)
      }
    }
    .sunlitBackground(.page, base: .stPageBg)
    // Three cards side by side need about 254 points each, or their spec values ("25 European
    // languages") break mid-word; 820 = 3 x 254 + 2 gaps of 12 + 2 paddings of 16 (rounded).
    .frame(minWidth: 820, idealWidth: 880, minHeight: 360)
    .sunlitSurfaceRoot()
  }
}

/// #5282: an engine row's Change, which opens its window. Search arrival at the row or at
/// Change lands here (the summary card's rule), and keyboard and VoiceOver focus come back to it
/// when the window closes.
struct MeetingEngineChangeButton: View {
  let row: SettingsMapID
  let change: SettingsMapID
  let accessibilityLabel: LocalizedStringResource
  @Binding var isPresented: Bool
  @FocusState private var focused: Bool
  @AccessibilityFocusState private var accessibilityFocused: Bool
  @State private var openedFromKeyboard = false
  @State private var openedFromAccessibility = false
  @Environment(\.settingsArrivalFocusRequest) private var arrivalRequest
  @Environment(\.settingsArrivalFocusTaken) private var arrivalTaken
  @Environment(\.settingsArrivalFocusIsCurrent) private var arrivalIsCurrent

  var body: some View {
    Button {
      openedFromKeyboard = focused
      openedFromAccessibility = accessibilityFocused
      isPresented = true
    } label: {
      EnviousButtonLabel(SettingsItemCopy.Shared.change, size: .medium)
        .modifier(
          EnviousButtonFace(
            emphasis: .outlined, shape: .roundedRect, size: .medium, paintsEnabled: true))
    }
    .buttonStyle(.plain)
    .fixedSize()
    .settingsMapRegistration(change)
    .focused($focused)
    .accessibilityFocused($accessibilityFocused)
    .accessibilityLabel(String(localized: accessibilityLabel))
    .transformPreference(SettingsArrivalFocusKey.self) { [row, change] value in
      for place in [row, change] where value[place] != .control { value[place] = .control }
    }
    .onChange(of: arrivalRequest, initial: true) { _, request in
      guard let request, request.target == row || request.target == change,
        request.kind == .control, arrivalIsCurrent(request)
      else { return }
      if NSApp.isFullKeyboardAccessEnabled { focused = true }
      if NSWorkspace.shared.isVoiceOverEnabled { accessibilityFocused = true }
      arrivalTaken(request)
    }
    .onChange(of: isPresented) { _, open in
      guard !open else { return }
      if openedFromKeyboard { focused = true }
      if openedFromAccessibility { accessibilityFocused = true }
    }
  }
}

private func meetingStatusText(_ text: String) -> some View {
  Text(text)
    .font(.stRowHelper)
    .foregroundStyle(.stTextSecondary)
    .fixedSize(horizontal: false, vertical: true)
}

// MARK: - Live words

/// #4105 / #4287 / #5282: DURING THE CALL. Row 1 is Live Preview's engine: its status chip and
/// lines, one action (Download, Try Again or Cancel) and Change, which opens the Apple and
/// Universal cards in a window. Row 2 is the language it listens for, whose Change opens the
/// engine's language window (`LanguagePickerContent.meetingLive`). A choice goes through
/// `MeetingLiveWordsRowModel`, never Live Preview's own setting (decision
/// `macos-4105-independent-meeting-languages`).
struct MeetingLiveWordsCard: View {
  @Environment(MeetingLiveWordsRowModel.self) private var model
  @Environment(SettingsManager.self) private var settings
  @State private var showEngines = false
  @State private var showLanguages = false

  /// Re-reads whenever the stored live choice or the transcript language changes, whoever
  /// changes it (a meeting Start saving the first guess too); appear is a no-op save once a
  /// choice exists.
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      BrandedSectionHeader(
        title: String(localized: MeetingTranscriptionCopy.duringTheCall),
        note: MeetingTranscriptionCopy.liveWordsOnly)
      BrandedSection {
        BrandedRow {
          SettingsRow(
            map: .id(.meetingLiveWords), icon: "captions.bubble", help: MeetingsCopy.liveWordsHelp
          ) {
            HStack(spacing: 8) {
              actionForStatus
              MeetingEngineChangeButton(
                row: .meetingLiveWords, change: .meetingLiveWordsChange,
                accessibilityLabel: MeetingsCopy.changeLiveWordsEngine, isPresented: $showEngines)
            }
          }
          .rowStatus { status }
        }
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.meetingLiveWordsLanguage), icon: "character.bubble",
            help: MeetingsCopy.liveWordsHelp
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
              .fixedSize()
              .settingsButton(isEnabled: languagesReady)
              .accessibilityLabel(String(localized: MeetingsCopy.liveLanguageTitle))
            }
          }
          .rowStatus { languageReason }
        }
      }
    }
    .sheet(isPresented: $showEngines) {
      MeetingEngineSheet(title: String(localized: MeetingsCopy.liveWordsTitle)) { dismiss in
        choiceGrid(dismiss: dismiss)
      }
    }
    // A Remove still asking "Remove it?" never carries over to the next visit; a confirmed
    // removal keeps running.
    .sheet(
      isPresented: $showLanguages,
      onDismiss: {
        model.cancelRemoveApplePack()
        model.endBrowsing()
      }
    ) {
      LanguageLockSheet { query, dismiss in
        LanguagePickerContent.meetingLive(model: model, query: query, dismiss: dismiss)
      }
      // macOS can delete a language while this tab stays open: re-read on every visit.
      .task { await model.refresh() }
    }
    .task(id: model.choiceGeneration) { await model.appear() }
    // A transcript language change only re-reads (the bridge line): it never saves a Live
    // Preview choice, which stays independent of the transcript.
    .onChange(of: settings.meetingLanguageMode) { Task { await model.refresh() } }
  }

  /// The window has rows once the engine's languages are read (Apple's list, or Universal's).
  private var languagesReady: Bool {
    guard let engine = model.effectiveEngine else { return false }
    return !model.languages(for: engine).isEmpty
  }

  private var languageName: String {
    guard let engine = model.selectedEngine, let code = model.selectedLanguage else {
      return String(localized: MeetingsCopy.chooseLanguage)
    }
    return model.languageName(engine: engine, code: code)
  }

  private var engineName: String {
    guard let engine = model.selectedEngine else {
      return String(localized: MeetingsCopy.chooseEngine)
    }
    return MeetingLiveWordsEngineCards.title(engine)
  }

  /// The chip and engine name, then the lines that say which language, what happened or what to
  /// do (#4320, #4325, #5123).
  private var status: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        ProviderStatusChip(status: MeetingEngineStatusPresentation.live(model.status))
        if model.selectedEngine != nil { meetingStatusText(engineName) }
      }
      if model.universalDownloadQueued {
        meetingStatusText(LivePreviewEngineCopy.waitingForMeeting)
      } else {
        statusLineForStatus
      }
      if let notice = model.visibleAppleNotice { meetingStatusText(notice) }
      if needsDownloadAction {
        if let refusal = model.downloadRefusal {
          meetingStatusText(refusal)
        } else if model.universalDownloadUnavailable, model.selectedEngine != .apple {
          meetingStatusText(String(localized: MeetingsCopy.liveWordsDownloadUnavailable))
        } else if let size = downloadSizeLine {
          meetingStatusText(size)
        }
      }
    }
  }

  /// The size of the download the Download or Try Again button starts, beside that button's
  /// status. Only Universal has one size; Apple downloads each language itself.
  private var downloadSizeLine: String? {
    let engine: LivePreviewEngineChoice
    switch model.status {
    case .notDownloaded(let chosen, _), .failed(let chosen, _): engine = chosen
    case .notSetUp(let suggestion?): engine = suggestion.engine
    default: return nil
    }
    guard engine == .universal else { return nil }
    return MeetingSpeakerLabelsCopy.downloadSize(
      EngineChoicePresentation.whisperPreviewDownloadBytes)
  }

  /// Why the language Change is unavailable, so a dimmed button is never unexplained.
  @ViewBuilder private var languageReason: some View {
    if !languagesReady {
      meetingStatusText(
        String(
          localized: model.effectiveEngine == nil
            ? MeetingsCopy.liveLanguageNeedsEngine : MeetingsCopy.liveLanguageChecking))
    }
  }

  @ViewBuilder private var statusLineForStatus: some View {
    switch model.status {
    case .loading, .ready:
      EmptyView()
    case .notSetUp(nil):
      meetingStatusText(String(localized: MeetingsCopy.liveWordsChooseEngine))
    case .notSetUp(let suggestion?):
      meetingStatusText(
        MeetingsCopy.liveWordsSuggested(
          model.languageName(engine: suggestion.engine, code: suggestion.language)))
    case .notDownloaded(let engine, let language):
      meetingStatusText(
        MeetingsCopy.liveWordsNotDownloaded(model.languageName(engine: engine, code: language)))
    case .downloading(let engine, let language, let fraction):
      VStack(alignment: .leading, spacing: 4) {
        meetingStatusText(
          MeetingsCopy.liveWordsDownloading(model.languageName(engine: engine, code: language)))
        // #4325: what live words do meanwhile, for the Universal engine.
        if engine == .universal {
          meetingStatusText(
            model.appleCanStandIn(forUniversal: language)
              ? LivePreviewEngineCopy.appleMeanwhile : LivePreviewEngineCopy.startsWhenDownloaded)
        }
        // Apple reports no progress before it finishes: an indeterminate bar, never a percentage.
        if let fraction {
          ProgressView(value: fraction).frame(maxWidth: 220)
        } else {
          ProgressView().controlSize(.small)
        }
      }
    case .failed:
      meetingStatusText(String(localized: MeetingsCopy.liveWordsFailed))
    case .appleUnavailable:
      meetingStatusText(String(localized: MeetingsCopy.liveWordsAppleUnavailable))
    }
  }

  /// Whether the status asks for Download or Try Again.
  private var needsDownloadAction: Bool {
    switch model.status {
    case .notDownloaded, .notSetUp(.some), .failed: !model.universalDownloadQueued
    default: false
    }
  }

  /// The one action beside Change: Download, Try Again (with Use Apple instead after a failed
  /// Universal download) or Cancel. During a meeting an Apple download says when it can start
  /// instead (the status lines); the model refuses the command too.
  @ViewBuilder private var actionForStatus: some View {
    if model.universalDownloadQueued {
      cancelButton
    } else {
      switch model.status {
      case .notDownloaded, .notSetUp(.some):
        downloadButton(SettingsItemCopy.LivePreview.universalDownload)
      case .failed(.universal, _) where model.isAppleAvailable:
        // #4325: after a failed Universal download, Try Again or switch to Apple.
        downloadButton(SettingsItemCopy.LivePreview.universalRetry)
        Button {
          Task { await model.selectEngine(.apple) }
        } label: {
          EnviousButtonLabel(verbatim: LivePreviewEngineCopy.useAppleInstead, size: .medium)
        }
        .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: true)
        .settingsArrivalWithoutInheritedPlace()
      case .failed:
        downloadButton(SettingsItemCopy.LivePreview.universalRetry)
      case .downloading(.universal, _, _):
        cancelButton
      case .loading, .notSetUp(nil), .ready, .downloading, .appleUnavailable:
        EmptyView()
      }
    }
  }

  private var cancelButton: some View {
    Button {
      model.cancelDownload()
    } label: {
      EnviousButtonLabel(SettingsItemCopy.LivePreview.universalCancel, size: .medium)
    }
    .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
    .settingsArrivalWithoutInheritedPlace()
  }

  /// Hidden while a meeting refuses it (the status line says when it can start); a Universal
  /// press after the cause of a refusal is fixed retries.
  @ViewBuilder private func downloadButton(_ title: LocalizedStringResource) -> some View {
    if model.downloadRefusal == nil {
      Button {
        model.download()
      } label: {
        EnviousButtonLabel(title, size: .medium)
      }
      .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
    }
  }

  /// The Apple and Universal cards, in the engine window.
  private func choiceGrid(dismiss: @escaping () -> Void) -> some View {
    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
      GridRow(alignment: .top) {
        ForEach(MeetingLiveWordsEngineCards.order, id: \.self) { engine in
          card(engine, dismiss: dismiss).frame(maxWidth: .infinity, alignment: .top)
        }
      }
    }
  }

  private func card(_ engine: LivePreviewEngineChoice, dismiss: @escaping () -> Void) -> some View {
    let selectable = MeetingLiveWordsEngineCards.isSelectable(
      engine, appleAvailable: model.isAppleAvailable)
    return EngineCard(
      icon: MeetingLiveWordsEngineCards.icon(engine),
      map: .id(engine.meetingLiveWordsMapID),
      tagline: MeetingLiveWordsEngineCards.tagline(engine),
      specs: MeetingLiveWordsEngineCards.specs(
        engine,
        appleLanguageCount: engine == .apple ? model.languages(for: .apple).count : 0),
      unavailability: selectable ? nil : String(localized: MeetingsCopy.liveWordsAppleNeedsMacOS),
      isSelectable: selectable,
      isSelected: model.selectedEngine == engine,
      onSelect: {
        Task { await model.selectEngine(engine) }
        dismiss()
      },
      fillsHeight: true,
      registersPlace: false,
      footer: {
        // #4325: the shared Universal Remove, the same as dictation's card. A sibling of the
        // selection button, never a child. Waits for an active meeting.
        if engine == .universal, model.universalInstalled {
          VStack(alignment: .leading, spacing: 6) {
            Button {
              model.removeUniversal()
            } label: {
              EnviousButtonLabel(
                verbatim: String(localized: SettingsItemCopy.LivePreview.universalRemove),
                size: .medium)
            }
            .settingsButton(
              .quiet, shape: .roundedRect, size: .medium,
              isEnabled: model.downloadRefusalForRemove == nil)
            if let refusal = model.downloadRefusalForRemove { meetingStatusText(refusal) }
          }
          .padding([.horizontal, .bottom], 16)
        }
      })
  }
}

/// #4287 PR 2: what the Live words engine cards say. Apple is listed where its meeting speech
/// cannot run, so the user sees why it is missing, and cannot be picked (the model refuses it
/// too).
enum MeetingLiveWordsEngineCards {
  static let order: [LivePreviewEngineChoice] = LivePreviewEngineChoice.allCases

  static func isSelectable(_ engine: LivePreviewEngineChoice, appleAvailable: Bool) -> Bool {
    switch engine {
    case .apple: appleAvailable
    case .universal: true
    }
  }

  static func icon(_ engine: LivePreviewEngineChoice) -> String {
    switch engine {
    case .apple: "apple.logo"
    case .universal: "globe"
    }
  }

  static func title(_ engine: LivePreviewEngineChoice) -> String {
    switch engine {
    case .apple: LivePreviewEngineCopy.appleTitle
    case .universal: LivePreviewEngineCopy.universalTitle
    }
  }

  static func tagline(_ engine: LivePreviewEngineChoice) -> String {
    switch engine {
    case .apple: String(localized: MeetingsCopy.liveWordsAppleTagline)
    case .universal: String(localized: MeetingsCopy.liveWordsUniversalTagline)
    }
  }

  /// #4320 (plan §3.4): the card's spec table, no transcribe times. Apple: the speech model,
  /// Apple's per-language download, and how many locales this Mac's Apple meeting module supports
  /// (`appleLanguageCount`, from `MeetingLiveWordsRowModel.languages(for: .apple)`). No Runs on row for Apple: which chip Apple's speech runs on is
  /// not established in our code (`AppleTranscriberFactory` selects none). Universal: whisper-small
  /// on the GPU (transcribe.cpp selects Metal), its delivery manifest's size and the catalogue's
  /// languages (`MeetingLiveWordsChoice` offers `LanguageCatalog.all`).
  static func specs(
    _ engine: LivePreviewEngineChoice, appleLanguageCount: Int
  ) -> [(label: String, value: String)] {
    let presentation = EngineChoicePresentation.self
    switch engine {
    case .apple:
      return [
        (String(localized: presentation.modelLabel), "Apple Speech"),
        (
          String(localized: presentation.downloadSizeLabel),
          String(localized: MeetingsCopy.liveSpecAppleDownload)
        ),
        (
          String(localized: presentation.languagesLabel),
          MeetingsCopy.liveSpecLanguages(appleLanguageCount)
        ),
      ]
    case .universal:
      return [
        (String(localized: presentation.modelLabel), "Whisper Small"),
        (
          String(localized: presentation.downloadSizeLabel),
          String(
            localized: presentation.downloadSize(bytes: presentation.whisperPreviewDownloadBytes))
        ),
        (
          String(localized: presentation.languagesLabel),
          MeetingsCopy.liveSpecLanguages(MeetingLiveWordsChoice.universalLanguageCodes.count)
        ),
        (String(localized: presentation.runsOnLabel), String(localized: presentation.appleGPU)),
      ]
    }
  }
}

/// #4320 (plan §3.2): the meeting engine status chips, one mapping per engine, exhaustive over
/// each model's states. Labels are the ones dictation's pages already use: Live Preview's for the
/// live engine (Ready, Checking, Needs a download, Download did not finish), AI Polish's neutral
/// Unavailable, the Engine tab's for
/// the transcript engines (Model ready, Checking model status...).
enum MeetingEngineStatusPresentation {
  static func live(_ status: MeetingLiveWordsRowModel.Status) -> ProviderStatus {
    switch status {
    case .ready:
      ProviderStatus(label: EngineSummaryCopy.ready, tone: .ready)
    case .loading:
      ProviderStatus(label: String(localized: MeetingsCopy.liveWordsChecking), tone: .unavailable)
    case .notSetUp:
      ProviderStatus(label: String(localized: MeetingsCopy.liveStatusNotSetUp), tone: .needsSetup)
    case .notDownloaded:
      ProviderStatus(label: LivePreviewSettingsCopy.statusNeedsDownloadLabel, tone: .needsSetup)
    case .downloading:
      ProviderStatus(label: LivePreviewSettingsCopy.statusGettingReadyLabel, tone: .needsSetup)
    case .failed:
      ProviderStatus(label: LivePreviewSettingsCopy.statusDownloadFailedLabel, tone: .error)
    case .appleUnavailable:
      // Not "needs macOS 26": this state also covers macOS 26 without Apple's meeting module.
      ProviderStatus(
        label: String(localized: "Unavailable", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    }
  }

  /// #4355 PR C: Speaker labels, reusing the Live Preview chip labels for the download states.
  static func speakerLabels(_ status: MeetingSpeakerLabelsModel.Status) -> ProviderStatus {
    switch status {
    case .ready:
      ProviderStatus(label: EngineSummaryCopy.ready, tone: .ready)
    case .checking:
      ProviderStatus(label: EngineSummaryCopy.checking, tone: .unavailable)
    case .waitingForMeeting:
      ProviderStatus(
        label: String(localized: MeetingSpeakerLabelsCopy.waitingChip), tone: .needsSetup)
    case .queuedForMeeting:
      ProviderStatus(
        label: String(localized: MeetingSpeakerLabelsCopy.queuedChip), tone: .needsSetup)
    case .notDownloaded:
      ProviderStatus(label: LivePreviewSettingsCopy.statusNeedsDownloadLabel, tone: .needsSetup)
    case .downloading:
      ProviderStatus(label: LivePreviewSettingsCopy.statusGettingReadyLabel, tone: .needsSetup)
    case .downloadFailed:
      ProviderStatus(label: LivePreviewSettingsCopy.statusDownloadFailedLabel, tone: .error)
    case .loadFailed, .unavailableInThisBuild:
      ProviderStatus(
        label: String(localized: "Unavailable", comment: "AI Polish provider status chip."),
        tone: .unavailable)
    }
  }

}

// MARK: - Speaker labels

/// #4355 PR C: the Speaker labels card. Download, progress, Cancel, Try Again and Remove all go
/// through `MeetingSpeakerLabelsModel` (app-owned) and the delivery home's one door, so closing
/// Settings never drops a download or a check. Ready only after the downloaded model loaded once
/// on this Mac.
struct MeetingSpeakerLabelsCard: View {
  @Environment(MeetingSpeakerLabelsModel.self) private var model

  var body: some View {
    // The section heading the other Models sections carry (the Transcript language precedent:
    // heading, then the row with the same name).
    BrandedSection(header: MeetingTranscriptionCopy.whoSaidWhat) {
      BrandedRow(showDivider: false) {
        SettingsRow(
          map: .id(.meetingSpeakerLabels), icon: "person.2.wave.2",
          help: MeetingSpeakerLabelsCopy.help
        ) {
          action
        }
        // The chip leads the status lines (the Live Preview card's place for it), so a long
        // translated title keeps the whole title line at narrow widths (UX review: German broke
        // "Sprecherkennzeichnung" mid-word beside the chip).
        .rowStatus {
          VStack(alignment: .leading, spacing: 4) {
            if model.finalStatus != nil {
              Text("Live Preview").font(.caption).foregroundStyle(.secondary)
            }
            ProviderStatusChip(
              status: MeetingEngineStatusPresentation.speakerLabels(model.status))
            statusLine(model.status)
            if let finished = model.finalStatus {
              Text("Finished calls").font(.caption).foregroundStyle(.secondary)
              ProviderStatusChip(status: MeetingEngineStatusPresentation.speakerLabels(finished))
              statusLine(finished)
            }
            if case .notDownloaded = model.actionStatus, let bytes = model.downloadBytes {
              meetingStatusText(MeetingSpeakerLabelsCopy.downloadSize(bytes))
            }
          }
        }
      }
    }
    // A check starts when the model is admitted while the card is shown, and when it appears.
    // Admission is part of the ID: validating an existing install and an admitted, unchecked
    // model both show Checking, so the status alone would not change when admission finishes.
    .task(
      id: CheckTrigger(
        status: model.status, installed: model.isInstalled,
        finished: model.finalStatus, finalInstalled: model.isFinalInstalled)
    ) {
      model.checkIfNeeded()
    }
  }

  private struct CheckTrigger: Equatable {
    let status: MeetingSpeakerLabelsModel.Status
    let installed: Bool
    let finished: MeetingSpeakerLabelsModel.Status?
    let finalInstalled: Bool
  }

  @ViewBuilder private func statusLine(_ status: MeetingSpeakerLabelsModel.Status) -> some View {
    switch status {
    case .unavailableInThisBuild:
      meetingStatusText(String(localized: MeetingSpeakerLabelsCopy.unavailable))
    case .notDownloaded:
      if model.downloadRefused {
        meetingStatusText(String(localized: MeetingsCopy.liveWordsDownloadUnavailable))
      }
    case .queuedForMeeting:
      meetingStatusText(LivePreviewEngineCopy.waitingForMeeting)
    case .downloading(let written, let total):
      VStack(alignment: .leading, spacing: 4) {
        if let written, let total, total > 0 {
          let progress = MeetingSpeakerLabelsCopy.progress(written: written, total: total)
          meetingStatusText(progress)
          ProgressView(value: Double(written), total: Double(total)).frame(maxWidth: 220)
            .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.progressName))
            .accessibilityValue(progress)
        } else {
          ProgressView().controlSize(.small)
            .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.progressName))
        }
      }
    case .downloadFailed(let failure):
      meetingStatusText(MeetingSpeakerLabelsCopy.downloadFailure(failure))
    case .checking:
      meetingStatusText(String(localized: MeetingSpeakerLabelsCopy.checking))
    case .waitingForMeeting:
      meetingStatusText(String(localized: MeetingSpeakerLabelsCopy.checkAfterMeeting))
    case .ready:
      if model.removeWaitsForMeeting {
        meetingStatusText(String(localized: MeetingSpeakerLabelsCopy.removeAfterMeeting))
      }
    case .loadFailed:
      meetingStatusText(String(localized: MeetingSpeakerLabelsCopy.loadFailed))
    }
  }

  /// One action per state, at the row's trailing edge. Remove is off while a meeting is active (the
  /// delivery home refuses it too).
  @ViewBuilder private var action: some View {
    HStack(spacing: 8) {
      primaryAction
      if model.isInstalled || model.isFinalInstalled,
        model.actionStatus != .ready, model.actionStatus != .loadFailed
      {
        removeButton
      }
    }
  }

  @ViewBuilder private var primaryAction: some View {
    switch model.actionStatus {
    case .unavailableInThisBuild, .checking, .waitingForMeeting:
      EmptyView()
    case .notDownloaded:
      Button {
        model.download()
      } label: {
        EnviousButtonLabel(SettingsItemCopy.LivePreview.universalDownload, size: .medium)
      }
      .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.downloadName))
    case .downloadFailed:
      Button {
        model.download()
      } label: {
        EnviousButtonLabel(SettingsItemCopy.LivePreview.universalRetry, size: .medium)
      }
      .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.retryDownloadName))
    case .queuedForMeeting, .downloading:
      Button {
        model.cancel()
      } label: {
        EnviousButtonLabel(SettingsItemCopy.LivePreview.universalCancel, size: .medium)
      }
      .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
      .settingsArrivalWithoutInheritedPlace()
      .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.cancelName))
    case .ready:
      removeButton
    case .loadFailed:
      HStack(spacing: 8) {
        Button {
          model.retryCheck()
        } label: {
          EnviousButtonLabel(SettingsItemCopy.LivePreview.universalRetry, size: .medium)
        }
        .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: true)
        .settingsArrivalWithoutInheritedPlace()
        .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.retryCheckName))
        removeButton
      }
    }
  }

  private var removeButton: some View {
    Button {
      model.remove()
    } label: {
      EnviousButtonLabel(SettingsItemCopy.LivePreview.universalRemove, size: .medium)
    }
    .settingsButton(
      .quiet, shape: .roundedRect, size: .medium, isEnabled: !model.removeWaitsForMeeting
    )
    .settingsArrivalWithoutInheritedPlace()
    .accessibilityLabel(String(localized: MeetingSpeakerLabelsCopy.removeName))
  }
}

/// #4355 PR C: the Speaker labels card's words. It never promises names on every call app or that
/// one label is always one person.
enum MeetingSpeakerLabelsCopy {
  static let title = LocalizedStringResource(
    "Speaker labels",
    comment: "EnviousMeet Models page: the name of the live and finished-call speaker labels card.")
  static let short = LocalizedStringResource(
    "Shows who is talking in Live Preview while a meeting records.",
    comment: "EnviousMeet Models page: the short line under Speaker labels.")
  static let help = LocalizedStringResource(
    "Speaker labels distinguish voices during a call and can improve grouping in finished calls when saved call information is available. Use Download to get the required models. Names depend on what the call app shows. For existing recordings, select Transcribe again. Labels can be wrong, especially when people talk over each other.",
    comment: "EnviousMeet Models page: help for Speaker labels.")
  static let unavailable = LocalizedStringResource(
    "Not available in this version of EnviousWispr.",
    comment: "EnviousMeet Models page, Speaker labels: the model is missing from this build.")
  static let checking = LocalizedStringResource(
    "Checking that speaker labels work on this Mac.",
    comment:
      "EnviousMeet Models page, Speaker labels: the downloaded model is being loaded once to check it works."
  )
  static let checkAfterMeeting = LocalizedStringResource(
    "Downloaded. The check runs when the meeting ends.",
    comment:
      "EnviousMeet Models page, Speaker labels: the check that the model works waits for the meeting to end."
  )
  static let loadFailed = LocalizedStringResource(
    "Speaker labels could not start on this Mac. Try again, or remove the download.",
    comment: "EnviousMeet Models page, Speaker labels: the downloaded model failed to load.")
  static let removeAfterMeeting = LocalizedStringResource(
    "Remove is available when the meeting ends.",
    comment:
      "EnviousMeet Models page, Speaker labels: Remove is off while a meeting records or is being transcribed."
  )
  static let queuedChip = LocalizedStringResource(
    "Download queued",
    comment:
      "EnviousMeet Models page, Speaker labels: status chip. The download was asked for during a meeting and starts when it ends."
  )
  static let waitingChip = LocalizedStringResource(
    "Check after the meeting",
    comment:
      "EnviousMeet Models page, Speaker labels: status chip. Downloaded; the check that it works runs when the meeting ends."
  )
  static let downloadName = LocalizedStringResource(
    "Download speaker labels",
    comment: "EnviousMeet Models page, Speaker labels: accessibility name of the Download button.")
  static let cancelName = LocalizedStringResource(
    "Cancel speaker labels download",
    comment: "EnviousMeet Models page, Speaker labels: accessibility name of the Cancel button.")
  static let retryDownloadName = LocalizedStringResource(
    "Retry speaker labels download",
    comment:
      "EnviousMeet Models page, Speaker labels: accessibility name of Try Again after a failed download."
  )
  static let retryCheckName = LocalizedStringResource(
    "Retry speaker labels check",
    comment:
      "EnviousMeet Models page, Speaker labels: accessibility name of Try Again after the model failed to start."
  )
  static let removeName = LocalizedStringResource(
    "Remove speaker labels",
    comment: "EnviousMeet Models page, Speaker labels: accessibility name of the Remove button.")
  static let progressName = LocalizedStringResource(
    "Speaker labels download progress",
    comment:
      "EnviousMeet Models page, Speaker labels: accessibility name of the download progress bar.")
  static let notEnoughSpace = LocalizedStringResource(
    "Not enough free space for speaker labels. Free up some space and try again.",
    comment:
      "EnviousMeet Models page, Speaker labels: the download failed because the disk is full.")

  static func setupDownloadNotice(_ bytes: Int64?) -> LocalizedStringResource? {
    guard let bytes, bytes > 0 else { return nil }
    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    return LocalizedStringResource(
      "Finishing setup lets EnviousMeet download the missing speaker label models in the background (about \(size)).",
      comment:
        "EnviousMeet setup: approximate total size of the missing speaker label models. A resumed download may transfer less."
    )
  }

  static func downloadSize(_ bytes: Int64) -> String {
    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    return String(
      localized: "One download of \(size).",
      comment:
        "EnviousMeet Models page, Speaker labels: the download size before downloading, such as 199 MB."
    )
  }

  static func progress(written: Int64, total: Int64) -> String {
    let done = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
    let all = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    return String(
      localized: "Downloading: \(done) of \(all)",
      comment:
        "EnviousMeet Models page, Speaker labels: download progress, such as 50 MB of 199 MB.")
  }

  /// Why the download stopped. The shared delivery copy for every reason except full disk, whose
  /// shared sentence names the speech model and its size.
  static func downloadFailure(_ failure: DeliveryFailure) -> String {
    if failure.reason == .insufficientDisk { return String(localized: notEnoughSpace) }
    return ModelDeliveryCopy.message(reason: failure.reason, detail: failure.detail)
  }
}

// MARK: - Transcript engine

/// #3973 C3 / #5414: AFTER THE CALL. The transcription model's card (`SpeechModelCard`, the same
/// card, list and Remove a model as Dictation Settings), then the transcript's language
/// (`MeetingTranscriptLanguageRow`). Every decision lives in `SpeechModelPage`; this view gathers
/// the live facts and runs the steps through `MeetingTranscriptEngineRowModel`.
struct MeetingTranscriptEngineCard: View {
  @Environment(MeetingTranscriptEngineRowModel.self) private var model
  @Environment(SettingsManager.self) private var settings
  @Environment(SetupCoordinator.self) private var setup
  @Environment(SpeechModelLibrary.self) private var library: SpeechModelLibrary?
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  @Environment(\.settingsNavigate) private var navigate
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var shown: SpeechModelCard.Shown
  @State private var dialog: SpeechModelPage.Dialog?
  /// A download was pressed while a meeting records or processes.
  @State private var downloadWaitsForMeeting = false
  /// The page's scroll, so the card behaves as Dictation Settings' does. Nil: nothing scrolls.
  private let reader: ScrollViewProxy?
  /// The After the call section (heading and card) and its heading, for `setShown`.
  private static let sectionScrollID = "meeting-speech-model-section"
  private static let headingScrollID = "meeting-speech-model-heading"

  init(shown: SpeechModelCard.Shown = .closed, reader: ScrollViewProxy? = nil) {
    _shown = State(initialValue: shown)
    self.reader = reader
  }

  var body: some View {
    let facts = facts
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 0) {
        BrandedSectionHeader(
          title: String(localized: MeetingTranscriptionCopy.afterTheCall),
          note: SpeechModelPage.MeetingCopy.changesApply)
        .id(Self.headingScrollID)
        SpeechModelCard(
          facts: facts, shown: shown, notices: notices,
          open: { setShown(.open(.choose)) },
          close: { setShown(shown == .open(.remove) ? .open(.choose) : .closed) },
          enterRemove: { setShown(.open(.remove)) },
          press: { action, pressed in run(SpeechModelPage.press(action, on: pressed, facts)) },
          note: SpeechModelPage.twoModelsNote(dictation: model.engineMismatch, facts).map { text in
            SpeechModelCard.Note(text: text, button: MeetingsCopy.turnsOffDictationTitle) {
              navigate(.meetings(.general))
            }
          })
      }
      .id(Self.sectionScrollID)
      BrandedSection {
        MeetingTranscriptLanguageRow(
          models: SpeechModelPage.languageModels(facts),
          seeModels: { setShown(.open(.choose), fromCard: false) })
      }
    }
    .speechModelDialog($dialog, facts: { self.facts }, run: run)
    .task { await model.appear() }
    // Leftover files are a disk fact: read again whenever the list opens or closes.
    .task(id: shown) { await library?.refreshLeftovers() }
  }

  private var facts: SpeechModelPage.Facts {
    let live = SpeechModelPage.liveInstalls(
      library: library, whisper: setup.whisperSetup, delivery: modelDelivery,
      freeBytes: SpeechModelPage.freeBytes())
    let language = model.transcriptLanguage
    return SpeechModelPage.Facts(
      place: .meetings,
      rows: SpeechModelTable.rows(
        parakeetModel: modelDelivery?.parakeetModelLabel ?? ParakeetModel.v3.displayName),
      selected: model.selectedEngine.modelID,
      installs: live.installs, savedBytes: live.savedBytes, unknown: live.unknown,
      language: language,
      languageName: language.map { LanguageCatalog.entry(for: $0).nameInSentence } ?? "",
      heldPick: model.heldPick, acceptedAnyway: model.acceptedAnyway,
      lastDownloadPick: model.lastDownloadPick, languageNote: model.languageNote,
      suggestsSmall: SetupAdvice.suggestsCohereSmall,
      meetingModel: model.selectedEngine.modelID, dictationModel: settings.selectedSpeechModel,
      leftovers: live.leftovers, stillServes: live.stillServes,
      upgrade: SpeechModelPage.liveUpgrade(delivery: modelDelivery))
  }

  private var notices: [String] {
    var notices = SpeechModelPage.removeNotices(library: library, whisper: setup.whisperSetup)
    if downloadWaitsForMeeting, model.isMeetingActive {
      notices.append(MeetingDownloadAdmission.refusal)
    }
    return notices
  }

  /// `fromCard`: false when something outside the card opens the list (`PageScroll`).
  private func setShown(_ new: SpeechModelCard.Shown, fromCard: Bool = true) {
    shown = new
    SpeechModelCardScroll.apply(
      SpeechModelPage.pageScroll(to: new, fromCard: fromCard), reader: reader,
      sectionID: Self.sectionScrollID, headingID: Self.headingScrollID,
      reduceMotion: reduceMotion)
  }

  private func run(_ step: SpeechModelPage.Step) {
    switch step {
    case .ask(let next):
      dialog = next
    case .use(let picked):
      model.select(MeetingEngineChoice(picked))
      setShown(.closed)
    case .useWithAutomatic(let picked):
      model.use(picked, language: .auto)
      setShown(.closed)
    case .download(let picked, let anyway):
      downloadWaitsForMeeting = model.isMeetingActive
      Task { await model.useAfterDownload(picked, anyway: anyway) }
    case .pause(let picked):
      library?.cancelDownload(model: picked)
    case .pauseUpgrade:
      modelDelivery?.cancelParakeetUpgradeDownload()
    case .resumeUpgrade:
      modelDelivery?.resumeParakeetUpgradeDownload()
    case .remove(let picked), .removeLeftovers(let picked):
      SpeechModelPage.remove(picked, library: library, whisper: setup.whisperSetup)
    case .retryLoad(let picked):
      SpeechModelPage.retryLoad(picked, delivery: modelDelivery)
    case .close:
      setShown(.closed)
    }
  }
}

/// The meeting models' names, shared by the meeting page's Transcribe again menu and its confirm
/// box: the model list's own.
enum MeetingTranscriptEngineRowTitles {
  static func title(
    of choice: MeetingEngineChoice, parakeetModel: String = ParakeetModel.ultra.displayName
  ) -> String {
    switch choice {
    case .parakeet: parakeetModel
    case .whisper, .cohereLarge, .cohereSmall: SpeechModelTable.row(for: choice.modelID).name
    }
  }
}
