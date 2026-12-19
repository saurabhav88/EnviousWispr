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

  @Environment(NavigationCoordinator.self) private var navigation: NavigationCoordinator?
  @State private var showLanguageLockSheet: Bool = false
  /// #4216: the Spoken punctuation window (start word and the English period switch).
  @State private var showSpokenPunctuationSheet = false
  /// #5414: the model card: closed, the open list, or Remove a model.
  @State private var shown: SpeechModelCard.Shown = .closed
  @State private var dialog: SpeechModelPage.Dialog?
  /// The model last pressed with Download & use, Resume or Try Again here, for the "next" line
  /// of a download that paused or failed. Display memory only: `EngineCoordinator.heldPick`
  /// stays the one owner of the pending pick.
  @State private var lastDownloadPick: SpeechModelID?
  /// The Speech model section (heading, note and card) and its heading, for `setShown`.
  private static let sectionScrollID = "speech-model-section"
  private static let headingScrollID = "speech-model-heading"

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

  /// #3546: the Parakeet model this Mac presents (serving, or pending), never
  /// one that is merely downloading or admitted. No delivery home means the
  /// no-handle route, which serves v3.
  private var parakeetModelLabel: String {
    modelDelivery?.parakeetModelLabel ?? ParakeetModel.v3.displayName
  }

  // MARK: - Facts

  private var facts: SpeechModelPage.Facts {
    let live = SpeechModelPage.liveInstalls(
      library: library, whisper: setup.whisperSetup, delivery: modelDelivery,
      freeBytes: SpeechModelPage.freeBytes())
    var code: String?
    var languageName = ""
    if case .locked(let locked) = settings.languageMode {
      code = locked
      languageName =
        LanguageCatalog.entry(forLockedCode: locked, spelling: settings.englishSpelling)
        .nameInSentence
    }
    return SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(parakeetModel: parakeetModelLabel),
      selected: settings.selectedSpeechModel,
      installs: live.installs, savedBytes: live.savedBytes, unknown: live.unknown, language: code,
      languageName: languageName,
      heldPick: engineCoordinator?.heldPick,
      acceptedAnyway: engineCoordinator?.acceptedAnyway,
      lastDownloadPick: lastDownloadPick, languageNote: engineCoordinator?.pickDroppedForLanguage,
      suggestsSmall: SetupAdvice.suggestsCohereSmall,
      meetingModel: settings.meetingTranscriptEngine.modelID, leftovers: live.leftovers,
      stillServes: live.stillServes, upgrade: SpeechModelPage.liveUpgrade(delivery: modelDelivery))
  }

  // MARK: - Steps

  /// `fromCard`: false when something outside the card opens the list (`PageScroll`).
  private func setShown(
    _ new: SpeechModelCard.Shown, reader: ScrollViewProxy, fromCard: Bool = true
  ) {
    shown = new
    SpeechModelCardScroll.apply(
      SpeechModelPage.pageScroll(to: new, fromCard: fromCard), reader: reader,
      sectionID: Self.sectionScrollID, headingID: Self.headingScrollID,
      reduceMotion: reduceMotion)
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
    case .pauseUpgrade:
      modelDelivery?.cancelParakeetUpgradeDownload()
    case .resumeUpgrade:
      modelDelivery?.resumeParakeetUpgradeDownload()
    case .remove(let model), .removeLeftovers(let model):
      SpeechModelPage.remove(model, library: library, whisper: setup.whisperSetup)
    case .retryLoad(let model):
      SpeechModelPage.retryLoad(model, delivery: modelDelivery)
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
        .speechModelDialog($dialog, facts: { facts }, run: { run($0, reader: reader) })
        // Leftover files are a disk fact: read again whenever the list opens or closes.
        .task(id: shown) { await library?.refreshLeftovers() }
    }
  }

  private func languageSheet(reader: ScrollViewProxy) -> some View {
    LanguageLockSheet(
      models: SpeechModelPage.languageModels(facts),
      pickLanguage: { entry in LanguagePickerContent.commitDictation(entry, to: settings) },
      useModel: { model, language in
        LanguagePickerContent.commitDictation(language, to: settings)
        settings.selectedSpeechModel = model
        engineCoordinator?.personPickedModel()
      },
      seeModels: { setShown(.open(.choose), reader: reader, fromCard: false) })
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
        .id(Self.headingScrollID)

        SpeechModelCard(
          facts: facts, shown: shown, notices: SpeechModelPage.removeNotices(library: library, whisper: setup.whisperSetup),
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

        if let notice = engineSwitchDeferredNotice {
          Text(notice)
            .font(.stHelper)
            .foregroundStyle(.stWarning)
            .padding(.leading, 4)
        }
      }
      .id(Self.sectionScrollID)

      // ── The model in use: Language and Faster Transcription ─────────
      // Each is ONE stored value shared by every model (`languageMode`, `useStreamingASR`);
      // only the explanations differ. Shown while a model is in use.
      if let model = facts.inUse {
        VStack(alignment: .leading, spacing: SettingsPR1Layout.headingGap) {
          // The heading names the model in use alone, in capitals (lab3.js): "COHERE SMALL".
          SettingsSectionHeading(
            map: .dynamic(.currentEngineSection, .speechModel(name: facts.name(model))),
            icon: facts.row(model).icon)

          BrandedSection {
            BrandedRow { languageRow(facts) }
            BrandedRow(showDivider: false) { fasterTranscriptionRow(model, facts) }
          }
        }
      }

      // ── Applies to all models (#3385, #5414) ─────────────────────────
      // Section 3: Auto-Stop, Section 5: Cleanup and Section 6: Memory
      // before #3385, gathered under one heading because none of them
      // behaves differently by model.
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
                high: SilenceTimeoutSlider.highLabel, format: "%.1fs",
                valueText: { SilenceTimeoutSlider.valueText($0) },
                spokenValue: { SilenceTimeoutSlider.spokenValue($0) })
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
    .onChange(of: navigation?.opensSpeechModelList, initial: true) { _, opens in
      guard opens == true else { return }
      navigation?.consumeSpeechModelList()
      setShown(.open(.choose), reader: reader, fromCard: false)
    }
    .onChange(of: settings.selectedSpeechModel) { _, newModel in
      // A model change made elsewhere (onboarding, a fallback) closes a list it made obsolete.
      shown = .closed
      detectWhisperStateIfSelected(newModel)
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

  // MARK: - Language and Faster Transcription (#5414)

  /// The one Language row: Automatic or a set language, chosen in the model-aware window.
  private func languageRow(_ facts: SpeechModelPage.Facts) -> some View {
    let row = DictationLanguageRow.make(
      mode: settings.languageMode, stored: settings.englishSpelling,
      models: SpeechModelPage.languageModels(facts))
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
          // A search for it lands on this row (the help is not an arrival target).
          .settingsMapRegistration(.autoDetectLanguageResetSuggestions)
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

  /// Whether Faster Transcription is what keeps Live Preview from showing words right now:
  /// the preview is on and uses the Universal engine, which yields while transcription runs
  /// during recording (`WhisperPreviewDeliveryWiring.heartIsStreaming`, the same answer the
  /// Live Preview page's Paused status reads).
  private var pausesLivePreview: Bool {
    settings.livePreviewEnabled && settings.livePreviewEngine == .universal
      && WhisperPreviewDeliveryWiring.heartIsStreaming(settings: settings)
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
        if isCohere {
          // The Whisper panel's speed and accuracy claims are not Cohere's; say its own limit.
          Text(Copy.fasterCohereHelp)
            .settingsReadingCopy()
            .frame(width: 340, alignment: .leading)
            .padding(16)
        } else {
          VStack(alignment: .leading, spacing: 12) {
            Text(LiveTranscriptionCopy.toggleDescription(for: settings.selectedBackend))
              .settingsReadingCopy()
            liveTranscriptionHelpPanel
          }
          // The panel's own 340 plus its 16pt padding each side.
          .frame(width: 372, alignment: .leading)
        }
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
      .rowStatus {
        if pausesLivePreview {
          Text(Copy.fasterPausesPreview)
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      if !enabled, !isCohere {
        Text(LiveTranscriptionCopy.autoLanguageFootnote)
          .settingsReadingCopy()
          .padding(.leading, 37)
      }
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
