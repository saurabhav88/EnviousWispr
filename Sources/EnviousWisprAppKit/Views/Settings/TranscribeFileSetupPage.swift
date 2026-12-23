import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Step 2 of Transcribe a File: check the choices, then Start.

extension TranscribeFileView {
  /// Set up: the file, how it will run, and the one button that starts it.
  func setupPage(_ size: TranscribeFilePageSize) -> some View {
    let action = setupAction
    return pageFrame(size, centered: true) {
      setupPageContent(size)
    } buttons: {
      if coordinator.canGoBack {
        wizardSecondary(
          String(
            localized: "Back",
            comment: "Transcribe a File: button that returns to the previous step.")
        ) { coordinator.goBack() }
      }
      wizardPrimary(
        action.title, isEnabled: action.isEnabled, size: .large, showsArrow: action.showsArrow
      ) {
        // Asked again at the press: a key can be cleared on the AI Polish page while this page
        // stays open, so the button is a picture and this is the admission.
        coordinator.perform(setupAction)
      }
    }
  }

  private var setupChanges: TranscribeFileModelStep.SetupChanges {
    .init(hasWords: coordinator.hasDocument)
  }

  var setupAction: FileImportSetupAction {
    let refused: Bool = if case .rejected = coordinator.state { true } else { false }
    return .next(
      hasWords: coordinator.hasDocument, speechIsUsable: fileModelFacts.canContinue,
      polish: polishReadiness, wasRefused: refused)
  }

  @ViewBuilder
  private func setupPageContent(_ size: TranscribeFilePageSize) -> some View {
    pageTitle(
      String(localized: "Ready when you are", comment: "Transcribe a File, Set up: heading."),
      setupAction == .start
        ? String(
          localized: "These are your usual choices. Press Start, or change one first.",
          comment: "Transcribe a File, Set up: the line under the heading.") : nil)
    problemLine
    if let file = coordinator.file {
      // With words in hand a new file is refused (New transcription does that), so the X,
      // which asks first, is the one way out.
      TranscribeFileFileCard(
        size: size, file: file, chooseFile: setupChanges.file ? { chooseFile() } : nil
      ) {
        clearFileButton
      }
      if file.isSharedMediaCopy && !coordinator.hasDocument {
        Text(
          String(
            localized:
              "History keeps the transcript. To play the recording there, locate the original.",
            comment:
              "Transcribe a File, Set up: under a file that came from the Share menu, whose original the app does not know."
          )
        )
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    presentingFileLanguages(runCard(size))
    setupTiming
  }

  /// "How it will run": four choices in cells divided by hairlines, two by two, or one column
  /// in a narrow page.
  private func runCard(_ size: TranscribeFilePageSize) -> some View {
    BrandedSection {
      Text(
        verbatim: String(
          localized: "How it will run",
          comment: "Transcribe a File, Set up: heading of the card with the choices for this file."
        ).localizedUppercase
      )
      .font(.stSectionHeader)
      .tracking(0.6)
      .foregroundStyle(Color.stAccent)
      .padding(.horizontal, DesignSpacing.xxl)
      .padding(.vertical, DesignSpacing.xl)
      .accessibilityAddTraits(.isHeader)
      Divider()
      if size.isCompact {
        speechCell(size)
        Divider()
        polishCell(size)
        Divider()
        languageCell(size)
        Divider()
        speakerCell(size)
      } else {
        HStack(spacing: 0) {
          speechCell(size)
          Divider()
          polishCell(size)
        }
        .fixedSize(horizontal: false, vertical: true)
        Divider()
        HStack(spacing: 0) {
          languageCell(size)
          Divider()
          speakerCell(size)
        }
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func speechCell(_ size: TranscribeFilePageSize) -> some View {
    let row = fileModelFacts.row(coordinator.setupSpeech.model)
    return TranscribeFileRunCell(
      size: size, icon: row.icon,
      label: String(
        localized: "Speech model",
        comment: "Transcribe a File, Set up: name of the choice of speech model."),
      value: row.name, detail: String(localized: row.strength)
    ) {
      if setupChanges.speechModel {
        changeButton(
          spoken: String(
            localized: "Change speech model",
            comment: "Transcribe a File, Set up: VoiceOver name of the speech model's Change.")
        ) { coordinator.openSetupPage(.speechModel) }
      }
    }
  }

  private func polishCell(_ size: TranscribeFilePageSize) -> some View {
    TranscribeFileRunCell(
      size: size, icon: "sparkles",
      label: String(
        localized: "AI polish",
        comment: "Transcribe a File, Set up: name of the choice of AI polish."),
      value: setupPolishTitle,
      detail: polishReadiness.footer
        ?? Self.polisherLocation(
          settings.effectiveFileImportLLMProvider,
          ollamaModelIsRemote: coordinator.polishOllamaLocalityNow())
    ) {
      changeButton(
        spoken: String(
          localized: "Change AI polish",
          comment: "Transcribe a File, Set up: VoiceOver name of the AI polish Change.")
      ) { coordinator.openSetupPage(.polish) }
    }
  }

  private func languageCell(_ size: TranscribeFilePageSize) -> some View {
    TranscribeFileRunCell(
      size: size, icon: "globe",
      label: String(
        localized: "Language",
        comment: "Transcribe a File, Set up: name of the choice of the file's language."),
      value: TranscribeFileModelStep.languageButtonText(coordinator.setupSpeech),
      detail: coordinator.setupSpeech.languageCode == nil
        ? String(
          localized: "Good if you are not sure",
          comment: "Transcribe a File, Set up: under the language when it is Automatic.")
        : nil
    ) {
      if setupChanges.language {
        changeButton(
          spoken: String(
            localized: "Change language",
            comment: "Transcribe a File, Set up: VoiceOver name of the language's Change.")
        ) { showFileLanguageSheet = true }
      }
    }
  }

  private func speakerCell(_ size: TranscribeFilePageSize) -> some View {
    TranscribeFileRunCell(
      size: size, icon: "person.2",
      label: String(
        localized: "Speaker labels",
        comment: "Transcribe a File, Set up: name of the speaker labels, which are always on."),
      value: TranscribeFileModelStep.automatic,
      detail: String(
        localized: "When two or more people talk",
        comment: "Transcribe a File, Set up: under Speaker labels, when they are added.")
    ) {
      EmptyView()
    }
  }

  private func changeButton(spoken: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      EnviousButtonLabel(
        verbatim: String(
          localized: "Change",
          comment: "Transcribe a File, Set up: button beside a choice that opens its page."),
        size: .medium)
    }
    .settingsButton(.outlined, shape: .roundedRect, size: .medium, isEnabled: true)
    .accessibilityLabel(Text(verbatim: spoken))
  }

  /// How long it takes, and what it costs meanwhile: said before the person commits, not
  /// discovered when their shortcut stops working.
  private var setupTiming: some View {
    let ready = HStack(spacing: DesignSpacing.lg) {
      Image(systemName: "clock").foregroundStyle(Color.stSuccess).accessibilityHidden(true)
      Text(
        verbatim: coordinator.readyInText(
          model: coordinator.fileSpeech.model, polishing: estimatePolishes)
      )
      .font(.stCardTitle)
      .foregroundStyle(Color.stTextPrimary)
    }
    let pause = HStack(spacing: DesignSpacing.md) {
      Image(systemName: "mic.slash").foregroundStyle(Color.stWarning).accessibilityHidden(true)
      Text(
        String(
          localized: "Dictation pauses while this runs.",
          comment: "Transcribe a File, Set up: dictation cannot be used during the run.")
      )
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
    }
    return ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignSpacing.xxl) {
        ready.fixedSize()
        Spacer(minLength: 0)
        pause.fixedSize()
      }
      VStack(alignment: .leading, spacing: DesignSpacing.md) {
        ready.fixedSize(horizontal: false, vertical: true)
        pause.fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, DesignSpacing.xs)
  }

  /// The model this file runs on (or ran on), and its language.
  var pathSpeech: FileSpeechChoice { coordinator.runSpeech ?? coordinator.fileSpeech }

  /// The AI polish the NEXT run will use, named from the PROVIDER and never from the list of
  /// cards: S1-mini has no card, and a person who had selected it was once told "No polish" on
  /// the page that confirms what is about to happen, while the run kept it (found by Codex).
  var setupPolishTitle: String {
    let provider = settings.effectiveFileImportLLMProvider
    return Self.polishTitle(provider, egOneSize: settings.polishModelID(for: provider).size)
  }

  /// #5442: an EG-1 engine is titled by the size the next run will use ("EG-1 Mini"), the name
  /// its size card shows. `egOneSize` is nil for every other provider.
  static func polishTitle(_ provider: LLMProvider, egOneSize: EGOneSize?) -> String {
    provider == .none
      ? String(localized: "No AI polish")
      : PolishSetupSurfaceCopy.engineName(provider, egOneSize: egOneSize)
  }

  /// WHERE a polisher runs, in the words under its name on Set up. Exhaustive over the provider,
  /// so a new one cannot be silently blank on the page that confirms what is about to happen to
  /// a recording. It answers a LOCATION and never the setup state, which is the gate's question:
  /// one answer for both once read "Needs a key" to a person who had saved one. For Ollama only
  /// the remoteness lookup can answer, because the daemon proxies some models to its own servers
  /// (found by Codex).
  ///
  /// Static and taking remoteness as an argument so the answer is testable without a
  /// running app: this sentence is a privacy claim.
  static func polisherLocation(_ provider: LLMProvider, ollamaModelIsRemote: Bool?) -> String {
    let onThisMac = String(
      localized: "Runs on this Mac",
      comment: "Transcribe a File, Set up: under the AI polish engine's name.")
    func leaves(to name: String) -> String {
      String(
        localized: "The text goes to \(name)",
        comment:
          "Transcribe a File, Set up: under the AI polish engine's name. %@ is a company, such as OpenAI."
      )
    }
    switch provider {
    case .egOne, .egM, .s1Mini, .appleIntelligence: return onThisMac
    case .openAI, .gemini, .claude: return leaves(to: provider.displayName)
    case .ollama:
      switch ollamaModelIsRemote {
      case .some(true): return leaves(to: provider.displayName)
      case .some(false): return onThisMac
      case nil:
        return String(
          localized: "Location not checked",
          comment: "Transcribe a File, Set up: where the cleanup runs is not known yet.")
      }
    case .none: return cleanupSettingsNote
    }
  }
}

/// One choice in "How it will run": its icon, its name, what is chosen, one line about it, and
/// its button when it can be changed. Long words wrap first, so the buttons stay in one column.
/// The button drops under the words only when less than 180 points are left for them.
private struct TranscribeFileRunCell<Control: View>: View {
  let size: TranscribeFilePageSize
  let icon: String
  let label: String
  let value: String
  let detail: String?
  @ViewBuilder let control: Control

  var body: some View {
    HStack(spacing: DesignSpacing.xl) {
      SettingsRowIcon(systemName: icon)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.xl) {
          words.fixedSize()
          Spacer(minLength: 0)
          control.fixedSize()
        }
        HStack(spacing: DesignSpacing.xl) {
          words.frame(minWidth: 180, idealWidth: 180, maxWidth: .infinity, alignment: .leading)
          control.fixedSize()
        }
        VStack(alignment: .leading, spacing: DesignSpacing.md) {
          words
          control
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, size.isShort || size.isCompact ? DesignSpacing.md : DesignSpacing.lg)
    .frame(maxWidth: .infinity, minHeight: size.isShort || size.isCompact ? 72 : 86)
    .frame(maxHeight: .infinity)
  }

  private var words: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      Text(verbatim: label).font(.stHelper).foregroundStyle(Color.stTextSecondary)
      Text(verbatim: value).font(.stRowTitle).foregroundStyle(Color.stTextPrimary)
      if let detail {
        Text(verbatim: detail).font(.stHelper).foregroundStyle(Color.stTextSecondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}
