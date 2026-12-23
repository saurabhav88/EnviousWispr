import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// Step 1 of Transcribe a File: the drop panel (or the file being read, or already chosen), the
// privacy line, and what comes back.

extension TranscribeFileView {
  /// Choose a file: the one page without a pinned footer. Its button is in the drop panel and
  /// the privacy line sits under it. In a tall window the panel and the cards share the free
  /// height; in a small one the panel comes first and the page scrolls.
  func startPage(_ size: TranscribeFilePageSize) -> some View {
    GeometryReader { area in
      let cardsWidth = area.size.width - 2 * SettingsLayout.contentH
      let showsBigCards = TranscribeFileFeatureCards.showsBigCards(width: cardsWidth)
      // Slim rows need the parts a little closer for all three to be seen at 820x620.
      let hasSlimRows =
        !showsBigCards && area.size.height < TranscribeFileSmallCards.tallPageHeight
      pageScroll(columnWidth: nil) {
        TranscribeFileFillLayout(
          minHeight: area.size.height - 2 * SettingsLayout.contentTop,
          spacing: hasSlimRows ? DesignSpacing.xl : startPageGap(size),
          // The approved page gives the big cards twice the panel's part of a tall window.
          // Small cards set their own height, and the panel takes the rest.
          shares: showsBigCards ? [1, 0, 2] : [1, 0, 0]
        ) {
          VStack(alignment: .leading, spacing: startPageGap(size)) { startPageContent(size) }
          privacyStrip(size)
          TranscribeFileFeatureCards(width: cardsWidth, pageHeight: area.size.height)
        }
      }
    }
  }

  private func startPageGap(_ size: TranscribeFilePageSize) -> CGFloat {
    size.isShort ? DesignSpacing.xl : SettingsLayout.sectionSpacing
  }

  /// The privacy line as a full-width band between the drop panel and the cards.
  private func privacyStrip(_ size: TranscribeFilePageSize) -> some View {
    privacyLine(size)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, SettingsLayout.contentH)
      .padding(.vertical, DesignSpacing.xl)
      .background(.sunlitCard(.stSidebarBg))
      .overlay(alignment: .top) { Divider() }
      .overlay(alignment: .bottom) { Divider() }
      .padding(.horizontal, -SettingsLayout.contentH)
  }

  @ViewBuilder
  private func startPageContent(_ size: TranscribeFilePageSize) -> some View {
    problemLine
    switch Self.startPanel(
      coordinator.state, file: coordinator.file, canRetry: coordinator.canRetry)
    {
    case .drop: dropZone
    case .reading(let name): readingPanel(name, size)
    case .chosen(let file): chosenFilePanel(file, size)
    }
  }

  enum StartPanel: Equatable {
    case drop
    case reading(String)
    case chosen(FileImportCoordinator.ChosenFile)
  }

  /// What the big box holds. A refused file whose audio is still in hand keeps its card and its
  /// Continue: a person who pressed Back from Set up can still run it (#5613).
  static func startPanel(
    _ state: FileImportCoordinator.State, file: FileImportCoordinator.ChosenFile?, canRetry: Bool
  ) -> StartPanel {
    switch state {
    case .reading(let name): .reading(name)
    // A Stop before any words released the audio, so Continue would do nothing. With words the
    // bar does not come here.
    case .idle, .stopped: .drop
    case .rejected: canRetry ? file.map(StartPanel.chosen) ?? .drop : .drop
    case .ready, .finished, .transcribing, .polishing:
      file.map(StartPanel.chosen) ?? .drop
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
    TranscribeFileStartPanel {
      TranscribeFileFloatingSheets()
      // `.hero` is the approved page's large button. Founder finding 2: an earlier one was
      // "noticeably" smaller than the mock's.
      //
      // NO ACTION, deliberately. This draws the button; the box around it IS the button.
      // A real `Button` here was a second actionable control in one target: hit-testing is
      // off for the pointer and says nothing about keyboard focus or VoiceOver activation,
      // so anyone not using a mouse met both. Found by Codex.
      wizardPrimary(
        String(
          localized: "Choose a file",
          comment: "Transcribe a File, Choose a file step: the button drawn inside the drop zone."),
        size: .hero,
        showsArrow: false
      )
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      Text(
        String(
          localized: "or drop an audio or video file here",
          comment: "Transcribe a File, Choose a file step: the line under the Choose a file button."
        )
      )
      .font(.stRowTitle).fontWeight(.medium)
      .foregroundStyle(Color.stTextPrimary)
      .multilineTextAlignment(.center)
      formatList
    }
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(
          Self.dropAreaIsLit(hovered: dropAreaHovered, dragTargeted: dropAreaTargeted)
            ? Color.stAccent : Color.stAccent.opacity(0.42),
          style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
    )
    // Without this the click-through region is only the drawn glyphs and text, so the gaps
    // between them would still swallow a press on a box that now claims to be a button.
    .contentShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
  }

  /// The file types as quiet text, not chips that read as buttons. One line when it fits,
  /// two balanced lines when it does not.
  private var formatList: some View {
    ViewThatFits(in: .horizontal) {
      formatRow(Self.supportedFormats[...])
      VStack(spacing: DesignSpacing.xs) {
        let halves = Self.formatHalves(Self.supportedFormats)
        formatRow(halves.first)
        formatRow(halves.second)
      }
    }
    .font(.stHelper)
    .foregroundStyle(Color.stTextSecondary)
  }

  private func formatRow(_ formats: ArraySlice<String>) -> some View {
    HStack(spacing: SettingsLayout.sectionSpacing) {
      ForEach(Array(formats), id: \.self) { Text(verbatim: $0).fixedSize() }
    }
  }

  /// The two lines of the narrow layout. Together they are the whole list, odd count or even.
  static func formatHalves(_ formats: [String]) -> (
    first: ArraySlice<String>, second: ArraySlice<String>
  ) {
    let half = formats.count / 2
    return (formats.prefix(half), formats.dropFirst(half))
  }

  /// The boundary lights for a pointer or a drag over it. Pure so a test pins the mapping.
  static func dropAreaIsLit(hovered: Bool, dragTargeted: Bool) -> Bool {
    hovered || dragTargeted
  }

  static let supportedFormats = ["m4a", "mp3", "wav", "aiff", "caf", "flac", "mp4", "mov"]

  /// A file being read: its name where the button was, and a way to pick another.
  private func readingPanel(_ name: String, _ size: TranscribeFilePageSize) -> some View {
    TranscribeFileStartPanel {
      TranscribeFileFloatingSheets()
      Text(verbatim: name).font(.stRowTitle)
        .lineLimit(1).truncationMode(.middle)
      HStack(spacing: DesignSpacing.md) {
        ProgressView().controlSize(.small)
        Text(
          String(
            localized: "Reading your file",
            comment: "Transcribe a File, Choose a file step: shown while the chosen file is read.")
        )
        .foregroundStyle(Color.stTextSecondary)
      }
      wizardSecondary(
        String(
          localized: "Choose another file",
          comment: "Transcribe a File, Choose a file step: button under the file being read.")
      ) {
        chooseFile()
      }
    }
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).strokeBorder(Color.stDivider))
  }

  /// The file already chosen, when the person pressed Back: the way on, a different file, or
  /// no file at all.
  private func chosenFilePanel(
    _ file: FileImportCoordinator.ChosenFile, _ size: TranscribeFilePageSize
  ) -> some View {
    TranscribeFileStartPanel {
      // The prototype's `.artwork`: a tinted rounded tile, not a bare glyph.
      iconTile("waveform", size: 50, radius: DesignRadius.xl)
      VStack(spacing: DesignSpacing.xxs) {
        Text(file.name).font(.stRowTitle)
          .lineLimit(1).truncationMode(.middle)
        Text(file.detailLine).foregroundStyle(Color.stTextTertiary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.lg) { chosenFileButtons }
        VStack(spacing: DesignSpacing.lg) { chosenFileButtons }
      }
    }
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).strokeBorder(Color.stDivider))
  }

  @ViewBuilder
  private var chosenFileButtons: some View {
    wizardPrimary(
      String(
        localized: "Continue", comment: "Transcribe a File: button that goes to the next step.")
    ) {
      coordinator.advance()
    }
    wizardSecondary(
      String(
        localized: "Choose a different file",
        comment: "Transcribe a File, Choose a file step: button beside the chosen file."),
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
}

/// The big box at the top of Choose a file: the same ground and padding in every state, its
/// content centered in whatever height the page gives it.
private struct TranscribeFileStartPanel<Content: View>: View {
  @ViewBuilder let content: Content
  @Environment(\.transcribeFilePageSize) private var size

  var body: some View {
    VStack(spacing: size.isShort ? DesignSpacing.lg : DesignSpacing.xl) {
      content
    }
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.vertical, size.isShort ? DesignSpacing.xl : SettingsLayout.sectionSpacing)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius).fill(.sunlitCard(.stSectionBg))
    )
  }
}

/// Stacks its parts at least `minHeight` tall, handing the window's free height to them by
/// their shares, and lets them be taller than that, so a small window scrolls instead of
/// squeezing.
private struct TranscribeFileFillLayout: Layout {
  let minHeight: CGFloat
  let spacing: CGFloat
  /// One per part: its part of the free height, 0 for a part that keeps its own.
  let shares: [CGFloat]

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
    let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    return CGSize(
      width: proposal.width ?? widest,
      height: max(minHeight, total(idealHeights(subviews, width: proposal.width))))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void
  ) {
    let heights = idealHeights(subviews, width: bounds.width)
    let free = max(0, bounds.height - total(heights))
    let whole = max(1, shares.reduce(0, +))
    var y = bounds.minY
    for (index, part) in subviews.enumerated() {
      let share = index < shares.count ? shares[index] : 0
      let height = heights[index] + free * share / whole
      part.place(
        at: CGPoint(x: bounds.minX, y: y),
        proposal: ProposedViewSize(width: bounds.width, height: height))
      y += height + spacing
    }
  }

  private func idealHeights(_ subviews: Subviews, width: CGFloat?) -> [CGFloat] {
    subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
  }

  private func total(_ heights: [CGFloat]) -> CGFloat {
    heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
  }
}
