import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// What every page of Transcribe a File is built from: the scroll, the pinned footer with its
// privacy line, the titles and the buttons.

/// The page's own size, which decides what a page shows. The window can be made small, and the
/// founder asked that the main button never leaves it.
struct TranscribeFilePageSize: Equatable {
  let width: CGFloat
  let height: CGFloat

  /// The privacy line keeps only its short form.
  var isNarrow: Bool { width < 900 }
  /// One column, and nothing that is only decoration.
  var isCompact: Bool { width < 640 }
  /// Near the smallest window: smaller gaps and no large pictures.
  var isShort: Bool { height < 520 }
}

private struct TranscribeFilePageSizeKey: EnvironmentKey {
  static let defaultValue = TranscribeFilePageSize(width: 1_000, height: 800)
}

extension EnvironmentValues {
  /// The room a Transcribe a File page has, for a part that is not handed the size.
  var transcribeFilePageSize: TranscribeFilePageSize {
    get { self[TranscribeFilePageSizeKey.self] }
    set { self[TranscribeFilePageSizeKey.self] = newValue }
  }
}

/// A page's heading and the one line under it; smaller near the smallest window.
struct TranscribeFilePageTitle<Trailing: View>: View {
  let title: String
  let subtitle: String?
  let trailing: Trailing
  @Environment(\.transcribeFilePageSize) private var size

  var body: some View {
    HStack(alignment: .top, spacing: 14) {
      VStack(alignment: .leading, spacing: size.isShort ? 3 : 5) {
        Text(verbatim: title).font(size.isShort ? .stPageTitleShort : .stPageTitle)
          .foregroundStyle(Color.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
        if let subtitle {
          Text(verbatim: subtitle).font(.stPageSubtitle).foregroundStyle(Color.stTextSecondary)
        }
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      trailing.fixedSize(horizontal: true, vertical: false)
    }
  }
}

/// The clock of a drawing that moves on this screen (#5613). It stops while the window cannot
/// be seen, and gives nil under Reduce Motion, which asks for the finished still picture.
struct TranscribeFileMotion<Content: View>: View {
  /// For a page that only waits: its pictures rest while another app is in front.
  var restsInBackground = false
  /// Seconds on a clock that only goes forward, or nil for the still picture.
  @ViewBuilder let content: (TimeInterval?) -> Content

  @Environment(MainWindowOnScreen.self) private var window: MainWindowOnScreen?
  @Environment(\.controlActiveState) private var activeState
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride

  private var isPaused: Bool {
    !(window?.isOnScreen ?? true) || (restsInBackground && activeState == .inactive)
  }

  var body: some View {
    if reduceMotionOverride ?? systemReduceMotion {
      content(nil)
    } else {
      TimelineView(.animation(minimumInterval: 1 / 30, paused: isPaused)) {
        content($0.date.timeIntervalSinceReferenceDate)
      }
    }
  }
}

/// A file's sound as thin round bars, one per level, for the file card and the Working page.
/// Decoration: VoiceOver reads the length beside it.
struct TranscribeFileBars: View {
  /// 0...1 per bar (`FilePreview.levels`).
  let levels: [Float]
  let color: (Int) -> Color

  var body: some View {
    Canvas { context, size in
      guard !levels.isEmpty else { return }
      let pitch = size.width / CGFloat(levels.count)
      let width = min(4, pitch * 0.62)
      for (index, level) in levels.enumerated() {
        let height = max(width, size.height * CGFloat(min(max(level, 0), 1)))
        let bar = CGRect(
          x: pitch * (CGFloat(index) + 0.5) - width / 2, y: (size.height - height) / 2,
          width: width, height: height)
        context.fill(Path(roundedRect: bar, cornerRadius: width / 2), with: .color(color(index)))
      }
    }
    .accessibilityHidden(true)
  }
}

extension TranscribeFileView {
  static let pageColumnWidth: CGFloat = 920

  /// A page that scrolls, with a footer that never does: where the words go on the left and the
  /// page's buttons on the right. The buttons are outside the scroll so that no window size and
  /// no long list can hide them.
  func pageFrame(
    _ size: TranscribeFilePageSize, centered: Bool = false,
    columnWidth: CGFloat? = Self.pageColumnWidth,
    @ViewBuilder content: () -> some View, @ViewBuilder buttons: () -> some View
  ) -> some View {
    VStack(spacing: 0) {
      pageScroll(centered: centered, columnWidth: columnWidth, content: content)
      pageFooter(size, buttons: buttons)
    }
  }

  func pageColumn(
    width: CGFloat? = Self.pageColumnWidth, @ViewBuilder content: () -> some View
  ) -> some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) { content() }
      .frame(maxWidth: width ?? .infinity, alignment: .leading)
      .padding(.vertical, SettingsLayout.contentTop)
      .padding(.horizontal, SettingsLayout.contentH)
  }

  /// `centered`: a page shorter than the window sits in the middle of it instead of leaving
  /// the space under itself empty. `columnWidth`: nil uses the whole width.
  func pageScroll(
    centered: Bool = false, columnWidth: CGFloat? = Self.pageColumnWidth,
    @ViewBuilder content: () -> some View
  ) -> some View {
    let column = pageColumn(width: columnWidth, content: content)
    return GeometryReader { area in
      ScrollView {
        column.frame(
          maxWidth: .infinity, minHeight: centered ? area.size.height : nil,
          alignment: centered ? .center : .top)
      }
    }
    .sunlitBackground(.page, base: .stPageBg)
  }

  /// `words`: what this page says about the audio in place of the step's own privacy line. Where
  /// a small window or a longer language has no room for both, the words go above the buttons:
  /// neither can give way, so one line would push the filled button off the page.
  func pageFooter(
    _ size: TranscribeFilePageSize, words: PrivacyWords? = nil,
    @ViewBuilder buttons: () -> some View
  ) -> some View {
    let line = privacyLine(size, words: words)
    let row = HStack(spacing: 10) { buttons() }.fixedSize()
    return ViewThatFits(in: .horizontal) {
      HStack(spacing: DesignSpacing.xl) {
        line.frame(maxWidth: .infinity, alignment: .leading)
        row
      }
      VStack(spacing: DesignSpacing.md) {
        line.frame(maxWidth: .infinity, alignment: .leading)
        row.frame(maxWidth: .infinity, alignment: .trailing)
      }
    }
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.vertical, size.isShort ? 6 : 10)
    .frame(minHeight: size.isShort ? 52 : 64)
    .sunlitBackground(.page, base: .stSidebarBg)
    .overlay(alignment: .top) { Divider() }
  }

  func pageTitle(_ title: String, _ subtitle: String? = nil) -> some View {
    pageTitle(title, subtitle) { EmptyView() }
  }

  /// `trailing`: what belongs to the whole page, at the right of its heading (Stop, a chip).
  func pageTitle(
    _ title: String, _ subtitle: String? = nil, @ViewBuilder trailing: () -> some View
  ) -> some View {
    TranscribeFilePageTitle(title: title, subtitle: subtitle, trailing: trailing())
  }

  /// The X. `startOver()` rather than a bare clear, because the document and the decoded
  /// audio have to go with the file; that is the method the coordinator already exposes for
  /// exactly this, and it is what returns the page to an empty Choose a file step.
  var clearFileButton: some View {
    Button(action: requestStartOver) {
      Image(systemName: "xmark")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Color.stTextSecondary)
        .frame(width: 30, height: 30)
        .contentShape(RoundedRectangle(cornerRadius: DesignRadius.md))
    }
    .buttonStyle(.plain)
    .overlay(RoundedRectangle(cornerRadius: DesignRadius.md).strokeBorder(Color.stDivider))
    .disabled(coordinator.isRunning)
    .help("Remove this file")
    .accessibilityLabel("Remove this file")
  }

  /// The prototype's `.tile`: a 36pt rounded square in accent-light with an
  /// accent border. Used wherever the design puts an icon beside a heading.
  func iconTile(_ systemName: String, size: CGFloat = 36, radius: CGFloat = 10)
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

  /// The prototype's button pair, in one place so "buttons need to look like this
  /// everywhere" is a property of the type rather than a habit at eight call sites.
  ///
  /// Secondary is `quiet`: a hairline divider-tone border, no fill, ordinary label. The
  /// shipped pair used `outlined`, which is the purple-bordered pill the founder rejected
  /// by name. Primary is filled and carries the prototype's trailing arrow. Both are 9pt
  /// rounded rectangles at the same height, never capsules (#2772 findings 5, 9, 14).
  func wizardSecondary(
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
  func wizardPrimary(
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

  // MARK: - The footer, which changes with the step

  private var footerGreen: Color { colorScheme == .dark ? .green : .stSuccess }

  typealias PrivacyWords = (lead: String?, detail: String?)

  /// The speech model page's line: it is about the models, and every one of them is local.
  static func speechPageWords(narrow: Bool) -> PrivacyWords {
    (
      String(
        localized: "Every model runs on this Mac.",
        comment: "Transcribe a File, speech model page: the footer's lead words."),
      narrow
        ? nil
        : String(
          localized: "Your audio stays here.",
          comment:
            "Transcribe a File, speech model page: the footer, after Every model runs on this Mac.")
    )
  }

  /// Where the words go, in one line: the whole sentence on a wide page, the short form on a
  /// narrow one.
  func privacyLine(_ size: TranscribeFilePageSize, words: PrivacyWords? = nil) -> some View {
    let line =
      words
      ?? Self.privacyWords(
        step: coordinator.step, isCloudPolish: isCloudPolish, provider: footerProvider,
        keepsTwoVersions: coordinator.hasCleanedVersion, narrow: size.isNarrow)
    return HStack(spacing: 8) {
      // Light uses the Sunlit-tested green; dark keeps the system green it had before (#5452).
      Image(systemName: "shield").foregroundStyle(footerGreen)
        .accessibilityHidden(true)
      if let lead = line.lead {
        Text(verbatim: lead).font(.stRowLabel).foregroundStyle(footerGreen)
          .fixedSize()
      }
      if let detail = line.detail {
        Text(verbatim: detail).foregroundStyle(Color.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
  }

  /// A narrow page says less, never something false: "Local" alone would be wrong with a cloud
  /// engine, so there only the sentence that names it stays.
  static func privacyWords(
    step: FileImportCoordinator.Step, isCloudPolish: Bool, provider: LLMProvider,
    keepsTwoVersions: Bool, narrow: Bool
  ) -> PrivacyWords {
    guard narrow else {
      return (
        footerLead(step: step),
        footerDetail(
          step: step, isCloudPolish: isCloudPolish, provider: provider,
          keepsTwoVersions: keepsTwoVersions)
      )
    }
    guard isCloudPolish else { return (footerLead(step: step), nil) }
    let name = provider.displayName
    switch step {
    case .upload, .setUp, .working:
      return (
        nil,
        String(
          localized: "Only the text goes to \(name).",
          comment:
            "Transcribe a File: the short privacy line in a narrow window, until the run ends. %@ is where the text goes, such as OpenAI."
        )
      )
    case .done:
      return (
        nil,
        String(
          localized: "Only the text went to \(name).",
          comment:
            "Transcribe a File: the short privacy line in a narrow window, after the run. %@ is where the text went, such as OpenAI."
        )
      )
    }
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
  ///
  /// `keepsTwoVersions`: a run stopped before its cleanup has one version, and nothing is kept
  /// "beside" it.
  static func footerDetail(
    step: FileImportCoordinator.Step, isCloudPolish: Bool, provider: LLMProvider,
    keepsTwoVersions: Bool
  ) -> String {
    let providerName = provider.displayName
    // Whole sentences: "under your own key" is never spliced in (#3142).
    let ownKey = Self.usesTheUsersOwnKey(provider)
    let bothStay = String(
      localized: "Your audio and text both stay on this Mac.",
      comment: "Transcribe a File: the footer's privacy sentence: nothing leaves the Mac.")
    switch step {
    case .working where !isCloudPolish:
      return String(
        localized: "We tell you when it is ready.",
        comment:
          "Transcribe a File: the footer while the run works, after Safe to leave this page."
      )
    case .done:
      guard isCloudPolish else {
        guard keepsTwoVersions else { return bothStay }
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
    case .upload, .setUp, .working:
      // The cloud sentence belongs on Working most of all: the text is sent during that step. It
      // says where the text goes, not that it is on its way: the transcription comes first.
      guard isCloudPolish else { return bothStay }
      return ownKey
        ? String(
          localized:
            "Your audio never leaves this Mac. Only the text goes to \(providerName), under your own key.",
          comment:
            "Transcribe a File: the footer's privacy sentence, until the run ends. %@ is the cloud provider, used with the user's own API key."
        )
        : String(
          localized: "Your audio never leaves this Mac. Only the text goes to \(providerName).",
          comment:
            "Transcribe a File: the footer's privacy sentence, until the run ends. %@ is where the text goes, such as Ollama."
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
  var footerProvider: LLMProvider {
    switch coordinator.step {
    case .working, .done:
      if let frozen = coordinator.runConfiguration { return frozen.polishProvider }
    case .upload, .setUp:
      break
    }
    return settings.effectiveFileImportLLMProvider
  }

  /// #5510: whether a polisher is selected for the estimate: the frozen one on Working and Done,
  /// the live one before Start, the same split as `footerProvider`.
  var estimatePolishes: Bool { footerProvider != .none }

  /// Whether the text this sentence is ABOUT leaves the Mac.
  ///
  /// **Which run it describes depends on the step.** On Working and Done it
  /// describes THIS document, so it must read the configuration frozen at Start
  /// — a later provider change must not retrospectively re-describe words
  /// already polished. On every earlier step it describes what is ABOUT to
  /// happen, so it must read live settings: after a local run, picking a cloud
  /// polisher on the AI polish page left the frozen local configuration on screen
  /// saying the text stays here. Found by Codex.
  ///
  /// Done says that the text went there only when it did: a Stop before the cleanup ends the
  /// run before anything is sent, and a recording of a few words is never sent. A Stop while the
  /// engine gets ready leaves Done with no run at all, and the live choice says nothing about it.
  var isCloudPolish: Bool {
    Self.polishLeavesTheMac(
      step: coordinator.step, run: coordinator.runConfiguration,
      polisherWasAsked: coordinator.polisherWasAsked,
      liveChoice: Self.isCloud(
        settings.effectiveFileImportLLMProvider,
        ollamaModelIsRemote: coordinator.polishOllamaLocalityNow()))
  }

  static func polishLeavesTheMac(
    step: FileImportCoordinator.Step, run: FileImportCoordinator.RunConfiguration?,
    polisherWasAsked: Bool, liveChoice: Bool
  ) -> Bool {
    switch step {
    case .upload, .setUp: return liveChoice
    case .working: return run?.polishIsCloud ?? liveChoice
    case .done: return run?.polishIsCloud == true && polisherWasAsked
    }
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
}
