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
  /// #5268: a close control at the card's trailing edge (the switching card's X). Nil for the
  /// import sheet's own method cards, which keep their original single-button body unchanged.
  var dismiss: Dismiss? = nil

  /// The card's corner, shared by its face, border and hover so they stay in step.
  private static let cornerRadius: CGFloat = 10

  struct Dismiss {
    /// Spoken by VoiceOver and shown as the tooltip.
    let label: String
    let action: () -> Void
  }

  var body: some View {
    if let dismiss {
      dismissibleCard(dismiss)
    } else {
      importButton
    }
  }

  /// The card's text row: icon, title and subtitle, then the chevron.
  private var cardContent: some View {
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
      Image(systemName: "chevron.right")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.stTextTertiary)
        .accessibilityHidden(true)
    }
  }

  /// Two sibling buttons side by side over one shared card face, so their click regions never
  /// overlap: the import button's frame ends where the X's column begins (swift-patterns
  /// RULE: plain-button-content-shape: never a real button nested inside another).
  private func dismissibleCard(_ dismiss: Dismiss) -> some View {
    HStack(alignment: .top, spacing: 0) {
      Button(action: action) {
        cardContent
          .padding(.leading, 14)
          .padding(.trailing, 8)
          .padding(.vertical, 12)
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("\(title). \(subtitle)")
      Button(action: dismiss.action) {
        // The click region is the label itself: the 22 pt glyph plus 3 pt on each side, a 28 pt
        // square (Apple's default macOS control size), so the X is easy to hit. Padding outside
        // the label would not add to it.
        EnviousCloseGlyph()
          .padding(3)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .padding(.top, 6)
      .padding(.trailing, 6)
      .accessibilityLabel(dismiss.label)
      .help(dismiss.label)
    }
    .background(Color.stSectionBg, in: RoundedRectangle(cornerRadius: Self.cornerRadius))
    .overlay(
      // Decoration only: the border must never take a click meant for either button.
      RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(Color.stDivider, lineWidth: 1)
        .allowsHitTesting(false)
    )
    .settingsHoverCard(cornerRadius: Self.cornerRadius)
  }

  private var importButton: some View {
    Button(action: action) {
      cardContent
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.stSectionBg, in: RoundedRectangle(cornerRadius: Self.cornerRadius))
        .overlay(
          RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(Color.stDivider, lineWidth: 1)
        )
        // The first screen of the import flow is three of these and nothing else,
        // so if they do not read as choices the flow has no visible entry point.
        .settingsHoverCard(cornerRadius: Self.cornerRadius)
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
