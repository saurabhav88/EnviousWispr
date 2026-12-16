import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import EnviousWisprServices
import SwiftUI

/// Dictation Settings > Speech model: the model card (#5414), the model's Language and Faster
/// Transcription rows, then cleanup and model-memory settings. Every decision lives in
/// `SpeechModelPage`; this view gathers the live facts, draws the values and runs the steps.
struct SpeechEngineSettingsView: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(SetupCoordinator.self) private var setup
  @Environment(LanguageSuggestionPresenter.self) private var languageSuggestionPresenter
  /// #1171: optional so the view never crashes if rendered outside the main window's
  /// environment. Owns the pending "Download & use" pick and the deferred-switch notice.
  @Environment(EngineCoordinator.self) private var engineCoordinator: EngineCoordinator?
  // #1348 Phase 2: delivery state mirror for the Parakeet download row.
  // Optional: nil in previews/tests that don't inject the home.
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  /// #4578: the installation owner every model's install fact comes from.
  @Environment(SpeechModelLibrary.self) private var library: SpeechModelLibrary?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var showLanguageLockSheet: Bool = false
  /// #4216: the Spoken punctuation window (start word and the English period switch).
  @State private var showSpokenPunctuationSheet = false
  /// #5414: the model card: closed, the open list, or Remove a model.
  @State private var shown: SpeechModelCard.Shown = .closed
  @State private var dialog: SpeechModelPage.Dialog?
  /// The last percent seen per download, for a download that stopped (the delivery states
  /// carry none once stopped). Display memory only.
  @State private var lastPercent: [SpeechModelID: Int] = [:]
  /// The model last pressed with Download & use, Resume or Try Again here, for the "next" line
  /// of a download that paused or failed. Display memory only: `EngineCoordinator.heldPick`
  /// stays the one owner of the pending pick.
  @State private var lastDownloadPick: SpeechModelID?
  private static let cardScrollID = "speech-model-card"

  init(choicesExpanded: Bool = false) {
    _shown = State(initialValue: choicesExpanded ? .open(.choose) : .closed)
  }

  /// #1171: shown ONLY when the saved model differs from the active one because a switch is
  /// deferred while a dictation/recovery is in flight.
  private var engineSwitchDeferredNotice: String? {
    guard let status = engineCoordinator?.status, status.isDiverged,
      let reason = status.blockedReason
    else { return nil }
    switch reason {
    case .pipelineActive, .recovery:
      return String(
        localized: "Applies after the current dictation finishes.",
        comment:
          "Speech engine settings: an engine change waits until the dictation in progress ends.")
    case .notInstalled, .loading: return nil
    }
  }

  // MARK: - Facts

  private var facts: SpeechModelPage.Facts {
    let live = SpeechModelPage.liveInstalls(
      library: library, whisper: setup.whisperSetup, delivery: modelDelivery,
      lastPercent: lastPercent, freeBytes: SpeechModelPage.freeBytes())
    var code: String?
    var languageName = ""
    if case .locked(let locked) = settings.languageMode {
      code = locked
      languageName =
        LanguageCatalog.entry(forLockedCode: locked, spelling: settings.englishSpelling).displayName
    }
    return SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(
        cohereOffered: CohereModels.isOffered, parakeetModel: parakeetModelLabel),
      selected: settings.selectedSpeechModel,
      installs: live.installs, unknown: live.unknown, language: code, languageName: languageName,
      heldPick: engineCoordinator?.heldPick,
      acceptedAnyway: engineCoordinator?.acceptedAnyway,
      lastDownloadPick: lastDownloadPick, languageNote: engineCoordinator?.pickDroppedForLanguage,
      memoryGiB: Double(settings.physicalMemoryBytes) / 1_073_741_824,
      meetingModel: SpeechModelID.defaultModel(of: settings.meetingTranscriptEngine.backendType))
  }

  /// Removal refusals and failures, in words, for every model.
  private var removeNotices: [String] {
    var notices: [WhisperRemoveNotice] = []
    if let notice = library?.parakeetRemoveNotice { notices.append(notice) }
    if let notice = setup.whisperSetup.removeNotice { notices.append(notice) }
    for model in [SpeechModelID.cohereLarge, .cohereSmall] {
      if let notice = library?.cohere.facts[model]?.removeNotice { notices.append(notice) }
    }
    return notices.map(Self.removeNoticeText)
  }

  /// Each download's percent, to remember the last one when it stops.
  private func downloadingPercents(_ facts: SpeechModelPage.Facts) -> [SpeechModelID: Int] {
    facts.installs.compactMapValues {
      if case .downloading(let percent) = $0 { return percent }
      return nil
    }
  }

  // MARK: - Steps

  private func setShown(_ new: SpeechModelCard.Shown, reader: ScrollViewProxy) {
    shown = new
    // Keep the card's top on screen when it grows or shrinks; no motion under Reduce Motion.
    if reduceMotion {
      reader.scrollTo(Self.cardScrollID, anchor: .top)
    } else {
      withAnimation(.easeInOut(duration: 0.2)) { reader.scrollTo(Self.cardScrollID, anchor: .top) }
    }
  }

  private func run(_ step: SpeechModelPage.Step, reader: ScrollViewProxy) {
    switch step {
    case .ask(let next):
      dialog = next
    case .use(let model):
      settings.selectedSpeechModel = model
      engineCoordinator?.personPickedModel()
      setShown(.closed, reader: reader)
    case .useWithAutomatic(let model):
      // "Switch anyway": Automatic and the model in the same step.
      LanguagePickerContent.commitDictation(nil, to: settings)
      settings.selectedSpeechModel = model
      engineCoordinator?.personPickedModel()
      setShown(.closed, reader: reader)
    case .download(let model, let anyway):
      lastDownloadPick = model
      let library = library
      guard let engineCoordinator else {
        Task { _ = await library?.requestDownload(model: model) }
        return
      }
      Task {
        await engineCoordinator.useAfterDownload(model, anywayLanguage: anyway) {
          await library?.requestDownload(model: model) ?? .refused
        }
      }
    case .pause(let model):
      library?.cancelDownload(model: model)
    case .remove(let model):
      switch model {
      case .parakeet: library?.removeParakeet()
      case .whisper: setup.whisperSetup.removeModel()
      case .cohereLarge, .cohereSmall: library?.cohere.remove(model)
      }
    case .close:
      setShown(.closed, reader: reader)
    }
  }

  var body: some View {
    ScrollViewReader { reader in
      settingsContent(reader: reader)
        .sheet(isPresented: $showLanguageLockSheet) {
          languageSheet(reader: reader)
        }
        .confirmationDialog(
          Text(verbatim: dialogTitle),
          isPresented: Binding(get: { dialog != nil }, set: { if !$0 { dialog = nil } }),
          titleVisibility: .visible, presenting: dialog
        ) { shownDialog in
          dialogButtons(shownDialog, reader: reader)
        } message: { shownDialog in
          Text(verbatim: dialogMessage(shownDialog))
        }
    }
  }

  private var dialogTitle: String {
    switch dialog {
    case .language(let d): d.title
    case .remove(let d): d.title
    case nil: ""
    }
  }

  private func dialogMessage(_ dialog: SpeechModelPage.Dialog) -> String {
    switch dialog {
    case .language(let d): d.message
    case .remove(let d): d.message
    }
  }

  @ViewBuilder
  private func dialogButtons(_ shownDialog: SpeechModelPage.Dialog, reader: ScrollViewProxy)
    -> some View
  {
    switch shownDialog {
    case .language(let d):
      Button {
        dialog = nil
        run(SpeechModelPage.acceptAnyway(d.model, facts), reader: reader)
      } label: {
        Text(verbatim: d.accept)
      }
      Button(role: .cancel) { dialog = nil } label: { Text(verbatim: d.keep) }
    case .remove(let d):
      Button(role: .destructive) {
        dialog = nil
        run(.remove(d.model), reader: reader)
      } label: {
        Text(SpeechEngineStatusCopy.removeButton)
      }
      Button(role: .cancel) { dialog = nil } label: {
        Text(verbatim: SpeechModelPage.Copy.cancel)
      }
    }
  }

  private func languageModels(_ facts: SpeechModelPage.Facts) -> DictationLanguageModels {
    DictationLanguageModels(
      inUse: facts.inUse ?? facts.selected,
      installed: Set(facts.rows.map(\.model).filter { facts.install($0) == .ready }),
      offered: facts.rows.map(\.model), name: { facts.name($0) })
  }

  private func languageSheet(reader: ScrollViewProxy) -> some View {
    LanguageLockSheet(
      models: languageModels(facts),
      pickLanguage: { entry in LanguagePickerContent.commitDictation(entry, to: settings) },
      useModel: { model, language in
        LanguagePickerContent.commitDictation(language, to: settings)
        settings.selectedSpeechModel = model
        engineCoordinator?.personPickedModel()
      },
      seeModels: { setShown(.open(.choose), reader: reader) })
  }

  private func settingsContent(reader: ScrollViewProxy) -> some View {
    @Bindable var settings = settings
    let facts = facts

    return SettingsContentView {
      // ── Speech model (#5414) ─────────────────────────────────────────
      // The note beside this heading replaces a page-level banner: these settings freeze at
      // recording start, stated once (#2).
      VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
        SettingsSectionHeading(map: .id(.sectionTranscriptionEngine)) {
          Text(Copy.nextRecordingNote)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }

        SpeechModelCard(
          facts: facts, shown: shown, notices: removeNotices,
          open: { setShown(.open(.choose), reader: reader) },
          close: {
            switch shown {
            case .open(.remove): setShown(.open(.choose), reader: reader)
            case .open(.choose), .closed: setShown(.closed, reader: reader)
            }
          },
          enterRemove: { setShown(.open(.remove), reader: reader) },
          press: { action, model in
            run(SpeechModelPage.press(action, on: model, facts), reader: reader)
          })
        .id(Self.cardScrollID)

        if let notice = engineSwitchDeferredNotice {
          Text(notice)
            .font(.stHelper)
            .foregroundStyle(.stWarning)
            .padding(.leading, 4)
        }
      }

      // ── The model in use: Language and Faster Transcription ─────────
      // Each is ONE stored value shared by every model (`languageMode`, `useStreamingASR`);
      // only the explanations differ. Shown while a model is in use.
      if let model = facts.inUse {
        VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
          SettingsSectionHeading(map: currentEngineRef, icon: facts.row(model).icon)

          BrandedSection {
            BrandedRow { languageRow(facts) }
            BrandedRow(showDivider: false) { fasterTranscriptionRow(model, facts) }
          }
        }
      }

      // ── Applies to both engines (#3385) ──────────────────────────────
      // Section 3: Auto-Stop, Section 5: Cleanup and Section 6: Memory
      // before #3385, gathered under one heading because none of them
      // behaves differently by engine.
      VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
      SettingsSectionHeading(map: .id(.sectionEngineShared))

      BrandedSection {
        BrandedRow {
          SettingsRow(
            map: .id(.stopOnSilence),
            icon: "stopwatch",
            help: Copy.stopOnSilenceHelp
          ) {
            Toggle("", isOn: $settings.vadAutoStop)
            .labelsHidden()
            .toggleStyle(BrandedToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(Copy.stopOnSilenceTitle))
          }
        }
        if settings.vadAutoStop {
          BrandedRow {
            VStack(alignment: .leading, spacing: 6) {
              BrandedSlider(
                String(localized: SettingsItemCopy.Engine.pauseDuration),
                value: $settings.vadSilenceTimeout, in: SilenceTimeoutSlider.range,
                step: SilenceTimeoutSlider.step, low: SilenceTimeoutSlider.lowLabel,
                high: SilenceTimeoutSlider.highLabel, format: "%.1fs")
              HStack(spacing: 6) {
                Text(Copy.pauseShort)
                  .font(.stRowHelper)
                  .foregroundStyle(.stTextSecondary)
                  .fixedSize(horizontal: false, vertical: true)
                SettingsInfoButton(
                  rowTitle: String(localized: SettingsItemCopy.Engine.pauseDuration),
                  tooltip: String(localized: Copy.pauseHelp)
                ) {
                  SettingsHelpText(text: String(localized: Copy.pauseHelp))
                }
              }
            }
            .settingsMapRegistration(.pauseDuration)
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.fillerRemoval),
            icon: "sparkles",
            help: Copy.fillerShort
          ) {
            Toggle("", isOn: $settings.fillerRemovalEnabled)
            .labelsHidden()
            .toggleStyle(BrandedToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(Copy.fillerTitle))
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.spokenEmoji),
            icon: "face.smiling",
            help: Copy.emojiHelp
          ) {
            Toggle("", isOn: $settings.emojiFormatterEnabled)
            .labelsHidden()
            .toggleStyle(BrandedToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(Copy.emojiTitle))
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.spokenPunctuation),
            icon: "text.quote"
          ) {
            SpokenPunctuationHelpPanel()
          } control: {
            HStack(spacing: 10) {
              // #4216: the start word and the English period switch live in their own window.
              if settings.spokenPunctuation.enabled {
                Button {
                  showSpokenPunctuationSheet = true
                } label: {
                  EnviousButtonLabel(verbatim: SpokenPunctuationCopy.configureButton)
                }
                .settingsButton(isEnabled: true)
                .settingsArrivalWithoutInheritedPlace()
                .accessibilityLabel(Text(SpokenPunctuationCopy.configureAccessibilityLabel))
              }
              Toggle("", isOn: $settings.spokenPunctuation.enabled)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(SpokenPunctuationCopy.toggleLabel))
            }
          }
        }
        BrandedRow {
          SettingsRow(
            map: .id(.casualMode),
            icon: "bubble.left",
            help: Copy.casualHelp
          ) {
            Toggle("", isOn: $settings.casualModeEnabled)
            .labelsHidden()
            .toggleStyle(BrandedToggleStyle())
            .fixedSize()
            .accessibilityLabel(Text(Copy.casualTitle))
          }
        }
        BrandedRow(showDivider: false) {
          VStack(alignment: .leading, spacing: 6) {
            SettingsRow(
              map: .id(.unloadModelAfter),
              icon: "memorychip",
              help: Copy.unloadHelp
            ) {
              SettingsMenuPicker(
                title: String(localized: Copy.unloadTitle),
                selection: $settings.modelUnloadPolicy,
                valueLabel: settings.modelUnloadPolicy.displayName
              ) {
                ForEach(ModelUnloadPolicy.allCases, id: \.self) { policy in
                  Text(policy.displayName).tag(policy)
                }
              }
              .settingsArrivalFocusControl()
              .accessibilityLabel(Text(Copy.unloadTitle))
            }
            if settings.modelUnloadPolicy == .immediately {
              InsetNotice(
                text:
                  "Model is freed after every transcription. Expect a reload delay on each recording.",
                systemImage: "exclamationmark.triangle", tint: .stWarning
              )
              .padding(.leading, 37)
            }
          }
        }
      }
      }
    }
    .environment(\.settingsPR1Density, true)
    .onAppear {
      detectWhisperStateIfSelected(settings.selectedSpeechModel)
    }
    .onChange(of: settings.selectedSpeechModel) { _, newModel in
      // A model change made elsewhere (onboarding, a fallback) closes a list it made obsolete.
      shown = .closed
      detectWhisperStateIfSelected(newModel)
    }
    .onChange(of: downloadingPercents(facts)) { _, percents in
      lastPercent.merge(percents) { _, new in new }
    }
    .sheet(isPresented: $showSpokenPunctuationSheet) {
      SpokenPunctuationConfigureSheet(settings: settings)
    }
  }

  private typealias Copy = DictationSettingsCopy.Engine

  private func detectWhisperStateIfSelected(_ model: SpeechModelID) {
    switch model {
    case .whisper: Task { await setup.whisperSetup.detectState() }
    case .parakeet, .cohereLarge, .cohereSmall: break
    }
  }

  private var currentEngine: EngineChoicePresentation.Choice {
    EngineChoicePresentation.choice(for: settings.selectedBackend, parakeetModel: parakeetModelLabel)
  }

  /// #3546: the Parakeet model this Mac presents (serving, or pending), never
  /// one that is merely downloading or admitted. No delivery home means the
  /// no-handle route, which serves v3.
  private var parakeetModelLabel: String {
    modelDelivery?.parakeetModelLabel ?? ParakeetModel.v3.displayName
  }

  /// "FAST · PARAKEET ULTRA": the heading names the engine these explanations describe. The
  /// Settings Map owns the composition (#3482); the search writer retitles it by model (#5414).
  private var currentEngineRef: SettingsMapRef {
    .dynamic(.currentEngineSection, .currentEngine(currentEngine))
  }

  // MARK: - Language and Faster Transcription (#5414)

  /// The one Language row: Automatic or a set language, chosen in the model-aware window.
  private func languageRow(_ facts: SpeechModelPage.Facts) -> some View {
    let row = DictationLanguageRow.make(
      mode: settings.languageMode, stored: settings.englishSpelling,
      models: languageModels(facts))
    return SettingsRow(
      map: .id(.lockedLanguage), icon: "globe", runtimeShort: row.shortLine ?? ""
    ) {
      VStack(alignment: .leading, spacing: 8) {
        SettingsHelpText(text: row.help)
        Button(row.resetSuggestionsTitle) { languageSuggestionPresenter.resetAllChipState() }
          .buttonStyle(.plain)
          .font(.stHelper)
          .foregroundStyle(Color.stAccent)
          .settingsHoverQuiet()
      }
      .frame(maxWidth: 340, alignment: .leading)
      .padding(16)
    } control: {
      Button {
        showLanguageLockSheet = true
      } label: {
        EnviousButtonLabel(verbatim: row.menuValue)
      }
      .settingsButton(isEnabled: true)
      .settingsArrivalFocusControl()
      .accessibilityLabel(Text(verbatim: row.title))
      .accessibilityValue(Text(verbatim: row.menuValue))
    }
  }

  /// Faster Transcription: today's lines for Parakeet and Whisper; Cohere cannot transcribe
  /// while you speak, so the switch is off and says so.
  private func fasterTranscriptionRow(_ model: SpeechModelID, _ facts: SpeechModelPage.Facts)
    -> some View
  {
    @Bindable var settings = settings
    let faster = SpeechModelPage.fasterTranscription(
      model: model, name: facts.name(model), languageSet: settings.canUseStreamingASR)
    let enabled = faster.isEnabled && settings.canUseStreamingASR
    let isCohere = model.family == .cohere
    return VStack(alignment: .leading, spacing: 6) {
      SettingsRow(map: .id(.fasterTranscription), icon: "waveform", runtimeShort: faster.short) {
        VStack(alignment: .leading, spacing: 12) {
          Text(LiveTranscriptionCopy.toggleDescription(for: settings.selectedBackend))
            .settingsReadingCopy()
          liveTranscriptionHelpPanel
        }
        // The panel's own 340 plus its 16pt padding each side.
        .frame(width: 372, alignment: .leading)
      } control: {
        Toggle("", isOn: $settings.useStreamingASR)
          .labelsHidden()
          .toggleStyle(BrandedToggleStyle(arrivalFocusEnabled: enabled))
          .fixedSize()
          .accessibilityLabel(Text(LiveTranscriptionCopy.toggleLabel))
          .accessibilityHint(
            Text(verbatim: enabled ? "" : isCohere ? faster.short : LiveTranscriptionCopy.autoLanguageFootnote))
          .disabled(!enabled)
          .opacity(enabled ? 1 : 0.5)
      }
      if !enabled, !isCohere {
        Text(LiveTranscriptionCopy.autoLanguageFootnote)
          .settingsReadingCopy()
          .padding(.leading, 37)
      }
    }
  }

  /// D6 row model for the delivery state; nil = render nothing (notReady /
  /// admitted are silent in settings).
  /// Which owner a Parakeet row's buttons act on (#3546).
  enum ParakeetRowOwner { case foreground, backgroundUpgrade, retry }

  struct ParakeetRow: Equatable {
    let title: String
    let detail: String?
    let fraction: Double?
    let showsCancel: Bool
    let action: SettingsMapID?
    let owner: ParakeetRowOwner
  }

  /// #3546: the one Parakeet row Settings shows, or none. Row T's explicit
  /// Retry first; then, while v3 serves under an upgrade target, the background
  /// Ultra download (downloading or declined; idle, deferred and failed stay
  /// silent because dictation works); otherwise the serving model's own
  /// delivery states, unchanged.
  ///
  /// #4578: also read by the shared engine status line on both Settings tabs.
  static func parakeetRow(of delivery: ModelDeliveryHome) -> ParakeetRow? {
    Self.parakeetRow(
      needsExplicitRetry: delivery.parakeetNeedsExplicitRetry,
      rowIsBackgroundUpgrade: delivery.parakeetRowIsBackgroundUpgrade,
      background: delivery.parakeetBackgroundUpgrade,
      foreground: delivery.parakeetState)
  }

  /// The pure chooser behind `parakeetRow(_:)`, so every state is testable.
  static func parakeetRow(
    needsExplicitRetry: Bool, rowIsBackgroundUpgrade: Bool,
    background: ParakeetUpgradeCoordinator.BackgroundUpgradeState, foreground: DeliveryState
  ) -> ParakeetRow? {
    if needsExplicitRetry {
      return ParakeetRow(
        title: String(
          localized: "Speech model couldn't load.",
          comment:
            "Speech engine settings, speech model: the downloaded model could not be loaded after several tries; Try again starts another attempt."
        ),
        detail: nil, fraction: nil, showsCancel: false, action: .fastModelTryAgain, owner: .retry)
    }
    if rowIsBackgroundUpgrade {
      switch background {
      case .downloading(let fraction, let bytesWritten, let totalBytes):
        let row = Self.downloadingRow(bytesWritten: bytesWritten, totalBytes: totalBytes)
        return ParakeetRow(
          title: row.title, detail: row.detail, fraction: fraction, showsCancel: true, action: nil,
          owner: .backgroundUpgrade)
      case .declined:
        return ParakeetRow(
          title: Self.pausedTitle, detail: nil, fraction: nil, showsCancel: false,
          action: .fastModelResume,
          owner: .backgroundUpgrade)
      case .idle, .deferredDisk, .failed:
        return nil
      }
    }
    return parakeetDeliveryRow(foreground).map {
      ParakeetRow(
        title: $0.title, detail: $0.detail, fraction: $0.fraction, showsCancel: $0.showsCancel,
        action: $0.action, owner: .foreground)
    }
  }

  private static func downloadingRow(bytesWritten: Int64, totalBytes: Int64) -> (
    title: String, detail: String
  ) {
    let mb = Int(Double(bytesWritten) / 1_048_576)
    let totalMB = Int(Double(totalBytes) / 1_048_576)
    return (
      String(
        localized: "Downloading speech model...",
        comment: "Speech engine settings, speech model download: in progress."),
      String(
        localized: "\(String(mb)) MB of \(String(totalMB)) MB",
        comment:
          "Speech engine settings, speech model download: progress. The first number is megabytes done, the second the total."
      )
    )
  }

  private static var pausedTitle: String {
    String(
      localized: "Download paused. Resume anytime.",
      comment: "Speech engine settings, speech model download: the user paused it.")
  }

  private static func parakeetDeliveryRow(_ state: DeliveryState) -> (
    title: String, detail: String?, fraction: Double?, showsCancel: Bool, action: SettingsMapID?
  )? {
    switch state {
    case .notReady, .admitted:
      return nil
    case .preparing(let validating):
      return (
        validating
          ? String(
            localized: "Checking speech model files...",
            comment:
              "Speech engine settings, speech model download: checking files already on disk.")
          : String(
            localized: "Preparing download...",
            comment: "Speech engine settings, speech model download: about to start."),
        nil, nil, false, nil
      )
    case .downloading(let fraction, let bytesWritten, let totalBytes):
      let row = Self.downloadingRow(bytesWritten: bytesWritten, totalBytes: totalBytes)
      return (row.title, row.detail, fraction, true, nil)
    case .verifying:
      return (
        String(
          localized: "Verifying download...",
          comment: "Speech engine settings, speech model download: checking the downloaded files."),
        nil, nil, false, nil
      )
    case .cancelled:
      return (
        Self.pausedTitle,
        nil, nil, false,
        .fastModelResume
      )
    case .failed(let failure):
      return (
        String(
          localized: "Speech model download failed.",
          comment: "Speech engine settings, speech model download: failed."),
        ModelDeliveryCopy.message(reason: failure.reason, detail: failure.detail),
        nil, false,
        .fastModelTryAgain
      )
    }
  }

  // MARK: - Faster Transcription help (#1337)

  // #3385: the panel below is the Faster Transcription row's "?" content, shown
  // through the shared `SettingsInfoButton`. The reason it is a real button is
  // carried there: a real `Button`, never a hover-only reveal, so it is
  // reachable by keyboard and VoiceOver. The two panels are the same
  // affordance and must read as one family.

  /// Ordered speed first, then accuracy, then why, then the recommendation. Speed leads
  /// because speed is why anyone turns this on, so the answer they came for should not be
  /// buried under a caveat.
  ///
  /// Content is per-engine. The two engines stream by different mechanisms and the evidence
  /// points opposite ways, so a single panel would give one of them wrong advice
  /// (diff review, 2026-07-31). The comparison table renders only when that engine actually
  /// has defensible figures.
  private var liveTranscriptionHelpPanel: some View {
    let panel = LiveTranscriptionCopy.panel(for: settings.selectedBackend)
    return VStack(alignment: .leading, spacing: 12) {
      Text(panel.title)
        .font(.stSectionHeader)

      helpSection(panel.speedHeading) {
        Text(panel.speedBody).settingsReadingCopy()
      }

      helpSection(panel.accuracyHeading) {
        VStack(alignment: .leading, spacing: 6) {
          if panel.comparisons.isEmpty == false {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
              GridRow {
                Text("")
                Text("Off")
                Text("On")
              }
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              ForEach(panel.comparisons) { row in
                GridRow {
                  Text(row.metric)
                  Text(row.off)
                  Text(row.on)
                }
              }
            }
            .font(.stBody)
          }
          Text(panel.accuracyBody).settingsReadingCopy()
        }
      }

      helpSection(panel.whyHeading) {
        Text(panel.whyBody).settingsReadingCopy()
      }

      helpSection(panel.recommendationHeading) {
        Text(panel.recommendationBody).settingsReadingCopy()
      }

      Text(panel.footnote)
        .settingsReadingCopy()
    }
    .frame(maxWidth: 340, alignment: .leading)
    .padding(16)
  }

  /// A labelled block inside the help panel. Extracted so the four sections cannot drift
  /// apart in spacing or heading treatment.
  private func helpSection<Content: View>(
    _ heading: String, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(heading)
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
      content()
    }
  }
}

extension SpeechEngineSettingsView {
  /// The inline line under the Whisper setup after a Remove press that did not remove. Shared by
  /// dictation's Engine tab and EnviousMeet's Transcript engine card (#4325).
  static func removeNoticeText(_ notice: WhisperRemoveNotice) -> String {
    switch notice {
    case .refusedDictationInFlight:
      String(localized: "Finish your current dictation first, then try again.")
    case .refusedMeetingActive:
      MeetingDownloadAdmission.refusal
    case .failed:
      String(localized: "The model could not be removed. Please try again.")
    }
  }
}
