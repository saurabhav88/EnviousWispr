import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Set up, Change on the AI polish row: the engine for this file and its setup.

extension TranscribeFileView {
  private var recommendedPolishProvider: LLMProvider {
    SetupAdvice.recommendedPolishProvider(languageMode: settings.languageMode)
  }

  static var recommendedBadge: String {
    String(localized: "Recommended", comment: "Transcribe a File: badge on the recommended engine.")
  }

  /// Named so that no unqualified call can resolve to SwiftUI's own `View.badge(_:)`. When
  /// this helper was `badge(_:)` and became static, one call site inside an instance method
  /// stayed unqualified, and the compiler quietly chose `self.badge("Recommended")`: the
  /// whole wizard, placed inside its own processing-path card, inside the wizard, without
  /// end. On macOS 27.0 that was a main-thread stack overflow the moment Review opened
  /// (#2798; 42,933 frames of SwiftUI stack sizing). `wizardBadge` has no SwiftUI twin, so
  /// an unqualified call is a compile error rather than a recursion.
  static func wizardBadge(_ text: String) -> some View {
    Text(text)
      .font(.stRowLabel)
      // Never "Recomme…": a badge that cannot say its word is not a badge. At the minimum
      // window the transcription card's header squeezed it before anything else gave.
      .fixedSize()
      .padding(.horizontal, 9)
      .padding(.vertical, 2)
      .background(Capsule().fill(Color.stAccentSolid))
      .foregroundStyle(.white)
  }

  /// The widest the two columns grow.
  private static var polishColumnWidth: CGFloat { 1120 }

  func polishPage(_ size: TranscribeFilePageSize) -> some View {
    // Too narrow for two columns: the list folds into one row and the page is one scroll.
    let isStacked = size.isNarrow && size.width < 760
    return VStack(spacing: 0) {
      if isStacked || size.isShort {
        pageScroll(columnWidth: Self.polishColumnWidth) {
          // Tighter near the smallest window, so the setup starts above the footer.
          VStack(
            alignment: .leading,
            spacing: size.isShort ? DesignSpacing.md : SettingsLayout.sectionSpacing
          ) {
            polishTitleBlock(size, showsFollow: !isStacked)
            if isStacked {
              TranscribeFilePolishCompactList(
                chosen: polishRow(settings.effectiveFileImportLLMProvider),
                inUse: polishInUse, row: polishRow, pick: pickPolish)
              polishSetup(size, showsHeading: false)
                .modifier(TranscribeFilePolishCard())
            } else {
              HStack(alignment: .top, spacing: DesignSpacing.xxl) {
                TranscribeFilePolishList(inUse: polishInUse, row: polishRow, pick: pickPolish)
                  .modifier(TranscribeFilePolishCard())
                  .frame(width: polishListWidth(size))
                polishSetup(size, showsHeading: true)
                  .modifier(TranscribeFilePolishCard())
              }
            }
          }
        }
      } else {
        polishColumnsPage(size)
      }
      polishBlockedLine(size)
      pageFooter(size) { polishButtons }
    }
    .onAppear { coordinator.notePolishChoiceAtOpen(settings.fileImportLLMProvider) }
    // #5498: what the engine still needs, so leaving the page before it is ready records why.
    .onChange(of: polishReadiness, initial: true) { _, readiness in
      coordinator.notePolishReadiness(readiness)
    }
    // #5498: the import's engine choice moved while this step is on screen. Every writer of
    // it here is a user action on this step (an engine row, a model pick that starts an
    // override, Use dictation's polish settings, removing a bundled engine), and dictation's
    // own engine changes never write it, so one observer covers them all. Cancel writes it
    // too, but takes the page away with it, so it reports the put-back engine itself.
    .onChange(of: settings.fileImportLLMProvider) { _, _ in
      coordinator.notePolishChoiceChanged()
    }
  }

  private func polishListWidth(_ size: TranscribeFilePageSize) -> CGFloat {
    let content = min(size.width - 2 * SettingsLayout.contentH, Self.polishColumnWidth)
    return max(270, (content - DesignSpacing.xxl) * 0.4)
  }

  /// Room for both columns: each scrolls by itself and the heading stays put.
  private func polishColumnsPage(_ size: TranscribeFilePageSize) -> some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      polishTitleBlock(size, showsFollow: true)
      HStack(alignment: .top, spacing: DesignSpacing.xxl) {
        ScrollView {
          TranscribeFilePolishList(inUse: polishInUse, row: polishRow, pick: pickPolish)
        }
        .modifier(TranscribeFilePolishCard())
        .frame(width: polishListWidth(size))
        ScrollView { polishSetup(size, showsHeading: true) }
          .modifier(TranscribeFilePolishCard())
      }
    }
    .frame(maxWidth: Self.polishColumnWidth, maxHeight: .infinity, alignment: .topLeading)
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.vertical, SettingsLayout.contentTop)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .sunlitBackground(.page, base: .stPageBg)
  }

  private func polishTitleBlock(_ size: TranscribeFilePageSize, showsFollow: Bool) -> some View {
    pageTitle(
      String(
        localized: "Choose the AI polish",
        comment: "Transcribe a File, AI polish page: heading."),
      size.isShort
        ? nil
        : String(
          localized: "Only for file imports. Dictation keeps its own choice.",
          comment: "Transcribe a File, AI polish page: the line under the heading.")
    ) {
      if showsFollow { followDictationButton }
    }
  }

  /// #2772: the ONLY way out of an override. Without it, one curious tap on a second
  /// engine is permanent, and a user who wants their imports to simply track their
  /// dictation engine again has nothing to press. Shown only when there is something to
  /// undo, so a follower never sees a control that would do nothing.
  @ViewBuilder
  private var followDictationButton: some View {
    if settings.fileImportLLMProvider != nil {
      wizardSecondary(String(localized: "Use dictation's polish settings")) {
        settings.followDictationForFileImportPolish()
      }
    }
  }

  /// Why Use is off, kept above the footer so that no scroll can hide it.
  @ViewBuilder
  private func polishBlockedLine(_ size: TranscribeFilePageSize) -> some View {
    if let missing = polishReadiness.footer {
      HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
        Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
        Text(verbatim: missing).fixedSize(horizontal: false, vertical: true)
      }
      .font(.stHelper)
      .foregroundStyle(Color.stWarning)
      .accessibilityElement(children: .combine)
      .frame(maxWidth: Self.polishColumnWidth, alignment: .leading)
      .padding(.horizontal, SettingsLayout.contentH)
      .padding(.vertical, size.isShort ? DesignSpacing.xs : DesignSpacing.md)
      .frame(maxWidth: .infinity)
      .sunlitBackground(.page, base: .stPageBg)
    }
  }

  /// The chosen engine and everything needed to set it up. `showsHeading` is false on a narrow
  /// page, whose one row above already names the engine.
  private func polishSetup(_ size: TranscribeFilePageSize, showsHeading: Bool) -> some View {
    let provider = settings.effectiveFileImportLLMProvider
    // A short narrow page puts the engine's description under its setup, so the setup starts
    // higher. The Ollama privacy sentence stays above.
    let detailBelow = !showsHeading && size.isShort
    return VStack(alignment: .leading, spacing: size.isShort ? DesignSpacing.md : DesignSpacing.xl)
    {
      if showsHeading {
        Text(verbatim: polishName(provider))
          .font(.stCardTitle)
          .foregroundStyle(Color.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
      }
      polishLeadIn(showsDetail: !detailBelow)
      // A short page puts this under the sizes, so the first one shows without scrolling.
      if provider == .egOne && !size.isShort { polishSizeNote }
      // #2772 chunk 3, findings 7b / 7c / 7f / 7h: the SAME setup editor the AI Polish page
      // renders, keyed to the import's choice. A key typed here is saved to the one Keychain
      // entry both screens read, and the model list is the one catalog both screens use;
      // what is separate is only WHICH engine each screen selected. The founder's ruling was
      // "Keep it on the page", because sending someone to another screen to switch a feature
      // on and then back again is the experience this replaces.
      // #3385: the same card as the AI Polish page, so Ollama's model list opens from its
      // Download more models card here too.
      ProviderSetupSection(model: setupModel, surface: .fileImport)
      if provider == .egOne && size.isShort { polishSizeNote }
      if detailBelow { polishDetail }
      // A narrow page has no room for it beside the heading.
      if !showsHeading { followDictationButton }
      Text(verbatim: Self.cleanupSettingsNote)
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(size.isShort ? DesignSpacing.md : DesignSpacing.xxl)
  }

  /// The size is one choice for the whole app, so picking it here reaches dictation.
  private var polishSizeNote: some View {
    Text(
      String(
        localized: "Changing the EG-1 size also changes dictation.",
        comment: "Transcribe a File, AI polish page: beside the EG-1 size choices.")
    )
    .font(.stHelper)
    .foregroundStyle(Color.stTextSecondary)
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private var polishButtons: some View {
    wizardSecondary(Self.cancelTitle) {
      dropKeyDrafts()
      let earlier =
        coordinator.polishRestore
        ?? TranscribeFilePolishRestore(opened: settings.fileImportLLMProvider)
      earlier.cancel(
        in: settings, readiness: { polishReadiness },
        report: { coordinator.notePolishReadiness($0) },
        leave: { coordinator.cancelSetupPage() })
    }
    wizardPrimary(
      Self.useTitle(setupPolishTitle), isEnabled: polishReadiness.isReady, showsArrow: false
    ) {
      guard polishReadiness.isReady else { return }
      coordinator.openSetupPage(.overview)
    }
  }

  /// A key typed and not saved goes with Cancel. Left in its field it would keep the engine that
  /// was put back from running on the key that is saved.
  private func dropKeyDrafts() {
    guard let keychainManager,
      setupModel.openAIKeyEdited || setupModel.geminiKeyEdited || setupModel.claudeKeyEdited
    else { return }
    ProviderSetupKeys.load(into: setupModel, using: keychainManager, presence: savedKeyPresence)
  }

  /// Dictation's engine and the import's, which the list shows even when neither is on offer.
  private var polishInUse: [LLMProvider] {
    [settings.llmProvider, settings.effectiveFileImportLLMProvider]
  }

  // MARK: - May this import start? (#2772 finding 7a)

  /// The Ollama model an import would run, whichever engine happens to be selected. A
  /// follower has no field of its own, so its answer is dictation's, exactly as everywhere
  /// else the follow rule applies.
  private var importOllamaModel: String {
    settings.fileImportLLMProvider == nil
      ? settings.ollamaModel : settings.fileImportOllamaModel
  }

  /// The gate on Start and on Use, for the engine this import will actually use.
  var polishReadiness: FileImportPolishReadiness {
    readiness(for: settings.effectiveFileImportLLMProvider)
  }

  /// Readiness for ANY engine, not only the selected one.
  ///
  /// **Every row reads its own state, which is what the approved prototype draws:** one
  /// screenshot shows OpenAI "Cloud based" and Gemini "Needs a key" side by side, neither
  /// selected. A first version answered only for the selected engine and fell back to a
  /// fixed word elsewhere, which is the same defect the founder reported one card over.
  ///
  /// Answerable for every engine because every input is per-engine: the two bundled runtimes,
  /// the availability report, the Ollama daemon, and each provider's own saved-key fact. The
  /// one shared input is the discovery verdict, and it is taken only when it is ABOUT this
  /// engine.
  ///
  /// Reads the coordinators directly rather than asking the embedded editor, because the
  /// editor renders a state and this decides an outcome; a view that reported its own
  /// readiness would be a second authority on the same question.
  private func readiness(for provider: LLMProvider) -> FileImportPolishReadiness {
    let savedKey: SavedKeyState
    // Whether the field was TYPED IN since it was last loaded or saved, which is not the
    // same fact as the SAVED one: polish reads the Keychain, so a key nobody pressed Save
    // on does not run.
    //
    // **Not "the field is non-empty".** The field is FILLED FROM the Keychain on appear, so
    // non-empty is true for every user who has a key and would block all of them. A
    // REPLACEMENT key typed over a saved one is the case this exists for: the old key is
    // still what runs. Found by the cloud review of PR #2786.
    let edited: Bool
    switch provider {
    case .openAI:
      savedKey = .from(setupModel.openAIKeySaved)
      edited = setupModel.openAIKeyEdited
    case .gemini:
      savedKey = .from(setupModel.geminiKeySaved)
      edited = setupModel.geminiKeyEdited
    case .claude:
      savedKey = .from(setupModel.claudeKeySaved)
      edited = setupModel.claudeKeyEdited
    // Enumerated, never `default:`. These carry no API key, so "absent" is the true
    // answer and the gate ignores it for them. A NEW key-carrying provider on a default
    // arm would have read as permanently key-less and blocked forever.
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
      savedKey = .absent
      edited = false
    }
    let verdict = FileImportPolishGate.readiness(
      provider: provider, savedKey: savedKey, hasUnsavedKeyDraft: edited,
      importOllamaModel: importOllamaModel, llmDiscovery: llmDiscovery,
      localPolishRuntimes: localPolishRuntimes, egOneSize: settings.preferredEGOneSize,
      aiAvailability: aiAvailability, setup: setup, savedKeyPresence: savedKeyPresence,
      chatGPTPlan: chatGPTAccount.planFact)
    return provider == .openAI
      ? verdict.requiring(chatGPTAccount.modelChoice(on: .fileImport)) : verdict
  }

  struct PolishChoice {
    let provider: LLMProvider
    let detail: String

    /// Read from the provider, never restated here: a licence-bound spelling or a
    /// rename has to change in one place, not in every screen that lists them.
    var title: String { provider.displayName }
  }

  /// The words for each engine's lead-in. The list's order is `TranscribeFilePolishSection`'s.
  ///
  /// **No `icon` and no `availability` any more (#2772 chunk 3).** The mark now comes from
  /// `ProviderLogoTile`, the one place all six brand mocks are drawn, and the line under
  /// the name comes from `FileImportPolishSubtitle`, which reads the engine's live state.
  /// Both were fixed strings in this table, which is how a card could say "Needs a key"
  /// beside an enabled Continue button, and how it kept saying it after a key was saved.
  static let polishChoices: [PolishChoice] = [
    PolishChoice(
      provider: .egOne,
      detail: String(
        localized: """
          Our best model for cleanup and list-making. On an imported recording it removes about \
          four times more filler than Apple Intelligence.
          """,
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. EG-1."
      )),
    PolishChoice(
      provider: .appleIntelligence,
      detail: String(
        localized: "Apple's on-device model. Needs macOS 26 or later.",
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. Apple Intelligence."
      )),
    PolishChoice(
      provider: .ollama,
      // Deliberately says nothing about where the text goes. Ollama proxies
      // some models to its own servers, so the answer depends on the MODEL, and
      // this line cannot see one. `ollamaPrivacyLine` says it right below.
      detail: String(
        localized: "Any model you run in Ollama.",
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. Ollama."
      )
    ),
    PolishChoice(
      provider: .openAI,
      detail: String(
        localized: "OpenAI's cloud models. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. OpenAI."
      )
    ),
    PolishChoice(
      provider: .gemini,
      detail: String(
        localized: "Your own Google key. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. Google Gemini."
      )),
    PolishChoice(
      provider: .claude,
      detail: String(
        localized: "Your own Anthropic key. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, AI polish page: the description of the selected cleanup engine. Anthropic Claude."
      )),
  ]

  /// Where an Ollama polish actually sends the text, for the model selected now.
  /// The unknown case says so rather than guessing either way.
  private var ollamaPrivacyLine: String {
    switch coordinator.polishOllamaLocalityNow() {
    case true:
      return String(
        localized: "The model you picked runs on Ollama's servers, so the text is sent there.",
        comment: "Transcribe a File, AI polish page: where the chosen Ollama model runs.")
    case false:
      return String(
        localized: "That model runs on this Mac, so nothing leaves it.",
        comment: "Transcribe a File, AI polish page: where the chosen Ollama model runs.")
    case nil:
      return String(
        localized:
          "Checking whether that model runs here or on Ollama's servers. Start Ollama to find out.",
        comment:
          "Transcribe a File, AI polish page: where the chosen Ollama model runs is not known yet.")
    }
  }

  private func polishName(_ provider: LLMProvider) -> String {
    provider == .none ? String(localized: "No AI polish") : provider.displayName
  }

  /// One row of the list. The chosen one is the engine this import will actually use.
  private func polishRow(_ provider: LLMProvider) -> TranscribeFilePolishRow {
    // #2772: the IMPORT's polisher, which is a SEPARATE choice from dictation's.
    //
    // The first version of this wrote `settings.llmProvider` — the same door the AI Polish
    // page uses — on the reasoning that writing a private copy would neither canonicalize
    // the model nor start the runtime. That reasoning was right about the mechanism and
    // wrong about the target: it meant picking an engine for ONE import silently changed
    // what every later DICTATION used. The founder found it in UAT.
    //
    // Reading `effectiveFileImportLLMProvider` rather than the stored override is what
    // makes a user who has never chosen show dictation's engine as selected, which is what
    // their next import will actually use.
    TranscribeFilePolishRow(
      engine: provider, name: polishName(provider), status: cardSubtitle(for: provider),
      tone: .init(readiness(for: provider)),
      isRecommended: provider == recommendedPolishProvider,
      isSelected: provider == settings.effectiveFileImportLLMProvider)
  }

  private func pickPolish(_ provider: LLMProvider) {
    // An explicit pick is an override even when it EQUALS dictation's engine: choosing
    // the same thing on purpose is still choosing, and must not silently resume
    // following dictation on its next change.
    PolishSettings.setProvider(provider, on: .fileImport, in: settings)
  }

  /// The line under a row's name, for that row's OWN engine. Founder finding 7g.
  private func cardSubtitle(for provider: LLMProvider) -> String {
    // Off still runs the person's own cleanup switches, so it must not read "No cleanup".
    if provider == .none {
      return String(
        localized: "Basic cleanup only",
        comment: "Transcribe a File, AI polish page: the line under No AI polish.")
    }
    return FileImportPolishSubtitle.text(
      provider: provider, readiness: readiness(for: provider),
      onChatGPTPlan: chatGPTAccount.planFact != nil)
  }

  private var selectedPolish: PolishChoice? {
    Self.polishChoices.first { $0.provider == settings.effectiveFileImportLLMProvider }
  }

  /// What the selected engine is, or for No AI polish that it is for file imports only.
  @ViewBuilder
  private var polishDetail: some View {
    if settings.effectiveFileImportLLMProvider == .none {
      Text(
        LocalizedStringResource(
          "Applies to file imports only.",
          comment:
            "Transcribe a File, AI polish page: the grey line under the \"No AI polish\" choice; it changes file imports only, never dictation."
        )
      )
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    if let choice = selectedPolish {
      Text(choice.detail)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  /// The short description of the selected engine, plus the one sentence about where an
  /// Ollama model actually runs, above the shared setup editor.
  @ViewBuilder
  private func polishLeadIn(showsDetail: Bool) -> some View {
    let isOllama = settings.effectiveFileImportLLMProvider == .ollama
    if showsDetail || isOllama {
      VStack(alignment: .leading, spacing: 4) {
        if showsDetail { polishDetail }
        // **The sentence sits where the user approves the choice**, not only
        // in the footer. This card promised "Nothing leaves this Mac" for
        // every Ollama model, immediately above the button that sends the
        // transcript to one Ollama proxies to its own servers. Found by
        // Codex. Chunk 3 moved it out of the old detail card, which the shared
        // setup editor replaced; the editor's own Ollama explainer describes local and
        // hosted models in general and cannot name the one that is selected.
        if isOllama {
          Text(ollamaPrivacyLine)
            .foregroundStyle(Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  static var cleanupSettingsNote: String {
    String(
      localized: "Your regular cleanup settings still apply.",
      comment:
        "Transcribe a File: on the AI polish page, and on Set up when polish is off; the person's own cleanup switches decide what runs."
    )
  }
}
