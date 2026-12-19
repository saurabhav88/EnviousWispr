import SwiftUI

/// The search-and-actions toolbar of a library page: Snippets and Dictionary > Your Words
/// (#5472, founder 2026-12-18: "one shared toolbar"). One row: the search field, then the
/// outlined actions, then the filled primary action last, all at the medium button size. When
/// the row cannot keep the whole placeholder visible, `SearchActionToolbarLayout` puts the
/// search above the buttons (#4901).
///
/// Both pages draw through this one part so their toolbars cannot drift apart again: the
/// search field's chrome, the minimum search width and the button face live here, and each
/// page supplies only its field, its actions and their Settings Map registrations (which the
/// map's source scan needs written literally at the page).
struct LibraryToolbar<Field: View, Trailing: View, Actions: View>: View {
  /// The visible placeholder. Its measured width is the narrowest the search may get
  /// before the buttons move under it, so the placeholder is never cut off.
  let placeholder: String
  let searchFocused: FocusState<Bool>.Binding
  @ViewBuilder let field: Field
  /// Inside the field after the text, such as a clear button. Empty on most pages.
  @ViewBuilder let trailing: Trailing
  /// `LibraryToolbarButton`s, the primary last.
  @ViewBuilder let actions: Actions
  /// False while the page pauses its search (Your Words' Show selected): the box is dimmed and
  /// takes no input; the actions are unaffected.
  let isSearchEnabled: Bool

  @State private var measuredSearchMinWidth: CGFloat = 150

  init(
    placeholder: String, searchFocused: FocusState<Bool>.Binding,
    isSearchEnabled: Bool = true,
    @ViewBuilder field: () -> Field,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() },
    @ViewBuilder actions: () -> Actions
  ) {
    self.placeholder = placeholder
    self.searchFocused = searchFocused
    self.isSearchEnabled = isSearchEnabled
    self.field = field()
    self.trailing = trailing()
    self.actions = actions()
  }

  var body: some View {
    SearchActionToolbarLayout(minSearchWidth: measuredSearchMinWidth) {
      searchBox
      WrappingHStack(spacing: 8) {
        actions
      }
    }
    .background(alignment: .topLeading) {
      placeholderSizer
    }
  }

  /// The shared search box (`SearchFieldBox`): the magnifying glass, the page's field and
  /// its trailing control.
  private var searchBox: some View {
    SearchFieldBox(focused: searchFocused) {
      field
    } trailing: {
      trailing
    }
    .disabled(!isSearchEnabled)
    .opacity(isSearchEnabled ? 1 : SearchFieldBox<EmptyView, EmptyView>.pausedOpacity)
  }

  /// The glass and the placeholder at the field's own font and padding, never drawn: its
  /// width is the search's minimum.
  private var placeholderSizer: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
      Text(placeholder)
        .lineLimit(1)
    }
    .font(.stBody)
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .fixedSize()
    .background(
      GeometryReader { geo in
        Color.clear
          .onAppear { updateMeasuredSearchMinWidth(geo.size.width) }
          .onChange(of: geo.size.width) { _, width in
            updateMeasuredSearchMinWidth(width)
          }
      }
    )
    .hidden()
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }

  private func updateMeasuredSearchMinWidth(_ width: CGFloat) {
    guard width.isFinite, width > 0, width != measuredSearchMinWidth else { return }
    measuredSearchMinWidth = width
  }
}

/// One action of a `LibraryToolbar`: the medium rounded-rectangle face with a leading glyph,
/// outlined, or filled for the page's primary action (Add snippet, Add word).
struct LibraryToolbarButton: View {
  let title: LocalizedStringResource
  let systemImage: String
  var isPrimary = false
  var isEnabled = true
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      EnviousButtonLabel(title, size: .medium, systemImage: systemImage)
    }
    .settingsButton(
      isPrimary ? .filled : .outlined, shape: .roundedRect, size: .medium, isEnabled: isEnabled
    )
    .fixedSize()
  }
}

/// The one search-box look of the app (controls item 05): the magnifying glass, the field, an
/// optional trailing control (normally `SearchFieldClearButton`), inside `settingsFieldChrome`,
/// whose accent ring shows focus. The library toolbar, the Settings sidebar search, History and
/// the language and blocked-words sheets all draw their search through it, so a search field
/// looks and behaves the same wherever it is.
struct SearchFieldBox<Field: View, Trailing: View>: View {
  /// How a paused search box and its paused filters are dimmed: the choice bar's disabled
  /// option uses the same value.
  static var pausedOpacity: Double { 0.55 }

  let focused: FocusState<Bool>.Binding
  @ViewBuilder let field: Field
  @ViewBuilder let trailing: Trailing

  init(
    focused: FocusState<Bool>.Binding,
    @ViewBuilder field: () -> Field,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) {
    self.focused = focused
    self.field = field()
    self.trailing = trailing()
  }

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.stTextTertiary)
        .accessibilityHidden(true)
      field
      trailing
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .settingsFieldChrome(focused: focused)
  }
}

/// The inline clear button inside a search box: shown only while there is text, it empties the
/// text and nothing else. Tabs, filters and the selection stay as they are; only a page's
/// empty-result button resets text and filters together (controls item 05).
struct SearchFieldClearButton: View {
  let isVisible: Bool
  /// What VoiceOver says and the tooltip shows.
  let label: LocalizedStringResource
  /// True keeps the button's room while it is hidden, so the field's text never moves when the
  /// first character shows the button (History's search row must keep its size while typing).
  var reservesSpace = false
  let action: () -> Void

  init(
    isVisible: Bool, label: LocalizedStringResource, reservesSpace: Bool = false,
    action: @escaping () -> Void
  ) {
    self.isVisible = isVisible
    self.label = label
    self.reservesSpace = reservesSpace
    self.action = action
  }

  var body: some View {
    if isVisible {
      button
    } else if reservesSpace {
      button
        .hidden()
        .disabled(true)
        .accessibilityHidden(true)
    }
  }

  private var button: some View {
    Button(action: action) {
      Image(systemName: "xmark.circle.fill")
        .foregroundStyle(.stTextSecondary)
        .settingsHoverQuiet(inset: 3)
        .minimumHitRegion()
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(label))
    .help(Text(label))
  }
}

/// Words a library toolbar shows that are not Settings Map titles.
enum LibraryToolbarCopy {
  /// The toolbar's Import button (controls item 12). The ellipsis says a choice of sources comes
  /// next; the switching card's button names the app picker it opens instead. The Settings Map
  /// keeps "Import" as the title of `snippets.import` and `yourWords.import`.
  static let importFromSource = LocalizedStringResource(
    "Import…",
    comment:
      "Snippets and Dictionary toolbars: button that opens the import, which first asks where to import from.")
}
