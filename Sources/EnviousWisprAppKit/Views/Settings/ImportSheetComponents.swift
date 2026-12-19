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
    /// not read as clickable once its chevron went.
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
  /// the chevron: beside a Dismiss button it reads as a second, misaligned control (founder
  /// 2026-12-07); the card still answers a click and lights on hover.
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

  /// Two sibling buttons side by side over one shared card face, so their click regions never
  /// overlap: the import button's frame ends where the Dismiss button's column begins
  /// (swift-patterns RULE: plain-button-content-shape: never a real button nested inside another).
  private func dismissibleCard(_ dismiss: Dismiss) -> some View {
    HStack(alignment: .center, spacing: 0) {
      Button(action: action) {
        cardContent(showsChevron: false)
          .padding(.leading, 14)
          .padding(.trailing, 8)
          .padding(.vertical, 12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      // The visible Import button below carries the same action for VoiceOver and the keyboard.
      .accessibilityHidden(true)
      .focusable(false)
      HStack(spacing: 8) {
        Button(action: action) {
          EnviousButtonLabel(verbatim: dismiss.importLabel)
        }
        .settingsButton(.outlined, isEnabled: true)
        .accessibilityLabel("\(title). \(subtitle)")
        // A worded quiet button, as the pill preview's Dismiss (founder 2026-12-07, replacing the X).
        Button(action: dismiss.action) {
          EnviousButtonLabel(verbatim: dismiss.label)
        }
        .settingsButton(.quiet, isEnabled: true)
      }
      .fixedSize()
      .padding(.trailing, 12)
    }
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: DesignRadius.lg))
    .overlay(
      // Decoration only: the border must never take a click meant for either button.
      RoundedRectangle(cornerRadius: DesignRadius.lg).strokeBorder(Color.stDivider, lineWidth: 1)
        .allowsHitTesting(false)
    )
    .settingsHoverCard(cornerRadius: DesignRadius.lg)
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
