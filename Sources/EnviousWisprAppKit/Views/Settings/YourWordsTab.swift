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

/// The Your Words tab of the Dictionary page (#5007; the body `DictionaryPageView` drew
/// before). It owns the tab's one `CustomTermListProjection`, handed to the list and to
/// the Export button, so both read the same prepared library; its sheets,
/// notices and switching card; and its own pane, whose pinned lazy stack keeps the list's
/// controls in view (`DictionaryTabScroller`). Mounted only while its tab is selected, so
/// its state resets on a tab switch, as it always has.
struct YourWordsTab: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(CustomWordsCoordinator.self) private var customWordsCoordinator
  /// #2494/#4086: the list's one prepared state, owned here so the toolbar's Export reads the
  /// same instance the list draws from (#5007).
  @State private var list: CustomTermListProjection
  @State private var sheetRoute: YourWordsSheetRoute?
  /// #5268: where focus goes after the switching card's Dismiss button removes the card.
  @FocusState private var importFocused: Bool
  @AccessibilityFocusState private var importVoiceOverFocused: Bool
  // Outcome-to-message mapping is shared with `BulkDeleteConfirmSheet` so both
  // export entry points present the identical copy (#1703). Owned and shown by
  // `DictionaryPageView`, which stays mounted across tab switches: an export that
  // finishes after the user left Your Words still reports its outcome (#5007).
  @Binding var exportNotice: CustomWordsExportNotice?

  /// `initialSearchQuery` lets a render test show the list mid-search (the Clear button,
  /// #3482, #3545); the app always opens it empty.
  init(exportNotice: Binding<CustomWordsExportNotice?>, initialSearchQuery: String = "") {
    _exportNotice = exportNotice
    _list = State(initialValue: CustomTermListProjection(initialQuery: initialSearchQuery))
  }

  var body: some View {
    @Bindable var settings = settings
    DictionaryTabScroller(
      arrivalContent: SettingsArrivalContent(page: .dictionary, dictionaryTab: .yourWords)
    ) {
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
      CustomTermsSection(list: list, dictionaryEnabled: $settings.wordCorrectionEnabled) { actionButtons }
    }
    // Outside the pane, so a sheet never depends on a lazy row being drawn.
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

  /// The notices above the Your Words list. They scroll away; the list's own
  /// controls are what stay pinned.
  private var yourWordsBanners: some View {
    let pendingCount = customWordsCoordinator.pendingEnrichmentCount
    let showsSwitchingCard = !settings.switchingCardHiddenOnYourWords
    // #5268: the gap below is for the banners, so it goes when none renders (the switching card
    // used to be always there, #3034, and the gap with it).
    let hasBanner =
      !settings.wordCorrectionEnabled || showsSwitchingCard
      || customWordsCoordinator.wordsLoadFailureAtLaunch != nil || pendingCount > 0
    return VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      DictionaryPausedNotice(tab: .yourWords, dictionaryEnabled: settings.wordCorrectionEnabled)

      // #3034: above any notice. #5268: until its Dismiss button hides it for good on this page.
      if showsSwitchingCard {
        SwitchingFromAnotherAppCard(
          subtitle: SwitchingFromAnotherAppCopy.wordsSubtitle(names: SmartImportRegistry.v1.displayNames),
          action: { sheetRoute = .importWordsFromApp },
          onHide: {
            settings.switchingCardHiddenOnYourWords = true
            importFocused = true
            importVoiceOverFocused = true
          })
      }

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
      if pendingCount > 0 {
        BulkImportEnrichmentProgressCard(
          total: customWordsCoordinator.pendingEnrichmentBatchTotal ?? pendingCount,
          pendingCount: pendingCount,
          recent: customWordsCoordinator.mostRecentEnrichment,
          onCancel: { customWordsCoordinator.cancelBulkImportEnrichment?() }
        )
      }
    }
    .padding(.bottom, hasBanner ? SettingsLayout.sectionSpacing : 0)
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
    .focused($importFocused)
    .accessibilityFocused($importVoiceOverFocused)
    .settingsMapRegistration(.yourWordsImport)
    // Export (#1680). ONE body-render snapshot drives both the count shown
    // in the save dialog and the array handed to the action, so the number
    // the user reads and the bytes written cannot come from different
    // moments (#1697). The sentence itself lives in the dialog, not on this
    // screen: a paragraph wedged between two buttons competes with them
    // (#1715).
    // #5007: prepared once per library revision by the projection, over the whole
    // library (never the searched, filtered or paged list), so no redraw re-filters it.
    let proposed = list.exportableWords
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

/// Warning-tinted page banner for a failed launch-time words load (#1646).
/// A rounded notice in the warning palette.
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
    .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius))
    .overlay(
      RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
        .strokeBorder(Color.stDivider, lineWidth: 1)
    )
  }
}
