import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Set up, Change on the speech model row: the model and language for this file.

extension TranscribeFileView {
  /// #5414: the speech model and language for THIS file; dictation's model and language are
  /// never written. #5613: every choice here is a draft (`editedSpeech`) until Use.
  func speechPage(_ size: TranscribeFilePageSize) -> some View {
    let facts = fileModelFacts
    let footer = TranscribeFileModelStep.footer(facts)
    return VStack(spacing: 0) {
      pageScroll(columnWidth: nil) { speechPageContent(facts) }
      // Outside the scroll, so the reason Use is off stays beside it at every window size.
      if footer.isShown {
        Text(verbatim: footer.text)
          .font(.stHelper)
          .foregroundStyle(footer.isWarning ? Color.stWarning : Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, SettingsLayout.contentH)
          .padding(.vertical, DesignSpacing.sm)
          .sunlitBackground(.page, base: .stPageBg)
      }
      pageFooter(size, words: Self.speechPageWords(narrow: size.isNarrow)) {
        wizardSecondary(Self.cancelTitle) { coordinator.cancelSetupPage() }
        wizardPrimary(
          Self.useTitle(facts.name(facts.choice.model)), isEnabled: facts.canContinue,
          showsArrow: false
        ) {
          guard fileModelFacts.canContinue else { return }
          coordinator.useSpeechDraft()
        }
      }
    }
  }

  @ViewBuilder
  private func speechPageContent(_ facts: TranscribeFileModelStep.Facts) -> some View {
    pageTitle(
      TranscribeFileModelStep.heading,
      TranscribeFileModelStep.onlyThisFile(dictation: facts.name(facts.dictationModel)))
    presentingFileLanguages(
      Group {
        BrandedSection {
          SpeechModelPickTable(
            items: TranscribeFileModelStep.items(facts), actions: fileModelActions(facts),
            time: TranscribeFileModelStep.time(facts))
        }
        BrandedSection {
          // The row's padding comes from `BrandedRow`, as on every Settings card.
          BrandedRow(showDivider: false) {
            SettingsRow(
              notInSettingsMap: .transcribeFileWizard, icon: "globe",
              resolvedTitle: TranscribeFileModelStep.languageTitle,
              resolvedShort: TranscribeFileModelStep.languageShortLine,
              resolvedHelp: TranscribeFileModelStep.languageHelp
            ) {
              Button {
                showFileLanguageSheet = true
              } label: {
                EnviousButtonLabel(
                  verbatim: TranscribeFileModelStep.languageButtonText(facts.choice),
                  size: .medium,
                  systemImage: nil, trailingSystemImage: "chevron.up.chevron.down")
              }
              .settingsButton(
                .outlined, shape: .roundedRect, size: .medium,
                isEnabled: coordinator.canChangeFileSpeech
              )
              .accessibilityLabel(Text(verbatim: TranscribeFileModelStep.languageTitle))
              .accessibilityValue(
                Text(verbatim: TranscribeFileModelStep.languageButtonText(facts.choice)))
            }
          }
        }
      }
    )
    // Only the page and its step bar are Settings search places: the list registers no place
    // (no `mapID`) and the language row is exempt.
    // `initial`: a download may land while another step or page is on screen.
    .onChange(of: fileModelReadySet(facts), initial: true) { _, ready in
      if let pick = coordinator.downloadPick, ready.contains(pick) {
        coordinator.noteModelInstalled(pick)
      }
    }
    .confirmationDialog(
      Text(verbatim: fileModelDialog?.title ?? ""),
      isPresented: Binding(
        get: { fileModelDialog != nil }, set: { if !$0 { fileModelDialog = nil } }),
      presenting: fileModelDialog
    ) { dialog in
      Button(dialog.accept) { runFileModelStep(dialog.acceptStep) }
      Button(dialog.other) { runFileModelStep(dialog.otherStep) }
    } message: { dialog in
      Text(verbatim: dialog.message)
    }
  }

  /// The file's language list over `content`: Set up and the speech model page both open it.
  func presentingFileLanguages(_ content: some View) -> some View {
    content.sheet(isPresented: $showFileLanguageSheet) { fileLanguageSheet }
  }

  /// What the file's model list knows now: the live installs, the file's choice and dictation's
  /// model. The model dictation uses counts as on this Mac while its install fact settles.
  var fileModelFacts: TranscribeFileModelStep.Facts {
    let live = SpeechModelPage.liveInstalls(
      library: library, whisper: setup.whisperSetup, delivery: modelDelivery,
      freeBytes: SpeechModelPage.freeBytes())
    let dictation = coordinator.dictationModelNow
    let installs = TranscribeFileModelStep.installs(
      live.installs, unknown: live.unknown, stillServes: live.stillServes, dictation: dictation)
    return TranscribeFileModelStep.Facts(
      rows: SpeechModelTable.rows(
        parakeetModel: modelDelivery?.parakeetModelLabel ?? ParakeetModel.v3.displayName),
      choice: coordinator.editedSpeech, dictationModel: dictation, installs: installs,
      downloadPick: coordinator.downloadPick, downloadAnyway: coordinator.downloadPickAnyway,
      audioSeconds: coordinator.file?.seconds ?? 0,
      suggestsSmall: SetupAdvice.suggestsCohereSmall)
  }

  /// The models on this Mac now, so a download from this list lands on the file when ready.
  private func fileModelReadySet(_ facts: TranscribeFileModelStep.Facts) -> Set<SpeechModelID> {
    Set(facts.rows.map(\.model).filter { facts.install($0) == .ready })
  }

  private func fileModelActions(_ facts: TranscribeFileModelStep.Facts) -> SpeechModelChoice.Actions
  {
    func press(_ action: SpeechModelChoice.Action) -> (SpeechModelID) -> Void {
      { model in runFileModelStep(TranscribeFileModelStep.press(action, on: model, fileModelFacts))
      }
    }
    return SpeechModelChoice.Actions(
      use: press(.use), download: press(.download), pause: press(.pause), resume: press(.resume),
      tryAgain: press(.tryAgain), remove: { _ in })
  }

  /// Acts on one press in the file's list. Downloads and pauses are the same library calls as
  /// Settings; the model becomes the FILE's, never dictation's (no `useAfterDownload`).
  private func runFileModelStep(_ step: TranscribeFileModelStep.Step) {
    switch step {
    case .ask(let dialog):
      fileModelDialog = dialog
    case .choose(let model):
      coordinator.chooseFileModel(model)
    case .chooseWithAutomatic(let model):
      coordinator.useFileModelAnyway(model)
    case .download(let model, let anyway):
      coordinator.holdFileModelUntilDownloaded(model, anyway: anyway)
      let library = library
      Task { _ = await library?.requestDownload(model: model) }
    case .pause(let model):
      library?.cancelDownload(model: model)
    case .retryLoad(let model):
      SpeechModelPage.retryLoad(model, delivery: modelDelivery)
    case .nothing:
      break
    }
  }

  /// "Language of this file": the dictation language window's groups, for the file's model,
  /// acting on the file. A language the model does not know opens the "needs another model" box.
  var fileLanguageSheet: some View {
    let facts = fileModelFacts
    let models = DictationLanguageModels(
      inUse: facts.choice.model,
      installed: Set(facts.rows.map(\.model).filter { facts.install($0) == .ready }),
      offered: facts.rows.map(\.model), name: facts.name)
    return LanguageLockSheet(
      models: models,
      confirm: { prompt in
        let entry = prompt.language
        switch prompt.primary {
        case .use(let model):
          coordinator.chooseFileLanguage(
            code: entry.lockCode, spelling: entry.spelling ?? .american)
          coordinator.chooseFileModel(model)
        case .seeModels:
          // Set up opens this list too: go to the page with the models first, so the language
          // is part of what Cancel there takes back. The list then says which models know it.
          showFileLanguageSheet = false
          coordinator.openSetupPage(.speechModel)
          coordinator.chooseFileLanguage(
            code: entry.lockCode, spelling: entry.spelling ?? .american)
        }
      }
    ) { query, dismiss, ask in
      let choice = coordinator.editedSpeech
      var content = LanguagePickerContent.dictation(
        models: models, mode: choice.language, stored: choice.spelling, query: query,
        recents: [],
        select: { entry in
          coordinator.chooseFileLanguage(
            code: entry?.lockCode, spelling: entry?.spelling ?? .american)
          dismiss()
        },
        askAnotherModel: ask)
      content.title = TranscribeFileModelStep.languageTitle
      let isAuto = choice.languageCode == nil
      // #5508: a Cohere file keeps this line and takes the honest "Automatic" title.
      content.autoRow = LanguagePickerAutoRow(
        isSelected: isAuto, title: content.autoRow?.title,
        subtitle: TranscribeFileModelStep.noLanguageSet
      ) {
        coordinator.chooseFileLanguage(code: nil)
        dismiss()
      }
      return content
    }
  }

  static var cancelTitle: String {
    String(
      localized: "Cancel",
      comment: "Transcribe a File: button that leaves a choice page and keeps the earlier choice.")
  }

  static func useTitle(_ name: String) -> String {
    String(
      localized: "Use \(name)",
      comment:
        "Transcribe a File: button that takes the choice on the page. %@ is a speech model or an AI polish engine, such as Cohere Large."
    )
  }
}
