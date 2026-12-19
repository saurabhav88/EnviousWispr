import SwiftUI

/// Screens shared by the Custom Words and Snippets import sheets (#2997).
///
/// Moved out of `CustomWordsImportSheet.swift` unchanged when the Snippets sheet needed the
/// same method cards and the same "working" row. Each sheet keeps its own flow model and
/// its own copy; only the views that carry no words-or-snippets meaning live here.

struct ImportMethodCard: View {
  let icon: String
  let title: String
  let subtitle: String
  let action: () -> Void
  /// #5268: a worded Dismiss button at the card's trailing edge (the switching card). Nil for the
  /// import sheet's own method cards, which keep their original single-button body unchanged.
  var dismiss: Dismiss? = nil

  struct Dismiss {
    /// The button's words, also what VoiceOver says.
    let label: String
    let action: () -> Void
    /// The words on the visible Import button beside Dismiss (#5488): the card face alone did
    /// not read as clickable once its chevron went, so the face is plain text now.
    let importLabel: String
  }

  var body: some View {
    if let dismiss {
      dismissibleCard(dismiss)
    } else {
      importButton
    }
  }

  /// The card's text row: icon, title and subtitle, then the chevron. The dismissible card drops
  /// the chevron: its Import and Dismiss buttons are the controls (founder 2026-12-07, #5488).
  private func cardContent(showsChevron: Bool) -> some View {
    HStack(alignment: .top, spacing: 11) {
      SettingsRowIcon(systemName: icon)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
        Text(subtitle)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }
      Spacer(minLength: 0)
      if showsChevron {
        Image(systemName: "chevron.right")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(.stTextTertiary)
          .accessibilityHidden(true)
      }
    }
  }

  /// The card text, then its two worded buttons: Import (opens the same picker as the page's
  /// own Import) and Dismiss. The text is not a button: one visible Import button is the only
  /// way in, for the mouse, the keyboard and VoiceOver alike (#5488).
  private func dismissibleCard(_ dismiss: Dismiss) -> some View {
    // Text and buttons side by side; in a pane too narrow for that, the buttons go under the text.
    ViewThatFits(in: .horizontal) {
      HStack(alignment: .center, spacing: 12) {
        cardText
        cardButtons(dismiss).fixedSize()
      }
      VStack(alignment: .leading, spacing: 10) {
        cardText
        cardButtons(dismiss)
      }
    }
    .padding(.leading, 14)
    .padding(.trailing, 12)
    .padding(.vertical, 12)
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: DesignRadius.lg))
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.lg).strokeBorder(Color.stDivider, lineWidth: 1)
        .allowsHitTesting(false)
    )
  }

  private var cardText: some View {
    cardContent(showsChevron: false)
      .accessibilityElement(children: .combine)
  }

  private func cardButtons(_ dismiss: Dismiss) -> some View {
    HStack(spacing: 8) {
      Button(action: action) {
        EnviousButtonLabel(verbatim: dismiss.importLabel)
      }
      .settingsButton(.outlined, isEnabled: true)
      .accessibilityLabel(title)
      // A worded quiet button, as the pill preview's Dismiss (founder 2026-12-07, replacing the X).
      Button(action: dismiss.action) {
        EnviousButtonLabel(verbatim: dismiss.label)
      }
      .settingsButton(.quiet, isEnabled: true)
    }
  }

  private var importButton: some View {
    Button(action: action) {
      cardContent(showsChevron: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: DesignRadius.lg))
        .overlay(
          RoundedRectangle(cornerRadius: DesignRadius.lg).strokeBorder(Color.stDivider, lineWidth: 1)
        )
        // The first screen of the import flow is three of these and nothing else,
        // so if they do not read as choices the flow has no visible entry point.
        .settingsHoverCard(cornerRadius: DesignRadius.lg)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(title). \(subtitle)")
  }
}

/// The one-line "something is happening" row. Each sheet maps its own `Work` enum to a
/// label, so this view never learns what the work is.
struct ImportWorkingRow: View {
  let label: String

  var body: some View {
    HStack(spacing: 10) {
      ProgressView()
        .controlSize(.small)
      Text(label)
        .settingsReadingCopy()
      Spacer(minLength: 0)
    }
  }
}
