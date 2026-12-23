import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI
import UniformTypeIdentifiers

/// #2648: Transcribe a File. Four steps, always visible in the bar: Choose a file, Set up,
/// Working, Done (#5613; it had six until then). Each step's page is an extension in its own
/// file, and `TranscribeFilePageShell.swift` holds what they share. This file keeps the state
/// they read, the step bar, the questions, and what runs while the screen is open.
///
/// The person can choose BOTH engines for this file before anything runs. The first build of
/// this page was one card with a Start button, and the founder rejected it on sight; Set up
/// shows the choices already made, so most people only press Start.
///
/// The transcript appears once, on Done. Working shows numbers and never the words (#2817).
///
/// **The privacy line changes with the step**, because what is true changes: before a
/// run it is where the audio stays, during a run it is that leaving is safe,
/// after a run it is about the words that were kept.
struct TranscribeFileView: View {
  @Environment(FileImportCoordinator.self) var coordinator
  /// #4353 D9: carries "open the import's model menu" to the AI polish page's card.
  @Environment(NavigationCoordinator.self) var navigation: NavigationCoordinator?
  @Environment(SettingsManager.self) var settings

  // #2772 chunk 3: the same coordinators the AI Polish page reads. The AI polish page here
  // hosts the shared setup editor, and `readiness(for:)` asks these directly rather than
  // trusting the editor to report readiness back up.
  @Environment(SetupCoordinator.self) var setup
  @Environment(AIAvailabilityCoordinator.self) var aiAvailability
  /// #3546: names the Parakeet model this Mac presents in the file's model list.
  @Environment(ModelDeliveryHome.self) var modelDelivery: ModelDeliveryHome?
  @Environment(LLMModelDiscoveryCoordinator.self) var llmDiscovery
  @Environment(\.colorScheme) var colorScheme
  @Environment(SavedKeyPresence.self) var savedKeyPresence
  @Environment(\.keychainManager) var keychainManager
  @Environment(ChatGPTAccountStatus.self) var chatGPTAccount
  @Environment(LocalPolishRuntimeSet.self) var localPolishRuntimes
  /// #5414: the speech model library, for the file's model list (installs, Download & use,
  /// Pause). Never used to change dictation's model.
  @Environment(SpeechModelLibrary.self) var library: SpeechModelLibrary?
  @Environment(MeetingCoordinator.self) var meetings: MeetingCoordinator?
  /// #5613: the card that says a file ended; it goes when the person reaches this page.
  @Environment(FileImportFinishedCard.self) private var finishedCard: FileImportFinishedCard?
  @Environment(MainWindowOnScreen.self) private var mainWindow: MainWindowOnScreen?

  /// #5414: the file's language window (it holds the needs-another-model box too), and the
  /// does-not-know box before using a model.
  @State var showFileLanguageSheet = false
  /// Pointer over the drop area, and a drag hovering over it. Either lights the whole
  /// boundary: it means "this is the target", never "the file was accepted".
  @State var dropAreaHovered = false
  @State var dropAreaTargeted = false
  @State var fileModelDialog: TranscribeFileModelStep.LanguageDialog?

  /// The shared setup editor's own state (key drafts, saved-key reads, a pending download).
  /// Owned here so both `Part`s and the lifecycle modifier read one copy, exactly as
  /// `AIPolishSettingsView` owns its own.
  @State var setupModel = ProviderSetupModel()

  /// #2817: the sections this view has watched land on the current run, for the card's
  /// "about N minutes left". View-owned on purpose: it is a property of what THIS screen has
  /// observed, reset with the document's generation.
  @State var pace = SectionPace()

  /// #2817 item 8: when Copy everything was last pressed, so the button can say "Copied"
  /// for a moment. The founder, 2026-09-13: pressing it "doesn't give any feedback that it
  /// worked. We need a copied pill so folks know it is actually copied." View-owned: it is a
  /// fact about this screen's last press, cleared with the document's generation.
  struct SubtitleCapCache {
    let key: FileImportCoordinator.SubtitleCapabilitiesCacheKey
    let capabilities: SubtitleCapabilities
    let originalFallbackAvailable: Bool
  }

  @State var copiedAt: Date?
  /// Design review 2026-12-18: New transcription (or the file's X) asks before clearing a
  /// transcript that History does not hold.
  @State var confirmingDiscard = false
  @State var cachedSubtitleCaps: SubtitleCapCache?
  @State var activePickerTask: Task<Void, Never>?
  /// The button pressed in the problem pop-up, done when the pop-up is gone.
  @State private var problemAction: FileProblem.Action?
  @State private var problemPlayer = TranscribeFileCardPlayback()

  var body: some View {
    // #3482 §3.4: the step bar is a fixed search target; the window's page owner arrives there.
    presentingProblem(
      GeometryReader { proxy in
        let size = TranscribeFilePageSize(width: proxy.size.width, height: proxy.size.height)
        VStack(spacing: 0) {
          stepBar
          page(size)
        }
        .environment(\.transcribeFilePageSize, size)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    )
    .sunlitBackground(.page, base: .stPageBg)
    .tint(.stAccent)
    .confirmationDialog(
      Text(
        String(
          localized: "Start over without saving?",
          comment: "Transcribe a File: title of the question before clearing an unsaved transcript.")),
      isPresented: $confirmingDiscard, titleVisibility: .visible
    ) {
      Button(role: .destructive) {
        coordinator.startOver()
      } label: {
        Text(
          String(
            localized: "Discard transcript",
            comment: "Transcribe a File: confirms clearing a transcript that is not saved to History."))
      }
    } message: {
      Text(verbatim: coordinator.discardWarning)
    }
    .font(.stBody)
    // **Asked where the answer is needed, once per arrival.** The Ollama catalog
    // is populated by the AI Polish page, so a user who opens this wizard
    // directly after a relaunch has never asked the daemon anything and every
    // model reads as unknown. Keyed on the page so it is one local request when
    // the user reaches a screen whose words depend on it, not one per redraw.
    .task(id: coordinator.step == .setUp ? coordinator.setupPage : nil) {
      guard coordinator.step == .setUp, coordinator.setupPage != .speechModel else { return }
      await coordinator.refreshOllamaFacts()
    }
    // #2772 chunk 3: arms the coordinators for the IMPORT's chosen engine — reads the saved
    // keys, validates a cloud key, detects Ollama, probes a bundled engine. Keyed to
    // `.fileImport`, so choosing OpenAI here validates OpenAI even when dictation is on
    // EG-1. Attached to the whole page rather than the AI polish page, because the
    // editor's state must survive going back to Set up and opening it again.
    .modifier(ProviderSetupLifecycle(model: setupModel, surface: .fileImport))
    // #5498: counts the screen for the attempt summary; observation only.
    .onAppear {
      coordinator.noteWizardPresented()
      finishedCard?.pageReached()
    }
    .onChange(of: mainWindow?.isOnScreen) { finishedCard?.pageReached() }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in finishedCard?.pageReached() }
    .onDisappear {
      activePickerTask?.cancel()
      activePickerTask = nil
      coordinator.noteWizardDismissed()
    }
  }

  @ViewBuilder
  private func page(_ size: TranscribeFilePageSize) -> some View {
    switch coordinator.step {
    case .upload: startPage(size)
    case .setUp:
      switch coordinator.setupPage {
      case .overview: setupPage(size)
      case .speechModel: speechPage(size)
      case .polish: polishPage(size)
      }
    case .working: workingPage(size)
    case .done: donePage(size)
    }
  }

  // MARK: - The step bar

  /// Completed steps carry a check and stay clickable; the current one is
  /// underlined; the rest are numbered and dim. Going back is offered only while
  /// nothing has run — after that the choices are frozen for the run, and a
  /// live-looking control would be a lie.
  ///
  /// Two renderings, and `ViewThatFits` picks the widest that fits, because titles that do not
  /// fit are broken mid-letter by SwiftUI ("Uploa d", with six steps at the 750-point minimum
  /// window; a long language can still reach it with four). The compact
  /// row keeps every ring and only the CURRENT step's title; the rest keep their titles for
  /// accessibility. Titles are `fixedSize` so the first candidate reports its true width
  /// rather than "fitting" by wrapping, which is how the break got there.
  private var stepBar: some View {
    ViewThatFits(in: .horizontal) {
      stepBarRow(compact: false)
      stepBarRow(compact: true)
    }
    .settingsMapRegistration(.transcribeFileSteps)
  }

  private func stepBarRow(compact: Bool) -> some View {
    HStack(spacing: 2) {
      ForEach(FileImportCoordinator.Step.allCases, id: \.self) { step in
        let canGo = coordinator.canGo(to: step)
        let chip = stepChip(step, compact: compact, canGo: canGo)
        let title = SettingsMapRef.dynamic(.transcribeFileSteps, .transcribeFileStep(step)).title
        // Working is never reached by navigation (`canGo(to: .working)` is always false),
        // so it is drawn as a label: a button that can never be pressed is a dead control.
        if step == .working {
          chip
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isStaticText)
        } else {
          Button {
            coordinator.jump(to: step)
          } label: {
            chip
          }
          .buttonStyle(StepButtonStyle())
          .accessibilityLabel(title)
          .disabled(!canGo)
        }
      }
    }
    .padding(.horizontal, 8)
    .sunlitBackground(.page, base: .stPageBg)
    .overlay(alignment: .bottom) { Divider() }
  }

  /// Match a plain button's press feedback without dimming its readable progress text when disabled.
  private struct StepButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
  }

  private func stepChip(_ step: FileImportCoordinator.Step, compact: Bool, canGo: Bool) -> some View
  {
    let done = step.rawValue < coordinator.step.rawValue
    let current = step == coordinator.step
    // The design's tab: a numbered ring that FILLS once the step is
    // behind you, and a 2pt underline on the one you are standing in. A finished step looks
    // the same whether or not it can be opened again (approved pages, 2026-12-22).
    let tint: Color = current ? .stAccent : (done || canGo ? .stTextPrimary : .stTextSecondary)
    return HStack(spacing: 8) {
      Group {
        if done {
          Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.white)
            .frame(width: 19, height: 19)
            .background(Circle().fill(Color.stAccentSolid))
        } else {
          Text("\(step.rawValue)")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(tint)
            .frame(width: 19, height: 19)
            .overlay(Circle().strokeBorder(tint, lineWidth: 1.5))
        }
      }
      if !compact || current {
        Text(SettingsMapRef.dynamic(.transcribeFileSteps, .transcribeFileStep(step)).title)
          .font(.stRowLabel)
          .foregroundStyle(tint)
          .lineLimit(1)
          .fixedSize()
      }
    }
    .padding(.top, 10)
    .padding(.bottom, 9)
    .padding(.horizontal, 4)
    .frame(maxWidth: .infinity)
    .overlay(alignment: .bottom) {
      Rectangle().fill(current ? Color.stAccent : Color.clear).frame(height: 2)
    }
    .contentShape(Rectangle())
  }

  // MARK: - Refusals

  var visibleRejection: FileImportCoordinator.FileImportRejection? {
    guard case .rejected(let reason) = coordinator.state else { return nil }
    if reason == .engineRequiresExplicitRetry {
      // Only a run on dictation's own engine meets this refusal, and only Parakeet's.
      guard coordinator.fileSpeech.model == .parakeet else { return nil }
      if let modelDelivery, modelDelivery.parakeetAutomaticLoadStopPoint == nil { return nil }
    }
    return reason
  }

  /// The refusal as the pop-up and the line on the page say it.
  private var problem: FileProblem? {
    guard let rejection = visibleRejection else { return nil }
    let model = coordinator.fileSpeech.model
    return FileProblem(
      rejection: rejection, hasAudio: coordinator.canRetry, hasWords: coordinator.hasDocument,
      modelName: fileModelFacts.name(model),
      downloadSize: SpeechModelTable.sizeText(bytes: SpeechModelTable.row(for: model).downloadBytes),
      fileName: coordinator.file?.name ?? coordinator.pickedName,
      fileLength: coordinator.file.map { FileImportCoordinator.durationText($0.seconds) })
  }

  /// What a closed pop-up leaves on the page.
  @ViewBuilder
  var problemLine: some View {
    if let problem {
      TranscribeFileProblemLine(problem: problem) { coordinator.showProblem() }
    }
  }

  /// The pop-up over the page. A refusal that arrives under another question waits for it.
  private func presentingProblem(_ content: some View) -> some View {
    let isFree = !confirmingDiscard && !showFileLanguageSheet && fileModelDialog == nil
    return content.sheet(
      isPresented: Binding(
        get: { coordinator.problemIsOpen && isFree && problem != nil },
        set: { if !$0 { coordinator.closeProblem() } }),
      onDismiss: finishProblem
    ) {
      if let problem {
        TranscribeFileProblemSheet(
          problem: problem, playback: problemPlayback,
          onAction: { action in
            problemAction = action
            coordinator.closeProblem()
          },
          onClose: { coordinator.closeProblem() })
      }
    }
  }

  private var problemPlayback: TranscribeFileProblemSheet.Playback? {
    guard coordinator.audioInHand != nil else { return nil }
    return .init(
      action: HistoryTranscriptPresentation.playAction(for: problemPlayer.player?.state ?? .idle)
    ) { problemPlayer.press(coordinator, arbiter: meetings?.playbackArbiter) }
  }

  /// Does what the pop-up's button said, once the pop-up is gone: a file chooser or another
  /// page cannot open under it.
  private func finishProblem() {
    problemPlayer.release()
    guard let action = problemAction else { return }
    problemAction = nil
    switch action {
    case .tryAgain, .tryAnotherModel, .changeModel, .downloadModel:
      // Back can leave a refused file on the first page; these all go on from Set up.
      if coordinator.step == .upload { coordinator.advance() }
    case .chooseAnotherFile, .cleanAgain, .readNow, .quitApp: break
    }
    switch action {
    case .chooseAnotherFile: chooseFile()
    case .tryAgain:
      // Parakeet stopped loading by itself. The press is the person's yes to another round.
      if visibleRejection == .engineRequiresExplicitRetry {
        SpeechModelPage.retryLoad(.parakeet, delivery: modelDelivery)
      }
      coordinator.perform(setupAction)
    case .tryAnotherModel, .changeModel: coordinator.openSetupPage(.speechModel)
    case .downloadModel:
      coordinator.openSetupPage(.speechModel)
      runFileModelStep(
        TranscribeFileModelStep.press(.download, on: coordinator.fileSpeech.model, fileModelFacts))
    case .cleanAgain:
      if polishReadiness.isReady {
        coordinator.rePolish()
      } else {
        coordinator.choosePolisherAgain()
      }
    case .readNow: break
    case .quitApp: NSApp.terminate(nil)
    }
  }

  // MARK: - Actions

  func chooseFile() {
    guard activePickerTask == nil else { return }
    let originatingGeneration = coordinator.generation
    let originatingPresentation = coordinator.wizardPresentationGeneration
    activePickerTask = Task { @MainActor in
      defer { activePickerTask = nil }
      let url = await MainRunLoopModal.runPanel(
        isEligible: {
          coordinator.generation == originatingGeneration
            && coordinator.wizardPresentationGeneration == originatingPresentation
        }
      ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .mp3, .wav, .aiff]
        return (
          panel,
          { response in
            response == .OK ? panel.url : nil
          }
        )
      }
      guard !Task.isCancelled,
        let url,
        coordinator.generation == originatingGeneration,
        coordinator.wizardPresentationGeneration == originatingPresentation
      else { return }
      coordinator.choose(url: url)
    }
  }
}
