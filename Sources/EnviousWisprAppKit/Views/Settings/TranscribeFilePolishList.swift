import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

// Set up, Change on the AI polish row: the list of engines, the one row that stands for it on a
// narrow page, and what Cancel puts back.

/// The three headings of the engine list, and the rows under each.
enum TranscribeFilePolishSection: CaseIterable {
  case onThisMac
  case cloud
  case off

  var providers: [LLMProvider] {
    switch self {
    case .onThisMac: return [.egOne, .appleIntelligence, .ollama]
    case .cloud: return [.openAI, .gemini, .claude]
    case .off: return [.none]
    }
  }

  var heading: String {
    switch self {
    case .onThisMac:
      return String(localized: "On this Mac", comment: "AI Polish provider list: group heading.")
    case .cloud:
      return String(
        localized: "In the cloud, on your account",
        comment:
          "Transcribe a File, AI polish page: heading over the engines that run online with the person's own account."
      )
    case .off:
      return String(
        localized: "Off",
        comment: "Transcribe a File, AI polish page: heading over the choice of no AI polish.")
    }
  }

  /// The row that stands for `provider`. S1-mini and EG-M have none of their own: dictation can
  /// be on one and the import follow it, and the EG-1 row then names it.
  static func row(for provider: LLMProvider) -> LLMProvider {
    switch provider {
    case .egOne, .egM, .s1Mini: return .egOne
    case .openAI, .gemini, .claude, .ollama, .appleIntelligence, .none: return provider
    }
  }

  /// The engine a row stands for, and writes when pressed: the chosen row keeps the chosen
  /// engine, so pressing the row that names S1-mini or EG-M does not switch the file to EG-1.
  static func engine(pressing row: LLMProvider, chosen: LLMProvider) -> LLMProvider {
    self.row(for: chosen) == row ? chosen : row
  }
}

/// The import's choice when the page opened, which Cancel puts back. Nil is a choice too: the
/// import was following dictation.
struct TranscribeFilePolishRestore: Equatable {
  let opened: LLMProvider?

  @MainActor
  func restore(in settings: SettingsManager) {
    guard settings.fileImportLLMProvider != opened else { return }
    settings.fileImportLLMProvider = opened
  }

  /// Cancel. #5498: the page's observers leave with it, so what the put-back engine still needs
  /// is reported here, read after the put-back: not what the engine only looked at needed.
  @MainActor
  func cancel(
    in settings: SettingsManager, readiness: () -> FileImportPolishReadiness,
    report: (FileImportPolishReadiness) -> Void, leave: () -> Void
  ) {
    restore(in: settings)
    report(readiness())
    leave()
  }
}

/// Holds what Cancel puts back for as long as the page is open. A redraw keeps the first value,
/// and the next opening of the page takes a new one.
struct TranscribeFilePolishCancelScope<Content: View>: View {
  @State private var restore: TranscribeFilePolishRestore
  private let content: (TranscribeFilePolishRestore) -> Content

  init(
    opened: LLMProvider?, @ViewBuilder content: @escaping (TranscribeFilePolishRestore) -> Content
  ) {
    _restore = State(initialValue: TranscribeFilePolishRestore(opened: opened))
    self.content = content
  }

  var body: some View { content(restore) }
}

/// What one row of the list says.
struct TranscribeFilePolishRow {
  enum Tone {
    case ready
    case needsSomething
    case quiet

    init(_ readiness: FileImportPolishReadiness) {
      switch readiness {
      case .ready: self = .ready
      case .blocked(.needsSetup), .blocked(.unsavedKey), .blocked(.availabilityUnconfirmed),
        .blocked(.couldNotCheckKey):
        self = .needsSomething
      case .blocked(.checking): self = .quiet
      }
    }

    var color: Color {
      switch self {
      case .ready: return .stSuccess
      case .needsSomething: return .stWarning
      case .quiet: return .stGraphicQuiet
      }
    }
  }

  /// The engine named and drawn, which the EG-1 row can borrow from S1-mini or EG-M.
  let engine: LLMProvider
  let name: String
  let status: String
  let tone: Tone
  let isRecommended: Bool
  let isSelected: Bool
}

/// The card both columns of the page are drawn on.
struct TranscribeFilePolishCard: ViewModifier {
  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
    content
      .frame(maxWidth: .infinity, alignment: .topLeading)
      .background(shape.fill(.sunlitCard(.stSectionBg)))
      .clipShape(shape)
      .overlay(shape.strokeBorder(Color.stDivider).allowsHitTesting(false))
  }
}

struct TranscribeFilePolishList: View {
  let row: (LLMProvider) -> TranscribeFilePolishRow
  let pick: (LLMProvider) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      ForEach(TranscribeFilePolishSection.allCases, id: \.self) { section in
        Text(verbatim: section.heading.localizedUppercase)
          .font(.stSectionHeader)
          .tracking(0.6)
          .foregroundStyle(Color.stAccent)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, DesignSpacing.xl)
          .padding(.top, DesignSpacing.lg)
          .padding(.bottom, DesignSpacing.xs)
          .accessibilityAddTraits(.isHeader)
        // #5439: Off is a real choice of this screen's override, so a blocked or unwanted engine
        // is never the only way forward to a plain transcript.
        ForEach(section.providers, id: \.self) { provider in
          button(provider)
        }
      }
    }
    .padding(DesignSpacing.md)
  }

  private func button(_ provider: LLMProvider) -> some View {
    let row = row(provider)
    let shape = RoundedRectangle(cornerRadius: DesignRadius.lg, style: .continuous)
    return Button {
      pick(provider)
    } label: {
      HStack(spacing: DesignSpacing.xl) {
        TranscribeFilePolishEngine(row: row, showsBadge: true)
      }
      .padding(.horizontal, DesignSpacing.xl)
      .padding(.vertical, DesignSpacing.sm)
      .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
      .settingsHoverRow(cornerRadius: DesignRadius.lg)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .background {
      if row.isSelected { SunlitSelectedFill(shape: shape, tint: .stAccentLight) }
    }
    .overlay(
      shape.strokeBorder(row.isSelected ? Color.stAccent : Color.clear, lineWidth: 1.5)
        .allowsHitTesting(false)
    )
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(row.isSelected ? [.isButton, .isSelected] : .isButton)
  }
}

/// The mark, the name and the live line under it, for a row of the list and the narrow page's one.
private struct TranscribeFilePolishEngine: View {
  let row: TranscribeFilePolishRow
  let showsBadge: Bool

  var body: some View {
    // #2772 finding 6: the real brand mark, from the one tile the AI Polish provider card
    // already draws. The founder's words were "we already have them in the software".
    ProviderLogoTile(provider: row.engine, size: 30, isSelected: row.isSelected)
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      if showsBadge && row.isRecommended {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: DesignSpacing.md) {
            name.fixedSize()
            badge
          }
          VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
            name
            badge
          }
        }
      } else {
        name
      }
      HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
        Circle().fill(row.tone.color).frame(width: 7, height: 7)
          .accessibilityHidden(true)
        // Wraps, like the name: the words a single line would lose are the ones saying whether
        // the engine is ready.
        Text(verbatim: row.status)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var name: some View {
    Text(verbatim: row.name).font(.stRowLabel).foregroundStyle(Color.stTextPrimary)
  }

  private var badge: some View {
    TranscribeFileView.wizardBadge(TranscribeFileView.recommendedBadge)
  }
}

/// A narrow page's list: one row with the chosen engine and Change, which opens the list in
/// place. A pick closes it.
struct TranscribeFilePolishCompactList: View {
  let chosen: TranscribeFilePolishRow
  let row: (LLMProvider) -> TranscribeFilePolishRow
  let pick: (LLMProvider) -> Void
  @State private var isOpen = false
  @Environment(\.transcribeFilePageSize) private var size

  var body: some View {
    VStack(spacing: DesignSpacing.md) {
      HStack(spacing: DesignSpacing.xl) {
        TranscribeFilePolishEngine(row: chosen, showsBadge: false)
          .accessibilityElement(children: .combine)
        Button {
          isOpen.toggle()
        } label: {
          EnviousButtonLabel(
            verbatim: String(
              localized: "Change",
              comment: "Transcribe a File, Set up: button beside a choice that opens its page."),
            size: .medium, trailingSystemImage: "chevron.up.chevron.down")
        }
        .settingsButton(.outlined, shape: .roundedRect, size: .medium, isEnabled: true)
        .fixedSize()
        .accessibilityLabel(
          Text(
            String(
              localized: "Change AI polish",
              comment: "Transcribe a File, Set up: VoiceOver name of the AI polish Change.")))
      }
      .padding(size.isShort ? DesignSpacing.sm : DesignSpacing.xl)
      .modifier(TranscribeFilePolishCard())
      if isOpen {
        TranscribeFilePolishList(row: row) { provider in
          pick(provider)
          isOpen = false
        }
        .modifier(TranscribeFilePolishCard())
      }
    }
  }
}
