import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

/// The Snippets page (#628), built to the approved Claude Design prototype
/// (`docs/feature-requests/issue-628-design/EnviousWispr Snippets.dc.html`).
///
/// The explainer and keyword share one card (#3385); the list retains its empty state. Laid out
/// to mockup 14 (founder, 2026-10-03: "You didn't update the snippets UX").
/// Import (#2997) opens the review-then-commit sheet from the place the design gives its button.
/// Single-screen exception: the list and its retained states stay together in this file.
struct SnippetsView: View {
  @Environment(SnippetsCoordinator.self) private var coordinator
  /// #5268: only for the switching card's saved hidden flag.
  @Environment(SettingsManager.self) private var settings

  @State private var query: String

  /// `initialQuery` lets a render test show the list mid-search (the Clear button, #3482); the
  /// app always opens it empty.
  init(initialQuery: String = "") {
    _query = State(initialValue: initialQuery)
  }
  /// ONE route for both sheets, so the two can never be presented at once: two independent
  /// `.sheet(item:)` states are not mutually exclusive, and macOS 14 behaviour with two
  /// presented sheets is unverified (plan §3.5).
  @State private var sheetRoute: SnippetsSheetRoute?
  /// The row under the pointer, so its chevron can light up with the shared row tint.
  @State private var hoveredSnippetID: Snippet.ID?
  @State private var keywordField = ""
  /// The newest keyword submission. Only its receipt may reset the field (#4930 phase 6).
  @State private var keywordAction: UUID?
  /// The text the app last put in the field (opening, a published keyword, a reset). The
  /// field is "edited" only when it differs from this.
  @State private var keywordSetByApp = ""
  /// True once the person typed in the field since the app last set it. Only a dirty field can
  /// submit on focus loss, whatever it shows, so an untouched field that has not yet caught up
  /// with a published keyword can never write itself back.
  @State private var keywordDirty = false
  /// Held here rather than on the coordinator: an export never changes the store, so a failed
  /// one must not sit in the same slot as a failed save and read as though a snippet was lost.
  @State private var exportMessage: String?
  /// The keyword field commits on focus loss as well as on Return. Only `.onSubmit` meant a
  /// user could type a new keyword, click Add snippet, and be silently left on the old one,
  /// with nothing on screen saying Return was required.
  @FocusState private var keywordFocused: Bool
  @FocusState private var searchFocused: Bool
  /// #5268: where focus goes after the switching card's Dismiss button removes the card.
  @FocusState private var importFocused: Bool
  @AccessibilityFocusState private var importVoiceOverFocused: Bool

  var body: some View {
    SettingsContentView {
      // #3034: opens the import on the app picker. #5268: until its Dismiss button hides it for good here.
      if !settings.switchingCardHiddenOnSnippets {
        SwitchingFromAnotherAppCard(
          title: SwitchingFromAnotherAppCopy.snippetsTitle,
          subtitle: SwitchingFromAnotherAppCopy.snippetsSubtitle(
            names: SnippetImportAppRegistry.v1.displayNames),
          action: { sheetRoute = SnippetsSheetRoute.switchingCardImport },
          onHide: {
            settings.switchingCardHiddenOnSnippets = true
            importFocused = true
            importVoiceOverFocused = true
          })
      }
      keywordCard
      listCard
    }
    .environment(\.settingsPR1Density, true)
    .onAppear {
      setKeywordField(coordinator.keyword)
      // Another copy of the app may have changed or broken the file; the ordered refresh
      // updates the list and the banner without reading the disk on the main actor.
      _ = coordinator.admitRefresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
      _ in _ = coordinator.admitRefresh()
    }
    // A refresh from disk (an import's review, an export) can adopt a keyword another
    // EnviousWispr process changed; the field follows unless the user is typing in it, or
    // leaving the untouched field would write the old keyword back.
    .onChange(of: coordinator.keyword) { _, keyword in
      if let shown = Self.fieldUpdate(
        published: keyword, focused: keywordFocused, submissionPending: keywordAction != nil,
        edited: keywordDirty)
      {
        setKeywordField(shown)
      }
    }
    // The page behind an open sheet dims, as in mockup 15 (founder, 2026-10-03).
    .overlay {
      if sheetRoute != nil {
        Color.black.opacity(0.4).allowsHitTesting(false).accessibilityHidden(true)
      }
    }
    .sheet(item: $sheetRoute) { route in
      switch route {
      case .edit(let draft):
        SnippetEditSheet(draft: draft, keyword: coordinator.keyword)
      case .importSnippets:
        importSheet(startingWith: nil)
      case .importSnippetsFromApp:
        importSheet(startingWith: .app)
      }
    }
  }

  /// Closures, not the coordinator: the sheet reads the list FROM DISK at each
  /// comparison so a stale rebuild sees what another process wrote, and commits
  /// through the coordinator's one import writer.
  private func importSheet(startingWith method: SnippetImportFlowModel.Method?)
    -> SnippetImportSheet
  {
    SnippetImportSheet(
      dependencies: .live(
        existingSnippets: { try await coordinator.admitRefresh().result().snippetsForReview() },
        commit: { plan in
          let receipt = coordinator.admitImport(plan)
          return { await receipt.result() }
        }),
      startingWith: method)
  }

  // MARK: - Keyword

  /// The mockup's top card (founder, 2026-10-03): the braces tile beside the headline, then
  /// the keyword on one line with its field inline and the hint after it.
  private var keywordCard: some View {
    BrandedSection {
      BrandedRow {
        HStack(alignment: .top, spacing: 14) {
          Image(systemName: "curlybraces")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.stAccent)
            .frame(width: 40, height: 40)
            .background(Color.stAccentLight, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
              RoundedRectangle(cornerRadius: 10).strokeBorder(Color.stAccent.opacity(0.25), lineWidth: 1)
                .allowsHitTesting(false))
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 6) {
            Text(SnippetsSettingsCopy.headline).settingsRowTitle()
            Text(SnippetsSettingsCopy.bodyShown)
              .font(.stRowHelper)
              .foregroundStyle(.stTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .settingsMapRegistration(.snippets)
        }
      }
      BrandedRow(showDivider: voiceExample != nil) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) { keywordLabel; keywordInput; keywordHint; Spacer(minLength: 0) }
          VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) { keywordLabel; keywordInput }
            keywordHint
          }
        }
      }
      if let example = voiceExample {
        BrandedRow(showDivider: false) {
          voiceExampleView(example)
        }
      }
    }
  }

  private var keywordLabel: some View {
    HStack(spacing: 10) {
      SettingsRowIcon(systemName: "mic")
      Text(SettingsItemCopy.Snippets.keyword).settingsRowLabel()
    }
    .accessibilityHidden(true)
  }

  private var keywordInput: some View {
    TextField("", text: $keywordField)
      .accessibilityLabel(Text(SettingsItemCopy.Snippets.keyword))
      .settingsArrivalFocusControl(textEntry: true) { keywordFocused = true }
      .settingsMapRegistration(.snippetKeyword)
      .focused($keywordFocused)
      .settingsFieldChrome(focused: $keywordFocused)
      .frame(width: 200)
      .onSubmit { commitKeyword() }
      // An app assignment arrives here equal to `keywordSetByApp`; anything else was typed.
      .onChange(of: keywordField) { _, text in
        if text != keywordSetByApp { keywordDirty = true }
      }
      .onChange(of: keywordFocused) { _, focused in
        // Leaving an untouched field submits nothing: it may still hold a value from before
        // startup published the saved keyword.
        if !focused,
          Self.submitsOnFocusLoss(
            field: keywordField, willBeSaved: coordinator.effectiveKeyword, dirty: keywordDirty)
        {
          commitKeyword()
        }
      }
  }

  /// The short hint inline, with the full rule behind "?".
  private var keywordHint: some View {
    HStack(spacing: 6) {
      Text(SnippetsSettingsCopy.keywordShort)
        .font(.stRowHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      SettingsInfoButton(
        rowTitle: String(localized: SettingsItemCopy.Snippets.keyword), tooltip: nil
      ) {
        SettingsHelpText(text: String(localized: SnippetsSettingsCopy.keywordHelp))
      }
    }
  }

  /// The one concrete instruction on the screen, built from the saved keyword and a trigger the
  /// person ACTUALLY HAS, never from a literal: a hardcoded "my email" became a lie the moment
  /// they renamed or deleted that starter. An untouched starter may show its fictional text,
  /// labelled as an example; a personal snippet shows its trigger only, because its text can be
  /// private. With no snippets there is no honest example, so none is shown and the empty list
  /// invites the first one.
  private var voiceExample: SnippetVoiceExample? {
    guard !coordinator.storeUnreadable, let first = coordinator.snippets.first else { return nil }
    return SnippetVoiceExample(
      keyword: coordinator.keyword, trigger: first.trigger,
      starterText: SnippetStarters.isUneditedExample(first) ? oneLine(first.expansion) : nil)
  }

  private func voiceExampleView(_ example: SnippetVoiceExample) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      SettingsRowIcon(systemName: "mic")
      VStack(alignment: .leading, spacing: 4) {
        Text(example.sayLine)
          .font(.stRowHelper)
          .foregroundStyle(.stTextBody)
          .fixedSize(horizontal: false, vertical: true)
        Text(example.aloneLine)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }
    .accessibilityElement(children: .combine)
  }

  /// What a PUBLISHED keyword does to the field: it replaces the text unless a submission is
  /// waiting for its receipt (an older value must not overwrite that draft; the newer receipt
  /// resets the field itself) or the person is typing in it (focused and edited). An untouched
  /// field takes the published keyword even while focused.
  static func fieldUpdate(
    published: String, focused: Bool, submissionPending: Bool, edited: Bool
  ) -> String? {
    (submissionPending || (focused && edited)) ? nil : published
  }

  /// Focus loss submits only a field the person typed in (`dirty`) AND that differs from the
  /// value that will end up saved: the newest pending submission when there is one, otherwise
  /// the published keyword. An untouched field never submits, whatever it shows or has not yet
  /// caught up to; typing the previous keyword back over a pending edit does (it is dirty and
  /// differs from the pending value).
  static func submitsOnFocusLoss(field: String, willBeSaved: String, dirty: Bool) -> Bool {
    dirty && field != willBeSaved
  }

  /// What the NEWEST submission's receipt does to the field: show the saved keyword, unless the
  /// person typed again since submitting (that text is theirs and blur will submit it) or a
  /// newer submission owns the field.
  static func fieldAfterReceipt(
    field: String, submitted: String, isNewest: Bool, published: String
  ) -> String? {
    (isNewest && field == submitted) ? published : nil
  }

  private func setKeywordField(_ text: String) {
    keywordSetByApp = text
    keywordField = text
    keywordDirty = false
  }

  private func commitKeyword() {
    // Admitted at the submission, before the field can change again. The coordinator compares
    // it with the pending submission too, so the last one wins.
    let submitted = keywordField
    guard let receipt = coordinator.submitKeyword(submitted) else { return }
    let action = UUID()
    keywordAction = action
    Task {
      _ = await receipt.result()
      let isNewest = keywordAction == action
      if isNewest { keywordAction = nil }
      // Read back the PUBLISHED keyword rather than keeping what was typed: a blank field
      // becomes the default and a refused one stays as it was, so the field must show what
      // was actually saved.
      if let shown = Self.fieldAfterReceipt(
        field: keywordField, submitted: submitted, isNewest: isNewest,
        published: coordinator.keyword)
      {
        setKeywordField(shown)
      }
    }
  }

  // MARK: - List

  private var listCard: some View {
    VStack(alignment: .leading, spacing: 7) {
      // The count sits on the heading line, right (mockup 14).
      SettingsSectionHeading(map: .id(.yourSnippets)) {
        if !coordinator.storeUnreadable, !coordinator.snippets.isEmpty {
          Text(countLabel).font(.stHelper).foregroundStyle(.stTextSecondary)
        }
      }
      BrandedSection {
        VStack(alignment: .leading, spacing: 0) {
          toolbar
          if coordinator.storeUnreadable {
            // NOT the empty state. An empty list is a lie the user would act on by adding
            // snippets over the top of ones that still exist.
            unreadableState
          } else if coordinator.snippets.isEmpty {
            emptyState
          } else {
            Divider().overlay(Color.stDivider)
            rows
          }
        }
      } footer: {
        if let message = coordinator.errorMessage ?? exportMessage {
          Text(message)
            .font(.stHelper)
            .foregroundStyle(.stError)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  /// The shared library toolbar (#5472) when there is a list to search; otherwise the
  /// buttons alone, at the trailing edge.
  private var toolbar: some View {
    Group {
      if !coordinator.storeUnreadable, !coordinator.snippets.isEmpty {
        LibraryToolbar(
          placeholder: String(localized: SettingsItemCopy.Snippets.search),
          searchFocused: $searchFocused
        ) {
          searchField
        } trailing: {
          // Empties the text only; the empty-result Clear search under the list stays too.
          SearchFieldClearButton(isVisible: !query.isEmpty, label: SettingsItemCopy.Snippets.clearSearch) {
            query = ""
            searchFocused = true
          }
        } actions: {
          actionButtons
        }
      } else {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 10) {
            Spacer(minLength: 0)
            actionButtons
          }
          WrappingHStack(spacing: 8) {
            actionButtons
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .padding(.horizontal, SettingsLayout.rowPaddingH)
    .padding(.vertical, SettingsLayout.rowPaddingV)
  }

  @ViewBuilder
  private var actionButtons: some View {
    // Enabled even when the store is unreadable, like Export: the import itself then
    // refuses with the coordinator's own sentence rather than the button going dark.
    // Shows "Import…"; the map title stays `SettingsItemCopy.Snippets.importSnippets`.
    LibraryToolbarButton(
      title: LibraryToolbarCopy.importFromSource, systemImage: "square.and.arrow.down"
    ) {
      sheetRoute = SnippetsSheetRoute.toolbarImport
    }
    .focused($importFocused)
    .accessibilityFocused($importVoiceOverFocused)
    .settingsMapRegistration(.snippetsImport)
    LibraryToolbarButton(
      title: SettingsItemCopy.Snippets.exportSnippets, systemImage: "square.and.arrow.up",
      isEnabled: !coordinator.snippets.isEmpty
    ) {
      let vocabulary = coordinator.vocabulary
      Task {
        let outcome = await SnippetsExportAction.run(
          vocabulary: vocabulary,
          currentVocabulary: { await coordinator.admitRefresh().result() })
        SnippetsExportAction.applyMessage(for: outcome, to: &exportMessage)
      }
    }
    .settingsMapRegistration(.snippetsExport)
    LibraryToolbarButton(title: SettingsItemCopy.Snippets.add, systemImage: "plus", isPrimary: true) {
      sheetRoute = .edit(SnippetDraft(snippet: nil))
    }
    .settingsMapRegistration(.snippetsAdd)
  }

  private var countLabel: String {
    let shown = coordinator.filtered(by: query).count
    let total = coordinator.snippets.count
    return Self.countLabel(
      shown: shown, total: total, searching: !query.trimmingCharacters(in: .whitespaces).isEmpty)
  }

  /// "N of M" while searching, else the whole count, by count (#3142).
  static func countLabel(shown: Int, total: Int, searching: Bool) -> String {
    if searching {
      return String(
        localized: "\(String(shown)) of \(String(total))",
        comment: "Snippets: count while searching. The first %@ is shown, the second the total.")
    }
    return total == 1
      ? String(localized: "1 snippet", comment: "Snippets: count above the list, one snippet.")
      : String(
        localized: "\(String(total)) snippets",
        comment: "Snippets: count above the list. %@ is the number of snippets, never 1.")
  }

  /// The page's own search text field; `LibraryToolbar` draws the box around it.
  private var searchField: some View {
    TextField(String(localized: SettingsItemCopy.Snippets.search), text: $query)
      .textFieldStyle(.plain)
      // #4545: a placeholder alone gives the field no accessible name.
      .accessibilityLabel(Text(SettingsItemCopy.Snippets.search))
      .focused($searchFocused)
      .settingsArrivalFocusControl(textEntry: true) {
        searchFocused = true
      }
      .settingsMapRegistration(.snippetsSearch)
  }

  @ViewBuilder
  private var rows: some View {
    let shown = coordinator.filtered(by: query)
    if shown.isEmpty {
      VStack(spacing: 8) {
        Text("No snippets match \u{201C}\(query.trimmingCharacters(in: .whitespaces))\u{201D}")
          .settingsRowLabel()
        Button {
          query = ""
        } label: {
          EnviousButtonLabel(SettingsItemCopy.Snippets.clearSearch)
        }
        .settingsButton(isEnabled: true)
        .settingsMapRegistration(.snippetsClearSearch)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 32)
    } else {
      ForEach(Array(shown.enumerated()), id: \.element.id) { index, snippet in
        if index > 0 { Divider().overlay(Color.stDivider) }
        row(snippet)
      }
    }
  }

  private func row(_ snippet: Snippet) -> some View {
    Button {
      sheetRoute = .edit(SnippetDraft(snippet: snippet))
    } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 7) {
            Text(snippet.trigger).settingsRowLabel()
            // Shown only while a starter is still exactly as it shipped. It is the one thing
            // standing between "John Doe" and a real message, and it disappears the moment the
            // user makes the snippet theirs, because the answer is recomputed from the text on
            // screen rather than stored.
            if SnippetStarters.isUneditedExample(snippet) { exampleTag }
          }
          // One line, ellipsised: an expansion can be a whole signature, and a list that grows
          // a row to fit one of them stops being scannable.
          Text(oneLine(snippet.expansion))
            .settingsHelperCopy()
            .lineLimit(1)
            .truncationMode(.tail)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(hoveredSnippetID == snippet.id ? Color.stAccent : Color.stTextTertiary)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, SettingsLayout.rowPaddingH)
      .padding(.vertical, SettingsLayout.rowPaddingV)
      // Rows run edge to edge inside a card that clips its own corners, so the tint is square.
      // Without it nothing on the row says it opens the editor.
      .settingsHoverRow(cornerRadius: 0)
      .onHover { inside in
        if inside {
          hoveredSnippetID = snippet.id
        } else if hoveredSnippetID == snippet.id {
          hoveredSnippetID = nil
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      SnippetStarters.isUneditedExample(snippet)
        ? "\(snippet.trigger), example, pastes \(oneLine(snippet.expansion))"
        : "\(snippet.trigger), pastes \(oneLine(snippet.expansion))")
  }

  /// The quiet tag on an untouched starter. Outlined rather than filled: it labels the row, and
  /// a filled accent pill would read as a recommendation to keep the example rather than a note
  /// that it is one.
  private var exampleTag: some View {
    Text("Example")
      .font(.stHelper.weight(.semibold))
      .foregroundStyle(Color.stTextSecondary)
      .padding(.horizontal, 7)
      .padding(.vertical, 1)
      .background(Capsule().strokeBorder(Color.stDivider, lineWidth: 1))
      .accessibilityHidden(true)
  }

  /// Line breaks flattened for the row preview only. The stored expansion keeps them — they are
  /// the point of the sign-off case.
  private func oneLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).joined(separator: " ")
  }

  private var unreadableState: some View {
    VStack(spacing: 10) {
      Image(systemName: "exclamationmark.triangle")
        .font(.system(size: 34, weight: .light))
        .foregroundStyle(.stWarning)
        .accessibilityHidden(true)
      Text("Your snippets could not be read").settingsRowTitle()
      Text(
        "They are still saved on your Mac. Nothing has been changed or deleted, and EnviousWispr will not write over them. Restart the app, and tell us if this keeps happening."
      )
      .settingsHelperCopy()
      .multilineTextAlignment(.center)
      .frame(maxWidth: 380)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 32)
  }

  // MARK: - Empty state

  private var emptyState: some View {
    VStack(spacing: 10) {
      Image(systemName: "curlybraces")
        .font(.system(size: 40, weight: .light))
        .foregroundStyle(Color.stAccent.opacity(0.25))
        .accessibilityHidden(true)
      Text("No snippets yet").settingsRowTitle()
      Text(
        "Save the text you type over and over. An email address, a signature, a link you always paste."
      )
      .settingsHelperCopy()
      .multilineTextAlignment(.center)
      .frame(maxWidth: 340)
      Button {
        sheetRoute = .edit(SnippetDraft(snippet: nil))
      } label: {
        EnviousButtonLabel(SettingsItemCopy.Snippets.addFirst)
      }
      .settingsButton(.filled, isEnabled: true)
      .settingsMapRegistration(.snippetsAddFirst)
      .padding(.top, 4)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 36)
  }
}

/// A sheet's subject, keyed by request rather than by a bare boolean, so `.sheet(item:)` gets a
/// fresh presentation per row — the pattern `DictionaryPageView` already uses for the same reason.
struct SnippetDraft: Identifiable {
  let id = UUID()
  let snippet: Snippet?
}

/// The one sheet the Snippets page can show at a time (#2997).
enum SnippetsSheetRoute: Identifiable {
  case edit(SnippetDraft)
  case importSnippets
  /// The "Switching from another app?" card: the same import, opened on the app picker (#3034).
  case importSnippetsFromApp

  /// The toolbar's Import…: the import's first screen, the choice of sources.
  static let toolbarImport = SnippetsSheetRoute.importSnippets
  /// The switching card's button: the same import, opened on the app picker.
  static let switchingCardImport = SnippetsSheetRoute.importSnippetsFromApp

  var id: String {
    switch self {
    case .edit(let draft): return "edit-\(draft.id.uuidString)"
    case .importSnippets: return "import"
    case .importSnippetsFromApp: return "import-from-app"
    }
  }
}

/// Approved #3385 copy. Shared with the edit sheet; the catalog owns translations.
enum SnippetsSettingsCopy {
  static let headline: LocalizedStringResource = "Paste the text you type over and over, by voice"
  static let body: LocalizedStringResource =
    "Save an email address, a signature, a link. Say your keyword, then the trigger, and the saved text lands where your cursor is. Say the trigger on its own and your dictation is left alone."
  /// What the page shows under the headline. The Settings Map keeps `body` as its line for this
  /// feature; the keyword rule is taught once, by the hint and the example under it.
  static let bodyShown: LocalizedStringResource =
    "Save an email address, a signature, a link. The saved text lands where your cursor is."
  static let keywordShort: LocalizedStringResource = "Say this first, then your trigger. One word."
  static let keywordHelp: LocalizedStringResource =
    "A snippet only fires when you say this word first. Say the trigger on its own and your dictation is left alone."
  static let triggerShort: LocalizedStringResource = "Choose short, distinctive words after the keyword."
  static let textShort: LocalizedStringResource = "Line breaks are kept, including in signatures."
  static let fillInHelp: LocalizedStringResource =
    "A fill-in becomes the date, the time, or what you copied. Everything else is pasted as written, and AI Polish never rewrites it. A fill-in can be moved anywhere in the text."
  static let addToEnd: LocalizedStringResource = "Add to end"
}

/// The Snippets page's one worked example of the voice command (#5472 follow-up): the saved
/// keyword, a trigger the person has, and what saying the trigger alone does.
struct SnippetVoiceExample: Equatable {
  let keyword: String
  let trigger: String
  /// The text of an untouched fictional starter; nil for a personal snippet, which shows its
  /// trigger only.
  let starterText: String?

  var sayLine: String {
    if let starterText {
      return String(
        localized: "Example: say \u{201C}\(keyword) \(trigger)\u{201D} to paste \(starterText)",
        comment:
          "Snippets: one worked example under the keyword. The first %@ is the keyword, the second a trigger, the third the starter text it pastes, all as saved.")
    }
    return String(
      localized: "Say \u{201C}\(keyword) \(trigger)\u{201D} to paste that snippet.",
      comment:
        "Snippets: one worked example under the keyword. The first %@ is the keyword, the second the trigger of the person's own first snippet.")
  }

  var aloneLine: String {
    String(
      localized: "Saying only \u{201C}\(trigger)\u{201D} leaves your dictation as spoken.",
      comment: "Snippets: under the example. %@ is a trigger, said without the keyword.")
  }
}
