import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI
import UniformTypeIdentifiers

/// #2648 — Transcribe a File, built to the clickable prototype the founder
/// approved on 2026-09-04 (`experiments/2648-file-import/import-prototype.html`).
///
/// **Six steps, always visible.** Upload, Transcription, Polish, Review,
/// Working, Done. The user picks BOTH engines for this import before anything
/// runs, each on its own screen with the specs needed to choose — which is why
/// this is a wizard rather than one card with a Start button. The first build of
/// this page was the latter, taken from the plan's prose instead of the
/// prototype, and the founder rejected it on sight.
///
/// **The text is the interface.** On Working the cleaned paragraphs fill the page as they
/// land, above the QUEUE of raw pieces still waiting, and on Done the document does.
///
/// This used to say the splitting is never named. That rule shipped, and the founder
/// rejected it against the prototype: "the clean up was supposed to show # of chunks and it
/// processing each chunk, not pasting the finished polished work in real-time." The Working
/// card reads "Cleaning section 9 of 14" (#2772 finding 14; the card itself is #2817).
///
/// **The footer changes with the step**, because what is true changes: before a
/// run it is where the audio stays, during a run it is that leaving is safe,
/// after a run it is about the words that were kept.
struct TranscribeFileView: View {
  @Environment(FileImportCoordinator.self) private var coordinator
  /// #4353 D9: carries "open the import's model menu" to the Polish step's card.
  @Environment(NavigationCoordinator.self) private var navigation: NavigationCoordinator?
  @Environment(SettingsManager.self) private var settings

  // #2772 chunk 3: the same coordinators the AI Polish page reads. The Polish step now
  // hosts the shared setup editor, and the Continue gate below asks these directly rather
  // than trusting the editor to report readiness back up.
  @Environment(SetupCoordinator.self) private var setup
  @Environment(AIAvailabilityCoordinator.self) private var aiAvailability
  /// #3546: names the Parakeet model this Mac presents in the file's model list.
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  @Environment(LLMModelDiscoveryCoordinator.self) private var llmDiscovery
  @Environment(\.colorScheme) private var colorScheme
  @Environment(SavedKeyPresence.self) private var savedKeyPresence
  @Environment(ChatGPTAccountStatus.self) private var chatGPTAccount
  @Environment(LocalPolishRuntimeSet.self) private var localPolishRuntimes
  /// #5414: the speech model library, for the file's model list (installs, Download & use,
  /// Pause). Never used to change dictation's model.
  @Environment(SpeechModelLibrary.self) private var library: SpeechModelLibrary?

  /// #5414: the file's language window (it holds the needs-another-model box too), and the
  /// does-not-know box before using a model.
  @State private var showFileLanguageSheet = false
  /// Pointer over the drop area, and a drag hovering over it. Either lights the whole
  /// boundary: it means "this is the target", never "the file was accepted".
  @State private var dropAreaHovered = false
  @State private var dropAreaTargeted = false
  @State private var fileModelDialog: TranscribeFileModelStep.LanguageDialog?

  /// The shared setup editor's own state (key drafts, saved-key reads, a pending download).
  /// Owned here so both `Part`s and the lifecycle modifier read one copy, exactly as
  /// `AIPolishSettingsView` owns its own.
  @State private var setupModel = ProviderSetupModel()

  /// #2817: the sections this view has watched land on the current run, for the card's
  /// "about N minutes left". View-owned on purpose: it is a property of what THIS screen has
  /// observed, reset with the document's generation.
  @State private var pace = SectionPace()

  /// #2817 item 8: when Copy everything was last pressed, so the button can say "Copied"
  /// for a moment. The founder, 2026-09-13: pressing it "doesn't give any feedback that it
  /// worked. We need a copied pill so folks know it is actually copied." View-owned: it is a
  /// fact about this screen's last press, cleared with the document's generation.
  private struct SubtitleCapCache {
    let key: FileImportCoordinator.SubtitleCapabilitiesCacheKey
    let capabilities: SubtitleCapabilities
    let originalFallbackAvailable: Bool
  }

  @State private var copiedAt: Date?
  /// Design review 2026-12-18: New transcription (or the file's X) asks before clearing a
  /// transcript that History does not hold.
  @State private var confirmingDiscard = false
  @State private var cachedSubtitleCaps: SubtitleCapCache?
  @State private var activePickerTask: Task<Void, Never>?

  var body: some View {
    // #3482 §3.4: the step bar is a fixed search target; the window's page owner arrives there.
    VStack(spacing: 0) {
      stepBar
      if coordinator.step == .done {
        doneLayout
      } else {
        stepPage
      }
      if pinsPrivacyFooter {
        privacyFooter
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    // model reads as unknown. Keyed on the step so it is one local request when
    // the user reaches a screen whose words depend on it, not one per redraw.
    .task(id: coordinator.step) {
      guard coordinator.step == .polish || coordinator.step == .review else { return }
      await coordinator.refreshOllamaFacts()
    }
    // #2772 chunk 3: arms the coordinators for the IMPORT's chosen engine — reads the saved
    // keys, validates a cloud key, detects Ollama, probes a bundled engine. Keyed to
    // `.fileImport`, so choosing OpenAI here validates OpenAI even when dictation is on
    // EG-1. Attached to the whole page rather than the Polish step, because the editor's
    // state must survive stepping forward to Review and back.
    .modifier(ProviderSetupLifecycle(model: setupModel, surface: .fileImport))
    // #5498: counts the screen for the attempt summary; observation only.
    .onAppear { coordinator.noteWizardPresented() }
    .onDisappear {
      activePickerTask?.cancel()
      activePickerTask = nil
      coordinator.noteWizardDismissed()
    }
  }

  /// The five steps that scroll as one page. Done is not among them (#2817 item 7): its
  /// document can be two hours long, and when the page scrolled as a whole the action row
  /// sat under the last speaker turn, pages away ("unless you scroll all the way down you
  /// can't see it", founder 2026-09-13). `doneLayout` gives the document its own scroll.
  private var stepPage: some View {
    ScrollView {
      // #2772 finding 3: the green bar sits DIRECTLY under the content, on every step.
      // It used to be pinned to the window's bottom edge, which on a short step left a
      // void the height of half the window between the last card and the sentence about
      // where the audio goes. Founder: "the footer touches the tiles ... Applies to ALL
      // SIX steps."
      //
      // TWO rules, because the two kinds of step behave differently, and Codex's read is
      // that this justifies them rather than excusing them. On the four SETUP steps the
      // content is short and a pinned bar leaves the void the founder reported, so the bar
      // follows the content. On Working and Done the content is a transcript of any
      // length, and there the bar carries "Safe to leave this page" — the one reassurance
      // that step exists to give — so it stays pinned and visible, which is also what the
      // prototype does.
      VStack(spacing: 0) {
        VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
          switch coordinator.step {
          case .upload: uploadStep
          case .transcription: transcriptionStep
          case .polish: polishStep
          case .review: reviewStep
          case .working: workingStep
          // Done never reaches this page (`body` routes it to `doneLayout`); the case is
          // spelled out so the switch stays exhaustive over the step and a seventh step is
          // decided rather than inherited.
          case .done: EmptyView()
          }
        }
        .padding(.top, SettingsLayout.contentTop)
        .padding(.horizontal, SettingsLayout.contentH)
        .padding(.bottom, SettingsLayout.contentBottom)
        .frame(maxWidth: .infinity)
        .sunlitBackground(.page, base: .stPageBg)
        if !pinsPrivacyFooter {
          privacyFooter
        }
      }
    }
    // Whatever is left below the bar carries the bar's OWN tone, so a short step reads as
    // a page that has ended rather than as a bar floating in the middle of one. Without
    // it, moving the bar up to touch the content just moved the void from above it to
    // below it, which looks less deliberate, not more.
    .sunlitBackground(.page, base: .stSidebarBg)
  }

  /// Done (#2817 item 7): the document is the one scrolling child. The action row and the
  /// pinned footer never leave the screen, whatever the document's length. The heading, the
  /// notices, the header card and the view switch stay fixed above the document too when the
  /// window is tall enough for them, which is what the prototype does (`.doc{flex:1;
  /// overflow-y:auto}` between two fixed cards).
  ///
  /// **Below `doneFixedHeaderMinimumHeight` the header scrolls with the document.** The
  /// window's floor is 400 points (`WisprBootstrapper`), and the fixed chrome alone (heading,
  /// header card, switch row, action row, footer, paddings) is near 300 before a single
  /// notice; nothing outside the one `ScrollView` can be reached by scrolling, so at a short
  /// window a fixed header would push the action row off the bottom, which is the exact
  /// defect this layout exists to remove. Found by Codex. The threshold is a pure rule so a
  /// test can pin it; the rendered result at 400 and 750 points is the Live UAT row.
  private var doneLayout: some View {
    GeometryReader { proxy in
      let headerFixed = Self.doneHeaderIsFixed(availableHeight: proxy.size.height)
      let slim = Self.doneUsesSlimActions(availableHeight: proxy.size.height)
      VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
        if headerFixed {
          doneFixedTop
        }
        ScrollView {
          VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
            if !headerFixed {
              doneFixedTop
            }
            doneDocument
            // Short window: New transcription and the "Dictation still uses" line (#5414)
            // scroll after the document. The main actions stay pinned below, slim, so a long transcript
            // never hides them. The scroll opens at the top, so every notice is seen.
            if slim {
              doneDictationTail
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        doneActions(slim: slim)
      }
      .padding(.top, SettingsLayout.contentTop)
      .padding(.horizontal, SettingsLayout.contentH)
      .padding(.bottom, SettingsLayout.contentBottom)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .sunlitBackground(.page, base: .stPageBg)
  }

  /// The window height below which Done's header scrolls with the document instead of
  /// staying fixed above it. Sized for the tallest fixed set the step can show without a
  /// notice (about 300 points of chrome) plus room for two notices and a Try again button
  /// (about 130) plus a readable slice of document (about 170).
  nonisolated static let doneFixedHeaderMinimumHeight: CGFloat = 600

  /// Whether the heading, notices, header card and view switch stay fixed above the document
  /// at `availableHeight` (the height handed to `doneLayout`, below the step bar and above
  /// the pinned footer). Pure, so `TranscribeFileDoneLayoutTests` can pin the threshold.
  nonisolated static func doneHeaderIsFixed(availableHeight: CGFloat) -> Bool {
    availableHeight >= doneFixedHeaderMinimumHeight
  }

  /// Whether Done pins a slim action row (Copy everything, Save as and Share) at
  /// `availableHeight`, with the "Dictation still uses" line and New transcription after the
  /// document, instead of the full action box: exactly when the header scrolls too. Pure, so
  /// `TranscribeFileDoneLayoutTests` can pin it.
  nonisolated static func doneUsesSlimActions(availableHeight: CGFloat) -> Bool {
    !doneHeaderIsFixed(availableHeight: availableHeight)
  }

  /// Whether the privacy bar is pinned to the window's bottom edge rather than following
  /// the content. Exhaustive over the step, so a seventh has to be decided rather than
  /// inheriting whichever branch it falls into.
  private var pinsPrivacyFooter: Bool {
    switch coordinator.step {
    case .working, .done: return true
    case .upload, .transcription, .polish, .review: return false
    }
  }

  // MARK: - The step bar

  /// Completed steps carry a check and stay clickable; the current one is
  /// underlined; the rest are numbered and dim. Going back is offered only while
  /// nothing has run — after that the choices are frozen for the run, and a
  /// live-looking control would be a lie.
  ///
  /// Two renderings, and `ViewThatFits` picks the widest that fits. At the 750-point minimum
  /// window six titled chips do not fit and SwiftUI broke the words mid-letter ("Uploa d",
  /// "Worki ng"; photographed in `docs/feature-requests/2772-uat-evidence/`). The compact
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
    // behind you, and a 2pt underline on the one you are standing in.
    let tint: Color = current ? .stAccent : (canGo ? .stTextPrimary : .stTextSecondary)
    return HStack(spacing: 8) {
      Group {
        if done {
          Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(canGo ? Color.white : Color.stPageBg)
            .frame(width: 19, height: 19)
            .background(Circle().fill(canGo ? Color.stAccentSolid : Color.stTextSecondary))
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
          .font(.system(size: 14, weight: .semibold))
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

  /// The prototype's `.tile`: a 36pt rounded square in accent-light with an
  /// accent border. Used wherever the design puts an icon beside a heading.
  private func iconTile(_ systemName: String, size: CGFloat = 36, radius: CGFloat = 10)
    -> some View
  {
    Image(systemName: systemName)
      .font(.system(size: size * 0.45, weight: .medium))
      .foregroundStyle(Color.stAccent)
      .frame(width: size, height: size)
      .background(RoundedRectangle(cornerRadius: radius).fill(Color.stAccentLight))
      .overlay(
        RoundedRectangle(cornerRadius: radius).strokeBorder(Color.stAccent.opacity(0.32))
      )
      .accessibilityHidden(true)
  }

  private func stepHeading(_ title: String) -> some View {
    HStack {
      Text(title).font(.system(size: 20, weight: .semibold))
      Spacer()
      Text("Step \(coordinator.step.rawValue) of 6").foregroundStyle(Color.stTextSecondary)
    }
  }

  /// The row every choosing step ends with: a plain sentence about the choice on
  /// the left, and the way forward on the right.
  /// The prototype's button pair, in one place so "buttons need to look like this
  /// everywhere" is a property of the type rather than a habit at eight call sites.
  ///
  /// Secondary is `quiet`: a hairline divider-tone border, no fill, ordinary label. The
  /// shipped pair used `outlined`, which is the purple-bordered pill the founder rejected
  /// by name. Primary is filled and carries the prototype's trailing arrow. Both are 9pt
  /// rounded rectangles at the same height, never capsules (#2772 findings 5, 9, 14).
  private func wizardSecondary(
    _ title: String, isEnabled: Bool = true, systemImage: String? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      EnviousButtonLabel(verbatim: title, size: .medium, systemImage: systemImage)
    }
    .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: isEnabled)
  }

  /// `showsArrow` is opt-OUT, because the prototype's primaries carry the arrow wherever
  /// they move the user forward: "Continue ->", "Start transcription ->". The one that does
  /// not is "Choose a file", which opens a chooser rather than advancing a step, and it
  /// carries none in the prototype either.
  /// `action` is OPTIONAL: `nil` draws the treatment without being a control, which the drop
  /// zone needs because the whole box is already the button (#2772 finding 1).
  @ViewBuilder
  private func wizardPrimary(
    _ title: String, isEnabled: Bool = true, size: EnviousButtonFace.Size = .medium,
    systemImage: String? = nil, showsArrow: Bool = true, action: (() -> Void)? = nil
  ) -> some View {
    let label = EnviousButtonLabel(
      verbatim: title,
      size: size,
      systemImage: systemImage,
      trailingSystemImage: showsArrow ? "arrow.right" : nil)
    if let action {
      Button(action: action) { label }
        .settingsButton(.filled, shape: .roundedRect, size: size, isEnabled: isEnabled)
    } else {
      label
        .modifier(
          EnviousButtonFace(
            emphasis: .filled, shape: .roundedRect, size: size, paintsEnabled: isEnabled)
        )
        .disabled(!isEnabled)
    }
  }

  /// `forwardEnabled` exists for #2772 finding 7a: with a cloud engine selected and no key
  /// saved, this row used to offer an enabled Continue, and the run then skipped polish in
  /// silence. Back stays enabled whatever the gate says, so a blocked user is never trapped
  /// on the step.
  private func actionRow(
    note: String, showBack: Bool = true, forwardTitle: String, forwardEnabled: Bool = true,
    forward: @escaping () -> Void
  ) -> some View {
    // #3399: the note and both buttons share one line only while they fit at their own sizes.
    // Narrower, the note goes above a button row, so no button title wraps or turns vertical.
    let buttons = HStack(spacing: 10) {
      if showBack, coordinator.canGoBack {
        wizardSecondary(
          String(
            localized: "Back",
            comment: "Transcribe a File: button that returns to the previous step.")
        ) { coordinator.goBack() }
      }
      wizardPrimary(forwardTitle, isEnabled: forwardEnabled, action: forward)
    }
    .fixedSize()
    return BrandedSection {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          Text(note).foregroundStyle(Color.stTextSecondary)
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 12)
          buttons
        }
        VStack(alignment: .leading, spacing: 10) {
          Text(note).foregroundStyle(Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack(spacing: 0) {
            Spacer(minLength: 0)
            buttons
          }
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
  }

  // MARK: - 1. Upload

  @ViewBuilder
  private var uploadStep: some View {
    // The file is the first decision: one drop area, no introduction or feature tiles around
    // it (#5488). The step bar above and the footer below already say what happens and where.
    switch coordinator.state {
    case .ready, .finished, .stopped, .transcribing, .polishing:
      chosenFileCard
    case .reading(let name):
      BrandedSection {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small)
          Text("Reading \(name)")
        }
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
    case .rejected:
      if let reason = visibleRejection {
        InsetNotice(
          verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle",
          tint: .orange
        )
      }
      dropZone
    case .idle:
      dropZone
    }
  }

  /// The empty state. A dashed target rather than a bare button, because the
  /// design accepts a dropped file as well as a chosen one and the shape has to
  /// say so before the sentence does.
  ///
  /// **The WHOLE box is the control** (#2772 finding 1). The prototype's drop zone is a
  /// `<button>`, and the founder's note is that only our inner button answered a click:
  /// aiming at a 400pt dashed rectangle and hitting nothing teaches people the target is
  /// decoration. The inner "Choose a file" stays because it is what the design draws and
  /// what says the box is pressable at all; it is `allowsHitTesting(false)` so the two
  /// cannot both fire, and the outer button carries the label VoiceOver reads.
  private var dropZone: some View {
    Button(action: { chooseFile() }) {
      dropZoneContent
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Choose a file")
    .accessibilityHint("Opens the file chooser. You can also drag a file here.")
    .onHover { dropAreaHovered = $0 }
    .onDrop(of: [.fileURL], isTargeted: $dropAreaTargeted) { providers in
      guard let provider = providers.first else { return false }
      _ = provider.loadObject(ofClass: URL.self) { url, _ in
        guard let url else { return }
        Task { @MainActor in coordinator.choose(url: url) }
      }
      return true
    }
  }

  private var dropZoneContent: some View {
    VStack(spacing: 7) {
      iconTile("arrow.up", size: 50, radius: 13)
      // `.large` is the prototype's `.btn.big`. Founder finding 2: the shipped one was
      // "noticeably" smaller than the mock's.
      //
      // NO ACTION, deliberately. This draws the button; the box around it IS the button.
      // A real `Button` here was a second actionable control in one target: hit-testing is
      // off for the pointer and says nothing about keyboard focus or VoiceOver activation,
      // so anyone not using a mouse met both. Found by Codex.
      wizardPrimary(
        String(
          localized: "Choose a file",
          comment: "Transcribe a File, Upload step: the button drawn inside the drop zone."),
        size: .large,
        showsArrow: false
      )
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      Text("or drag and drop here").foregroundStyle(Color.stTextSecondary)
      // One quiet group, not eight chips that read as buttons. Two fixed rows of four never
      // wrap, so no width leaves a lone format on its own line.
      VStack(spacing: 2) {
        Text("Supported formats").foregroundStyle(Color.stTextTertiary)
        ForEach(Self.supportedFormatRows, id: \.self) { row in
          Text(verbatim: row)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(Color.stTextSecondary)
            .lineLimit(1)
            .fixedSize()
        }
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 30)
    .padding(.horizontal, 20)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg))
    )
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(
          Self.dropAreaIsLit(hovered: dropAreaHovered, dragTargeted: dropAreaTargeted)
            ? Color.stAccent : Color.stDivider,
          style: StrokeStyle(lineWidth: 1.5, dash: [7, 5]))
    )
    // Without this the click-through region is only the drawn glyphs and text, so the gaps
    // between them would still swallow a press on a box that now claims to be a button.
    .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
  }

  /// The boundary lights for a pointer or a drag over it. Pure so a test pins the mapping.
  static func dropAreaIsLit(hovered: Bool, dragTargeted: Bool) -> Bool {
    hovered || dragTargeted
  }

  static let supportedFormats = ["m4a", "mp3", "wav", "aiff", "caf", "mp4", "mov", "flac"]

  /// The formats as two balanced rows of four, each one unbreakable line.
  static let supportedFormatRows: [String] = {
    let half = supportedFormats.count / 2
    return [supportedFormats[..<half], supportedFormats[half...]].map {
      $0.joined(separator: "   ")
    }
  }()

  /// The chosen file: ONE card, THREE rows, a full-width hairline between each pair.
  ///
  /// **This is the headline visual defect the founder named**, in his words: "you see how
  /// there are lines dividing everything vs you just smushed it all into 1 box". The shipped
  /// version smushed the file row and the checks together with no divider, and then exiled
  /// the action row into a SECOND detached card floating below. The prototype's `.selected`
  /// card is `.selhead` / `.selchecks` / `.selact`, each separated by a 1pt divider, all
  /// inside one border (#2772 findings 5, 5a, 5b).
  @ViewBuilder
  private var chosenFileCard: some View {
    if let file = coordinator.file {
      BrandedSection {
        VStack(alignment: .leading, spacing: 0) {
          fileHeadRow(file)
          Divider()
          fileChecksRow
          Divider()
          fileActionRow
        }
      }
    }
  }

  private func fileHeadRow(_ file: FileImportCoordinator.ChosenFile) -> some View {
    HStack(spacing: 12) {
      // The prototype's `.artwork`: a tinted rounded tile, not a bare glyph. The same tile
      // the hero card and the drop zone already draw, so there is one of them.
      iconTile("waveform", size: 40, radius: 10)
      VStack(alignment: .leading, spacing: 1) {
        Text(file.name).font(.system(size: 16, weight: .semibold))
          .lineLimit(1).truncationMode(.middle)
        Text(file.detailLine).foregroundStyle(Color.stTextTertiary)
      }
      Spacer(minLength: 12)
      wizardSecondary(
        String(
          localized: "Choose a different file",
          comment: "Transcribe a File, Upload step: button beside the chosen file."),
        isEnabled: !coordinator.isRunning
      ) {
        chooseFile()
      }
      // #2772 finding 4: the prototype's `.ellip`, a bordered square to the RIGHT of
      // "Choose a different file". The shipped card had no way to put the page back to an
      // empty drop zone at all — the only exit was choosing a different file, which is a
      // different intention.
      clearFileButton
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
  }

  /// The X. `startOver()` rather than a bare clear, because the document and the decoded
  /// audio have to go with the file; that is the method the coordinator already exposes for
  /// exactly this, and it is what returns the page to an empty Upload step.
  private var clearFileButton: some View {
    Button(action: requestStartOver) {
      Image(systemName: "xmark")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Color.stTextSecondary)
        .frame(width: 30, height: 30)
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.stDivider))
    .disabled(coordinator.isRunning)
    .help("Remove this file")
    .accessibilityLabel("Remove this file")
  }

  /// The two checks, SPREAD across the row rather than crammed together on the left, which
  /// is the prototype's `.selchecks` grid (#2772 finding 5). Equal-width columns, so the
  /// second one starts at the halfway mark whatever the first one says.
  private var fileChecksRow: some View {
    HStack(spacing: 20) {
      check(
        String(
          localized: "Audio found", comment: "Transcribe a File: a check under the chosen file.")
      )
      .frame(maxWidth: .infinity, alignment: .leading)
      check(
        coordinator.readyInText(
          model: coordinator.fileSpeech.model, polishing: estimatePolishes)
      )
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private var fileActionRow: some View {
    HStack(spacing: 10) {
      Text("Nothing has run yet. You can still change everything.")
        .foregroundStyle(Color.stTextTertiary)
      Spacer(minLength: 12)
      wizardPrimary(
        String(
          localized: "Continue", comment: "Transcribe a File: button that goes to the next step.")
      ) {
        coordinator.advance()
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  private func check(_ text: String) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
      Text(text)
    }
  }

  // MARK: - 2. Transcription

  /// #5414: the speech model and language for THIS file. Every choice here goes to the
  /// coordinator's `fileSpeech`; dictation's model and language are never written. Approved
  /// screen: `other/final/app.js` (`filePage` step 2).
  @ViewBuilder
  private var transcriptionStep: some View {
    let facts = fileModelFacts
    VStack(alignment: .leading, spacing: 4) {
      stepHeading(TranscribeFileModelStep.heading)
      Text(
        verbatim: TranscribeFileModelStep.onlyThisFile(dictation: facts.name(facts.dictationModel))
      )
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
    }
    Group {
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
                verbatim: TranscribeFileModelStep.languageButtonText(facts.choice), size: .medium,
                systemImage: nil, trailingSystemImage: "chevron.up.chevron.down")
            }
            .settingsButton(
              .quiet, shape: .roundedRect, size: .medium,
              isEnabled: coordinator.canChangeFileSpeech
            )
            .accessibilityLabel(Text(verbatim: TranscribeFileModelStep.languageTitle))
            .accessibilityValue(
              Text(verbatim: TranscribeFileModelStep.languageButtonText(facts.choice)))
          }
        }
      }
      BrandedSection {
        SpeechModelPickTable(
          items: TranscribeFileModelStep.items(facts), actions: fileModelActions(facts),
          time: TranscribeFileModelStep.time(facts))
      }
    }
    // Only the page and its step bar are Settings search places: the list registers no place
    // (no `mapID`) and the language row is exempt.
    // `initial`: a download may land while another step or page is on screen.
    .onChange(of: fileModelReadySet(facts), initial: true) { _, ready in
      if let pick = coordinator.downloadPick, ready.contains(pick) {
        coordinator.noteModelInstalled(pick)
      }
    }
    .sheet(isPresented: $showFileLanguageSheet) { fileLanguageSheet }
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
    let footer = TranscribeFileModelStep.footer(facts)
    actionRow(
      note: footer.text, forwardTitle: Self.continueTitle, forwardEnabled: facts.canContinue,
      forward: {
        guard fileModelFacts.canContinue else { return }
        coordinator.advance()
      })
  }

  /// What the file's model list knows now: the live installs, the file's choice and dictation's
  /// model. The model dictation uses counts as on this Mac while its install fact settles.
  private var fileModelFacts: TranscribeFileModelStep.Facts {
    let live = SpeechModelPage.liveInstalls(
      library: library, whisper: setup.whisperSetup, delivery: modelDelivery,
      freeBytes: SpeechModelPage.freeBytes())
    let dictation = coordinator.dictationModelNow
    let installs = TranscribeFileModelStep.installs(
      live.installs, unknown: live.unknown, stillServes: live.stillServes, dictation: dictation)
    return TranscribeFileModelStep.Facts(
      rows: SpeechModelTable.rows(
        parakeetModel: modelDelivery?.parakeetModelLabel ?? ParakeetModel.v3.displayName),
      choice: coordinator.fileSpeech, dictationModel: dictation, installs: installs,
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
  private var fileLanguageSheet: some View {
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
          // The file's language is set; the list then says which models know it.
          coordinator.chooseFileLanguage(
            code: entry.lockCode, spelling: entry.spelling ?? .american)
        }
      }
    ) { query, dismiss, ask in
      let choice = coordinator.fileSpeech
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

  static var continueTitle: String {
    String(localized: "Continue", comment: "Transcribe a File: button that goes to the next step.")
  }

  private var recommendedPolishProvider: LLMProvider {
    SetupAdvice.recommendedPolishProvider(languageMode: settings.languageMode)
  }

  static var recommendedBadge: String {
    String(localized: "Recommended", comment: "Transcribe a File: badge on the recommended engine.")
  }
  static var specRunsOn: String {
    String(
      localized: "Runs on",
      comment: "Transcribe a File, Transcription step: a row label in an engine card's spec table.")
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

  // MARK: - 3. Polish

  /// The grid's measured width. Zero before the first layout, which `polishColumns` reads
  /// as the design width so the first frame is six across rather than a flash of two.
  @State private var polishGridWidth: CGFloat = 0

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

  @ViewBuilder
  private var polishStep: some View {
    stepHeading(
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
    actionRow(
      note: polishReadiness.footer
        ?? Self.cleanupSettingsNote,
      forwardTitle: Self.continueTitle, forwardEnabled: polishReadiness.isReady,
      forward: {
        guard polishReadiness.isReady else { return }
        coordinator.advance()
      }
    )
    // #5498: what blocks Continue, so leaving a blocked Polish step records why.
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

  /// The gate on Continue, for the engine this import will actually use.
  private var polishReadiness: FileImportPolishReadiness {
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
        "Transcribe a File: beside Continue on the Polish step and on the Review card when polish is off; the person's own cleanup switches decide what runs.")
  }

  /// The Review card's words for a provider. Off is "No AI polish" with the shared cleanup note
  /// and no "Runs on" row; an engine keeps its name, blurb and location row (#5439).
  ///
  /// #5442: an EG-1 engine is titled by the size the next run will use ("EG-1 Mini"), the name its
  /// size card shows. `egOneSize` is nil for every other provider.
  static func reviewPolishCopy(_ provider: LLMProvider, egOneSize: EGOneSize?) -> (
    title: String, blurb: String, showsLocation: Bool
  ) {
    if provider == .none {
      return (String(localized: "No AI polish"), cleanupSettingsNote, false)
    }
    return (
      PolishSetupSurfaceCopy.engineName(provider, egOneSize: egOneSize),
      String(
        localized: "Cleans it into readable text.",
        comment:
          "Transcribe a File, Review step: the cleanup engine's card in the processing path."),
      true
    )
  }

  /// #5442: whether the Review card wears the "Recommended" badge. The provider must be the advised
  /// one, and an EG-1 card named by a size is advised only when that size is the advised size, so
  /// "EG-1 Micro Recommended" never appears beside an advice of Mini. Other providers have no size.
  static func reviewShowsRecommended(
    provider: LLMProvider, recommendedProvider: LLMProvider,
    egOneSize: EGOneSize?, recommendedEGOneSize: EGOneSize
  ) -> Bool {
    guard provider == recommendedProvider else { return false }
    return provider != .egOne || egOneSize == recommendedEGOneSize
  }

  /// WHERE a polisher runs. Exhaustive over the provider, so a seventh cannot be silently
  /// blank on the screen that confirms what is about to happen to a recording.
  ///
  /// **This replaced `availability(_:)`, a FIXED SETUP mapping the Review row was using to
  /// answer a LOCATION question.** It read "Needs a key" on the confirmation screen of a
  /// user who had saved one, and "Needs the app" for a working Ollama. Setup state now
  /// comes from `FileImportPolishGate`, which reads the live coordinators; location comes
  /// from here, and for Ollama only the remoteness lookup can answer it, because the daemon
  /// proxies some models to its own servers. Found by Codex.
  ///
  /// Static and taking remoteness as an argument so the answer is testable without a
  /// running app: this sentence is a privacy claim.
  static func polisherLocation(_ provider: LLMProvider, ollamaModelIsRemote: Bool?) -> String {
    switch provider {
    case .egOne, .egM, .s1Mini, .appleIntelligence: return Self.thisMac
    case .openAI, .gemini, .claude: return provider.displayName
    case .ollama:
      switch ollamaModelIsRemote {
      case .some(true):
        return String(
          localized: "Ollama's servers",
          comment: "Transcribe a File, Review step: where the cleanup runs.")
      case .some(false): return Self.thisMac
      case nil:
        return String(
          localized: "Location not checked",
          comment: "Transcribe a File, Review step: where the cleanup runs is not known yet.")
      }
    case .none:
      return String(
        localized: "No cleanup",
        comment: "Transcribe a File, Review step: no cleanup engine was chosen.")
    }
  }

  static var thisMac: String {
    String(
      localized: "This Mac",
      comment: "Transcribe a File, Review step: the cleanup runs on this Mac.")
  }

  private var selectedPolish: PolishChoice? {
    Self.polishChoices.first { $0.provider == settings.effectiveFileImportLLMProvider }
  }

  // MARK: - 4. Review

  private var visibleRejection: FileImportCoordinator.FileImportRejection? {
    guard case .rejected(let reason) = coordinator.state else { return nil }
    if reason == .engineRequiresExplicitRetry {
      // Only a run on dictation's own engine meets this refusal, and only Parakeet's.
      guard coordinator.fileSpeech.model == .parakeet else { return nil }
      if let modelDelivery, modelDelivery.parakeetAutomaticLoadStopPoint == nil { return nil }
    }
    return reason
  }

  @ViewBuilder
  private var reviewStep: some View {
    stepHeading(
      String(localized: "Review and start", comment: "Transcribe a File, Review step: heading."))
    if let reason = visibleRejection {
      InsetNotice(
        verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle", tint: .orange
      )
    }
    // #5523: one container decides two columns or one from the cards' own measured widths.
    // The cards are declared in reading order (file, processing path, dictation notice,
    // actions), so VoiceOver and keyboard focus reach what will run before Start in both
    // layouts. `Group` hands the layout its children one by one.
    ReviewColumnsLayout {
      Group {
        BrandedSection(header: "SELECTED FILE") {
          VStack(alignment: .leading, spacing: 12) {
            if let file = coordinator.file {
              HStack(alignment: .top, spacing: 14) {
                SettingsRowIcon(systemName: "waveform")
                VStack(alignment: .leading, spacing: 4) {
                  Text(file.name).font(.stRowTitle)
                  Text(file.detailLine).foregroundStyle(Color.stTextSecondary)
                }
                Spacer(minLength: 0)
              }
              check(
                String(
                  localized: "Audio found",
                  comment: "Transcribe a File: a check under the chosen file."))
              check(
                coordinator.readyInText(
                  model: coordinator.fileSpeech.model, polishing: estimatePolishes))
              if file.isSharedMediaCopy {
                Text(
                  "History keeps the transcript. To play the recording there, locate the original."
                )
                .font(.stHelper)
                .foregroundStyle(Color.stTextSecondary)
              }
            }
          }
          .padding(.horizontal, SettingsLayout.rowPaddingH)
          .padding(.vertical, SettingsLayout.rowPaddingV)
        }
        processingPath
        // The founder's lock decision, said BEFORE the user commits rather than
        // discovered when their keybind stops working.
        InsetNotice(
          verbatim: coordinator.dictationPauseText(
            model: coordinator.fileSpeech.model, polishing: estimatePolishes),
          systemImage: "mic.slash", tint: .orange)
        // The words change with what the action IS. After a refusal the file is
        // still read and still in memory, so this is a retry, not a fresh start.
        //
        // #2772 finding 7a, SECOND door. Review re-checks the selected polisher for BOTH a
        // first run and a re-polish, because setup can change after Continue was pressed:
        // `FileImportCoordinator.canGo` lets any step be reached from the bar once a
        // document exists, and a user can also sit on this step, clear the key on the AI
        // Polish page, and come back to a Start button that is still enabled. Explicitly
        // choosing no cleanup passes the same gate.
        //
        // A first version scoped this to the re-polish case, reasoning that the only way to
        // reach Review without a document is the gated Continue. That is true at the moment
        // of ARRIVAL and says nothing about the moment of PRESSING. Found by Codex, which
        // also named `retry()` as reaching `start()` with no second check.
        //
        // The guard is in the closure as well as on the button, because a disabled button is
        // a presentation and this is an admission.
        actionRow(
          note: polishReadiness.footer
            ?? (coordinator.canRetry
              ? String(
                localized: "Your file is still here. Nothing needs reading again.",
                comment:
                  "Transcribe a File, Review step: the note beside Try again after a refusal.")
              : (coordinator.rawTranscript.isEmpty
                ? String(
                  localized: "Nothing has run yet.",
                  comment: "Transcribe a File, Review step: the note beside Start transcription.")
                : String(
                  localized: "Already transcribed. Only the cleanup runs again.",
                  comment: "Transcribe a File, Review step: the note beside Clean it again."))),
          forwardTitle: coordinator.canRetry
            && coordinator.state != .rejected(.engineRequiresExplicitRetry)
            ? String(
              localized: "Try again",
              comment: "Transcribe a File, Review step: button that retries after a refusal.")
            : (coordinator.rawTranscript.isEmpty
              ? String(
                localized: "Start transcription",
                comment: "Transcribe a File, Review step: button that starts the run.")
              : String(
                localized: "Clean it again",
                comment: "Transcribe a File, Review step: button that runs only the cleanup again.")),
          forwardEnabled: polishReadiness.isReady,
          forward: {
            guard polishReadiness.isReady else { return }
            if coordinator.canRetry { coordinator.retry() } else { coordinator.advance() }
          })
      }
    }
  }

  /// The model this file runs on (or ran on), and its language, for the processing path.
  private var pathSpeech: FileSpeechChoice { coordinator.runSpeech ?? coordinator.fileSpeech }

  /// The two engines this run will use, stacked in the order they run with an
  /// arrow between them. It answers "what is about to happen to my recording" in
  /// one glance.
  private var processingPath: some View {
    let speech = pathSpeech
    let row = fileModelFacts.row(speech.model)
    return VStack(alignment: .leading, spacing: 8) {
      Text("YOUR PROCESSING PATH")
        .font(.stSectionHeader).tracking(0.6).foregroundStyle(Color.stAccent)
      pathCard(
        mark: {
          Image(systemName: row.icon)
            .foregroundStyle(Color.stAccent)
        },
        title: row.name,
        recommended: false,
        blurb: String(
          localized: "Writes down what was said.",
          comment:
            "Transcribe a File, Review step: the transcription engine's card in the processing path."
        ),
        rows: [],
        note: TranscribeFileModelStep.languageLine(speech))
      Image(systemName: "arrow.down")
        .foregroundStyle(Color.stTextSecondary)
        .frame(maxWidth: .infinity)
      // **Named from the PROVIDER, not from the tile list.** `polishChoices`
      // renders six tiles and S1-mini is not one of them, so a user who had
      // selected it in AI Polish was told "No polish" on the one screen that
      // exists to confirm what is about to happen — while the freeze kept
      // S1-mini and the runner ran it. A hand-written list of what to DISPLAY
      // cannot answer a question about what will RUN. Found by Codex.
      let reviewProvider = settings.effectiveFileImportLLMProvider
      // #5442: Review shows what the NEXT run will use: the same lookup Start freezes.
      let reviewEGOneSize = settings.polishModelID(for: reviewProvider).size
      let reviewCopy = Self.reviewPolishCopy(reviewProvider, egOneSize: reviewEGOneSize)
      pathCard(
        // #2772 finding 6: the real brand mark here too. `ProviderLogoTile` covers every
        // provider including the ones the six-tile grid does not render, which is the same
        // reason the title and the "Runs on" row are derived from the provider.
        mark: {
          ProviderLogoTile(
            provider: settings.effectiveFileImportLLMProvider, size: 22, isSelected: false)
        },
        title: reviewCopy.title,
        recommended: Self.reviewShowsRecommended(
          provider: reviewProvider, recommendedProvider: recommendedPolishProvider,
          egOneSize: reviewEGOneSize,
          recommendedEGOneSize: SetupAdvice.recommendedEGOneSize(languageMode: settings.languageMode)),
        blurb: reviewCopy.blurb,
        rows: reviewCopy.showsLocation ? [(Self.specRunsOn, selectedPolisherLocation)] : [])
    }
  }

  /// `mark` rather than an SF Symbol name, because the two cards no longer draw the same
  /// KIND of thing: the transcription engine has no brand mark of its own and the polisher
  /// does (#2772 chunk 3).
  /// WHERE the chosen polisher runs, for the row that asks exactly that.
  ///
  /// This row used `availability(_:)`, a fixed setup mapping, so it read "Needs a key" on
  /// the confirmation screen of a user who had saved one, and "Needs the app" for a working
  /// Ollama. Setup state and location are different questions, and the one owner that can
  /// answer location for Ollama is the remoteness lookup, because the daemon proxies some
  /// models to its own servers. Found by Codex.
  private var selectedPolisherLocation: String {
    Self.polisherLocation(
      settings.effectiveFileImportLLMProvider,
      ollamaModelIsRemote: coordinator.polishOllamaLocalityNow())
  }

  private func pathCard(
    @ViewBuilder mark: () -> some View,
    title: String, recommended: Bool, blurb: String, rows: [(String, String)],
    note: String? = nil
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        mark()
        Text(title).font(.stRowLabel)
        if recommended { Self.wizardBadge(Self.recommendedBadge) }
        Spacer(minLength: 0)
      }
      Text(blurb).foregroundStyle(Color.stTextSecondary)
      ForEach(rows, id: \.0) { row in
        Divider()
        Text(row.0).foregroundStyle(Color.stTextSecondary)
        Text(row.1).font(.stRowLabel)
      }
      if let note {
        Divider()
        Text(verbatim: note).foregroundStyle(Color.stTextSecondary)
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg))
    )
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).strokeBorder(Color.stDivider))
  }

  // MARK: - 5. Working

  @ViewBuilder
  private var workingStep: some View {
    stepHeading(
      String(
        localized: "Working on your transcript",
        comment: "Transcribe a File, Working step: heading."))
    // #2817: ONE card and nothing else (founder, 2026-09-13: hide the work). The finished
    // parts, the raw queue and the live document that used to grow under this card are gone:
    // on a two-hour file the page grew by 500 words each time a part landed and the user read
    // their meeting twice. The transcript appears once, at Done. The step name, the bar and
    // the time left are the only things that change; the lips move so the page is visibly
    // alive between sections (finding 3). No separate speaker line either (founder,
    // 2026-09-13: the bar plus a "Finding speakers" spinner read as two jobs): the speaker
    // step is one of the card's own steps, and Stop cancels it with the rest.
    if let model = WorkingStepModel.make(
      state: coordinator.state, phase: coordinator.phase,
      speakerStepState: coordinator.speakerStepState,
      transcribingFraction: coordinator.transcribingFraction,
      fileSeconds: coordinator.file?.seconds ?? 0,
      reportsProgress: pathSpeech.model.reportsTranscriptionProgress)
    {
      BrandedSection {
        TranscribeFileWorkingCard(
          model: model,
          remainingText: remainingText(for: model),
          stepStartedAt: coordinator.stepStartedAt,
          onStop: { coordinator.stop() }
        )
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
      // Each step has its own pace (#2918): the transcribing row lands audio seconds, the
      // cleaning row lands sections. The pace starts over when the active step changes and
      // when the document does (a re-polish restarts the numbering).
      .onChange(of: coordinator.generation, initial: true) { _, _ in pace = SectionPace() }
      .onChange(of: model.active?.kind, initial: true) { _, kind in
        pace = SectionPace(minimumLandings: kind == .transcribing ? 3 : 1)
      }
      .onChange(of: paceUnits(for: model), initial: true) { _, units in
        if let units { pace.observe(sectionsDone: units, at: Date()) }
      }
      // #2918 (founder, 23:16): the rest of the page is the run's own numbers, never its
      // words: the file summary, then the live counts as the run learns them.
      TranscribeFileWorkingPage(model: workingPageModel)
    }
  }

  /// #5442: the EG-1 size the Working page names: the run's FROZEN size once a run exists (nil when
  /// it froze none, which reads as plain "EG-1", never the live preference), the live one before.
  private var workingEGOneSize: EGOneSize? {
    if let frozen = coordinator.runConfiguration { return frozen.localPolishModel?.size }
    return settings.polishModelID(for: settings.effectiveFileImportLLMProvider).size
  }

  /// The page below the step card, from values the coordinator already holds.
  private var workingPageModel: WorkingPageModel {
    var sectionsDone: Int?
    var sectionsTotal: Int?
    if case .polishing(let done, let total) = coordinator.state, total > 0 {
      sectionsDone = done
      sectionsTotal = total
    }
    // #5414: the file's own model: the run's once it froze, else the one Review showed.
    let model = pathSpeech.model
    return WorkingPageModel.make(
      fileName: coordinator.file?.name ?? "",
      fileSeconds: coordinator.file?.seconds ?? 0,
      model: model,
      polisher: coordinator.runConfiguration?.polishProvider
        ?? settings.effectiveFileImportLLMProvider,
      polisherEGOneSize: workingEGOneSize,
      // The estimate is per engine since #2927; the Working page's is for the engine it names.
      estimate: coordinator.estimateText(model: model, polishing: estimatePolishes),
      transcribingFraction: coordinator.transcribingFraction,
      transcriptLanded: coordinator.hasDocument,
      speakersFound: coordinator.speakersFoundForDisplay,
      sectionsDone: sectionsDone, sectionsTotal: sectionsTotal,
      words: coordinator.hasDocument ? coordinator.wordCount : nil)
  }

  /// What the active row has landed, in its own unit: sections cleaned, or audio seconds
  /// transcribed. Nil when the row has no honest number.
  private func paceUnits(for model: WorkingStepModel) -> Int? {
    guard let row = model.active, let fraction = row.fraction else { return nil }
    switch row.kind {
    case .cleaning:
      if case .polishing(let done, _) = coordinator.state { return done }
      return nil
    case .transcribing:
      guard let seconds = coordinator.file?.seconds, seconds > 0 else { return nil }
      return Int(fraction * seconds)
    case .findingSpeakers:
      return nil
    }
  }

  /// "about 3 minutes left" for the active row once its pace has enough landings; nil before.
  private func remainingText(for model: WorkingStepModel) -> String? {
    // #5414: a model with no progress says how long it usually takes for this file instead.
    if let row = model.active, row.countsTime {
      return coordinator.usualTranscriptionText(model: pathSpeech.model)
    }
    guard let row = model.active, let units = paceUnits(for: model) else { return nil }
    switch row.kind {
    case .cleaning:
      guard case .polishing(_, let total) = coordinator.state else { return nil }
      return pace.remainingText(sectionsDone: units, sectionsTotal: total)
    case .transcribing:
      guard let seconds = coordinator.file?.seconds else { return nil }
      return pace.remainingText(sectionsDone: units, sectionsTotal: Int(seconds))
    case .findingSpeakers:
      return nil
    }
  }

  /// The document on Done (#2817: the transcript appears once, here; Working shows only its
  /// card). When there are real turns to show (#2811, phase 4 of #2807) `TurnDocumentView`
  /// draws them; for any document with nothing turn-shaped it falls back to the wizard's own
  /// rendering below — "a solo memo looks exactly like today" (plan §2.1).
  private var doneDocument: some View {
    VStack(alignment: .leading, spacing: 14) {
      TurnDocumentView(
        turns: renderedTurns,
        onRename: { id, name in await coordinator.renameSpeaker(id: id, name: name) },
        onRenameCancelled: { coordinator.noteRenameCancelled() },
        onTurnsDisplayed: { coordinator.noteTurnsDisplayed() },
        fallback: { legacyTranscriptContent }
      )
      .task(
        id: FileImportCoordinator.TurnDiffRequest(
          input: coordinator.turnDiffInput, markedUp: coordinator.documentView == .markedUp)
      ) {
        guard coordinator.documentView == .markedUp else { return }
        await coordinator.prepareTurnDiffs()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, 14)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg)))
  }

  /// `TurnDocumentView`'s `diffLookup` reads whatever `prepareTurnDiffs` has cached so far —
  /// `nil` for a turn not yet diffed falls back to that turn's cleaned text (chunk-1's own
  /// contract), never blocking. `coordinator.turnDiffs` is read exactly ONCE here, outside
  /// the closure `render` calls once per turn (found by chunk review): that getter validates
  /// its cache against a freshly-rebuilt `turnDiffInput`, which itself re-slices every turn's
  /// text — calling it per-turn made the whole render pass quadratic in turn count despite the
  /// diffs themselves being cached.
  private var renderedTurns: [TranscriptDocumentPresenter.RenderedTurn]? {
    let diffs = coordinator.turnDiffs
    return TranscriptDocumentPresenter.render(
      turns: coordinator.turns, rawText: coordinator.rawTranscript,
      speakerNames: coordinator.speakerNames, mode: coordinator.documentView,
      timesOn: coordinator.timesOn,
      // Finished, stopped or refused, with no speaker pass still writing or aligning: the
      // same question History asks (`isSettlingTurns`). While the turn text is still being
      // settled, a turn without its words yet is not "unpolished", it is next.
      documentFinished: !coordinator.isSettlingTurns,
      diffLookup: { turn in diffs?[turn.id] })
  }

  /// The wizard's own plain-text rendering — `TurnDocumentView`'s fallback for `turns == nil`.
  /// Done only since #2817; the Working step no longer draws any words.
  @ViewBuilder
  private var legacyTranscriptContent: some View {
    ForEach(
      coordinator.screenShowsRawWords || coordinator.documentView == .markedUp
        ? [] : coordinator.parts
    ) { part in
      VStack(alignment: .leading, spacing: 4) {
        Text(part.text)
          .lineSpacing(6)
          .foregroundStyle(Color.stTextBody)
          .textSelection(.enabled)
        // Only a FAILED polish is marked. A document the user chose not to
        // have polished is not a document with fourteen problems in it.
        if part.isUnpolished {
          Text("This passage could not be cleaned up. These are the raw words.")
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
        }
      }
    }
    // The marked-up view (#2773): the original words with the cleanup on them, and the
    // counts that are the point. One attributed `Text` PER PASSAGE in a lazy stack (#2817
    // item 5), the shape the turn view already has, so the passages read as paragraphs
    // like the Cleaned view's and only the visible ones are laid out. Measured on the
    // 8,352-word solo memo (PR #2817 items 4+5): main-thread time during a 5 s scroll did
    // not change against the one-text version; the two-hour case was not reproducible.
    // The legend reads the fold; the passages come from the same worker, so the two
    // cannot disagree.
    if coordinator.documentView == .markedUp, !coordinator.parts.isEmpty {
      Group {
        if let markedUp = coordinator.markedUp, let passages = coordinator.markedUpPassages {
          LazyVStack(alignment: .leading, spacing: 12) {
            Text(markedUp.legend)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .accessibilityLabel("Cleanup summary: \(markedUp.legend)")
            ForEach(Array(passages.enumerated()), id: \.offset) { _, passage in
              MarkedUpPassageText(segments: passage.segments)
                .lineSpacing(6)
            }
          }
        } else {
          ProgressView("Comparing words")
            .controlSize(.small)
        }
      }
      .task(id: coordinator.markedUpInput) { await coordinator.prepareMarkedUp() }
    }
    // The "Original" view and the empty-document floor.
    if coordinator.screenShowsRawWords, !coordinator.rawTranscript.isEmpty {
      Text(coordinator.rawTranscript)
        .lineSpacing(6)
        .foregroundStyle(Color.stTextSecondary)
        .textSelection(.enabled)
    }
  }

  // MARK: - 6. Done

  /// #4353 D9: the document notice's words, from the reviewed chunk 3 copy, naming the
  /// provider and model the run used (frozen in the part outcome), never the live selection.
  static func cloudSetupSentence(_ setup: CloudPolishSetupOutcome) -> String {
    switch setup {
    case .noModelChosen(let provider): return PolishSetupSurfaceCopy.chooseModelTitle(provider)
    case .modelUnavailable(let provider, let model):
      return PolishSetupSurfaceCopy.modelNoLongerWorksNotice(model, provider: provider)
    }
  }

  /// Everything above the document on Done: heading, notices, the header card and the view
  /// switch. Fixed on screen; `doneLayout` puts the document's own `ScrollView` under it.
  @ViewBuilder
  private var doneFixedTop: some View {
    stepHeading(
      coordinator.state == .stopped
        ? String(
          localized: "Stopped",
          comment: "Transcribe a File, Done step: heading after the user stopped the run.")
        : (coordinator.nothingSavedToHistory
          ? String(
            localized: "Transcript not saved to History",
            comment: "Transcribe a File, Done step: heading when the History save failed.")
          : String(
            localized: "Your transcript is ready", comment: "Transcribe a File, Done step: heading.")))
    // A refusal raised while a document exists lands HERE rather than on Upload,
    // because Upload's only offer is choosing another file, which clears it. The
    // sentence sits above the words it did not touch.
    if let reason = visibleRejection {
      InsetNotice(
        verbatim: Self.sentence(for: reason), systemImage: "exclamationmark.triangle", tint: .orange
      )
    }
    // #2772 finding 11, the failure half. The approved plan's table says a failed History
    // write must STOP before polish and show the raw words with Copy and Retry, and must
    // never claim "Saved to History". The words are on screen and only on screen, so this
    // says the actionable thing rather than the diagnostic one.
    // The coordinator owns the WORDING, because it is the only thing that knows whether the
    // original words are safe or whether nothing was saved at all. A single sentence for both
    // would alarm the first user and under-warn the second. Found by Codex.
    if let notice = coordinator.historySaveNotice {
      if coordinator.nothingSavedToHistory, coordinator.canGo(to: .review) {
        // Go to Review only navigates: no retry, no cleanup, no cloud call. Copy, Save and
        // Share stay in the row below.
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          InsetNotice(verbatim: notice, systemImage: "exclamationmark.triangle", tint: .orange)
          Button(
            String(
              localized: "Go to Review",
              comment: "Transcribe a File, Done step: opens the Review step for an unsaved transcript.")
          ) {
            // Navigation only: no retry, cleanup or cloud call.
            coordinator.jump(to: .review)
          }
          .buttonStyle(.plain)
          .foregroundStyle(Color.stAccent)
        }
      } else {
        InsetNotice(verbatim: notice, systemImage: "exclamationmark.triangle", tint: .orange)
      }
    }
    // #4353 D9: one notice for the whole document when its cloud polish had no model, or the
    // chosen model no longer works. It sits above both presentations (speaker turns and plain
    // text). The button goes back to the Polish step with the import's model menu open; it
    // changes no setting and runs nothing until the person picks and starts again.
    if let setup = coordinator.cloudSetupNotice {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        InsetNotice(
          verbatim: Self.cloudSetupSentence(setup), systemImage: "exclamationmark.triangle",
          tint: .orange)
        Button(PolishSetupSurfaceCopy.selectNewCloudModel) {
          navigation?.requestModelMenu(on: .fileImport)
          coordinator.choosePolisherAgain()
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.stAccent)
      }
    }
    // Background speaker work outlives the visible Working step (#2811 §3 Design correction)
    // and Done has no other Stop, so this one line carries its own. ONE line, saying what is
    // happening ("Finding speakers", then "Cleaning speaker turns: 120 of 372"); the count
    // is what a 48-minute file needs (founder UAT, 2026-09-13).
    if let label = coordinator.speakerStatusLabel {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(label).foregroundStyle(Color.stTextSecondary)
        Spacer(minLength: 12)
        wizardSecondary(
          String(
            localized: "Stop",
            comment:
              "Transcribe a File, Done step: button that stops the speaker labelling still running."
          )
        ) {
          coordinator.stop()
        }
      }
    }
    // Two distinct stored outcomes (found by chunk review), each with its own honestly-scoped
    // wording (#2811 §3e: neither may imply a retry will fix a cause it cannot, such as
    // #2838's CJK/space-free-script gap) — collapsing them into one message is exactly the
    // "success transitions straight to a silently-unresolved state" gap §3 Design warns about.
    switch coordinator.speakerNoticeReason {
    case .none:
      EmptyView()
    case .failed:
      // Not "couldn't find distinct speakers": `.failed(.noWordTimings)` is reached when the
      // analyzer DID find several and the word timings could not bind them (a space-free
      // script, #2838), so that wording was false for one of this case's own reasons (found
      // by second-pass review). This is true for every stored failure reason.
      InsetNotice(
        text: "Couldn't add speaker labels to this recording.",
        systemImage: "person.crop.circle.badge.questionmark", tint: .orange)
      // Absent, not inert, when a retry could only reach the same failure (no usable word
      // timings): offering it would promise what the retry cannot deliver (§3e).
      if coordinator.canRetrySpeakerAnalysis {
        wizardSecondary(
          String(
            localized: "Try again",
            comment: "Transcribe a File, Done step: button that retries speaker labelling.")
        ) {
          coordinator.retrySpeakerAnalysis()
        }
      }
    case .unresolved:
      InsetNotice(
        text: "Speaker detection didn't finish for this recording.",
        systemImage: "person.crop.circle.badge.questionmark", tint: .orange)
      if coordinator.canRetrySpeakerAnalysis {
        wizardSecondary(
          String(
            localized: "Try again",
            comment: "Transcribe a File, Done step: button that retries speaker labelling.")
        ) {
          coordinator.retrySpeakerAnalysis()
        }
      }
    }
    // ONE row, which is finding 12. Founder, on the shipped two-row version: "You see how
    // cleaned up by EG-1 is on the wrong line and looks unpolished?" The prototype puts the
    // title on the left and a right-aligned run of chips after it, the polisher among them.
    //
    // **`ViewThatFits`, not a `Spacer` inside `WrappingHStack`.** That layout measures each
    // child against the full width and places them in sequence; it never distributes leftover
    // space, so a `Spacer` there does not right-align anything and can take a whole line to
    // itself. A real `HStack` when the row fits, a stacked layout when it does not. Found by
    // Codex.
    BrandedSection {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 12) {
          doneTitle.fixedSize(horizontal: true, vertical: false)
          Spacer(minLength: 12)
          doneMetadata.fixedSize(horizontal: true, vertical: false)
        }
        VStack(alignment: .leading, spacing: 10) {
          doneTitle
          doneMetadata.frame(maxWidth: .infinity, alignment: .trailing)
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
    }
    documentControls
  }

  /// The view switch on its own row directly above the document, at the regular control
  /// size (#2817 item 6). It was a small control among the header chips, where a caption-size
  /// segmented control read as one more chip rather than as the control that changes what the
  /// whole document shows. The Timestamps switch rides with it because it is the other control
  /// that changes the document; the chips stay chips.
  ///
  /// Each control keeps the gate it had in the chip run: the picker needs parts (it chooses
  /// between cleaned and original words), the switch needs turns (it shows their times). A
  /// labeled document can have turns and no parts, when the polisher never started or a
  /// Stop landed before the first section; the switch stays offered there. Found by the cloud
  /// review of PR #2908.
  ///
  /// One row while the picker and the switch fit side by side, the switch under the picker when
  /// they do not (German and Spanish at the 750 point minimum, #5528), the same choice
  /// `HistoryDocumentHeader` makes for its view row.
  @ViewBuilder
  private var documentControls: some View {
    if !coordinator.parts.isEmpty || coordinator.turns != nil {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          documentViewPicker
          Spacer(minLength: 12)
          timestampsSwitch
        }
        VStack(alignment: .leading, spacing: 8) {
          documentViewPicker
          timestampsSwitch
        }
      }
    }
  }

  // The page promises the untouched words are kept. This is where the user reads them,
  // and Copy, Save and Share follow Cleaned and Original; Marked up exports Cleaned.
  // Three states want one picker rather than two links (#2773).
  @ViewBuilder
  private var documentViewPicker: some View {
    if !coordinator.parts.isEmpty {
      Picker(
        "View",
        selection: Binding(
          get: { coordinator.documentView }, set: { coordinator.documentView = $0 })
      ) {
        Text("Cleaned").tag(FileImportCoordinator.DocumentView.cleaned)
        Text("Marked up").tag(FileImportCoordinator.DocumentView.markedUp)
        Text("Original").tag(FileImportCoordinator.DocumentView.original)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .controlSize(.regular)
      .accessibilityLabel("Which words to show")
    }
  }

  // Timestamps on/off (#2811 §2.1) — only meaningful once there are turns to time. The same
  // word History uses; `fixedSize` lets the row above report its true width (#5528).
  @ViewBuilder
  private var timestampsSwitch: some View {
    if coordinator.turns != nil {
      Toggle(
        isOn: Binding(get: { coordinator.timesOn }, set: { coordinator.timesOn = $0 })
      ) {
        Text(
          "Timestamps",
          comment: "History transcript and meeting pages: shows or hides each turn's start time.")
      }
      .controlSize(.regular)
      .toggleStyle(.switch)
      .fixedSize()
    }
  }

  /// "Dictation still uses Parakeet Ultra.", only when this file ran on another model.
  private var doneDictationLine: String? {
    guard let run = coordinator.runSpeech else { return nil }
    let dictation = coordinator.dictationModelNow
    guard run.model != dictation else { return nil }
    return TranscribeFileModelStep.dictationStillUses(fileModelFacts.name(dictation))
  }

  /// How the Done buttons are drawn. `spread` and `wrapped` are the full action box (the last
  /// button at the far edge, or wrapping). `slim` is the short window's pinned row: Copy,
  /// Save as and Share with their words (New transcription scrolls after the transcript).
  /// `slimIcons` is the same row when the words do not fit one row (a longer language): only
  /// Copy keeps its words.
  enum DoneButtonStyle { case spread, wrapped, slim, slimIcons }

  /// An icon-only button face for Save as and Share in the slim row's fallback. The words stay the accessibility name and the
  /// tooltip, so nothing is lost to VoiceOver or the pointer.
  private func doneIconLabel(_ image: String, title: String, chevron: Bool = false, enabled: Bool)
    -> some View
  {
    HStack(spacing: 4) {
      Image(systemName: image)
      if chevron { Image(systemName: "chevron.down") }
    }
    .fontWeight(.semibold)
    .modifier(
      EnviousButtonFace(
        emphasis: .quiet, shape: .roundedRect, size: .medium, paintsEnabled: enabled)
    )
    .accessibilityLabel(title)
    .help(title)
  }

  /// Copy, Save as and Share, plus New transcription in the full action box, in the given style.
  @ViewBuilder
  private func doneButtons(style: DoneButtonStyle) -> some View {
    // **Offered only when there is something to hand over.** Stopping before
    // the first words arrive lands on this step with an empty document, and
    // Copy would then CLEAR the user's clipboard while Save wrote an empty
    // file — both of which destroy something the user had, to give them
    // nothing. Found enumerating (step, state) rather than by review.
    // No trailing arrow on any of these: the arrow means "this moves you forward a
    // step", and copying, saving and starting over do not. Titles relabel while Marked
    // up is showing, disclosing that Copy/Save/Share hand over the CLEANED text instead
    // (#2811 §2.1, generalized from the founder's existing export-substitution rule).
    // Copied for two seconds after a press, then the label again (item 8). The revert
    // is a task keyed on the press time, so a second press restarts the clock and
    // leaving the step cancels it; New transcription clears it with the generation.
    let copy = TranscribeFileExport.copyButtonPresentation(
      label: coordinator.exportButtonLabels.copy, copiedAt: copiedAt, now: Date())
    wizardPrimary(
      copy.title, isEnabled: coordinator.hasDocument,
      systemImage: copy.systemImage, showsArrow: false,
      action: {
        TranscribeFileExport.copy(coordinator.exportText)
        coordinator.noteCopyPressed()
        copiedAt = Date()
      }
    )
    .task(id: copiedAt) {
      guard copiedAt != nil else { return }
      try? await Task.sleep(for: .seconds(TranscribeFileExport.copiedHoldSeconds))
      guard !Task.isCancelled else { return }
      copiedAt = nil
    }
    .onChange(of: coordinator.generation) { _, _ in copiedAt = nil }
    let savePlainText = {
      guard activePickerTask == nil else { return }
      let originatingGeneration = coordinator.generation
      let originatingPresentation = coordinator.wizardPresentationGeneration
      activePickerTask = Task { @MainActor in
        defer { activePickerTask = nil }
        let outcome = await TranscribeFileExport.save(
          suggestedName: coordinator.file?.name,
          isEligible: {
            coordinator.generation == originatingGeneration
              && coordinator.wizardPresentationGeneration == originatingPresentation
          },
          text: { coordinator.exportText }
        )
        guard !Task.isCancelled,
          coordinator.generation == originatingGeneration,
          coordinator.wizardPresentationGeneration == originatingPresentation
        else { return }
        switch outcome {
        case .saved(let fileName): coordinator.noteSaveSucceeded(fileName: fileName)
        case .failed(let error): coordinator.noteSaveFailed(error)
        case nil: break
        }
      }
    }
    let subtitleCapKey = coordinator.subtitleCapabilitiesCacheKey
    let subtitleCaps =
      cachedSubtitleCaps?.key == subtitleCapKey
      ? cachedSubtitleCaps!.capabilities : .unavailable
    let showOriginalSubtitleHint =
      cachedSubtitleCaps?.key == subtitleCapKey
      && (cachedSubtitleCaps?.originalFallbackAvailable ?? false)
    Menu {
      Button(
        String(
          localized: "Plain text (.txt)…",
          comment: "Transcribe a File, Save menu: saves the transcript as a plain text file."
        ),
        action: savePlainText)
      Divider()
      Button(
        String(
          localized: "SRT (.srt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in SRT format."
        )
      ) {
        TranscribeFileExport.saveSubtitles(
          coordinator: coordinator, format: .srt, capabilities: subtitleCaps)
      }
      .disabled(!subtitleCaps.canExport)
      Button(
        String(
          localized: "WebVTT (.vtt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in WebVTT format."
        )
      ) {
        TranscribeFileExport.saveSubtitles(
          coordinator: coordinator, format: .vtt, capabilities: subtitleCaps)
      }
      .disabled(!subtitleCaps.canExport)
      if showOriginalSubtitleHint {
        Divider()
        Button(SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage) {}
          .disabled(true)
      }
    } label: {
      if style == .slimIcons {
        doneIconLabel(
          "square.and.arrow.down", title: coordinator.exportButtonLabels.save, chevron: true,
          enabled: coordinator.hasDocument)
      } else {
        EnviousButtonLabel(
          verbatim: coordinator.exportButtonLabels.save,
          size: .medium,
          systemImage: "square.and.arrow.down",
          trailingSystemImage: "chevron.down"
        )
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .medium,
            paintsEnabled: coordinator.hasDocument)
        )
      }
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .fixedSize()
    .disabled(!coordinator.hasDocument)
    // The icon-only row has no visible words, so the control itself carries its name.
    .accessibilityLabel(coordinator.exportButtonLabels.save)
    // #2772 finding 10a: the prototype has FOUR buttons and this one was missing
    // entirely. Anchored to its own frame so the macOS picker points at the button the
    // user pressed rather than at the window corner.
    shareButton(iconOnly: style == .slimIcons)
    // The short window's pinned row ends at Share; New transcription scrolls after the
    // transcript (`doneDictationTail`).
    if style == .spread || style == .wrapped {
      if style == .spread { Spacer(minLength: 12) }
      newTranscriptionButton
    }
  }

  /// New transcription, with its words.
  private var newTranscriptionButton: some View {
    wizardSecondary(
      String(
        localized: "New transcription",
        comment: "Transcribe a File, Done step: button that clears this transcript and starts over."
      ),
      systemImage: "arrow.up"
    ) {
      requestStartOver()
    }
  }

  /// Clears the document, asking first when History does not hold the words on screen.
  private func requestStartOver() {
    if coordinator.startOverDiscardsUnsavedWork {
      confirmingDiscard = true
    } else {
      coordinator.startOver()
    }
  }

  /// What a short window shows after the document: the "Dictation still uses" line when there
  /// is one, then New transcription with its words.
  private var doneDictationTail: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let line = doneDictationLine {
        Text(verbatim: line)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      newTranscriptionButton
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
  }

  /// The action row and the save message: fixed under the document's scroll on Done. `slim` is
  /// the short window's version: the save message above one row of buttons, with the
  /// "Dictation still uses" line moved after the document (`doneDictationTail`).
  @ViewBuilder
  private func doneActions(slim: Bool) -> some View {
    BrandedSection {
      VStack(alignment: .leading, spacing: 8) {
        if slim {
          // Seen where the press happened: a message after a long transcript would be missed.
          if let message = coordinator.saveMessage {
            Text(message)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { doneButtons(style: .slim) }
            HStack(spacing: 10) { doneButtons(style: .slimIcons) }
          }
        } else {
          // #5414: after a file ran on a model dictation does not use, say dictation did not
          // change. Not shown when the file used dictation's own model.
          if let line = doneDictationLine {
            Text(verbatim: line)
              .font(.stHelper)
              .foregroundStyle(Color.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          // One row where it fits, else the buttons wrap: squeezed, their titles broke mid-word.
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { doneButtons(style: .spread) }
            WrappingHStack(spacing: 10) { doneButtons(style: .wrapped) }
          }
        }
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
      .task(id: coordinator.subtitleCapabilitiesCacheKey) {
        let key = coordinator.subtitleCapabilitiesCacheKey
        guard cachedSubtitleCaps?.key != key else { return }
        guard let inputs = coordinator.makeSubtitleCapabilityInputs() else {
          cachedSubtitleCaps = SubtitleCapCache(
            key: key, capabilities: .unavailable, originalFallbackAvailable: false)
          return
        }
        let result = await HistoryDelivery.computeOffMain { () -> (SubtitleCapabilities, Bool) in
          guard !Task.isCancelled else { return (.unavailable, false) }
          let caps = SubtitleExporter.documentCapabilities(
            rawText: inputs.rawText, cleanedText: inputs.cleanedText, turns: inputs.turns,
            speakerNames: inputs.speakerNames, language: inputs.language, sidecar: inputs.sidecar,
            mode: inputs.mode)
          guard !Task.isCancelled else { return (.unavailable, false) }
          let originalFallback =
            !caps.canExport && inputs.mode == .cleaned
            && SubtitleExporter.documentCapabilities(
              rawText: inputs.rawText, cleanedText: nil, turns: inputs.turns,
              speakerNames: inputs.speakerNames, language: inputs.language,
              sidecar: inputs.sidecar, mode: .original
            ).canExport
          return (caps, originalFallback)
        }
        guard !Task.isCancelled else { return }
        cachedSubtitleCaps = SubtitleCapCache(
          key: key, capabilities: result.0, originalFallbackAvailable: result.1)
      }
    }
    // Sits directly under the buttons that produce it, and stays there, because
    // New transcription is one click away and it clears the document.
    if !slim, let message = coordinator.saveMessage {
      Text(message).foregroundStyle(Color.stTextSecondary)
    }
  }

  /// #2772 finding 11: the badge the approved plan named, and it says only what happened.
  ///
  /// **Three states, not two.** Saved is a green outline. NOT saved says so, in the warning
  /// tone, because a user who is about to close the window needs to know the words are only
  /// on this screen. And a run with no words at all shows nothing rather than reassuring
  /// somebody about a document that does not exist.
  @ViewBuilder
  private var savedToHistoryChip: some View {
    if coordinator.hasDocument {
      if coordinator.isSavedToHistory {
        HStack(spacing: 4) {
          Image(systemName: "checkmark.circle")
          Text("Saved to History")
        }
        .font(.stHelper)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(Color.stSuccess)
        .overlay(Capsule().strokeBorder(Color.stSuccess.opacity(0.5)))
      } else {
        HStack(spacing: 4) {
          Image(systemName: "exclamationmark.triangle")
          Text("This version is not saved")
        }
        .font(.stHelper)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(Color.stWarning)
        .overlay(Capsule().strokeBorder(Color.stWarning.opacity(0.5)))
        .help("These words are only on this screen. Copy or save them before you leave.")
      }
    }
  }

  private var doneTitle: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text(documentTitle).font(.system(size: 16, weight: .semibold))
        .lineLimit(1).truncationMode(.middle)
      if let subtitle = documentSubtitle {
        Text(subtitle).font(.stHelper).foregroundStyle(Color.stTextTertiary)
      }
    }
  }

  /// The chips, which wrap among themselves when the row is narrow.
  private var doneMetadata: some View {
    WrappingHStack(spacing: 10) {
      chip(Self.wordCountChip(coordinator.wordCount))
      if let file = coordinator.file {
        chip(FileImportCoordinator.durationText(file.seconds))
      }
      savedToHistoryChip
      speechModelChip
      polishedByChip
    }
  }

  /// #5414: the speech model that wrote THIS document, beside the polisher, so the two engines
  /// read in the order they ran. Drawn as History names it (the waveform and the model's name,
  /// VoiceOver "Speech engine: Cohere Large") in the "Polished by" chip's shape. Without it
  /// the only model on Done was the "Dictation still uses Cohere Small" line, read as the
  /// file's model (live review, 2026-12-17).
  @ViewBuilder
  private var speechModelChip: some View {
    if let name = Self.speechModelName(coordinator) {
      HStack(spacing: DesignSpacing.xs) {
        Image(systemName: "waveform").accessibilityHidden(true)
        Text(verbatim: name)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md).fill(Color.stDivider.opacity(0.35))
      )
      .accessibilityElement(children: .combine)
      .accessibilityLabel(Self.speechModelSpoken(name))
    }
  }

  /// The model's name from the run's frozen choice (`runSpeech`), never the file's list as it
  /// stands now or dictation's model: a pick or a Settings change after the run, and Clean it
  /// again, keep the model that wrote the words. The same names History gives a stored row
  /// (`SpeechModelID.displayName`). Nil before any run, and nil with no words (a Stop before
  /// the first words lands on Done with an empty document), so nothing is claimed.
  static func speechModelName(_ coordinator: FileImportCoordinator) -> String? {
    guard coordinator.hasDocument else { return nil }
    return coordinator.runSpeech?.model.displayName
  }

  /// What VoiceOver reads for the chip: History's own words for the same fact.
  static func speechModelSpoken(_ name: String) -> String {
    String(
      localized: "Speech engine: \(name)",
      comment:
        "History page header, VoiceOver: the speech engine that wrote the words. %@ is its name.")
  }

  /// The polisher, as a CHIP in the same right-hand run rather than on a second line.
  ///
  /// **The provider this document was RUN with**, from the frozen configuration, and named by
  /// `LLMProvider.displayName` so the six names have one owner. Reading the live selection
  /// credited whatever was picked after the run: pick Claude on Change, return to Done, and
  /// unchanged EG-1 output was labelled Claude's. Found by Codex.
  ///
  /// **"Polished by", not "Cleanup engine".** The old wording was chosen so it could not
  /// overrule a passage whose polish failed; that passage carries its own note directly
  /// beneath it, which is closer to the words and says the specific thing. The founder asked
  /// for the prototype's phrasing.
  private var polishedByChip: some View {
    HStack(spacing: 6) {
      Text(polishCredit)
      Button("Change") { coordinator.choosePolisherAgain() }
        .buttonStyle(.plain)
        .foregroundStyle(Color.stAccent)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 4)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.stDivider.opacity(0.35)))
  }

  /// What the chip SAYS, which is what happened rather than what was configured.
  ///
  /// **"Polished by EG-1" is a claim about completed work.** The configured provider is not
  /// evidence of any: a refused History write stops the run before a single part is cleaned,
  /// a Stop can land after one of fourteen, and explicit no-polish would still have credited
  /// an engine. None of those carry a passage-level failure note to qualify the claim,
  /// because no passage failed — none ran. Found by Codex.
  ///
  /// Change stays offered in every case: a document that was not polished is exactly the one
  /// a user wants to re-run.
  private var polishCredit: String {
    Self.polishCredit(
      provider: coordinator.runConfiguration?.polishProvider,
      egOneSize: coordinator.runConfiguration?.localPolishModel?.size,
      anyPartPolished: coordinator.parts.contains(where: \.wasPolished))
  }

  /// The rule behind the chip (#2817 item 4, founder 2026-09-12): "Polished by X" whenever
  /// the polisher ran and any part was polished; the exception lives on the section that
  /// kept its raw words ("Not fully polished" beneath it), never on the chip. No provider,
  /// or the provider `None`, reads "No AI polish"; a provider that polished nothing reads
  /// "No AI polish applied". There is no "Partly polished" any more.
  ///
  /// #5442: an EG-1 credit names the size the run froze ("Polished by EG-1 Mini"); nil, a frozen
  /// size this build did not know, reads plain "EG-1".
  static func polishCredit(
    provider: LLMProvider?, egOneSize: EGOneSize?, anyPartPolished: Bool
  ) -> String {
    guard let provider, provider != LLMProvider.none else {
      return String(
        localized: "No AI polish",
        comment: "Transcribe a File, Done step: chip: no cleanup engine was chosen.")
    }
    guard anyPartPolished else {
      return String(
        localized: "No AI polish applied",
        comment: "Transcribe a File, Done step: chip: the cleanup engine ran but cleaned nothing.")
    }
    return String(
      localized: "Polished by \(PolishSetupSurfaceCopy.engineName(provider, egOneSize: egOneSize))",
      comment: "Transcribe a File, Done step: chip. %@ is the cleanup engine's name.")
  }

  /// A readable name for the finished document, and the date under it.
  ///
  /// #2772 finding 12: the founder asked for "Marketing sync . 4 September 2026" rather than
  /// "import-demo.m4a". A file name is what the FILESYSTEM calls the recording; this screen
  /// is about the meeting. Derived rather than asked for, because asking would be a form on
  /// the screen that exists to hand the words over.
  private var documentTitle: String {
    guard let name = coordinator.file?.name else {
      return String(
        localized: "Transcript",
        comment: "Transcribe a File, Done step: the document title when the file has no name.")
    }
    return TranscribeFileExport.readableTitle(fromFileName: name)
  }

  /// The date this DOCUMENT was made, taken from the History row the run created. `Date()`
  /// described today, so a transcript left open overnight relabelled itself. Found by Codex.
  private var documentSubtitle: String? {
    guard let date = coordinator.documentCreatedAt else { return nil }
    return TranscribeFileExport.documentDateFormatter.string(from: date)
  }

  /// The Done step's word count chip. The English has always said "1 words" for one word;
  /// that exact text is kept as its own entry, so other languages can say it naturally.
  static func wordCountChip(_ count: Int) -> String {
    count == 1
      ? String(
        localized: "1 words",
        comment:
          "Transcribe a File, Done step: chip for a one-word transcript. Translate naturally for one word."
      )
      : String(
        localized: "\(String(count)) words",
        comment: "Transcribe a File, Done step: chip. %@ is the transcript's word count, never 1.")
  }

  private func chip(_ text: String) -> some View {
    Text(text)
      .padding(.horizontal, 10)
      .padding(.vertical, 4)
      .background(RoundedRectangle(cornerRadius: 8).fill(Color.stDivider.opacity(0.35)))
  }

  // MARK: - The footer, which changes with the step

  private var footerGreen: Color { colorScheme == .dark ? .green : .stSuccess }

  private var privacyFooter: some View {
    HStack(spacing: 8) {
      // Light uses the Sunlit-tested green; dark keeps the system green it had before (#5452).
      Image(systemName: "shield").foregroundStyle(footerGreen)
      Text(Self.footerLead(step: coordinator.step))
        .font(.stRowLabel).foregroundStyle(footerGreen)
      Text(
        Self.footerDetail(
          step: coordinator.step, isCloudPolish: isCloudPolish,
          provider: footerProvider)
      )
      .foregroundStyle(Color.stTextSecondary)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 9)
    .frame(minHeight: 52)
    .sunlitBackground(.page, base: .stSidebarBg)
    .overlay(alignment: .top) { Divider() }
  }

  static func footerLead(step: FileImportCoordinator.Step) -> String {
    step == .working
      ? String(
        localized: "Safe to leave this page.",
        comment: "Transcribe a File: the footer while the run works.")
      : String(
        localized: "Secure. Private. Local.", comment: "Transcribe a File: the footer's lead words."
      )
  }

  /// **Computed, never fixed, and after a run it describes THAT run.**
  /// "Your audio and text both stay on this Mac" is false the moment a cloud
  /// polisher is chosen, which the founder caught in the prototype; and reading
  /// the LIVE provider after a run would retrospectively re-describe a finished
  /// document, which cloud review caught in the first build.
  /// #2772 finding 7e: the sentence NAMES the provider. "The provider you chose" is true
  /// and asks the reader to remember which one that was, on the screen whose whole job is
  /// telling them where their words go. The provider is passed in rather than read here so
  /// the Working and Done steps can name the one FROZEN with the run, which is a different
  /// answer from the one selected now.
  ///
  /// **"under your own key" is NOT part of the cloud branch, and that is the point.** The
  /// first version appended it to every cloud sentence, and Ollama reaches the cloud branch
  /// whenever the daemon proxies the selected model to Ollama's own servers — where no key
  /// exists. Found in Live UAT: the footer read "Only the text goes to Ollama, under your
  /// own key" with no key involved anywhere. The clause belongs to the providers that need a
  /// key and only to them; OpenAI can also run on a ChatGPT plan (#5394), so it has no clause.
  static func footerDetail(
    step: FileImportCoordinator.Step, isCloudPolish: Bool, provider: LLMProvider
  ) -> String {
    let providerName = provider.displayName
    // Whole sentences: "under your own key" is never spliced in (#3142).
    let ownKey = Self.usesTheUsersOwnKey(provider)
    let bothStay = String(
      localized: "Your audio and text both stay on this Mac.",
      comment: "Transcribe a File: the footer's privacy sentence: nothing leaves the Mac.")
    switch step {
    case .working:
      // The cloud branch belongs HERE most of all: this is the step during
      // which the text is actually being sent. A line claiming both stay on the
      // Mac would be false at the exact moment it is on screen.
      guard isCloudPolish else { return bothStay }
      return ownKey
        ? String(
          localized:
            "Your audio never leaves this Mac. The text is going to \(providerName), under your own key.",
          comment:
            "Transcribe a File: the footer's privacy sentence, while the run works. %@ is the cloud provider, used with the user's own API key."
        )
        : String(
          localized: "Your audio never leaves this Mac. The text is going to \(providerName).",
          comment:
            "Transcribe a File: the footer's privacy sentence, while the run works. %@ is where the text goes, such as Ollama."
        )
    case .done:
      guard isCloudPolish else {
        return String(
          localized: "Your untouched words are kept beside this one.",
          comment:
            "Transcribe a File: the footer's privacy sentence, after a local run: the original words are kept."
        )
      }
      return ownKey
        ? String(
          localized:
            "Your audio stayed on this Mac. Only the text went to \(providerName), under your own key.",
          comment:
            "Transcribe a File: the footer's privacy sentence, after the run. %@ is the cloud provider, used with the user's own API key."
        )
        : String(
          localized: "Your audio stayed on this Mac. Only the text went to \(providerName).",
          comment:
            "Transcribe a File: the footer's privacy sentence, after the run. %@ is where the text went, such as Ollama."
        )
    case .upload, .transcription, .polish, .review:
      guard isCloudPolish else { return bothStay }
      return ownKey
        ? String(
          localized:
            "Your audio never leaves this Mac. Only the text goes to \(providerName), under your own key.",
          comment:
            "Transcribe a File: the footer's privacy sentence, before the run. %@ is the cloud provider, used with the user's own API key."
        )
        : String(
          localized: "Your audio never leaves this Mac. Only the text goes to \(providerName).",
          comment:
            "Transcribe a File: the footer's privacy sentence, before the run. %@ is where the text will go, such as Ollama."
        )
    }
  }

  /// Whether the user supplies their own credential to this provider.
  ///
  /// Exhaustive, never `default:`, because the sentence it decides is a claim about the
  /// user's own account. Ollama is the case that matters: a hosted Ollama model sends the
  /// text off this Mac with no key of the user's involved.
  static func usesTheUsersOwnKey(_ provider: LLMProvider) -> Bool {
    switch provider {
    case .gemini, .claude: return true
    case .openAI, .ollama, .egOne, .egM, .s1Mini, .appleIntelligence, .none: return false
    }
  }

  /// Which provider the footer names, on the same split as `isCloudPolish`: the FROZEN one
  /// once a run exists, the live one before that. Reading the live selection after a run
  /// would name an engine that never touched those words.
  private var footerProvider: LLMProvider {
    switch coordinator.step {
    case .working, .done:
      if let frozen = coordinator.runConfiguration { return frozen.polishProvider }
    case .upload, .transcription, .polish, .review:
      break
    }
    return settings.effectiveFileImportLLMProvider
  }

  /// #5510: whether a polisher is selected for the estimate: the frozen one on Working and Done,
  /// the live one before Start, the same split as `footerProvider`.
  private var estimatePolishes: Bool { footerProvider != .none }

  /// Whether the text this sentence is ABOUT leaves the Mac.
  ///
  /// **Which run it describes depends on the step.** On Working and Done it
  /// describes THIS document, so it must read the configuration frozen at Start
  /// — a later provider change must not retrospectively re-describe words
  /// already polished. On every earlier step it describes what is ABOUT to
  /// happen, so it must read live settings: after a local run, picking a cloud
  /// polisher on the Polish step left the frozen local configuration on screen
  /// saying the text stays here. Found by Codex.
  private var isCloudPolish: Bool {
    switch coordinator.step {
    case .working, .done:
      if let frozen = coordinator.runConfiguration { return frozen.polishIsCloud }
    case .upload, .transcription, .polish, .review:
      break
    }
    return Self.isCloud(
      settings.effectiveFileImportLLMProvider,
      ollamaModelIsRemote: coordinator.polishOllamaLocalityNow())
  }

  /// Enumerated, never `default:`. A new provider must be classified here
  /// deliberately, because getting it wrong publishes a false privacy claim.
  /// Whether the chosen polisher sends the transcript off this Mac.
  ///
  /// **Ollama is the case the provider name cannot answer.** The daemon proxies
  /// some models to its own servers, which it reports as a non-empty
  /// `remote_host` and `OllamaModelFacts.isRemote` decodes; a user polishing
  /// with one of those is sending their transcript to Ollama's infrastructure
  /// while a provider-only classification tells them it stayed here. The
  /// remoteness is resolved by the same lookup `PipelineSettingsSync` uses and
  /// FROZEN with the run, so a document already polished is never re-described.
  /// Found by Codex.
  /// - Parameter ollamaModelIsRemote: `nil` when the daemon has not been asked.
  ///   **Unknown counts as leaving the Mac**, because the two mistakes are not
  ///   equal: promising local processing for a model Ollama proxies to its own
  ///   servers is a broken privacy promise, while saying the text may be sent
  ///   when it is not is merely cautious. The eviction rule uses the SAME lookup
  ///   with the opposite default on purpose — there an unknown model is evicted,
  ///   because the cost of a needless unload is one local request and the cost
  ///   of skipping a real local model is weights left in memory.
  static func isCloud(_ provider: LLMProvider, ollamaModelIsRemote: Bool?) -> Bool {
    switch provider {
    case .openAI, .gemini, .claude: return true
    case .ollama: return ollamaModelIsRemote ?? true
    case .egOne, .egM, .s1Mini, .appleIntelligence, .none: return false
    }
  }

  /// One honest sentence per refusal. No mechanism, no error codes.
  static func sentence(for reason: FileImportCoordinator.FileImportRejection) -> String {
    switch reason {
    case .cannotRead:
      return String(
        localized: "That file couldn't be opened. Try a different one.",
        comment: "Transcribe a File: why the file was refused.")
    case .noAudio:
      return String(
        localized: "There's no sound in that file.",
        comment: "Transcribe a File: why the file was refused.")
    case .noSpeechFound:
      return String(
        localized: "No speech was found in that file.",
        comment: "Transcribe a File: why the file was refused.")
    case .engineBusy(.dictation):
      return String(
        localized: "A dictation is running. Try again when it finishes.",
        comment: "Transcribe a File: why the file was refused.")
    case .engineBusy(.crashRecovery):
      return String(
        localized: "Finishing an earlier take. Try again in a moment.",
        comment:
          "Transcribe a File: why the file was refused. An interrupted dictation is being recovered."
      )
    case .engineNotInstalled:
      return String(
        localized:
          "That transcription engine isn't downloaded yet. Get it under Settings > Dictation Settings > Engine.",
        comment: "Transcribe a File: why the file was refused.")
    case .engineNotReady:
      return String(
        localized: "The transcription engine didn't start. Try again.",
        comment: "Transcribe a File: why the file was refused.")
    case .engineRequiresExplicitRetry:
      return DictationNarrator.copy(
        for: .modelRequiresExplicitRetry(engineLabel: ASRBackendType.parakeet.displayName))
    case .polisherNotReady:
      return String(
        localized: "The cleanup engine didn't start. Your words are here. Clean it again to retry.",
        comment: "Transcribe a File: why the file was refused. Clean it again is a button.")
    case .engineBusy(.fileImport):
      return String(
        localized: "Another file is being transcribed right now.",
        comment: "Transcribe a File: why the file was refused.")
    // #2787: a dictation ended but its transcription never returned; the engine
    // is not free until the app restarts.
    case .engineBusy(.abandonedDecode):
      return String(
        localized: "The last dictation is still transcribing. Restart the app, then try again.",
        comment: "Transcribe a File: why the file was refused.")
    // #4052: EnviousMeet's transcript is using dictation's engine.
    case .engineBusy(.meeting):
      return String(
        localized: "A meeting is being transcribed. Try again when it finishes.",
        comment:
          "Transcribe a File: why the file was refused. A meeting transcript is using the engine.")
    case .failed:
      return String(
        localized: "The import didn't finish. Select the file again to retry.",
        comment: "Transcribe a File: why the file was refused.")
    }
  }

  // MARK: - Actions

  private func chooseFile() {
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

  /// Hands the document to whatever the user has: Messages, Mail, AirDrop, Notes.
  ///
  /// **`ShareLink` with a custom label**, which is the platform control and takes this row's
  /// own button as its label. I first wrapped `NSSharingServicePicker` in a 1x1 anchor view
  /// on the stated reason that `ShareLink` renders its own treatment and could not match the
  /// other three buttons. That was false: Apple provides a label initialiser, and chunk 4
  /// already made `SettingsActionButton` usable without an action (since #4506: a label with
  /// `EnviousButtonFace` and no `Button`). Found by Codex; the anchor
  /// machinery is deleted rather than kept beside a correction.
  ///
  /// Shares the TEXT, and the text it shares is whatever is on screen: with "Show original
  /// words" on, the original travels, which is the rule Copy and Save follow. Sharing the
  /// FILE would hand over the recording rather than the transcript, and the recording is the
  /// thing this feature exists to keep on the Mac.
  @ViewBuilder
  private func shareButton(iconOnly: Bool = false) -> some View {
    ShareLink(item: coordinator.exportText) {
      if iconOnly {
        doneIconLabel(
          "square.and.arrow.up", title: coordinator.exportButtonLabels.share,
          enabled: coordinator.hasDocument
        )
        .disabled(!coordinator.hasDocument)
      } else {
        EnviousButtonLabel(
          verbatim: coordinator.exportButtonLabels.share,
          size: .medium,
          systemImage: "square.and.arrow.up"
        )
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .medium,
            paintsEnabled: coordinator.hasDocument)
        )
        .disabled(!coordinator.hasDocument)
      }
    }
    .buttonStyle(.plain)
    // Same rule as Copy and Save: nothing to hand over means no offer, rather than a sheet
    // that shares an empty string.
    .disabled(!coordinator.hasDocument || coordinator.exportText.isEmpty)
    .accessibilityLabel(coordinator.exportButtonLabels.share)
  }

}

/// #5523: the Review step's four cards, in two columns while they fit and in one column when
/// they do not. Declared in reading order, so VoiceOver and keyboard focus follow the same
/// order in both layouts: the file card, the processing path, the dictation notice, then the
/// action row. The layout only decides where each one sits.
///
/// The choice is measured, not a width constant: the left minimum is the widest of the three
/// left cards at a zero-width offer, so it follows the real fonts and the translated button
/// labels. Two columns exactly when the left minimum, the gap and the path column fit.
struct ReviewColumnsLayout: Layout {
  static let gap: CGFloat = 14
  static let pathWidth: CGFloat = 300

  /// An unknown or unbounded offer is the wide design.
  static func isTwoColumn(width: CGFloat?, leftMinimum: CGFloat) -> Bool {
    guard let width, width.isFinite else { return true }
    return width >= leftMinimum + gap + pathWidth
  }

  private struct Plan {
    var twoColumn: Bool
    var leftWidth: CGFloat
    /// Heights in declaration order: file, path, notice, action.
    var heights: [CGFloat]
    var size: CGSize
  }

  private let spacing = SettingsLayout.sectionSpacing

  private func plan(offered: CGFloat?, subviews: Subviews) -> Plan? {
    guard subviews.count == 4 else { return nil }
    let left = [subviews[0], subviews[2], subviews[3]]
    let width = offered.flatMap { $0.isFinite ? max($0, 0) : nil }
    let leftMinimum =
      left.map { $0.sizeThatFits(ProposedViewSize(width: 0, height: nil)).width }.max() ?? 0
    func height(_ view: LayoutSubview, _ width: CGFloat) -> CGFloat {
      view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }
    if Self.isTwoColumn(width: width, leftMinimum: leftMinimum) {
      let leftWidth =
        width.map { $0 - Self.gap - Self.pathWidth }
        ?? (left.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0)
      let file = height(subviews[0], leftWidth)
      let notice = height(subviews[2], leftWidth)
      let action = height(subviews[3], leftWidth)
      let path = height(subviews[1], Self.pathWidth)
      let leftHeight = file + notice + action + spacing * 2
      return Plan(
        twoColumn: true, leftWidth: leftWidth, heights: [file, path, notice, action],
        size: CGSize(
          width: width ?? leftWidth + Self.gap + Self.pathWidth, height: max(leftHeight, path)))
    }
    let full = width ?? 0
    let heights = subviews.map { height($0, full) }
    return Plan(
      twoColumn: false, leftWidth: full, heights: heights,
      size: CGSize(width: full, height: heights.reduce(0, +) + spacing * 3))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
    plan(offered: proposal.width, subviews: subviews)?.size ?? .zero
  }

  func placeSubviews(
    in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()
  ) {
    guard let plan = plan(offered: bounds.width, subviews: subviews) else { return }
    func place(_ index: Int, x: CGFloat, y: CGFloat, width: CGFloat) {
      subviews[index].place(
        at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading,
        proposal: ProposedViewSize(width: width, height: plan.heights[index]))
    }
    if plan.twoColumn {
      var y: CGFloat = 0
      for index in [0, 2, 3] {
        place(index, x: 0, y: y, width: plan.leftWidth)
        y += plan.heights[index] + spacing
      }
      place(1, x: plan.leftWidth + Self.gap, y: 0, width: Self.pathWidth)
    } else {
      var y: CGFloat = 0
      for index in 0..<4 {
        place(index, x: 0, y: y, width: plan.leftWidth)
        y += plan.heights[index] + spacing
      }
    }
  }
}
