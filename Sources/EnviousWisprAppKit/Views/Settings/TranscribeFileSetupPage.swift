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
      setupPageContent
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

  private var setupAction: FileImportSetupAction {
    let refused: Bool = if case .rejected = coordinator.state { true } else { false }
    return .next(
      hasWords: coordinator.hasDocument, speechIsUsable: fileModelFacts.canContinue,
      polish: polishReadiness, wasRefused: refused)
  }

  @ViewBuilder
  private var setupPageContent: some View {
    pageTitle(
      String(localized: "Ready when you are", comment: "Transcribe a File, Set up: heading."),
      String(
        localized: "These are your usual choices. Press Start, or change one first.",
        comment: "Transcribe a File, Set up: the line under the heading."))
    if let reason = visibleRejection {
      InsetNotice(
        verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle", tint: .orange
      )
    }
    if let file = coordinator.file {
      BrandedSection {
        HStack(spacing: 14) {
          SettingsRowIcon(systemName: "waveform")
          VStack(alignment: .leading, spacing: 4) {
            Text(file.name).font(.stRowTitle).lineLimit(1).truncationMode(.middle)
            Text(file.detailLine).foregroundStyle(Color.stTextSecondary)
          }
          Spacer(minLength: 12)
          clearFileButton
        }
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
    }
    BrandedSection {
      VStack(alignment: .leading, spacing: 0) {
        setupRow(fileModelFacts.name(pathSpeech.model)) { coordinator.openSetupPage(.speechModel) }
        Divider()
        setupRow(
          setupPolishTitle,
          detail: polishReadiness.footer
            ?? Self.polisherLocation(
              settings.effectiveFileImportLLMProvider,
              ollamaModelIsRemote: coordinator.polishOllamaLocalityNow())
        ) { coordinator.openSetupPage(.polish) }
        Divider()
        setupRow(TranscribeFileModelStep.languageLine(pathSpeech)) { showFileLanguageSheet = true }
      }
    }
    .sheet(isPresented: $showFileLanguageSheet) { fileLanguageSheet }
    check(
      coordinator.readyInText(model: coordinator.fileSpeech.model, polishing: estimatePolishes))
    // Said before the person commits, not discovered when their shortcut stops working.
    InsetNotice(
      verbatim: coordinator.dictationPauseText(
        model: coordinator.fileSpeech.model, polishing: estimatePolishes),
      systemImage: "mic.slash", tint: .orange)
  }

  private func setupRow(_ value: String, detail: String? = nil, change: @escaping () -> Void)
    -> some View
  {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: value).font(.stRowLabel)
        if let detail {
          Text(verbatim: detail).foregroundStyle(Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 12)
      wizardSecondary(
        String(
          localized: "Change",
          comment: "Transcribe a File, Set up: button beside a choice that opens its page."),
        action: change)
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsLayout.rowPaddingV)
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
