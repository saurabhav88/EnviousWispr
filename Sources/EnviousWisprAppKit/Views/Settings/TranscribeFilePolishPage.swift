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

  /// Static and internal so `TranscribeFilePolishGridTests` can measure the one badge that
  /// sets the polish card's minimum width.
  ///
  /// Named so that no unqualified call can resolve to SwiftUI's own `View.badge(_:)`. When
  /// this helper was `badge(_:)` and became static, one call site inside an instance method
  /// stayed unqualified, and the compiler quietly chose `self.badge("Recommended")`: the
  /// whole wizard, placed inside its own processing-path card, inside the wizard, without
  /// end. On macOS 27.0 that was a main-thread stack overflow the moment Review opened
  /// (#2798; 42,933 frames of SwiftUI stack sizing). `wizardBadge` has no SwiftUI twin, so
  /// an unqualified call is a compile error rather than a recursion.
  static func wizardBadge(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 13, weight: .semibold))
      // Never "Recomme…": a badge that cannot say its word is not a badge. At the minimum
      // window the transcription card's header squeezed it before anything else gave.
      .fixedSize()
      .padding(.horizontal, 9)
      .padding(.vertical, 2)
      .background(Capsule().fill(Color.stAccentSolid))
      .foregroundStyle(.white)
  }

  static let polishGridSpacing: CGFloat = 9

  /// The narrowest a polish card may be. Its title and subtitle wrap, so the one thing that
  /// cannot is the Recommended badge, inside the card's 12-point padding on each side.
  /// `TranscribeFilePolishGridTests` measures the real badge against this.
  static let polishCardMinimumWidth: CGFloat = 140

  /// How many cards fit across `width`. The design's steps are six, three, two; nothing in
  /// between, because a row of four beside a row of two is a layout the design never shows.
  static func polishColumns(fitting width: CGFloat) -> Int {
    guard width > 0 else { return 6 }
    for count in [6, 3] {
      let cardWidth = (width - polishGridSpacing * CGFloat(count - 1)) / CGFloat(count)
      if cardWidth >= polishCardMinimumWidth { return count }
    }
    return 2
  }

  func polishPage(_ size: TranscribeFilePageSize) -> some View {
    pageFrame(size) {
      polishPageContent
    } buttons: {
      wizardSecondary(Self.cancelTitle) { coordinator.cancelSetupPage() }
      wizardPrimary(
        Self.useTitle(setupPolishTitle), isEnabled: polishReadiness.isReady, showsArrow: false
      ) {
        guard polishReadiness.isReady else { return }
        coordinator.openSetupPage(.overview)
      }
    }
  }

  @ViewBuilder
  private var polishPageContent: some View {
    pageTitle(
      String(
        localized: "Select polishing engine", comment: "Transcribe a File, Polish step: heading."))
    // #5439: the way to a plain transcript. Off is a real choice of this screen's override, so a
    // blocked or unwanted engine is never the only way forward.
    RadioChoiceCard(
      title: "No AI polish",
      detail: LocalizedStringResource(
        "Applies to file imports only.",
        comment:
          "Transcribe a File, Polish step: the grey line under the \"No AI polish\" choice; it changes file imports only, never dictation."
      ),
      isSelected: settings.effectiveFileImportLLMProvider == .none
    ) {
      PolishSettings.setProvider(.none, on: .fileImport, in: settings)
    }
    // Six across at the design's width, three when six would squeeze a card under
    // `polishCardMinimumWidth`, two below that. The prototype steps 6 → 3 → 2 at its own
    // window breakpoints; the app's pane is narrower than its window by the sidebar, so the
    // step is taken on the CARD's width, which is what those breakpoints were protecting.
    // The count was a constant 6 while the comment above it promised the fallback; at the
    // 750-point minimum window that clipped every title. Found by the cloud review of
    // PR #2786. Width is read from a background `GeometryReader` because the grid must
    // keep its own height; `onGeometryChange` would be neater and is macOS 15.
    LazyVGrid(
      columns: Array(
        repeating: GridItem(.flexible(), spacing: Self.polishGridSpacing),
        count: Self.polishColumns(fitting: polishGridWidth)),
      spacing: Self.polishGridSpacing
    ) {
      ForEach(Self.polishChoices, id: \.provider) { choice in
        polishCard(choice)
      }
    }
    .background(
      GeometryReader { geo in
        Color.clear
          .onAppear { polishGridWidth = geo.size.width }
          .onChange(of: geo.size.width) { _, width in polishGridWidth = width }
      })
    polishLeadIn
    // #2772 chunk 3, findings 7b / 7c / 7f / 7h: the SAME setup editor the AI Polish page
    // renders, keyed to the import's choice. A key typed here is saved to the one Keychain
    // entry both screens read, and the model list is the one catalog both screens use;
    // what is separate is only WHICH engine each screen selected. The founder's ruling was
    // "Keep it on the page", because sending someone to another screen to switch a feature
    // on and then back again is the experience this replaces.
    // #3385: the same card as the AI Polish page, so Ollama's model list opens from its
    // Download more models card here too.
    ProviderSetupSection(model: setupModel, surface: .fileImport)
    // #2772: the ONLY way out of an override. Without it, one curious tap on a second
    // engine is permanent, and a user who wants their imports to simply track their
    // dictation engine again has nothing to press. Shown only when there is something to
    // undo, so a follower never sees a control that would do nothing.
    if settings.fileImportLLMProvider != nil {
      Button("Use dictation's polish settings") {
        settings.followDictationForFileImportPolish()
      }
      .buttonStyle(.link)
      .font(.stHelper)
    }
    Text(verbatim: polishReadiness.footer ?? Self.cleanupSettingsNote)
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
      // #5498: what the engine still needs, so leaving the page before it is ready records why.
      .onChange(of: polishReadiness, initial: true) { _, readiness in
        coordinator.notePolishReadiness(readiness)
      }
      // #5498: the import's engine choice moved while this step is on screen. Every writer of
      // it here is a user action on this step (an engine card, a model pick that starts an
      // override, Use dictation's polish settings, removing a bundled engine), and dictation's
      // own engine changes never write it, so one observer covers them all.
      .onChange(of: settings.fileImportLLMProvider) { _, _ in
        coordinator.notePolishChoiceChanged()
      }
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
  /// **Every card reads its own state, which is what the approved prototype draws:** one
  /// screenshot shows OpenAI "Cloud based" and Gemini "Needs a key" side by side, neither
  /// selected. A first version answered only for the selected engine and fell back to a
  /// fixed word elsewhere, which is the same defect the founder reported one card over.
  ///
  /// Answerable for all six because every input is per-engine: the two bundled runtimes,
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

  /// The six, in the order the design shows them.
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
          "Transcribe a File, Polish step: the description of the selected cleanup engine. EG-1."
      )),
    PolishChoice(
      provider: .appleIntelligence,
      detail: String(
        localized: "Apple's on-device model. Needs macOS 26 or later.",
        comment:
          "Transcribe a File, Polish step: the description of the selected cleanup engine. Apple Intelligence."
      )),
    PolishChoice(
      provider: .ollama,
      // Deliberately says nothing about where the text goes. Ollama proxies
      // some models to its own servers, so the answer depends on the MODEL, and
      // this line cannot see one. `ollamaPrivacyLine` says it right below.
      detail: String(
        localized: "Any model you run in Ollama.",
        comment:
          "Transcribe a File, Polish step: the description of the selected cleanup engine. Ollama.")
    ),
    PolishChoice(
      provider: .openAI,
      detail: String(
        localized: "OpenAI's cloud models. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, Polish step: the description of the selected cleanup engine. OpenAI.")
    ),
    PolishChoice(
      provider: .gemini,
      detail: String(
        localized: "Your own Google key. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, Polish step: the description of the selected cleanup engine. Google Gemini."
      )),
    PolishChoice(
      provider: .claude,
      detail: String(
        localized: "Your own Anthropic key. Only the text is sent, never the audio.",
        comment:
          "Transcribe a File, Polish step: the description of the selected cleanup engine. Anthropic Claude."
      )),
  ]

  /// Where an Ollama polish actually sends the text, for the model selected now.
  /// The unknown case says so rather than guessing either way.
  private var ollamaPrivacyLine: String {
    switch coordinator.polishOllamaLocalityNow() {
    case true:
      return String(
        localized: "The model you picked runs on Ollama's servers, so the text is sent there.",
        comment: "Transcribe a File, Polish step: where the chosen Ollama model runs.")
    case false:
      return String(
        localized: "That model runs on this Mac, so nothing leaves it.",
        comment: "Transcribe a File, Polish step: where the chosen Ollama model runs.")
    case nil:
      return String(
        localized:
          "Checking whether that model runs here or on Ollama's servers. Start Ollama to find out.",
        comment:
          "Transcribe a File, Polish step: where the chosen Ollama model runs is not known yet.")
    }
  }

  private func polishCard(_ choice: PolishChoice) -> some View {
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
    let selected = settings.effectiveFileImportLLMProvider == choice.provider
    return Button {
      // An explicit pick is an override even when it EQUALS dictation's engine: choosing
      // the same thing on purpose is still choosing, and must not silently resume
      // following dictation on its next change.
      PolishSettings.setProvider(choice.provider, on: .fileImport, in: settings)
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          // #2772 finding 6: the real brand mark, from the one tile the AI Polish provider
          // card already draws. The founder's words were "we already have them in the software".
          ProviderLogoTile(provider: choice.provider, size: 26, isSelected: selected)
          Spacer(minLength: 4)
          Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selected ? Color.stAccent : Color.stTextSecondary)
        }
        Text(choice.title).font(.stRowLabel).fixedSize(horizontal: false, vertical: true)
        if choice.provider == recommendedPolishProvider { Self.wizardBadge(Self.recommendedBadge) }
        // Wraps, like the title. A single-line subtitle truncated at three columns, and the
        // words it lost were the ones saying whether the engine is ready.
        Text(cardSubtitle(for: choice.provider))
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(12)
      .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
      .background(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg))
      )
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
          .strokeBorder(selected ? Color.stAccent : Color.stDivider)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  /// The line under a card's name, for that card's OWN engine. Founder finding 7g.
  private func cardSubtitle(for provider: LLMProvider) -> String {
    FileImportPolishSubtitle.text(
      provider: provider, readiness: readiness(for: provider),
      onChatGPTPlan: chatGPTAccount.planFact != nil)
  }

  private var selectedPolish: PolishChoice? {
    Self.polishChoices.first { $0.provider == settings.effectiveFileImportLLMProvider }
  }

  /// The short description of the selected engine, plus the one sentence about where an
  /// Ollama model actually runs, above the shared setup editor.
  @ViewBuilder
  private var polishLeadIn: some View {
    if let choice = selectedPolish {
      VStack(alignment: .leading, spacing: 4) {
        Text(choice.detail)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        // **The sentence sits where the user approves the choice**, not only
        // in the footer. This card promised "Nothing leaves this Mac" for
        // every Ollama model, immediately above the button that sends the
        // transcript to one Ollama proxies to its own servers. Found by
        // Codex. Chunk 3 moved it out of the old detail card, which the shared
        // setup editor replaced; the editor's own Ollama explainer describes local and
        // hosted models in general and cannot name the one that is selected.
        if choice.provider == .ollama {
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
        "Transcribe a File: on the AI polish page, and on Set up when polish is off; the person's own cleanup switches decide what runs.")
  }
}
