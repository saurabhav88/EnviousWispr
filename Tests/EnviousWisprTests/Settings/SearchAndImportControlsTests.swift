import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// Controls items 05 and 12: what the search boxes and the Import buttons say and do.
@MainActor
@Suite("Search fields and Import buttons (controls 05, 12)", .tags(.productOutcome))
struct SearchAndImportControlsTests {
  // MARK: - 05 Search

  @Test("History's search names the tab it searches")
  func historyPlaceholderNamesTheTab() {
    #expect(HistorySearchCopy.placeholder(for: .meetings) == "Search meetings")
    #expect(HistorySearchCopy.placeholder(for: .transcripts) == "Search transcripts")
    // #2807 and the runtime UAT scripts: Dictations keeps its old words.
    #expect(HistorySearchCopy.placeholder(for: .dictations) == "Search history")
  }

  @Test(
    "the inline clear empties the text and keeps the tab's filters; the empty-result reset clears both"
  )
  func clearKeepsFiltersAndResetClearsBoth() {
    var state = HistoryTabState()
    state.query = "carrier"
    state.app = .named("Mail")
    state.dateInterval = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)
    state.callApp = .zoom

    let cleared = HistorySearchCopy.clearingQuery(state)
    #expect(cleared.query.isEmpty)
    #expect(cleared.app == .named("Mail"))
    #expect(cleared.dateInterval == state.dateInterval)
    #expect(cleared.callApp == .zoom)
    #expect(cleared.listFilter == state.listFilter)

    let reset = HistoryDiaryLayout.clearingNarrowing(state)
    #expect(reset.query.isEmpty)
    #expect(reset.listFilter == .none)
  }

  @Test("Show selected pauses the Your Words search and filter pills, and only Show selected does")
  func showSelectedPausesSearchAndFilters() {
    #expect(CustomTermsSection<EmptyView>.searchAndFiltersPaused(showSelectedOnly: true))
    #expect(CustomTermsSection<EmptyView>.searchAndFiltersPaused(showSelectedOnly: false) == false)
  }

  // MARK: - 12 Import

  @Test(
    "the toolbar says Import… and opens the choice of sources; the switching card opens the app picker"
  )
  func importLabelsAndDestinations() {
    #expect(String(localized: LibraryToolbarCopy.importFromSource) == "Import…")

    #expect(SnippetsSheetRoute.toolbarImport.id == SnippetsSheetRoute.importSnippets.id)
    #expect(
      SnippetsSheetRoute.switchingCardImport.id == SnippetsSheetRoute.importSnippetsFromApp.id)
    #expect(YourWordsSheetRoute.toolbarImport == .importWords)
    #expect(YourWordsSheetRoute.switchingCardImport == .importWordsFromApp)

    // The Settings Map titles stay "Import" (renaming them needs the 32-language search review).
    #expect(String(localized: SettingsItemCopy.Snippets.importSnippets) == "Import")
    #expect(String(localized: SettingsItemCopy.Dictionary.importWords) == "Import")
  }
}
