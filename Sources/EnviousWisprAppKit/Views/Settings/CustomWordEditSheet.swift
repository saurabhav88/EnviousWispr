import EnviousWisprCore
import EnviousWisprPostProcessing
import SwiftUI

/// Edit sheet for a single `CustomWord`. Used by Phase 4 (#634) for both
/// "+ Add term" (new blank) and "Edit" (existing term) flows.
///
/// Phase 1 (#637): `noSuggestionsAvailable` flag surfaces AFM degeneration
/// instead of silently leaving the chip area empty.
/// Phase 4 (#634) extracted from `WordFixSettingsView.swift`. Visibility raised
/// to `internal` so `DictionaryPageView` and `CustomTermsSection` can both present
/// it. Match Strictness picker added (bible §19 Q4) wired to
/// `CustomWord.minSimilarityOverride`. Empty-canonical guard added on `.task`
/// AFM call to prevent degenerate input on the Add path.
struct CustomWordEditSheet: View {
  @State private var word: CustomWord
  @State private var newAlias: String = ""
  @FocusState private var aliasFieldFocused: Bool
  @FocusState private var wordFieldFocused: Bool
  @State private var isLoadingSuggestions = false
  @State private var suggestionsApplied = false
  @State private var noSuggestionsAvailable = false
  @State private var showingDeleteConfirmation = false
  @State private var saveError: String?
  /// A Save or Delete is running (#4086). The buttons wait for its answer, so a second
  /// press cannot send the same change twice.
  @State private var isSubmitting = false
  let wordSuggestionService: WordSuggestionService?
  /// Returns nil when the word was saved, or the reason it was not.
  let onSave: @MainActor (CustomWord) async -> String?
  /// Returns nil when the word was deleted, or the reason it was not.
  let onDelete: (@MainActor () async -> String?)?
  @Environment(\.dismiss) private var dismiss

  init(
    word: CustomWord, wordSuggestionService: WordSuggestionService? = nil,
    onSave: @escaping @MainActor (CustomWord) async -> String?,
    onDelete: (@MainActor () async -> String?)? = nil
  ) {
    _word = State(initialValue: word)
    self.wordSuggestionService = wordSuggestionService
    self.onSave = onSave
    self.onDelete = onDelete
  }

  /// Runs one Save or Delete and closes the sheet only when it succeeded. The change is
  /// a dictionary command: closing the window does not stop it.
  private func submit(_ change: @escaping @MainActor () async -> String?) {
    guard !isSubmitting else { return }
    isSubmitting = true
    Task { @MainActor in
      let error = await change()
      isSubmitting = false
      saveError = error
      if error == nil { dismiss() }
    }
  }

  /// Round-trip binding for the Match Strictness picker.
  private var strictnessBinding: Binding<MatchStrictness> {
    Binding(
      get: { MatchStrictness.from(word.minSimilarityOverride) },
      set: { word.minSimilarityOverride = $0.override }
    )
  }

  private var aliasCountLabel: String { Self.mishearingCount(word.aliases.count) }

  /// Whole phrases chosen by count, never "mishearing" or "mishearings" spliced in (#3142).
  static func mishearingCount(_ count: Int) -> String {
    count == 1
      ? String(localized: "1 mishearing", comment: "Edit word sheet: one alternate spelling.")
      : String(
        localized: "\(String(count)) mishearings",
        comment: "Edit word sheet: %@ is the number of alternate spellings, never 1.")
  }

  var body: some View {
    // Two objects, not five loose stacks. Everything about the WORD (its
    // spelling, its kind) sits plain at the top; everything about MATCHING
    // (aliases, strictness, force) sits in cards, because those are the parts
    // with sub-controls that need a container to belong to. Labels are one
    // style throughout — the alias group used to be the only one shouting in a
    // bold title, which is what made the sheet read as assembled rather than
    // designed (founder, 2026-09-10).
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 2) {
        Text(CustomWordEditSheetCopy.title(isNew: word.canonical.isEmpty))
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
        Text(CustomWordEditSheetCopy.subtitle)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }

      // The fields hold still while a Save or Delete runs (#4086): that command carries the
      // draft as it was pressed, so a later keystroke would be dropped when it closes.
      Group {
        // Canonical
        VStack(alignment: .leading, spacing: 5) {
          groupLabel(CustomWordEditSheetCopy.correctWordLabel)
          TextField(CustomWordEditSheetCopy.wordPlaceholder, text: $word.canonical)
            // A placeholder is not a name: VoiceOver read this as an empty text field (#4545).
            .accessibilityLabel(Text(CustomWordEditSheetCopy.correctWordLabel))
            .focused($wordFieldFocused)
            .settingsFieldChrome(focused: $wordFieldFocused)
        }

        // Category
        VStack(alignment: .leading, spacing: 5) {
          groupLabel(CustomWordEditSheetCopy.categoryLabel)
          Picker("Category", selection: $word.category) {
            ForEach(WordCategory.allCases, id: \.self) { cat in
              Text(cat.displayName).tag(cat)
            }
          }
          .labelsHidden()
          .pickerStyle(.segmented)
        }

        aliasesCard
        recognitionCard
      }
      .disabled(isSubmitting)

      if let saveError {
        Label(saveError, systemImage: "exclamationmark.triangle.fill")
          .font(.stHelper)
          .foregroundStyle(.stError)
          .fixedSize(horizontal: false, vertical: true)
      }

      Spacer(minLength: 0)

      // Suggestion status, LAID OUT rather than floated (#1705).
      //
      // This was an `.overlay(alignment: .bottomLeading)` with hardcoded
      // padding, which put it directly on top of Delete — visually illegible,
      // and an overlay sits above the button in the z-order, so it could
      // intercept clicks meant for it.
      //
      // Height is reserved from REAL content, not a constant: both variants are
      // laid out hidden so the row always reserves the taller one at whatever
      // the current text size is. A fixed height would clip at larger text
      // sizes, and a row that grows and shrinks moves Save and Delete under a
      // cursor that is already on its way down.
      ZStack(alignment: .leading) {
        suggestionStatusRow(isLoading: true).hidden()
        suggestionStatusRow(isLoading: false).hidden()
        if isLoadingSuggestions {
          suggestionStatusRow(isLoading: true)
        } else if noSuggestionsAvailable {
          suggestionStatusRow(isLoading: false)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)

      Divider()
        .overlay(Color.stDivider)

      // Actions
      HStack {
        if onDelete != nil {
          Button(role: .destructive) {
            showingDeleteConfirmation = true
          } label: {
            EnviousButtonLabel("Delete")
          }
          .settingsButton(isEnabled: !isSubmitting)
        }
        Spacer()
        Button {
          dismiss()
        } label: {
          EnviousButtonLabel("Cancel")
        }
        .settingsButton(isEnabled: true, shortcut: .cancelAction)
        Button {
          submit { await onSave(word) }
        } label: {
          EnviousButtonLabel("Save")
        }
        .settingsButton(
          .filled,
          isEnabled: !isSubmitting && !word.canonical.trimmingCharacters(in: .whitespaces).isEmpty,
          shortcut: .defaultAction)
      }
    }
    .confirmationDialog(
      "Delete \"\(word.canonical)\"?",
      isPresented: $showingDeleteConfirmation,
      titleVisibility: .visible
    ) {
      Button("Delete", role: .destructive) {
        guard let onDelete else { return }
        submit { await onDelete() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Removes this word and its mishearings. Can't be undone.")
    }
    .padding(20)
    .frame(width: 520, height: 640)
    .sunlitSheet()
    // Phase 1 (#637) + Phase 4 (#634) + Codex P2 fix: keyed task that restarts
    // when canonical changes. Empty-canonical guard prevents the AFM call from
    // running on the blank "+ Add term" sheet open. After the user types into
    // the Word field, .task(id:) restarts and the suggest call fires for the
    // new canonical (debounced ~400ms to avoid one call per keystroke).
    .task(id: word.canonical.trimmingCharacters(in: .whitespaces)) {
      let trimmed = word.canonical.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty, word.aliases.isEmpty, !suggestionsApplied else { return }
      guard let service = wordSuggestionService, service.isAvailable else { return }
      // Debounce: wait briefly so rapid typing doesn't kick off a call per keystroke.
      // Cancellation is automatic — typing again restarts the task and cancels this one.
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      // Re-read canonical after the sleep in case the user typed more.
      let snapshotCanonical = word.canonical.trimmingCharacters(in: .whitespaces)
      guard !snapshotCanonical.isEmpty, snapshotCanonical == trimmed else { return }
      isLoadingSuggestions = true
      noSuggestionsAvailable = false
      let fetchResult = await CustomWordSuggestionFlow.fetch(
        canonical: trimmed,
        suggest: { await service.suggest(for: $0, priority: .interactive) })
      guard case .completed(let suggestions) = fetchResult else {
        isLoadingSuggestions = false
        return
      }
      // Read word.aliases/word.category LIVE, here, after the await — never a
      // value captured before it — so a manual edit made while the fetch was
      // in flight is never silently overwritten (#1701 Grounded Review
      // Chunk 1 round 2 finding).
      let outcome = CustomWordSuggestionFlow.apply(
        suggestions: suggestions, currentAliases: word.aliases, currentCategory: word.category)
      word.aliases = outcome.aliases
      word.category = outcome.category
      suggestionsApplied = outcome.suggestionsApplied
      noSuggestionsAvailable = outcome.noSuggestionsAvailable
      isLoadingSuggestions = false
    }
  }

  /// Focus is claimed FIRST, before the empty/duplicate guard, because Add is
  /// always enabled: an empty field is the case where clicking Add has nothing
  /// to append and putting the cursor in the field is the whole response. Set
  /// after the guard, that click would do nothing at all — which is the "this
  /// is broken" reading the always-enabled button exists to remove
  /// (Codex review, 2026-09-10).
  private func addAlias() {
    aliasFieldFocused = true
    let trimmed = newAlias.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, !word.aliases.contains(trimmed) else { return }
    word.aliases.append(trimmed)
    newAlias = ""
  }

  // MARK: - Group label

  /// One label style for every group on this sheet, so nothing shouts.
  private func groupLabel(_ text: LocalizedStringResource) -> some View {
    Text(text)
      .font(.stRowLabel)
      .foregroundStyle(.stTextSecondary)
  }

  /// One card treatment for the two matching groups.
  private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10, content: content)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
      .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 10))
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .strokeBorder(Color.stDivider, lineWidth: 1)
          // Decoration, same class as the field border. A card wraps the alias
          // list's own tap gesture and every control in it.
          .allowsHitTesting(false)
      )
  }

  // MARK: - Aliases

  /// The add field is the thing to click, and it kept losing that contest to
  /// the alias list beneath it: a 150pt box wearing a border and the page
  /// background, which reads as the place you type (founder, 2026-09-10 —
  /// "I keep trying to click on the black box to add words"). The list no
  /// longer wears a field's border and fill, Add is a real button rather than
  /// a grey word, the list is sized to its chips instead of reserving an empty
  /// void, and clicking anywhere in the list focuses the add field.
  private var aliasesCard: some View {
    card {
      HStack(alignment: .firstTextBaseline) {
        groupLabel(CustomWordEditSheetCopy.aliasesLabel)
        Spacer()
        Text(aliasCountLabel)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }

      HStack(spacing: 8) {
        TextField(CustomWordEditSheetCopy.aliasPlaceholder, text: $newAlias)
          .accessibilityLabel(Text(CustomWordEditSheetCopy.aliasPlaceholder))
          .focused($aliasFieldFocused)
          .settingsFieldChrome(focused: $aliasFieldFocused)
          .onSubmit { addAlias() }
        // Enabled whatever the field holds. Empty, it puts the cursor in the
        // field rather than doing nothing — a greyed-out Add was the second
        // thing on this sheet that looked broken.
        Button {
          addAlias()
        } label: {
          EnviousButtonLabel("Add")
        }
        .settingsButton(.filled, isEnabled: true)
      }

      aliasList
      learnedAliasesHelper
    }
  }

  /// The chips, capped rather than fixed: `ViewThatFits` takes the plain flow
  /// when it fits and only then falls back to a scroller, so two aliases occupy
  /// two rows instead of reserving the height of nine.
  private var aliasList: some View {
    ViewThatFits(in: .vertical) {
      aliasChips
      ScrollView(.vertical) { aliasChips }
    }
    .frame(maxWidth: .infinity, maxHeight: 116, alignment: .leading)
    // The whole list answers a click by focusing the field above it. The chips'
    // own remove buttons still take their clicks first — this only picks up the
    // taps that would otherwise land on nothing.
    .contentShape(Rectangle())
    .onTapGesture { aliasFieldFocused = true }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Mishearings")
  }

  @ViewBuilder
  private var aliasChips: some View {
    if word.aliases.isEmpty {
      Text(CustomWordEditSheetCopy.noAliases)
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      let aliases = word.aliases
      let isAutoLearned = word.isAutoLearned
      let learnedAliasKeys = word.learnedAliasKeys
      let removeAlias: @MainActor (String) -> Void = { alias in
        CustomWordSuggestionFlow.removeAlias(alias, from: &word)
      }

      WrappingHStack(spacing: 6) {
        // SwiftUI can build ForEach items while fitting this layout off the main actor.
        ForEach(aliases, id: \.self) { @Sendable alias in
          // Built-in check-only aliases were not learned from a user's edits (#3339).
          CustomWordAliasChip(
            alias: alias,
            learned: isAutoLearned && learnedAliasKeys.contains(CustomWord.persistedSpellingKey(alias)),
            onRemove: removeAlias)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  /// #996: shown under the list only while a displayed sound-alike is
  /// learned; a sibling of `aliasList`, never inside it (`ViewThatFits`
  /// would read a second child as a second candidate layout).
  @ViewBuilder
  private var learnedAliasesHelper: some View {
    if word.isAutoLearned, word.aliases.contains(where: word.hasLearnedAlias) {
      Text(CustomTermProvenanceCopy.learnedAliasesHelper)
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  // MARK: - Recognition behavior

  private var recognitionCard: some View {
    card {
      groupLabel(CustomWordEditSheetCopy.recognitionLabel)

      Text(CustomWordEditSheetCopy.matchStrictness)
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
      Picker(CustomWordEditSheetCopy.matchStrictness, selection: strictnessBinding) {
        Text(CustomWordEditSheetCopy.loose).tag(MatchStrictness.loose)
        Text(CustomWordEditSheetCopy.standard).tag(MatchStrictness.standard)
        Text(CustomWordEditSheetCopy.strict).tag(MatchStrictness.strict)
      }
      .labelsHidden()
      .pickerStyle(.segmented)
      // No "Always replace" switch: nothing in the corrector reads `forceReplace`, so the
      // switch changed nothing (#3385 audit, founder 2026-10-03). Saved values stay in
      // the word file and in import/export untouched.
    }
  }

  // MARK: - Suggestion status

  /// One row, two states, one shape — so the hidden layout copies that reserve
  /// the row's height are the same views that will actually be shown.
  @ViewBuilder
  private func suggestionStatusRow(isLoading: Bool) -> some View {
    if isLoading {
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        Text("Getting AI suggestions...")
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
      }
    } else {
      Text("No suggestions available")
        .font(.stHelper)
        .foregroundStyle(.stTextSecondary)
    }
  }

}

private struct CustomWordAliasChip: View {
  let alias: String
  let learned: Bool
  let onRemove: @MainActor (String) -> Void

  nonisolated init(alias: String, learned: Bool, onRemove: @escaping @MainActor (String) -> Void) {
    self.alias = alias
    self.learned = learned
    self.onRemove = onRemove
  }

  var body: some View {
    HStack(spacing: 4) {
      // #996: a sound-alike the app learned from the user's edits wears
      // a sparkle and a deeper tint, so the person can tell what they
      // typed from what the app added. The mark matches the stored
      // spelling exactly (the manager keeps it that way).
      if learned {
        Image(systemName: "sparkles")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(Color.stAccent)
          .accessibilityHidden(true)
      }
      Text(alias)
        .font(.stHelper)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityValue(learned ? CustomTermProvenanceCopy.learnedFromYourEdits : "")
      Button {
        onRemove(alias)
      } label: {
        // An 8pt glyph inside a chip: the smallest target in the
        // whole window, and the one that deletes an alias.
        Image(systemName: "xmark")
          .font(.system(size: 8, weight: .bold))
          .settingsHoverQuiet(inset: 2, tint: .stError)
      }
      .buttonStyle(.plain)
      .fixedSize()
      .accessibilityLabel("Remove mishearing \(alias)")
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 4)
    .background(
      learned ? Color.stAccent.opacity(0.18) : Color.stAccentLight, in: Capsule())
  }
}

/// The suggestion-fetch-and-apply step of `CustomWordEditSheet`'s
/// `.task(id:)` body, extracted so it can be driven and characterized by a
/// unit test without a live view hierarchy (#1701 Grounded Review Chunk 1 —
/// the founder authorized this extraction after the reviewer stopped the
/// build for skipping the plan's required Add-term characterization test).
/// Covers exactly the piece this PR's migration touches: applying the
/// service's result. The surrounding debounce, empty/already-applied guards,
/// and loading-indicator choreography stay in the view body, unchanged.
/// `suggest` is a closure, not a concrete `WordSuggestionService`, so a test
/// can drive this deterministically without live FoundationModels — the
/// production call site (above) is what pins the actual `.interactive`
/// priority argument.
@MainActor
enum CustomWordSuggestionFlow {
  /// `.cancelled` when the calling task was cancelled before `suggest`
  /// returned (checked AFTER the await, matching the original's post-await
  /// `!Task.isCancelled` guard) — the caller must discard this entirely and
  /// leave every `@State` field as it was, never calling `apply`.
  enum FetchResult {
    case cancelled
    case completed(WordSuggestions?)
  }

  /// The async half: call `suggest` and report whether the calling task
  /// survived. Deliberately does NOT touch aliases/category at all — see
  /// `apply` below for why applying the result must happen synchronously,
  /// after this returns, using live state read at that exact moment.
  /// `suggest` is `@MainActor`-isolated, matching the view's own isolation —
  /// it's invoked in place, never sent across actors.
  static func fetch(
    canonical: String,
    suggest: @MainActor (String) async -> WordSuggestions?
  ) async -> FetchResult {
    let suggestions = await suggest(canonical)
    guard !Task.isCancelled else { return .cancelled }
    return .completed(suggestions)
  }

  struct Outcome: Equatable {
    var aliases: [String]
    var category: WordCategory
    var suggestionsApplied: Bool
    var noSuggestionsAvailable: Bool
  }

  /// Synchronous — mirrors the original inline body's `if let suggestions
  /// { ... } else { ... }` exactly: aliases/category are only ever set once
  /// (`if aliases.isEmpty` / `if category == .general`, never overwriting
  /// what's already there). Being synchronous is the point (#1701 Grounded
  /// Review Chunk 1 round 2 finding): `currentAliases`/`currentCategory`
  /// must be the view's LIVE `@State` read by the caller at the moment this
  /// is called, never a value captured before `fetch`'s await — a manual
  /// edit made while the suggestion request was in flight must never be
  /// silently overwritten by a stale pre-await snapshot.
  /// Remove one sound-alike chip. The learned mark leaves with it (#996
  /// second-pass review 2026-09-22): a sound-alike the person types back in
  /// before saving is their own, not the app's, and must not come back
  /// sparkled from a stale `learnedAliases` entry.
  static func removeAlias(_ alias: String, from word: inout CustomWord) {
    word.aliases.removeAll { $0 == alias }
    let key = CustomWord.persistedSpellingKey(alias)
    if !word.aliases.contains(where: { CustomWord.persistedSpellingKey($0) == key }) {
      word.learnedAliases.removeAll { CustomWord.persistedSpellingKey($0) == key }
    }
  }

  static func apply(
    suggestions: WordSuggestions?,
    currentAliases: [String],
    currentCategory: WordCategory
  ) -> Outcome {
    var aliases = currentAliases
    var category = currentCategory
    var suggestionsApplied = false
    var noSuggestionsAvailable = false
    if let suggestions {
      if aliases.isEmpty {
        aliases = suggestions.suggestedAliases
      }
      if category == .general {
        category = suggestions.category
      }
      suggestionsApplied = true
    } else {
      noSuggestionsAvailable = true
    }
    return Outcome(
      aliases: aliases,
      category: category,
      suggestionsApplied: suggestionsApplied,
      noSuggestionsAvailable: noSuggestionsAvailable
    )
  }
}

/// #5268: the word sheet's own words, read by `CustomWordEditSheet` and by the Dictionary Help
/// tour's picture of it, so the two can never say different things. Each phrase keeps the
/// localization form it had in the sheet (a SwiftUI key or a resource with its translator note),
/// so the extracted catalog entries do not change. The count line stays
/// `CustomWordEditSheet.mishearingCount(_:)`; Cancel, Save and Add are the shared button words.
enum CustomWordEditSheetCopy {
  static func title(isNew: Bool) -> LocalizedStringKey {
    isNew ? "Add Custom Word" : "Edit Custom Word"
  }
  static var subtitle: LocalizedStringKey { "Set how this word is recognized in what you dictate." }
  static var correctWordLabel: LocalizedStringResource {
    LocalizedStringResource(
      "The correct word",
      comment: "Edit word sheet: section label for the word as it should be written.")
  }
  static var wordPlaceholder: LocalizedStringKey { "How it should be written" }
  static var categoryLabel: LocalizedStringResource {
    LocalizedStringResource(
      "Category", comment: "Edit word sheet: section label for the word's category.")
  }
  static var aliasesLabel: LocalizedStringResource {
    LocalizedStringResource(
      "Aliases (aka the common mishearings)",
      comment:
        "Edit word sheet: section label for the misheard forms that should become this word.")
  }
  static var aliasPlaceholder: LocalizedStringKey { "Add a mishearing (e.g. clawed)" }
  static var noAliases: LocalizedStringKey { "No mishearings yet. Type one above and click Add." }
  static var recognitionLabel: LocalizedStringResource {
    LocalizedStringResource(
      "Recognition behavior",
      comment: "Edit word sheet: section label for how strictly a spoken word must match.")
  }
  static var matchStrictness: LocalizedStringKey { "Match strictness" }
  static var loose: LocalizedStringKey { "Loose" }
  static var standard: LocalizedStringKey { "Default" }
  static var strict: LocalizedStringKey { "Strict" }
}
