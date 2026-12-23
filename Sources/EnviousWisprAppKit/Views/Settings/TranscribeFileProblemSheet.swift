import SwiftUI

// The pop-up for a file that could not run, and the one line it leaves on the page (#5613).

/// The pop-up. It reports the pressed button and the close; the page does the work and takes
/// the pop-up away.
struct TranscribeFileProblemSheet: View {
  /// The page's player for the chosen file, as far as the pop-up's one button needs it.
  struct Playback {
    let action: HistoryTranscriptPresentation.PlayAction
    let toggle: () -> Void
  }

  let problem: FileProblem
  /// Nil when there is no sound to play.
  let playback: Playback?
  let onAction: (FileProblem.Action) -> Void
  let onClose: () -> Void

  private static let width: CGFloat = 440
  private static let tileSide: CGFloat = 48

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      iconTile
      VStack(alignment: .leading, spacing: DesignSpacing.md) {
        Text(verbatim: problem.title)
          .font(.stPageTitleShort)
          .foregroundStyle(Color.stTextPrimary)
          .accessibilityAddTraits(.isHeader)
          // VoiceOver starts here, not at the close button.
          .accessibilitySortPriority(1)
        Text(verbatim: problem.sentence)
          .font(.stPageSubtitle)
          .foregroundStyle(Color.stTextSecondary)
      }
      .fixedSize(horizontal: false, vertical: true)
      if let name = problem.fileName {
        fileChip(name)
      }
      // Side by side at one width, or one above the other when a language needs the room.
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.lg) { buttons(asWideAsTheWidest: true) }
        VStack(spacing: DesignSpacing.md) { buttons(asWideAsTheWidest: false) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(SettingsLayout.contentH)
    .overlay(alignment: .topTrailing) { closeButton }
    .accessibilityElement(children: .contain)
    .frame(width: Self.width)
    .sunlitSheet()
  }

  private var iconTile: some View {
    Image(systemName: problem.symbol)
      .font(.stPageTitleShort)
      .foregroundStyle(problem.tone == .warning ? Color.stWarning : Color.stAccent)
      .frame(width: Self.tileSide, height: Self.tileSide)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.xl)
          .fill(problem.tone == .warning ? Color.stWarningSoft : Color.stAccentLight)
      )
      .accessibilityHidden(true)
  }

  private func fileChip(_ name: String) -> some View {
    HStack(spacing: DesignSpacing.lg) {
      Image(systemName: "waveform")
        .foregroundStyle(Color.stAccent)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        Text(verbatim: name)
          .font(.stRowLabel)
          .foregroundStyle(Color.stTextPrimary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(name)
        if let detail = problem.fileDetail {
          Text(verbatim: detail)
            .font(.stHelper)
            .foregroundStyle(Color.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 0)
      if problem.offersPlay, let playback {
        playButton(playback)
      }
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsLayout.rowPaddingV)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl)
        .fill(SunlitCardStyle(base: Color.stSectionBg))
    )
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.xl)
        .strokeBorder(Color.stDivider)
        .allowsHitTesting(false)
    )
  }

  private func playButton(_ playback: Playback) -> some View {
    Button(action: playback.toggle) {
      EnviousButtonLabel(
        verbatim: HistoryTranscriptPresentation.playLabel(playback.action),
        systemImage: HistoryTranscriptPresentation.playSymbol(playback.action))
    }
    .settingsButton(.outlined, shape: .roundedRect, isEnabled: true)
    .fixedSize()
  }

  /// `asWideAsTheWidest` gives both titles the room of the longer one, so the row counts as
  /// too wide as soon as one half could not hold its title on one line.
  @ViewBuilder
  private func buttons(asWideAsTheWidest: Bool) -> some View {
    let widest = asWideAsTheWidest ? [problem.primary, problem.secondary].compactMap(\.self) : []
    button(problem.primary, .filled, room: widest, shortcut: .defaultAction)
    if let secondary = problem.secondary {
      button(secondary, .outlined, room: widest)
    }
  }

  private func button(
    _ action: FileProblem.Action, _ emphasis: EnviousButtonFace.Emphasis,
    room: [FileProblem.Action], shortcut: KeyboardShortcut? = nil
  ) -> some View {
    Button {
      onAction(action)
    } label: {
      ZStack {
        ForEach(Array(room.enumerated()), id: \.offset) { _, other in
          EnviousButtonLabel(verbatim: other.title, size: .medium).hidden()
        }
        EnviousButtonLabel(verbatim: action.title, size: .medium)
      }
      .frame(maxWidth: .infinity)
    }
    .settingsButton(
      emphasis, shape: .roundedRect, size: .medium, isEnabled: true, shortcut: shortcut)
  }

  private var closeButton: some View {
    Button(action: onClose) {
      EnviousCloseGlyph()
        .minimumHitRegion()
    }
    .buttonStyle(.plain)
    .keyboardShortcut(.cancelAction)
    .accessibilityLabel(Text("Close", comment: "Transcribe a File: closes the problem pop-up."))
    .padding(SettingsLayout.rowPaddingH)
  }
}

/// What stays on the page after the pop-up was closed.
struct TranscribeFileProblemLine: View {
  let problem: FileProblem
  let onShowHelp: () -> Void

  var body: some View {
    HStack(spacing: DesignSpacing.lg) {
      Image(systemName: problem.symbol)
        .foregroundStyle(problem.tone == .warning ? Color.stWarning : Color.stAccent)
        .accessibilityHidden(true)
      Text(verbatim: problem.title)
        .font(.stBody)
        .foregroundStyle(Color.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      Button(action: onShowHelp) {
        EnviousButtonLabel(
          verbatim: String(
            localized: "Show help",
            comment: "Transcribe a File: button that opens the problem pop-up again."))
      }
      .settingsButton(.quiet, shape: .roundedRect, isEnabled: true)
      .fixedSize()
    }
  }
}
