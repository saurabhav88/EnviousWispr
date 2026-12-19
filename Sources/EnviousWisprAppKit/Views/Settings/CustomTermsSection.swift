import EnviousWisprCore
import SwiftUI

/// A pending bulk-delete confirmation, keyed by request rather than a bare
/// boolean (#1703) — the confirmation's content depends on which IDs were
/// selected, so `.sheet(item:)` is the correct presentation, matching the
/// data-dependent sheet pattern this repo already uses (`DictionaryPageView`).
private struct BulkDeleteRequest: Identifiable {
  let id = UUID()
  let ids: Set<UUID>
}

/// Phase 4 (#634) — Custom Terms section. Search + pagination + per-term Edit.
/// Reads `frequencyUsed` from Phase 3a/b for "used N times" subtitle (omitted
/// when frequency is 0 to avoid the "0 times" looks-like-a-bug case). Bible §10.2.
/// Bulk select/delete (#1703): a "Mass edit" mode lets several of the user's own
/// words be checked off and removed in one action.
struct CustomTermsSection<Actions: View>: View {
  /// The page-level actions (Import / Export / Add word), drawn after the search field in
  /// the shared library toolbar (#5472). Passed in rather than built here because they
  /// belong to `YourWordsTab`: they open its sheets and use its export plumbing.
  @ViewBuilder let actions: Actions
  /// Enable Dictionary, drawn as the card's first row (founder 2026-12-07). `YourWordsTab`
  /// binds it to `settings.wordCorrectionEnabled`.
  @Binding var dictionaryEnabled: Bool

  /// The projection is owned by the mounted `YourWordsTab` (#5007), which also hands it to
  /// the Export button, so the list and the toolbar read one instance.
  init(
    list: CustomTermListProjection, dictionaryEnabled: Binding<Bool>,
    @ViewBuilder actions: () -> Actions
  ) {
    self.list = list
    _dictionaryEnabled = dictionaryEnabled
    self.actions = actions()
  }

  /// Content width at or above which the table shows its "Fixes when you say" column
  /// (#5007). Below it the column hides and Word and Category share the row.
  static var aliasColumnMinContentWidth: CGFloat { 640 }

  /// The table's one width decision, shared by the column header and every row.
  static func showsAliasColumn(contentWidth: CGFloat) -> Bool {
    contentWidth >= aliasColumnMinContentWidth
  }

  @Environment(CustomWordsCoordinator.self) private var customWordsCoordinator
  @Environment(\.customWordsProbe) private var customWordsProbe
  /// See `EnvironmentValues.dictionaryScrollToTop`. This list has paged since
  /// it shipped and has always swapped rows under an unchanged scroll offset;
  /// the cloud review that named it on the pack list applies here too, so both
  /// are fixed through the one owner rather than one of them.
  @Environment(\.dictionaryScrollToTop) private var scrollToTop
  /// #2494/#4086: search, the category and Auto-learned pills, the page and the
  /// selection, plus the one prepared list they produce. One combined projection
  /// feeds search, the filters, count, pagination, selection, and the empty state
  /// — never two separate lists that could disagree about which words are showing.
  private let list: CustomTermListProjection
  @State private var editingWord: CustomWord?
  @State private var isSelecting = false
  @State private var pendingBulkDelete: BulkDeleteRequest?
  @FocusState private var searchFocused: Bool
  /// The card's width, measured once by the header's existing geometry reader.
  @State private var contentWidth: CGFloat = 0

  private var showsAliasColumn: Bool { Self.showsAliasColumn(contentWidth: contentWidth) }

  private var allWords: [CustomWord] {
    customWordsCoordinator.customWords
  }

  private var filteredWords: [CustomWord] { list.prepared.words }

  /// IDs eligible for bulk selection within the current search/filter — never
  /// the whole library, and never a built-in or vocabulary-pack term. One
  /// projection reused by both the Select-All control and row rendering.
  private var filteredSelectableIDs: Set<UUID> { list.prepared.selectableIDs }

  private var pageCount: Int { list.prepared.pageCount }

  private var pagedWords: [CustomWord] { list.pagedWords }

  /// #2494 review: an empty result can mean four different things — say
  /// which one, don't claim the whole dictionary is empty when it's really
  /// "no words in this category." The table lives in the policy (#996).
  private var emptyStateMessage: String {
    CustomTermListPolicy.emptyStateMessage(
      query: list.query, autoLearnedOnly: list.autoLearnedOnly, category: list.category)
  }

  var body: some View {
    // The controls stay put while the words scroll (founder, 2026-10-04: lock
    // the search bar and filters so only the words move). One card drawn as two
    // halves: the top half is the section HEADER, which the Dictionary pane's
    // `LazyVStack(pinnedViews: .sectionHeaders)` pins to its top edge; the
    // words are the section's content and scroll underneath it.
    Section {
      listCard
    } header: {
      headerCard
    }
  }

  /// Top half of the card: Enable Dictionary, the search-and-actions toolbar, the category
  /// filters with the count, and the column names with Mass edit. Everything that acts on
  /// the list, so all of it stays reachable while the words scroll.
  private var headerCard: some View {
    // #2492: no "Your Words" repeated here — the selected tab in the strip
    // already says it. The count lives inside the card, at the end of the filter row (#5472).
    CardHalf(edge: .top) {
      // Founder 2026-12-07: the switch lives with the words it turns on, as on Dictation.
      BrandedRow(showDivider: true) {
        DictionaryEnableRow(isEnabled: $dictionaryEnabled)
      }

      // #5472: the Snippets toolbar, shared: search, then Import, Export and the filled
      // Add word last, on one row (search above the buttons when the pane is too narrow).
      // It replaced a count-and-buttons row above a search-and-Mass-edit row.
      BrandedRow(showDivider: true) {
        LibraryToolbar(
          placeholder: Self.searchPlaceholder, searchFocused: $searchFocused,
          isSearchEnabled: !searchAndFiltersPaused
        ) {
          searchField
        } trailing: {
          clearSearchButton
        } actions: {
          actions
        }
      }

      // #2494: category filter pills, directly under search, with the word count at the
      // row's end (#5472). Wraps to a second line rather than scrolling sideways: this row
      // is short (7 pills) and the pane narrows with the window.
      BrandedRow(showDivider: true) {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          categoryFilterRow
            .frame(maxWidth: .infinity, alignment: .leading)
          wordCountLabel
        }
      }

      if list.hasLibrary,
        Self.showsSelectionScopeLine(
          isSelecting: isSelecting, hidden: list.hiddenSelectedCount,
          showSelectedOnly: list.showSelectedOnly)
      {
        BrandedRow(showDivider: true) {
          selectionScopeLine
        }
      }
      // #5007: the table's column names, last in the pinned half so they stay
      // above the words they name. #5472: this line also carries Mass edit and, while it
      // is on, the bulk actions, so it stays while selecting even when a search shows no
      // words: Cancel must stay reachable.
      if list.hasLibrary, !filteredWords.isEmpty || isSelecting {
        BrandedRow(showDivider: true) {
          columnHeader
        }
      }
    }
    // The pane pins this header only while it fits (`DictionaryPageView`), so it
    // reports its own height.
    // The same reader measures the card's width: the table's one column decision.
    .background(
      GeometryReader { proxy in
        Color.clear.preference(key: DictionaryPinnedHeaderHeightKey.self, value: proxy.size.height)
          .onAppear { contentWidth = proxy.size.width }
          .onChange(of: proxy.size.width) { _, width in contentWidth = width }
      })
    // The page's modifiers ride on the header, which is always rendered;
    // a modifier on the `Section` itself would wrap it and lose the pinning.
    // Every page starts at its first row. Keyed on the page rather than fired
    // from the buttons, so it also covers the clamps that reset to page one
    // when a search or category filter shortens the list.
    .onChange(of: list.currentPage) { _, _ in scrollToTop() }
    // The list is prepared here, where the library changes, not while drawing
    // (#4086). `initial: true` hands over the library the first time the view
    // appears; the selection pruning (#1703) lives in `libraryChanged`.
    .onChange(of: customWordsCoordinator.customWordsRevision, initial: true) { _, revision in
      list.probe = customWordsProbe
      list.libraryChanged(allWords, revision: revision)
    }
    .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
      list.localeChanged()
    }
    .sheet(item: $editingWord) { word in
      CustomWordEditSheet(
        word: word,
        wordSuggestionService: customWordsCoordinator.suggestionService,
        // #3975: a user's own edit or delete is their "no" for a learned pair.
        // `word` is the sheet's item, fixed when it opened: the base both commands
        // compare against under the lock (#4086), never the draft.
        onSave: { draft in
          await customWordsCoordinator.updateByUser(base: word, draft: draft)
        },
        onDelete: {
          await customWordsCoordinator.deleteByUser(shownAs: word)
        }
      )
    }
    .sheet(item: $pendingBulkDelete) { request in
      BulkDeleteConfirmSheet(
        ids: request.ids,
        onDeleted: {
          list.selectedIDs.subtract(request.ids)
          // The delete can finish after this sheet closed and another opened (#4086): it
          // closes only its own sheet.
          guard pendingBulkDelete?.id == request.id else { return }
          list.showSelectedOnly = false
          isSelecting = false
          pendingBulkDelete = nil
        },
        onCancel: { pendingBulkDelete = nil }
      )
    }
  }

  /// Bottom half of the card: the words themselves and the page controls.
  private var listCard: some View {
    CardHalf(edge: .bottom) {
      // List or empty state
      if !list.hasLibrary {
        // Not handed the library yet: show no message rather than "No words yet".
        EmptyView()
      } else if pagedWords.isEmpty {
        BrandedRow(showDivider: false) {
          Text(emptyStateMessage)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
      } else {
        ForEach(Array(pagedWords.enumerated()), id: \.element.id) { idx, word in
          BrandedRow(showDivider: idx < pagedWords.count - 1 || pageCount > 1) {
            termRow(for: word)
          }
        }
      }

      // Pagination (only shown when filtered count exceeds one page)
      if pageCount > 1 {
        BrandedRow(showDivider: false) {
          HStack {
            Button {
              if list.currentPage > 0 { list.currentPage -= 1 }
            } label: {
              Image(systemName: "chevron.left")
                .settingsHoverQuiet(isEnabled: list.currentPage > 0)
                .minimumHitRegion()
            }
            .buttonStyle(.plain)
            .disabled(list.currentPage == 0)
            .accessibilityLabel("Previous page")
            Spacer()
            Text("Page \(list.currentPage + 1) of \(pageCount)")
              .font(.stHelper)
              .foregroundStyle(.stTextSecondary)
            Spacer()
            Button {
              if list.currentPage < pageCount - 1 { list.currentPage += 1 }
            } label: {
              Image(systemName: "chevron.right")
                .settingsHoverQuiet(isEnabled: list.currentPage < pageCount - 1)
                .minimumHitRegion()
            }
            .buttonStyle(.plain)
            .disabled(list.currentPage >= pageCount - 1)
            .accessibilityLabel("Next page")
          }
        }
      }
    }
  }

  /// The column names (#5007), at the places `WordTableLayout` gives every row's columns,
  /// and at the trailing end the list's Mass edit controls (#5472).
  private var columnHeader: some View {
    WordTableHeaderLayout {
      columnTitle(WordTableCopy.word)
      columnTitle(WordTableCopy.category)
      if showsAliasColumn {
        columnTitle(WordTableCopy.fixesWhenYouSay)
      }
      // The Edit column is exactly as wide as a row's Edit button, in every language.
      editColumnPlaceholder
      WrappingHStack(spacing: 8) {
        selectionControls
      }
    }
  }

  private func columnTitle(_ title: LocalizedStringResource) -> some View {
    Text(title)
      .font(.stHelper)
      .fontWeight(.semibold)
      .foregroundStyle(.stTextSecondary)
      .lineLimit(1)
      .accessibilityAddTraits(.isHeader)
  }

  /// An Edit button that does nothing and is never seen, heard or clicked. It holds the
  /// Edit column's width wherever no live Edit button is drawn: the header, and rows
  /// while Mass edit is on.
  private var editColumnPlaceholder: some View {
    Button {} label: {
      EnviousButtonLabel("Edit")
    }
    .settingsButton(isEnabled: true)
    .disabled(true)
    .hidden()
    .accessibilityHidden(true)
  }

  private func termRow(for word: CustomWord) -> some View {
    WordTableLayout {
      wordCell(for: word)
      Text(Self.usageSubtitle(category: word.category, frequencyUsed: word.frequencyUsed))
        .foregroundStyle(.stTextSecondary)
        .lineLimit(2)
      if showsAliasColumn {
        Text(list.aliasesText(for: word.id))
          .foregroundStyle(.stTextSecondary)
          .lineLimit(2)
          .truncationMode(.tail)
      }
      // Edit is unavailable while selecting — structurally, not merely by
      // convention, so the two sheets this section presents never both
      // apply to the same row at once. The placeholder only keeps the width.
      if isSelecting {
        editColumnPlaceholder
      } else {
        Button {
          customWordsProbe?.emit(.editRequested(wordID: word.id))
          editingWord = word
        } label: {
          EnviousButtonLabel("Edit")
        }
        .settingsButton(isEnabled: true)
      }
    }
  }

  /// The Word column: the word, its learned mark, and while Mass edit is on, its checkbox.
  @ViewBuilder
  private func wordCell(for word: CustomWord) -> some View {
    if isSelecting, filteredSelectableIDs.contains(word.id) {
      Toggle(
        isOn: Binding(
          get: { list.selectedIDs.contains(word.id) },
          set: { selected in
            if selected {
              list.selectedIDs.insert(word.id)
            } else {
              list.selectedIDs.remove(word.id)
            }
          }
        )
      ) {
        termLabel(for: word)
      }
      .toggleStyle(.checkbox)
    } else {
      termLabel(for: word)
    }
  }

  private func termLabel(for word: CustomWord) -> some View {
    HStack(spacing: 5) {
      Text(word.canonical)
        .font(.body)
      // #996: the app learned this word, or one of its sound-alikes, from
      // the user's own edits. One predicate, shared with the filter.
      if word.isAutoLearned {
        Image(systemName: "sparkles")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(Color.stAccent)
          .accessibilityLabel(CustomTermProvenanceCopy.learnedFromYourEdits)
      }
    }
  }

  /// Whole phrases chosen by count, never "word" or "words" spliced in (#3142).
  static func wordCountLabel(_ count: Int) -> String {
    count == 1
      ? String(localized: "1 word", comment: "Your Words: the word count at the end of the category filter row.")
      : String(
        localized: "\(String(count)) words",
        comment:
          "Your Words: the word count at the end of the category filter row. %@ is the number of words, never 1.")
  }

  /// The count of words showing, drawn as Snippets draws its count (#5472).
  private var wordCountLabel: some View {
    Text(Self.wordCountLabel(filteredWords.count))
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      .lineLimit(1)
      .fixedSize(horizontal: true, vertical: false)
  }

  /// #2494: one button per `WordCategory` plus "All categories," selected
  /// state driven by `list.category`. `WrappingHStack` (not a horizontal
  /// scroller) so the row is fully visible and never hides a category behind
  /// a scroll gesture.
  private var categoryFilterRow: some View {
    WrappingHStack(spacing: 6) {
      categoryFilterButton(
        title: String(localized: SettingsItemCopy.Dictionary.allCategories),
        isSelected: list.category == nil
      ) {
        list.category = nil
      }
      ForEach(WordCategory.allCases, id: \.self) { category in
        categoryFilterButton(title: category.displayName, isSelected: list.category == category) {
          list.category = category
        }
      }
      // #996: not a category. Its own selected state, combined with the
      // category button by AND, so "Person + Auto-learned" is one click each.
      categoryFilterButton(title: CustomTermProvenanceCopy.filterPill, isSelected: list.autoLearnedOnly) {
        list.autoLearnedOnly.toggle()
      }
    }
    // Paused in Show selected: dimmed and not clickable (`searchAndFiltersPaused`).
    .disabled(searchAndFiltersPaused)
    .opacity(searchAndFiltersPaused ? SearchFieldBox<EmptyView, EmptyView>.pausedOpacity : 1)
    .settingsMapRegistration(.yourWordsCategoryFilter)
  }

  private func categoryFilterButton(title: String, isSelected: Bool, action: @escaping () -> Void)
    -> some View
  {
    let outline = EnviousButtonFace.roundedRectangle
    return Button(action: action) {
      Text(title)
        .font(.stHelper)
        .fontWeight(isSelected ? .semibold : .regular)
        .foregroundStyle(isSelected ? Color.stAccent : Color.stTextSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
          outline
            .fill(isSelected ? Color.stAccentLight : Color.stTextPrimary.opacity(0.04))
        }
        .overlay {
          // #2494 review: a filled Shape overlay is hit-testable even where
          // its own fill is invisible, so an undecorated stroke sitting over
          // the text can steal the tap from the Button underneath it.
          if isSelected {
            outline
              .strokeBorder(Color.stAccent.opacity(0.35), lineWidth: 1)
              .allowsHitTesting(false)
          }
        }
        // Keep the hover feedback aligned with the visible outline.
        .settingsHoverRow(cornerRadius: outline.cornerSize.width)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }

  /// The visible placeholder of the search field.
  static var searchPlaceholder: String {
    String(localized: "Search words", comment: "Dictionary page, search field placeholder")
  }

  /// The search text field; `LibraryToolbar` draws the box around it (founder, 2026-08-29: a
  /// field drawn as bare text on the card left it "unclear where people need to type").
  private var searchField: some View {
    TextField(Self.searchPlaceholder, text: Bindable(list).query)
      .textFieldStyle(.plain)
      // #4545: a placeholder alone gives the field no accessible name.
      .accessibilityLabel(Text(SettingsItemCopy.Dictionary.searchWords))
      .focused($searchFocused)
      .settingsArrivalFocusControl(textEntry: true) {
        searchFocused = true
      }
      .settingsMapRegistration(.yourWordsSearch)
  }

  /// Empties the search text only: the category, Auto-learned and the selection stay.
  private var clearSearchButton: some View {
    SearchFieldClearButton(
      isVisible: !list.query.isEmpty, label: SettingsItemCopy.Dictionary.clearSearch
    ) {
      list.query = ""
      searchFocused = true
    }
    .settingsArrivalFocusControl()
    .settingsMapRegistration(.yourWordsClearSearch)
  }

  private var searchAndFiltersPaused: Bool {
    Self.searchAndFiltersPaused(showSelectedOnly: list.showSelectedOnly)
  }

  /// Mass edit's Show selected lists the ticked words whatever the search and filters say
  /// (`CustomTermListProjection` ignores them meanwhile), so the search box and the filter pills
  /// are drawn disabled until Back to the list: a control that looks live must do something.
  static func searchAndFiltersPaused(showSelectedOnly: Bool) -> Bool { showSelectedOnly }

  /// Says what the filter hides from the selection (only when something is hidden), with
  /// Show selected to reveal it; inside Show selected, a way back to the list. Both only
  /// change the view: the selection and Delete are untouched.
  private var selectionScopeLine: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(
        list.showSelectedOnly
          ? Self.showingSelectedLabel
          : Self.hiddenSelectionLabel(
            selected: list.selectedIDs.count, hidden: list.hiddenSelectedCount)
      )
      .font(.stHelper)
      .foregroundStyle(.stTextSecondary)
      Spacer(minLength: 0)
      Button {
        list.showSelectedOnly.toggle()
      } label: {
        EnviousButtonLabel(
          verbatim: list.showSelectedOnly ? Self.backToListLabel : Self.showSelectedLabel)
      }
      .settingsButton(.quiet, isEnabled: true)
      .fixedSize()
    }
  }

  static func hiddenSelectionLabel(selected: Int, hidden: Int) -> String {
    String(
      localized: "\(String(selected)) selected · \(String(hidden)) hidden by the search or filters",
      comment:
        "Your Words, Mass edit: the first %@ is how many words are ticked, the second how many of them the search or filters are hiding. Written so no word changes with the numbers.")
  }

  /// The line shows only while selecting, and only when it has something to say: some selected
  /// words are hidden, or the Show selected view is on (so its way back stays reachable).
  static func showsSelectionScopeLine(isSelecting: Bool, hidden: Int, showSelectedOnly: Bool)
    -> Bool
  {
    isSelecting && (hidden > 0 || showSelectedOnly)
  }

  static var showSelectedLabel: String {
    String(
      localized: "Show selected",
      comment:
        "Your Words, Mass edit: button that lists the ticked words, including those the search or filters hide."
    )
  }

  static var backToListLabel: String {
    String(
      localized: "Back to the list",
      comment:
        "Your Words, Mass edit: button that leaves the ticked-words view and returns to the search and filters."
    )
  }

  static var showingSelectedLabel: String {
    String(
      localized: "Showing only the selected words. Search and filters are paused.",
      comment:
        "Your Words, Mass edit: line shown while the list is limited to the ticked words; the search box and filters have no effect until the user goes back."
    )
  }

  /// The trailing end of the column-name line (#5472): "Mass edit" when idle (only offered
  /// if there is anything selectable in the current filtered set), or Select All / Deselect
  /// All, Delete and Cancel while selecting. With nothing selectable, the Edit column's name.
  @ViewBuilder
  private var selectionControls: some View {
    if isSelecting {
      let allSelected =
        !filteredSelectableIDs.isEmpty && filteredSelectableIDs.isSubset(of: list.selectedIDs)
      Button {
        list.selectedIDs = CustomTermListPolicy.toggledSelection(
          current: list.selectedIDs, target: filteredSelectableIDs)
      } label: {
        EnviousButtonLabel(allSelected ? "Deselect All" : "Select All")
      }
      .settingsButton(isEnabled: !filteredSelectableIDs.isEmpty)
      .fixedSize()

      // The one irreversible action on this page, so it carries the destructive role and
      // look, and says how many words it will delete. It used to sit on its own bar under
      // the search row, shown once something was selected (founder 2026-07-24: never below
      // a page of words); this line is pinned above the words, so it is never below them.
      let selectedCount = list.selectedIDs.count
      Button(role: .destructive) {
        pendingBulkDelete = BulkDeleteRequest(ids: list.selectedIDs)
      } label: {
        if selectedCount > 0 {
          EnviousButtonLabel(verbatim: Self.deleteSelectedLabel(selectedCount))
        } else {
          EnviousButtonLabel("Delete…")
        }
      }
      .settingsButton(isEnabled: selectedCount > 0)
      .fixedSize()

      Button {
        list.selectedIDs = []
        list.showSelectedOnly = false
        isSelecting = false
      } label: {
        EnviousButtonLabel("Cancel")
      }
      .settingsButton(.quiet, isEnabled: true)
      .fixedSize()
    } else if !filteredSelectableIDs.isEmpty {
      // "Mass edit", not "Select": founder, 2026-10-04, people did not read
      // "Select" as the way to act on many words at once.
      Button {
        isSelecting = true
      } label: {
        EnviousButtonLabel(SettingsItemCopy.Dictionary.massEdit)
      }
      .settingsButton(isEnabled: true)
      .fixedSize()
      .settingsMapRegistration(.yourWordsMassEdit)
    } else {
      editColumnPlaceholder
        .overlay { columnTitle(WordTableCopy.edit) }
    }
  }

  /// The bulk Delete button's label with the number of words it deletes; the confirmation
  /// that follows names them.
  static func deleteSelectedLabel(_ count: Int) -> String {
    String(
      localized: "Delete \(String(count))…",
      comment:
        "Your Words, Mass edit: button that deletes the ticked words after a confirmation. %@ is how many are ticked.")
  }

  /// "<Category> · used N times" when frequencyUsed > 0; just the category
  /// otherwise. Hides the "0 times" case to avoid looking like a bug.
  static func usageSubtitle(category: WordCategory, frequencyUsed: Int) -> String {
    let categoryLabel = category.displayName
    if frequencyUsed > 0 {
      return frequencyUsed == 1
        ? String(
          localized: "\(categoryLabel) · used 1 times",
          comment:
            "Your Words: under a word. %@ is its category. The English says 1 times; translate naturally for one use."
        )
        : String(
          localized: "\(categoryLabel) · used \(String(frequencyUsed)) times",
          comment:
            "Your Words: under a word. the first %@ is its category, the second how many times it was used (never 1)."
        )
    }
    return categoryLabel
  }
}

/// Column names of the Your Words table (#5007).
enum WordTableCopy {
  static let word = LocalizedStringResource(
    "Word", comment: "Your Words table: column heading over each saved word.")
  static let category = LocalizedStringResource(
    "Category", comment: "Your Words table: column heading over each word's category.")
  static let fixesWhenYouSay = LocalizedStringResource(
    "Fixes when you say",
    comment:
      "Your Words table: column heading over the misheard forms each word corrects, for example 'cube nets' for Kubernetes.")
  static let edit = LocalizedStringResource(
    "Edit", comment: "Your Words table: column heading over each row's Edit button.")
}

/// One line of the Your Words table (#5007): the text columns share the width left
/// after the last cell (the Edit column, at its own size) by fixed fractions, so the
/// header and every row, given the same width, put each column at the same place.
/// Three text cells are Word, Category and Fixes when you say; two drop the last.
/// A `Layout`, not a `GeometryReader` per row and not a SwiftUI `Table`.
struct WordTableLayout: Layout {
  static var spacing: CGFloat { 12 }
  /// Word, Category, Fixes when you say (the approved mock's 1.4fr 1fr 1.6fr).
  static var fractions: [CGFloat] { [1.4, 1, 1.6] }

  /// The text columns' widths for a line `width` wide whose last cell is `actionWidth`.
  static func textColumnWidths(width: CGFloat, actionWidth: CGFloat, textColumns: Int) -> [CGFloat] {
    let shares = Array(fractions.prefix(textColumns))
    let total = shares.reduce(0, +)
    guard total > 0 else { return [] }
    let free = max(0, width - actionWidth - spacing * CGFloat(shares.count))
    return shares.map { free * $0 / total }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let action = subviews.last else { return .zero }
    let actionSize = action.sizeThatFits(.unspecified)
    let texts = subviews.dropLast()
    let width =
      proposal.width
      ?? texts.reduce(actionSize.width) { $0 + $1.sizeThatFits(.unspecified).width + Self.spacing }
    let widths = Self.textColumnWidths(
      width: width, actionWidth: actionSize.width, textColumns: texts.count)
    let height = zip(texts, widths).reduce(actionSize.height) {
      max($0, $1.0.sizeThatFits(ProposedViewSize(width: $1.1, height: nil)).height)
    }
    return CGSize(width: width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard let action = subviews.last else { return }
    let actionSize = action.sizeThatFits(.unspecified)
    let texts = subviews.dropLast()
    let widths = Self.textColumnWidths(
      width: bounds.width, actionWidth: actionSize.width, textColumns: texts.count)
    var x = bounds.minX
    for (text, width) in zip(texts, widths) {
      text.place(
        at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
        proposal: ProposedViewSize(width: width, height: nil))
      x += width + Self.spacing
    }
    action.place(
      at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
      proposal: ProposedViewSize(actionSize))
  }
}

/// The Your Words table's header line (#5472). Subviews: the column names, then a view as
/// wide as the Edit column, then the trailing controls (Mass edit, or the bulk actions).
/// The names sit where `WordTableLayout` puts every row's columns for that Edit width, so
/// they stay over their columns; the controls end at the trailing edge, over the Edit
/// buttons. When the controls would cover the last name, they take a line of their own
/// above the names instead, and wrap if even that line is too narrow.
struct WordTableHeaderLayout: Layout {
  static var lineGap: CGFloat { 8 }

  private struct Plan {
    var titleWidths: [CGFloat]
    var titlesHeight: CGFloat
    var controls: CGSize
    var stacked: Bool
    var size: CGSize
  }

  private func plan(width proposed: CGFloat?, subviews: Subviews) -> Plan? {
    guard subviews.count >= 2 else { return nil }
    let titles = subviews.dropLast(2)
    let column = subviews[subviews.count - 2]
    let controls = subviews[subviews.count - 1]
    let columnSize = column.sizeThatFits(.unspecified)
    let controlsIdeal = controls.sizeThatFits(.unspecified)
    let width =
      proposed.flatMap { $0.isFinite ? $0 : nil }
      ?? titles.reduce(controlsIdeal.width) { $0 + $1.sizeThatFits(.unspecified).width + WordTableLayout.spacing }
    let widths = WordTableLayout.textColumnWidths(
      width: width, actionWidth: columnSize.width, textColumns: titles.count)
    var x: CGFloat = 0
    var lastTitleEnd: CGFloat = 0
    var titlesHeight = columnSize.height
    for (title, columnWidth) in zip(titles, widths) {
      let ideal = title.sizeThatFits(.unspecified)
      lastTitleEnd = x + min(ideal.width, columnWidth)
      titlesHeight = max(
        titlesHeight, title.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)).height)
      x += columnWidth + WordTableLayout.spacing
    }
    let stacked = lastTitleEnd + WordTableLayout.spacing > width - controlsIdeal.width
    if stacked {
      let controlsSize = controls.sizeThatFits(
        ProposedViewSize(width: min(controlsIdeal.width, width), height: nil))
      return Plan(
        titleWidths: widths, titlesHeight: titlesHeight, controls: controlsSize, stacked: true,
        size: CGSize(width: width, height: controlsSize.height + Self.lineGap + titlesHeight))
    }
    return Plan(
      titleWidths: widths, titlesHeight: titlesHeight, controls: controlsIdeal, stacked: false,
      size: CGSize(width: width, height: max(titlesHeight, controlsIdeal.height)))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    plan(width: proposal.width, subviews: subviews)?.size ?? .zero
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    guard let plan = plan(width: bounds.width, subviews: subviews) else { return }
    let titles = subviews.dropLast(2)
    let column = subviews[subviews.count - 2]
    let controls = subviews[subviews.count - 1]
    let titlesMidY =
      plan.stacked ? bounds.maxY - plan.titlesHeight / 2 : bounds.midY
    var x = bounds.minX
    for (title, width) in zip(titles, plan.titleWidths) {
      title.place(
        at: CGPoint(x: x, y: titlesMidY), anchor: .leading,
        proposal: ProposedViewSize(width: width, height: nil))
      x += width + WordTableLayout.spacing
    }
    column.place(
      at: CGPoint(x: bounds.maxX, y: titlesMidY), anchor: .trailing, proposal: .unspecified)
    let controlsY = plan.stacked ? bounds.minY + plan.controls.height / 2 : bounds.midY
    controls.place(
      at: CGPoint(x: bounds.maxX, y: controlsY), anchor: .trailing,
      proposal: ProposedViewSize(plan.controls))
  }
}

/// The height of the Your Words controls that the Dictionary pane pins.
struct DictionaryPinnedHeaderHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// One half of a `BrandedSection`-style card: the same fill, radius and
/// hairline, with the corners and border only on its own outer edge. Two halves
/// stacked with no gap draw one card, which lets the top half be pinned while
/// the bottom half scrolls under it.
private struct CardHalf<Content: View>: View {
  enum Edge { case top, bottom }

  let edge: Edge
  @ViewBuilder let content: Content

  init(edge: Edge, @ViewBuilder content: () -> Content) {
    self.edge = edge
    self.content = content()
  }

  private var shape: UnevenRoundedRectangle {
    let r = SettingsLayout.sectionRadius
    return edge == .top
      ? UnevenRoundedRectangle(topLeadingRadius: r, topTrailingRadius: r)
      : UnevenRoundedRectangle(bottomLeadingRadius: r, bottomTrailingRadius: r)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Opaque: the pinned top half covers the words scrolling beneath it. In Sunlit it draws
    // the page picture under the frost, so it matches the frosted half below (#5452).
    .background(SunlitOpaqueCardFill(base: .stSectionBg))
    .overlay(
      // The border runs one point past the open edge, and the clip below cuts
      // it there, so the seam between the halves carries no line of its own.
      shape
        .strokeBorder(Color.stDivider, lineWidth: 1)
        .padding(edge == .top ? .bottom : .top, -1)
        .allowsHitTesting(false)
    )
    .clipShape(shape)
  }
}
