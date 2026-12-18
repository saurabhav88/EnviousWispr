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

  @State private var measuredSearchMinWidth: CGFloat = 150

  init(
    placeholder: String, searchFocused: FocusState<Bool>.Binding,
    @ViewBuilder field: () -> Field,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() },
    @ViewBuilder actions: () -> Actions
  ) {
    self.placeholder = placeholder
    self.searchFocused = searchFocused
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

  /// A real input box (`settingsFieldChrome`): the magnifying glass, the page's field and
  /// its trailing control.
  private var searchBox: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.stTextTertiary)
        .accessibilityHidden(true)
      field
      trailing
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .settingsFieldChrome(focused: searchFocused)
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
