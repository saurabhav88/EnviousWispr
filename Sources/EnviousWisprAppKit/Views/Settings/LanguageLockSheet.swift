import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// Modal sheet that lets users pin the active engine to a specific language.
///
/// Surfaces the engine's supported languages with a search field and an
/// optional "Recent" section driven by the persisted `SessionLanguageMemory`
/// usage cache. Tapping a row sets `languageMode = .locked(lockCode)` (and, for the two
/// English rows, the English spelling first, #3124); the
/// Auto row above them sets `.auto`, so the sheet can both set and clear a lock.
/// Either way it dismisses. The sheet is a settings detail, never an interrupt: nothing
/// here blocks dictation.
///
/// #4320: the sheet renders only from a `LanguagePickerContent`. The dictation initializer
/// builds today's content (`LanguagePickerContent.dictation`); `init(content:)` takes a
/// caller's own rows and actions (EnviousMeet's Live Preview and transcript languages), which
/// write only the caller's setting: no dictation write, recents or lock telemetry.
struct LanguageLockSheet: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(\.dismiss) private var dismiss

  /// Codes this engine may be locked to, or nil for "no restriction" (the
  /// multilingual engine's full catalogue).
  ///
  /// #1678: the fast engine claims 25 European languages. A lock outside that set
  /// silently falls back to auto-detect. The sheet only applies supported locks.
  let lockableCodes: Set<String>?

  /// One line of caller context under the title, or nil for none (#2436).
  ///
  /// Live Preview passes the dictation caveat; the Transcription page passes
  /// nothing and is unchanged by construction, since the parameter is defaulted.
  /// The sentence lives HERE rather than beside the button that opens this sheet
  /// because it states a consequence of the action, and a consequence belongs at
  /// the moment it becomes true.
  let contextSubtitle: String?

  /// #3124: false only when the caller's list must name what runs RIGHT NOW and English (UK)
  /// cannot (`LanguageLockOptions.previewOffersEnglishUK`). The Transcription page passes nothing.
  let offersEnglishUK: Bool

  /// #4320: a caller's own content, built during rendering from the current search, so it
  /// follows the caller's live state. `dismiss` closes this window; call it after a choice.
  typealias ContentBuilder =
    @MainActor (_ query: String, _ dismiss: @escaping @MainActor () -> Void) ->
    LanguagePickerContent

  /// #5414: the model-aware dictation window's inputs and the choices it reports. The window
  /// never writes a model: "use model O with language L" and "see models" go to the page.
  struct ModelChoices {
    let models: DictationLanguageModels
    /// A language from the list the model in use knows, or nil for Automatic.
    let pickLanguage: @MainActor (LanguageCatalog.Entry?) -> Void
    /// "Use {O}" in the needs-another-model box: switch to O and set language L.
    let useModel: @MainActor (SpeechModelID, LanguageCatalog.Entry) -> Void
    /// "See models" in that box: open the model list.
    let seeModels: @MainActor () -> Void
    /// EnviousMeet's saved transcript language: the window then sets that one, never dictation's.
    var meetingLanguage: LanguageMode? = nil
  }

  /// A caller's own rows that can open the "needs another model" box here (Transcribe a File).
  /// `ask` opens the box for a language the model does not know; `confirm` runs its primary
  /// choice after the window's own list has been kept in place.
  typealias AskingContentBuilder =
    @MainActor (
      _ query: String, _ dismiss: @escaping @MainActor () -> Void,
      _ ask: @escaping @MainActor (LanguageCatalog.Entry) -> Void
    ) -> LanguagePickerContent

  struct AskingContent {
    let models: DictationLanguageModels
    let build: AskingContentBuilder
    let confirm: @MainActor (LanguageNeedsModelPrompt) -> Void
  }

  /// nil unless the caller's rows can ask for another model.
  private let askingContent: AskingContent?

  /// nil for the dictation window.
  private let customContent: ContentBuilder?
  /// nil for the lockable-codes window (Live Preview).
  private let modelChoices: ModelChoices?

  /// The dictation window over a set of lockable codes (Live Preview's picker). A choice writes
  /// the dictation language (`LanguagePickerContent.commitDictation`).
  init(
    lockableCodes: Set<String>? = nil, contextSubtitle: String? = nil, offersEnglishUK: Bool = true
  ) {
    self.lockableCodes = lockableCodes
    self.contextSubtitle = contextSubtitle
    self.offersEnglishUK = offersEnglishUK
    self.customContent = nil
    self.modelChoices = nil
    self.askingContent = nil
  }

  /// #5414: the dictation window for the model in use, with NEEDS ANOTHER MODEL. Picking a
  /// language there opens the "needs another model" box in this window.
  init(
    models: DictationLanguageModels,
    pickLanguage: @escaping @MainActor (LanguageCatalog.Entry?) -> Void,
    useModel: @escaping @MainActor (SpeechModelID, LanguageCatalog.Entry) -> Void,
    seeModels: @escaping @MainActor () -> Void
  ) {
    self.lockableCodes = LanguageLockOptions.lockableCodes(forModel: models.inUse)
    self.contextSubtitle = nil
    self.offersEnglishUK = true
    self.customContent = nil
    self.modelChoices = ModelChoices(
      models: models, pickLanguage: pickLanguage, useModel: useModel, seeModels: seeModels)
    self.askingContent = nil
  }

  /// #5414: the same window for EnviousMeet's transcript language and the meetings' model.
  init(
    meetingLanguage: LanguageMode, models: DictationLanguageModels,
    pickLanguage: @escaping @MainActor (LanguageCatalog.Entry?) -> Void,
    useModel: @escaping @MainActor (SpeechModelID, LanguageCatalog.Entry) -> Void,
    seeModels: @escaping @MainActor () -> Void
  ) {
    self.lockableCodes = LanguageLockOptions.lockableCodes(forModel: models.inUse)
    self.contextSubtitle = nil
    self.offersEnglishUK = false
    self.customContent = nil
    self.modelChoices = ModelChoices(
      models: models, pickLanguage: pickLanguage, useModel: useModel, seeModels: seeModels,
      meetingLanguage: meetingLanguage)
    self.askingContent = nil
  }

  /// #4320: a window over a caller's own rows and actions.
  init(content: @escaping ContentBuilder) {
    self.lockableCodes = nil
    self.contextSubtitle = nil
    self.offersEnglishUK = true
    self.customContent = content
    self.modelChoices = nil
    self.askingContent = nil
  }

  /// #5414: a window over a caller's own rows that can open the "needs another model" box in
  /// this same window, so Cancel returns to the list where it was.
  init(
    models: DictationLanguageModels,
    confirm: @escaping @MainActor (LanguageNeedsModelPrompt) -> Void,
    content: @escaping AskingContentBuilder
  ) {
    self.lockableCodes = nil
    self.contextSubtitle = nil
    self.offersEnglishUK = true
    self.customContent = nil
    self.modelChoices = nil
    self.askingContent = AskingContent(models: models, build: content, confirm: confirm)
  }

  /// What this render shows. Resolved here, after environment injection, never frozen at init.
  private var content: LanguagePickerContent {
    let close: @MainActor () -> Void = { dismiss() }
    if let customContent { return customContent(searchText, close) }
    if let askingContent {
      return askingContent.build(searchText, close) { entry in
        prompt = LanguageNeedsModelPrompt.make(language: entry, models: askingContent.models)
      }
    }
    if let modelChoices {
      let select: @MainActor (LanguageCatalog.Entry?) -> Void = { entry in
        modelChoices.pickLanguage(entry)
        close()
      }
      let ask: @MainActor (LanguageCatalog.Entry) -> Void = { entry in
        prompt = LanguageNeedsModelPrompt.make(language: entry, models: modelChoices.models)
      }
      if let language = modelChoices.meetingLanguage {
        return LanguagePickerContent.meetingTranscript(
          models: modelChoices.models, language: language, query: searchText, select: select,
          askAnotherModel: ask)
      }
      return LanguagePickerContent.dictation(
        models: modelChoices.models, mode: settings.languageMode, stored: settings.englishSpelling,
        query: searchText, recents: recents, select: select, askAnotherModel: ask)
    }
    return LanguagePickerContent.dictation(
      mode: settings.languageMode, stored: settings.englishSpelling,
      lockableCodes: lockableCodes, contextSubtitle: contextSubtitle,
      offersEnglishUK: offersEnglishUK, query: searchText, recents: recents
    ) { entry in
      LanguagePickerContent.commitDictation(entry, to: settings, dismiss: close)
    }
  }

  /// #5414: the open "needs another model" box, or nil for the list. Shown in place of the list
  /// (approved design); Cancel returns to the list with the search kept.
  @State private var prompt: LanguageNeedsModelPrompt?

  @State private var searchText: String = ""
  @FocusState private var searchFocused: Bool

  /// Recents are loaded once when the sheet appears. We intentionally do not
  /// observe UserDefaults live: the sheet lifetime is short and W2 owns the
  /// persistence contract.
  @State private var recents: [LanguageCatalog.Entry] = []

  private let maxRecents = 5

  /// The list stays in the view tree while the box is open, dimmed and out of reach of clicks,
  /// keys and VoiceOver, so its scroll place and search text survive Cancel. The box is a small
  /// card over it, the approved box's size and wording. Swapping the list out rebuilt it at the
  /// top.
  var body: some View {
    ZStack {
      list
        .opacity(prompt == nil ? 1 : Self.dimmedListOpacity)
        .disabled(prompt != nil)
        .accessibilityHidden(prompt != nil)
      if let prompt, canAskModel {
        LanguageNeedsModelBox(
          prompt: prompt,
          cancel: { self.prompt = nil },
          confirm: {
            if let modelChoices {
              switch prompt.primary {
              case .use(let model): modelChoices.useModel(model, prompt.language)
              case .seeModels: modelChoices.seeModels()
              }
            } else {
              askingContent?.confirm(prompt)
            }
            dismiss()
          }
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous)
            .strokeBorder(Color.stDivider, lineWidth: 1)
        )
        .transition(.opacity)
      }
    }
    // Back on the list after Cancel, the search field has the keyboard again.
    .onChange(of: prompt == nil) { _, listShowing in
      if listShowing { searchFocused = true }
    }
  }

  /// How much of the list shows through while the question is open.
  static let dimmedListOpacity: Double = 0.35

  private var canAskModel: Bool { modelChoices != nil || askingContent != nil }

  @ViewBuilder
  private var list: some View {
    let content = content
    // **Same chrome as `LivePreviewPackCatalogSheet`, for the same reason.**
    // `.navigationTitle` renders through AppKit's title chrome, whose inset this
    // sheet does not control — measured here at ~178pt from the sheet edge while
    // the body copy under it started at ~115pt, so the title read as belonging to
    // a different container (founder, 2026-08-26, on both sheets independently).
    // One shared inset makes them line up by construction.
    VStack(spacing: 0) {
      titleBar(content.title)
      Divider().overlay(Color.stDivider)

      VStack(alignment: .leading, spacing: 12) {
        if let contextSubtitle = content.contextSubtitle {
          // **Reading copy, not microcopy.** This was `stHelper`, the app's
          // smallest token, on the one sentence explaining that the choice reaches
          // dictation and not only the preview — "too wordy and too small to read"
          // (founder). The words are shorter now and the type is the reading size.
          Text(contextSubtitle).settingsReadingCopy()
        }
        searchField
      }
      .padding(Self.inset)

      Divider().overlay(Color.stDivider)

      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          // #5282: first, so "2 of 4" is seen before any pick (founder). Shown during a search too:
          // a result can say "remove a kept language above".
          if let managed = content.managedSection {
            if !managed.items.isEmpty {
              LanguagePickerManagedList(section: managed)
            } else if let note = managed.note {
              // #5282: a Remove that left the kept list empty still says why it did not finish.
              Text(note)
                .font(.stHelper)
                .foregroundStyle(.stTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 4)
            }
          }
          if searchText.isEmpty, let autoRow = content.autoRow {
            autoDetectSection(autoRow)
          }
          if !content.recents.isEmpty && searchText.isEmpty {
            recentSection(content.recents)
          }
          // #5282: an empty main list hides when another list has rows (EnviousMeet's Apple
          // window on a Mac with no meeting language yet), so "no match" is not shown above them.
          if !content.rows.isEmpty || !content.extraSections.contains(where: { !$0.rows.isEmpty }) {
            allLanguagesSection(content)
          }
          ForEach(content.extraSections.filter { !$0.rows.isEmpty }) { section in
            rowsSection(heading: section.heading, rows: section.rows)
          }
          if let offer = content.footerOffer {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              Text(offer.text)
                .font(.stHelper)
                .foregroundStyle(.stTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
              Spacer(minLength: 8)
              LanguagePickerButtonView(button: offer.button)
            }
            .padding(.leading, 4)
          }
        }
        .padding(.horizontal, Self.inset)
        .padding(.vertical, 12)
      }

      Divider().overlay(Color.stDivider)
      footer
    }
    .sunlitBackground(.page, base: .stPageBg)
    .sunlitSurfaceRoot()
    .frame(minWidth: 420, minHeight: 520)
    .onAppear {
      // Recents are loaded once when the sheet appears, and only for the dictation window.
      if customContent == nil { loadRecents() }
    }
  }

  /// One inset shared by the title, the header and the list beneath them.
  private static let inset: CGFloat = 16

  /// The title comes from the content (the dictation title's reasons live with
  /// `LanguagePickerContent.dictation`).
  private func titleBar(_ title: String) -> some View {
    HStack(spacing: 8) {
      Text(title)
        .font(LanguageWindowFonts.title)
        .foregroundStyle(Color.stTextPrimary)
      Spacer(minLength: 12)
      Button { dismiss() } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .accessibilityLabel(String(
          localized: "Close",
          comment: "Dictation language picker: VoiceOver name of the close button."))
    }
    .padding(.horizontal, Self.inset)
    .padding(.vertical, 12)
  }

  /// `Cancel`, not `Done`: this sheet COMMITS on row selection, so the bottom
  /// action is an abandon rather than a confirm. Kept alongside the close control
  /// because the word is what says nothing was changed.
  private var footer: some View {
    HStack {
      Spacer(minLength: 0)
      // **Outlined, not filled, and not a bare accent word.** The catalogue
      // sheet's `Done` became a filled primary and this was left as coloured
      // text — one sheet's exit polished, its twin untouched, in the same change
      // (founder, 2026-08-26). Same control now, one emphasis lower: leaving
      // WITHOUT choosing is a secondary action here, because the rows are the
      // primary one. `Done` on the catalogue sheet is filled because nothing
      // competes with it there.
      Button {
        dismiss()
      } label: {
        EnviousButtonLabel("Cancel")
      }
      .settingsButton(isEnabled: true, shortcut: .cancelAction)
    }
    .padding(.horizontal, Self.inset)
    .padding(.vertical, 12)
  }

  // MARK: - Subviews

  private var searchField: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .foregroundStyle(.stTextSecondary)
      TextField("Search by name or code", text: $searchText)
        .textFieldStyle(.plain)
        .accessibilityLabel("Search languages")
        .focused($searchFocused)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    // **Was full-bleed with an underline**, which put it flush against the
    // sentence above with no gap and made it read as part of that paragraph
    // rather than as a control ("placement and size feels weird", founder).
    // Same recessed bordered field the catalogue sheet uses: one idiom for one
    // job, across both language sheets.
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 9))
    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.stDivider, lineWidth: 1))
  }

  /// **The way BACK. Without it this sheet is a one-way door.**
  ///
  /// Cloud review r11: #2154 put a Change button on the Live Preview page that
  /// opens this sheet, and every row here assigns `.locked(code)`. So a user on
  /// Auto could lock a language from that page and had no way to undo it there —
  /// the only Auto control lives on the Transcription page as a separate toggle,
  /// which is a different page they have no reason to look at. An affordance that
  /// can set a state and not clear it is worse than no affordance, because it
  /// strands the people who trusted it.
  ///
  /// Placed FIRST rather than in the list: it is not a language, and sorting it
  /// among them would hide the escape route in a long scroll. Hidden while
  /// searching for the same reason recents are — typing means looking for a
  /// specific language.
  @ViewBuilder
  private func autoDetectSection(_ autoRow: LanguagePickerAutoRow) -> some View {
    let isAuto = autoRow.isSelected

    VStack(alignment: .leading, spacing: 6) {
      Text("Automatic")
        .font(.stSectionHeader)
        .foregroundStyle(.stTextSecondary)

      VStack(spacing: 0) {
        Button {
          autoRow.action()
        } label: {
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
              Text(autoRow.title ?? String(localized: "Auto-detect language"))
                .settingsRowLabel()
              Text(autoRow.subtitle ?? String(localized: "Work out the language from what you say."))
                .font(.stHelper)
                .foregroundStyle(.stTextSecondary)
            }
            Spacer()
            if isAuto {
              Image(systemName: "checkmark")
                .font(LanguageWindowFonts.glyph)
                .foregroundStyle(Color.stAccent)
            }
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
          // The TWIN of `LanguageLockRow`, and it was drifting from it in two
          // ways at once. Live UAT caught the first: every language row beneath
          // this one lit up under the pointer and this one did not, on the first
          // row of the list. The second was only visible once both were read
          // together -- the selected wash here was 0.06 against the rows' 0.10,
          // so "this is the current choice" was drawn two different strengths
          // depending on which kind of choice it was.
          .background(isAuto ? Color.stAccent.opacity(0.10) : Color.clear)
          .settingsHoverRow(cornerRadius: 0)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(autoRow.title ?? String(localized: "Auto-detect language"))
        .accessibilityValue(
          isAuto
            ? String(
              localized: "selected",
              comment:
                "VoiceOver: a chosen segmented option; here, the Auto-detect row of the dictation language picker."
            )
            : "")
      }
      .background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
  }

  @ViewBuilder
  private func recentSection(_ recents: [LanguagePickerRow]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("RECENT")
        .font(.stSectionHeader)
        .foregroundStyle(.stTextSecondary)
        .padding(.leading, 4)

      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(recents.enumerated()), id: \.element.id) { index, row in
          languageRow(row, showDivider: index < recents.count - 1)
        }
      }
      .background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
          .strokeBorder(Color.stDivider, lineWidth: 1)
      )
    }
  }

  /// #5282: a heading and its rows, drawn as the main list is.
  @ViewBuilder
  private func rowsSection(heading: String, rows: [LanguagePickerRow]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(heading)
        .font(.stSectionHeader)
        .foregroundStyle(.stTextSecondary)
        .padding(.leading, 4)
      VStack(alignment: .leading, spacing: 0) {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
          languageRow(row, showDivider: index < rows.count - 1)
        }
      }
      .background(.sunlitCard(.stSectionBg))
      .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
      .overlay(
        RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
          .strokeBorder(Color.stDivider, lineWidth: 1)
      )
    }
  }

  @ViewBuilder
  private func allLanguagesSection(_ content: LanguagePickerContent) -> some View {
    let filtered = content.rows

    VStack(alignment: .leading, spacing: 6) {
      // The heading comes from the content (the dictation heading's reasons, #2443, live with
      // `LanguagePickerContent.dictation`).
      Text(content.heading)
        .font(.stSectionHeader)
        .foregroundStyle(.stTextSecondary)
        .padding(.leading, 4)

      if filtered.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          HStack {
            Text(content.emptySearchText)
              .font(.stHelper)
              .foregroundStyle(.stTextSecondary)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 16)
        }
        .background(.sunlitCard(.stSectionBg))
        .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
        .overlay(
          RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
            .strokeBorder(Color.stDivider, lineWidth: 1)
        )
      } else {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(filtered.enumerated()), id: \.element.id) { index, row in
            languageRow(row, showDivider: index < filtered.count - 1)
          }
        }
        .background(.sunlitCard(.stSectionBg))
        .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
        .overlay(
          RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
            .strokeBorder(Color.stDivider, lineWidth: 1)
        )
      }
    }
  }

  @ViewBuilder
  private func languageRow(_ row: LanguagePickerRow, showDivider: Bool) -> some View {
    VStack(spacing: 0) {
      // **Hover is what makes a row read as a row you can press.** These are the
      // only way to choose a language and nothing changed under the pointer, so
      // the list looked like a table of facts ("hovering over the languages
      // doesn't highlight so it doesn't feel like it's clickable", founder).
      // Extracted into a type because a hover needs its own `@State`, which a
      // `@ViewBuilder` function cannot hold.
      LanguageLockRow(row: row)

      if showDivider {
        Divider()
          .overlay(Color.stDivider)
          .padding(.leading, 14)
      }
    }
  }

  // MARK: - Recents

  /// Reads `SessionLanguageMemory.usage24h` from UserDefaults; the TTL, ordering, engine
  /// restriction and spelling rules live in `LanguagePickerContent.dictationRecents`.
  private func loadRecents() {
    recents = LanguagePickerContent.dictationRecents(
      memoryData: UserDefaults.standard.data(forKey: SessionLanguageMemory.userDefaultsKey),
      now: Date(), lockableCodes: lockableCodes, stored: settings.englishSpelling,
      offersEnglishUK: offersEnglishUK, maxRecents: maxRecents)
  }
}

// MARK: - Row

/// One selectable language.
///
/// A `View` rather than a builder function purely so it can own the hover state;
/// selection still lives with the caller, which is the only thing that knows what
/// is currently locked.
private struct LanguageLockRow: View {
  let row: LanguagePickerRow

  var body: some View {
    Button(action: row.action) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 2) {
          Text(row.nativeName).settingsRowLabel()
          Text(row.subtitle)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
        }
        Spacer()
        if row.isSelected {
          Image(systemName: "checkmark")
            .font(LanguageWindowFonts.glyph)
            .foregroundStyle(Color.stAccent)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      // Selection outranks hover: a selected row keeps its accent wash even while
      // the pointer sits on a neighbour, so the current choice never disappears.
      // The hover tint composites ON TOP of that wash rather than replacing it,
      // so the selected row under the pointer reads as both.
      .background(row.isSelected ? Color.stAccent.opacity(0.10) : Color.clear)
      .settingsHoverRow(cornerRadius: 0)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // #3124: the two English rows differ only by spelling, so VoiceOver says which
    // (`LanguagePickerContent.accessibilityLabel(for:)`).
    .accessibilityLabel(row.accessibilityLabel)
    .accessibilityValue(
      row.isSelected
        ? String(
          localized: "selected", comment: "Dictation language picker, VoiceOver: the chosen row.")
        : "")
  }
}

// The close control this file used to declare is now
// `EnviousCloseGlyph` in `Views/Design/EnviousButtonStyle.swift`, shared with
// `LivePreviewPackCatalogSheet`, which held a byte-identical copy.

// MARK: - Needs another model box (#5414)

/// The "needs another model" box: title, one or two sentences, Cancel and one primary button.
/// Built from the Settings parts (`settingsButton`, tokens) like the app's other confirmation
/// sheets. `cancel` returns to the language list; `confirm` runs the primary choice.
struct LanguageNeedsModelBox: View {
  let prompt: LanguageNeedsModelPrompt
  let cancel: @MainActor () -> Void
  let confirm: @MainActor () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(prompt.title)
        .font(LanguageWindowFonts.title)
        .foregroundStyle(Color.stTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      Text(prompt.message)
        .font(.stBody)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 10) {
        Spacer(minLength: 0)
        Button(action: cancel) {
          EnviousButtonLabel("Cancel")
        }
        .settingsButton(isEnabled: true, shortcut: .cancelAction)
        Button(action: confirm) {
          EnviousButtonLabel(verbatim: prompt.primaryTitle)
        }
        .settingsButton(.filled, isEnabled: true, shortcut: .defaultAction)
      }
      .padding(.top, 4)
    }
    .padding(24)
    .frame(width: 420, alignment: .leading)
    .sunlitBackground(.page, base: .stPageBg)
    .sunlitSurfaceRoot()
  }
}

// MARK: - Window type (#5282)

/// The language and engine windows' own type, shared by their title bars and small glyphs
/// (check marks, the fold chevron). DESIGN.md has no window-title token yet; one value here keeps
/// every window the same instead of each typing its own.
enum LanguageWindowFonts {
  static let title = Font.system(size: 15, weight: .semibold)
  static let glyph = Font.system(size: 12, weight: .semibold)
}

// MARK: - Managed list (#5282)

/// A folded list of languages to manage (EnviousMeet's kept Apple languages): each row is the
/// language's name with its own buttons beside it, never a button inside a row button.
private struct LanguagePickerManagedList: View {
  let section: LanguagePickerManagedSection
  @State private var isOpen: Bool?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var open: Bool { isOpen ?? section.startsOpen }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { isOpen = !open }
      } label: {
        HStack(spacing: 6) {
          Text(section.heading)
            .font(.stSectionHeader)
            .foregroundStyle(.stTextSecondary)
          Image(systemName: "chevron.right")
            .font(LanguageWindowFonts.glyph)
            .foregroundStyle(.stTextSecondary)
            .rotationEffect(.degrees(open ? 90 : 0))
          Spacer(minLength: 0)
        }
        .padding(.leading, 4)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(
        open
          ? String(localized: "Expanded", comment: "VoiceOver: a folded list is open.")
          : String(localized: "Collapsed", comment: "VoiceOver: a folded list is closed."))

      if open {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
            VStack(spacing: 0) {
              HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                  Text(item.name).settingsRowLabel()
                  if let subtitle = item.subtitle {
                    Text(subtitle)
                      .font(.stHelper)
                      .foregroundStyle(.stTextSecondary)
                  }
                }
                Spacer(minLength: 8)
                ForEach(item.buttons) { LanguagePickerButtonView(button: $0) }
              }
              .padding(.horizontal, 14)
              .padding(.vertical, 8)
              if index < section.items.count - 1 {
                Divider().overlay(Color.stDivider).padding(.leading, 14)
              }
            }
          }
        }
        .background(.sunlitCard(.stSectionBg))
        .clipShape(RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
        .overlay(
          RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
            .strokeBorder(Color.stDivider, lineWidth: 1)
        )
      }
      // Outside the fold (#5282 review): a Remove can drop the list below full and fold it, and
      // the sentence about that Remove must stay in view.
      if let note = section.note {
        Text(note)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 4)
      }
    }
  }
}

/// One of a caller's buttons in the language window: the Settings button, quiet, destructive
/// when it removes.
private struct LanguagePickerButtonView: View {
  let button: LanguagePickerButton

  var body: some View {
    if button.isDestructive {
      Button(role: .destructive, action: button.action) {
        EnviousButtonLabel(verbatim: button.title, size: .medium)
      }
      .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: button.isEnabled)
      .accessibilityLabel(button.accessibilityLabel)
    } else {
      Button(action: button.action) {
        EnviousButtonLabel(verbatim: button.title, size: .medium)
      }
      .settingsButton(.quiet, shape: .roundedRect, size: .medium, isEnabled: button.isEnabled)
      .accessibilityLabel(button.accessibilityLabel)
    }
  }
}
