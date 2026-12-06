import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

/// Which sheet Your Words is presenting (#1657): the Add-term editor or the
/// Custom Words import shell. One route + `.sheet(item:)` because the view
/// now presents two different sheets.
private enum YourWordsSheetRoute: String, Identifiable {
  case addTerm
  case importWords
  /// The "Switching from another app?" card: the same import, opened on the app picker (#3034).
  case importWordsFromApp
  var id: Self { self }
}

/// Scrolls the Dictionary page's content pane back to its first row.
///
/// Set by `DictionaryPageView`, which owns the scroll view; read by every paged
/// list inside it. The default is a no-op, so a list rendered outside that
/// pane — a preview, a test — simply does nothing rather than needing a
/// different code path. Mirrors `settingsNavigate`, the settings window's
/// other environment-carried action.
private struct DictionaryScrollToTopKey: EnvironmentKey {
  static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
  var dictionaryScrollToTop: @MainActor () -> Void {
    get { self[DictionaryScrollToTopKey.self] }
    set { self[DictionaryScrollToTopKey.self] = newValue }
  }
}

/// #2492 — the Dictionary page (was "Your Words"): a fixed heading and tab strip
/// above an independently-scrolling pane. `SettingsContentView` puts its whole page
/// (header included) inside ONE `ScrollView`, and the founder's ask here is the
/// opposite — the heading and the tabs never move, only the selected tab's content
/// does. (#3385: the heading is `DictionarySettingsHeading`, the DICTIONARY heading
/// and the Enable Dictionary row.) #5007 replaced the left rail with the shared
/// `SettingsTabStrip` every other tabbed Settings page uses.
struct DictionaryPageView: View {
  /// Identity of the zero-height anchor at the top of the scrolling pane.
  fileprivate static let topAnchor = "dictionaryPaneTop"

  @Environment(SettingsManager.self) private var settings
  @Environment(CustomWordsCoordinator.self) private var customWordsCoordinator
  /// The tab on screen. Owned by `SettingsNavigationState` (#3482), so a search result can open
  /// one; the page only reads and sets it, as `AppSettingsView(selection:)` does.
  @Binding var selection: DictionaryTab
  /// The Your Words list's search on opening; empty in the app. Lets the render tests reach the
  /// searching state through the real page (#3545).
  var initialSearchQuery = ""
  @State private var sheetRoute: YourWordsSheetRoute?
  // Outcome-to-message mapping is shared with `BulkDeleteConfirmSheet` so both
  // export entry points present the identical copy (#1703).
  @State private var exportNotice: CustomWordsExportNotice?
  /// Measured heights behind `pinsListControls`.
  @State private var paneHeight: CGFloat = 0
  @State private var pinnedHeaderHeight: CGFloat = 0

  /// Whether the Your Words controls stay at the top while the words scroll.
  ///
  /// Only while they take at most half the pane. In a short window the
  /// controls wrap onto several lines and the Dictionary heading takes its
  /// share too, so a pinned header could cover the whole pane and leave no
  /// word visible (review, PR #3460). Unpinned, they scroll away as they
  /// always did, and the words are reachable again.
  private var pinsListControls: Bool {
    pinnedHeaderHeight > 0 && pinnedHeaderHeight <= paneHeight / 2
  }

  var body: some View {
    @Bindable var settings = settings

    // #3482 §3.4: the window's page owner arrives at the heading (a fixed target) and in the
    // scrolled pane; lazy rows are reached by scrolling the pane to its top first.
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      // #3385: the banner became the shared heading and row (tracker A5).
      DictionarySettingsHeading(isEnabled: $settings.wordCorrectionEnabled)

      // #5007: the shared strip, as on Dictation, App Settings and Meetings. Each item carries
      // its map id, so search arrival focuses the tab and the map registers it.
      SettingsTabStrip(
        items: DictionaryTab.allCases.map {
          SettingsTabItem(id: $0, icon: $0.icon, label: $0.labelResource, map: $0.mapID)
        },
        selection: $selection
      )
      .frame(maxWidth: .infinity)

      Group {
        // `ScrollViewReader` so a paged list can return to its first row.
        //
        // The scroll offset belongs to THIS view — there is one scroll view
        // for every tab — while the page buttons live two levels down, in
        // `CustomTermsSection` and `VocabularyPackDetailSection`. Without a way
        // to reach back up, pressing Next at the bottom of a 50-row page swaps
        // the rows underneath an unchanged offset, so the next page opens
        // somewhere in its middle and the reader has to scroll up to find its
        // start (cloud review, PR #2504).
        //
        // Handed down through the environment as ONE action rather than
        // solved twice: both paged lists are inside this scroll view and the
        // Your Words list has had the same defect since it shipped.
        ScrollViewReader { proxy in
          ScrollView {
            // Lazy only for `pinnedViews`: the Your Words card's controls are a
            // section header that stays at the top while its words scroll
            // (when it fits: `pinsListControls`).
            // Spacing 0 so the header and the words meet as one card; the
            // notices above them carry their own gap (`yourWordsBanners`).
            LazyVStack(
              alignment: .leading, spacing: 0,
              pinnedViews: pinsListControls ? [.sectionHeaders] : []
            ) {
              selectedTabContent
            }
            // #3545: the tab drawn here, carried by every control inside it.
            .environment(\.settingsArrivalContent, drawnTab)
            .padding(.bottom, SettingsLayout.contentBottom)
            // The anchor the action scrolls to. Zero-height and behind
            // everything, so it changes nothing about the layout.
            .overlay(alignment: .top) {
              Color.clear.frame(height: 0).id(Self.topAnchor)
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .settingsArrivalViewport()
          // Tagged with the same rendered tab as the content it tops, never the page-only tag
          // this scroll view inherits (#3545).
          .preference(
            key: SettingsArrivalLazyTopKey.self,
            value: SettingsArrivalLazyTop(scrollID: Self.topAnchor, content: drawnTab))
          .background(
            GeometryReader { proxy in
              Color.clear.onAppear { paneHeight = proxy.size.height }
                .onChange(of: proxy.size.height) { _, height in paneHeight = height }
            })
          .onPreferenceChange(DictionaryPinnedHeaderHeightKey.self) { pinnedHeaderHeight = $0 }
          .environment(\.dictionaryScrollToTop) {
            withAnimation(.easeOut(duration: 0.18)) {
              proxy.scrollTo(Self.topAnchor, anchor: .top)
            }
          }
        }
      }
    }
    .padding(.top, SettingsLayout.contentTop)
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.bottom, SettingsLayout.contentBottom)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.stPageBg)
    .tint(.stAccent)
    // 14pt floor for the whole page, matching `SettingsContentView` (founder
    // directive 2026-07-03) — this page opts out of that container's ONE
    // shared ScrollView, not out of its type scale.
    .font(.stBody)
    .alert(
      exportNotice?.title ?? "",
      isPresented: Binding(
        get: { exportNotice != nil },
        set: { if !$0 { exportNotice = nil } }
      )
    ) {
      Button("OK", role: .cancel) { exportNotice = nil }
    } message: {
      Text(exportNotice?.message ?? "")
    }
    .sheet(item: $sheetRoute) { route in
      switch route {
      case .addTerm:
        CustomWordEditSheet(
          word: CustomWord(canonical: ""),
          wordSuggestionService: customWordsCoordinator.suggestionService,
          onSave: saveNewWord
        )
      case .importWords:
        importSheet(startingWith: nil)
      case .importWordsFromApp:
        importSheet(startingWith: .smartImport)
      }
    }
  }

  /// The import flow reads the live list and commits through the same
  /// coordinator every other Your Words mutation uses (#1669) — two
  /// narrow closures rather than handing the sheet the coordinator.
  private func importSheet(startingWith method: CustomWordsImportFlowModel.Method?)
    -> CustomWordsImportSheet
  {
    CustomWordsImportSheet(
      dependencies: .live(
        existingWords: { customWordsCoordinator.customWords },
        commit: { await customWordsCoordinator.commitImport($0) },
        // #2951: one row per landed import; the flow model cannot name
        // the Services module, so the mapping lives here.
        report: {
          TelemetryService.shared.customWordsImported(
            source: $0.sourceID, found: $0.found, imported: $0.imported,
            skipped: $0.skipped)
        }
      ),
      startingWith: method)
  }

  /// The tab this view draws, as arrival identifies content (#3545).
  private var drawnTab: SettingsArrivalContent {
    SettingsArrivalContent(page: .dictionary, dictionaryTab: selection)
  }

  @ViewBuilder
  private var selectedTabContent: some View {
    switch selection {
    case .yourWords:
      yourWordsBanners
      // The three page actions are handed to the list card rather than drawn
      // above it. They used to be their own right-aligned row, with the word
      // count on a third row below that, so the pane opened as three stacked
      // bands and the buttons belonged to nothing (founder, 2026-08-29: they
      // "push the whole UI down, making it look disjointed and not unified").
      // Count and actions are one bar now: what you have, and what you can do
      // to it.
      // Not wrapped in a stack: the section inside must be a direct child of
      // the pane's `LazyVStack` for its header to pin.
      CustomTermsSection(initialSearchQuery: initialSearchQuery) { actionButtons }
    case .vocabularyPacks:
      tabWithPausedNotice { VocabPacksSection() }
    case .selfLearning:
      tabWithPausedNotice { SelfLearningSection() }
    case .contacts:
      tabWithPausedNotice { ContactsSection() }
    case .help:
      QuickAddTeachingSection()
    }
  }

  /// A non-Your-Words tab under its paused line (#5007): one notice while Enable Dictionary
  /// is off, above the tab's own content. Your Words carries its notice in `yourWordsBanners`,
  /// because its list section must stay a direct child of the pane's `LazyVStack` to pin.
  private func tabWithPausedNotice<Content: View>(@ViewBuilder _ content: () -> Content)
    -> some View
  {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      DictionaryPausedNotice(tab: selection, dictionaryEnabled: settings.wordCorrectionEnabled)
      content()
    }
  }

  /// The notices above the Your Words list. They scroll away; the list's own
  /// controls are what stay pinned.
  private var yourWordsBanners: some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      DictionaryPausedNotice(tab: .yourWords, dictionaryEnabled: settings.wordCorrectionEnabled)

      // #3034: always shown, above any notice.
      SwitchingFromAnotherAppCard(
        subtitle: SwitchingFromAnotherAppCopy.wordsSubtitle(names: SmartImportRegistry.v1.displayNames)
      ) { sheetRoute = .importWordsFromApp }

      // Launch-time load failure (#1646): honest banner instead of a silent
      // empty list. Two distinct situations, two distinct messages.
      if let failure = customWordsCoordinator.wordsLoadFailureAtLaunch {
        WordsLoadFailureBanner(failure: failure)
      }

      // Visibility and the progress numerator both read `pendingEnrichmentCount`
      // — the observable in-memory count, never `pendingEnrichmentWords()`
      // (a real locked file read) and never the total's mere presence
      // (Codex Chunk 2 review finding 5: neither belongs in a SwiftUI
      // `body`, and the durable total can theoretically lag live state
      // during the brief self-heal window). The durable total remains the
      // denominator when available, falling back to the live count itself
      // as an honest floor if the total is momentarily nil.
      let pendingCount = customWordsCoordinator.pendingEnrichmentCount
      if pendingCount > 0 {
        BulkImportEnrichmentProgressCard(
          total: customWordsCoordinator.pendingEnrichmentBatchTotal ?? pendingCount,
          pendingCount: pendingCount,
          recent: customWordsCoordinator.mostRecentEnrichment,
          onCancel: { customWordsCoordinator.cancelBulkImportEnrichment?() }
        )
      }
    }
    // Space below: the switching card is always above the list, so the gap is always needed.
    .padding(.bottom, SettingsLayout.sectionSpacing)
  }

  /// The Your Words tab's three page-level actions, factored out so
  /// `ViewThatFits` can try them in a row and fall back to a column without
  /// duplicating each button's title, icon, and action closure.
  @ViewBuilder
  private var actionButtons: some View {
    // Three page-level actions that were on the system default style, which
    // on this dark surface renders as the same grey as a disabled control
    // and gives no hover of its own. Add word is the primary, so it is the
    // one that fills.
    Button {
      sheetRoute = .addTerm
    } label: {
      EnviousButtonLabel(SettingsItemCopy.Dictionary.addWord, systemImage: "plus")
    }
    .settingsButton(.filled, isEnabled: true)
    .settingsMapRegistration(.yourWordsAdd)
    // The ONLY doorway into Custom Words import (epic #1619). Shipped to
    // release users from v2.4.1 by founder decision, 2026-07-24; every
    // import PR still carries "adds no second entry point" in its
    // definition of done, so this stays the single doorway.
    Button {
      sheetRoute = .importWords
    } label: {
      EnviousButtonLabel(
        SettingsItemCopy.Dictionary.importWords, systemImage: "square.and.arrow.down")
    }
    .settingsButton(isEnabled: true)
    .settingsMapRegistration(.yourWordsImport)
    // Export (#1680). ONE body-render snapshot drives both the count shown
    // in the save dialog and the array handed to the action, so the number
    // the user reads and the bytes written cannot come from different
    // moments (#1697). The sentence itself lives in the dialog, not on this
    // screen: a paragraph wedged between two buttons competes with them
    // (#1715).
    let proposed = CustomWordsExportAction.exportableWords(
      from: customWordsCoordinator.customWords)
    Button {
      exportWords(proposed: proposed)
    } label: {
      EnviousButtonLabel(
        SettingsItemCopy.Dictionary.exportWords, systemImage: "square.and.arrow.up")
    }
    .settingsButton(isEnabled: true)
    .settingsMapRegistration(.yourWordsExport)
  }

  /// Export the user's own words (#1680).
  ///
  /// Order matters: the destination is chosen first, and only then is the
  /// word list snapshotted — so cancelling reads nothing and writes nothing.
  /// Built-ins are excluded; what ships is what the user authored or edited,
  /// which is the only scope whose restore path this app can actually honor.
  private func exportWords(proposed: [CustomWord]) {
    // The decision lives in CustomWordsExportAction so the ORDER of its
    // steps is testable; this is just the wiring (#1680).
    Task {
      let outcome = await CustomWordsExportAction.run(
        coordinator: customWordsCoordinator,
        proposedExportWords: proposed,
        chooseDestination: {
          await CustomWordsExportPanel.chooseDestination(
            exportableCount: proposed.count, formats: [.json, .csv])
        },
        write: { document, destination in
          try await CustomWordsExportWriter.write(document, to: destination)
        }
      )
      CustomWordsExportNotice.apply(outcome, to: &exportNotice)
    }
  }

  private func saveNewWord(_ newWord: CustomWord) async -> String? {
    let trimmedCanonical = newWord.canonical.trimmingCharacters(in: .whitespaces)
    guard !trimmedCanonical.isEmpty else { return nil }
    var wordToSave = newWord
    wordToSave.canonical = trimmedCanonical
    return await customWordsCoordinator.addByUser(wordToSave)
  }
}

/// The one line a Dictionary tab shows while Enable Dictionary is off (#5007). It owns the copy:
/// one sentence per tab saying that dictation stops using what the tab holds, never that the
/// tab's own switches stop (learning and Contacts sync keep their own switches). Help has none.
struct DictionaryPausedNotice: View {
  let tab: DictionaryTab
  let dictionaryEnabled: Bool

  static func text(for tab: DictionaryTab) -> LocalizedStringResource? {
    switch tab {
    case .yourWords:
      LocalizedStringResource(
        "Dictionary is off, so dictation doesn't use these words. Turn on Enable Dictionary to use them again.",
        comment:
          "Dictionary, Your Words tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .vocabularyPacks:
      LocalizedStringResource(
        "Dictionary is off, so dictation doesn't use your packs. Turn on Enable Dictionary to use them again.",
        comment:
          "Dictionary, Vocabulary Packs tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .selfLearning:
      LocalizedStringResource(
        "Dictionary is off, so dictation doesn't fix learned words. Turn on Enable Dictionary to use them again.",
        comment:
          "Dictionary, Self-Learning tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .contacts:
      LocalizedStringResource(
        "Dictionary is off, so dictation doesn't use imported names. Turn on Enable Dictionary to use them again.",
        comment:
          "Dictionary, Contacts tab: note shown while the Enable Dictionary switch is off. Enable Dictionary is the switch's label.")
    case .help:
      nil
    }
  }

  var body: some View {
    if !dictionaryEnabled, let text = Self.text(for: tab) {
      InsetNotice(text: text, systemImage: "pause.circle")
    }
  }
}

/// Warning-tinted page banner for a failed launch-time words load (#1646).
/// Mirrors `FrozenPerRecordingBanner`'s shape with the warning palette.
private struct WordsLoadFailureBanner: View {
  let failure: CustomWordsInitialLoadFailure

  private var message: String {
    switch failure {
    case .unreadable:
      return String(
        localized:
          "Your saved words couldn't be read this time. Nothing was changed or deleted. Try relaunching.",
        comment: "Your Words: the saved list could not be read.")
    case .corrupted:
      return String(
        localized:
          "Your saved words file was damaged and moved aside for recovery. EnviousWispr started with an empty saved list.",
        comment: "Your Words: the saved list was damaged and set aside.")
    }
  }

  var body: some View {
    HStack(spacing: 9) {
      Image(systemName: "exclamationmark.triangle")
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.stWarning)
        .accessibilityHidden(true)
      Text(message)
        .font(.stHelper)
        .foregroundStyle(.stTextBody)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.stWarningSoft, in: RoundedRectangle(cornerRadius: 10))
    .overlay(
      RoundedRectangle(cornerRadius: 10)
        .strokeBorder(Color.stWarning.opacity(0.25), lineWidth: 1)
    )
  }
}

/// Bulk-import-enrichment progress card (#1701 Chunk 2). Visible whenever a
/// background enrichment run is in progress. Real progress against the
/// durable total (never a timed animation standing in for it); once at least
/// one word has actually completed, the word-transform display shows the
/// actual word and its actual freshly generated aliases (mockup:
/// docs/feature-requests/issue-1701-mockup-flow.html). A word that completed
/// with no useful aliases shows no transform row for that moment — nothing
/// honest to display.
private struct BulkImportEnrichmentProgressCard: View {
  let total: Int
  let pendingCount: Int
  let recent: CustomWordEnrichmentDisplay?
  let onCancel: () -> Void

  private var processedCount: Int { max(0, total - pendingCount) }
  private var fraction: Double {
    guard total > 0 else { return 0 }
    return Double(processedCount) / Double(total)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Importing your words").settingsRowLabel()
        Spacer()
        Button(action: onCancel) {
          // The only way out of a running import, drawn as accent-coloured
          // helper text -- which on this page is also how non-interactive
          // labels are drawn.
          Text("Cancel").settingsHoverQuiet()
        }
        .buttonStyle(.plain)
        .font(.stHelper)
        .foregroundStyle(.stAccent)
      }

      ProgressView(value: fraction)
        .tint(.stAccentSolid)

      HStack(alignment: .firstTextBaseline) {
        Text("\(processedCount) of \(total) processed")
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
        Spacer(minLength: 8)
        if let recent, !recent.generatedAliases.isEmpty {
          HStack(spacing: 4) {
            Text(recent.canonical)
              .foregroundStyle(.stTextBody)
            Image(systemName: "arrow.right")
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.stTextTertiary)
              .accessibilityHidden(true)
            Text(recent.generatedAliases.joined(separator: ", "))
              .foregroundStyle(.stAccent)
          }
          .font(.stHelper)
          .lineLimit(1)
          .truncationMode(.tail)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            String(
              localized:
                "\(recent.canonical) now recognizes \(recent.generatedAliases.joined(separator: ", "))",
              comment:
                "Your Words, VoiceOver: a word just learned. The first %@ is the word, the second the misheard forms it now fixes, separated by commas."
            )
          )
        }
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.stSectionBg, in: RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(Color.stDivider, lineWidth: 1)
    )
  }
}
