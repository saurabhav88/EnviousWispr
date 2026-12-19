import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #4086 (finding D1): the Your Words list builds its filtered, sorted list once per
/// real input change and every other read reuses it. These drive the real state
/// holder the view uses (`CustomTermListProjection`) through the same calls the
/// view makes: the library hand-over, the search field, the pills, the page
/// buttons and the selection. A failure means the list re-sorts on page or
/// selection changes again, or shows a stale or wrong page after a change.
/// Real on-screen clicks are covered by full-app UAT, not here.
@MainActor
@Suite("CustomTermListProjection — one prepared list per input (#4086)", .tags(.productOutcome))
struct CustomTermListProjectionTests {

  /// Counts real list builds through the production probe events.
  private final class BuildCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var finished = 0
    var builds: Int { lock.withLock { min(started, finished) } }
    lazy var probe = CustomWordsProbe { [weak self] event, _ in
      guard let self else { return }
      self.lock.withLock {
        switch event {
        case .projectionStarted: self.started += 1
        case .projectionFinished: self.finished += 1
        default: break
        }
      }
    }
  }

  private static let zulu = CustomWord(canonical: "zulu")
  private static let kubernetes = CustomWord(
    canonical: "Kubernetes", aliases: ["cube nets"], category: .brand)
  private static let alpha = CustomWord(
    canonical: "alpha", category: .person, learnedAliases: [],
    learnedAt: Date(timeIntervalSince1970: 1))
  private static let shipped = CustomWord(canonical: "Shipped", source: .builtin)
  private static let library = [zulu, kubernetes, alpha, shipped]

  private func loaded(_ words: [CustomWord] = library, query: String = "")
    -> (CustomTermListProjection, BuildCounter)
  {
    let counter = BuildCounter()
    let list = CustomTermListProjection(initialQuery: query)
    list.probe = counter.probe
    list.libraryChanged(words, revision: 1)
    return (list, counter)
  }

  @Test("before the library arrives nothing is built and no empty message is due")
  func nothingBuiltBeforeTheLibrary() {
    let counter = BuildCounter()
    let list = CustomTermListProjection()
    list.probe = counter.probe
    list.query = "zu"
    #expect(list.hasLibrary == false)
    #expect(counter.builds == 0)
    #expect(list.prepared.words.isEmpty)
  }

  @Test("the library hand-over builds once, sorted, with the user's own words selectable")
  func handOverBuildsOnce() {
    let (list, counter) = loaded()
    #expect(counter.builds == 1)
    #expect(list.prepared.words.map(\.canonical) == ["alpha", "Kubernetes", "Shipped", "zulu"])
    #expect(list.prepared.selectableIDs == [Self.zulu.id, Self.kubernetes.id, Self.alpha.id])
    #expect(list.pagedWords.map(\.id) == list.prepared.words.map(\.id))
  }

  @Test("the same library revision again, page changes, selection and reads reuse the list")
  func nonInputsReuseThePreparedList() {
    let many = (0..<120).map { CustomWord(canonical: String(format: "word%03d", $0)) }
    let (list, counter) = loaded(many)
    list.libraryChanged(many, revision: 1)
    list.currentPage = 2
    #expect(list.pagedWords.map(\.canonical) == (100..<120).map { String(format: "word%03d", $0) })
    list.currentPage = 1
    #expect(list.pagedWords.first?.canonical == "word050")
    list.selectedIDs.insert(many[3].id)
    list.selectedIDs = CustomTermListPolicy.toggledSelection(
      current: list.selectedIDs, target: list.prepared.selectableIDs)
    for _ in 0..<20 {
      _ = list.prepared
      _ = list.pagedWords
    }
    #expect(counter.builds == 1)
    #expect(list.selectedIDs.count == 120)
  }

  @Test("search, each pill and a new library each rebuild once and return to page one")
  func eachInputRebuildsOnce() {
    let many = (0..<120).map { CustomWord(canonical: String(format: "word%03d", $0)) }
    let (list, counter) = loaded(many + Self.library)

    list.currentPage = 2
    list.query = "cube"
    #expect(counter.builds == 2)
    #expect(list.currentPage == 0)
    #expect(list.prepared.words.map(\.id) == [Self.kubernetes.id])

    list.query = "cube"  // same text: not a change
    #expect(counter.builds == 2)

    list.query = ""
    list.category = .person
    #expect(counter.builds == 4)
    #expect(list.prepared.words.map(\.id) == [Self.alpha.id])

    list.category = nil
    list.autoLearnedOnly = true
    #expect(counter.builds == 6)
    #expect(list.prepared.words.map(\.id) == [Self.alpha.id])

    list.autoLearnedOnly = false
    let added = CustomWord(canonical: "aaa first")
    list.libraryChanged(many + Self.library + [added], revision: 2)
    #expect(counter.builds == 8)
    #expect(list.prepared.words.first?.id == added.id)
    #expect(list.prepared.words.count == 125)
  }

  @Test("a new locale rebuilds once; the same locale again reuses the list")
  func localeChangeRebuildsOnce() {
    let (list, counter) = loaded()
    list.localeChanged(Locale.current.identifier)
    #expect(counter.builds == 1)
    list.localeChanged("x-test-locale")
    #expect(counter.builds == 2)
    list.localeChanged("x-test-locale")
    #expect(counter.builds == 2)
    #expect(list.prepared.words.map(\.canonical) == ["alpha", "Kubernetes", "Shipped", "zulu"])
  }

  @Test("a shorter list moves a page that no longer exists back to the last page")
  func shrinkingLibraryClampsThePage() {
    let many = (0..<120).map { CustomWord(canonical: String(format: "word%03d", $0)) }
    let (list, _) = loaded(many)
    list.currentPage = 2
    list.libraryChanged(Array(many.prefix(60)), revision: 2)
    #expect(list.prepared.pageCount == 2)
    #expect(list.currentPage == 1)
    #expect(list.pagedWords.map(\.canonical) == (50..<60).map { String(format: "word%03d", $0) })

    list.libraryChanged(Array(many.prefix(3)), revision: 3)
    #expect(list.currentPage == 0)
    #expect(list.pagedWords.count == 3)
  }

  @Test("a new library drops selected words that are gone or no longer the user's own")
  func newLibraryPrunesTheSelection() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    let zuluNowShipped = CustomWord(id: Self.zulu.id, canonical: "zulu", source: .builtin)
    list.libraryChanged([zuluNowShipped, Self.alpha], revision: 2)
    #expect(list.selectedIDs.isEmpty)
  }
  // MARK: - #5007: library-only data (Fixes when you say, the export snapshot)

  @Test("Fixes when you say follows an alias edit and is empty for a word with none")
  func aliasEditUpdatesTheRow() {
    let (list, _) = loaded()
    #expect(list.aliasesText(for: Self.kubernetes.id) == "cube nets")
    #expect(list.aliasesText(for: Self.zulu.id) == "")
    var edited = Self.kubernetes
    edited.aliases = ["cube nets", "cooper netties"]
    list.libraryChanged([Self.zulu, edited, Self.alpha, Self.shipped], revision: 2)
    #expect(list.aliasesText(for: Self.kubernetes.id) == "cube nets, cooper netties")
    #expect(list.libraryPreparationCount == 2)
  }

  @Test("only a new library revision prepares library data; search, pills, pages, locale and reads do not")
  func libraryDataIsPreparedOncePerRevision() {
    let many = (0..<120).map { CustomWord(canonical: String(format: "word%03d", $0)) }
    let (list, counter) = loaded(many)
    #expect(list.libraryPreparationCount == 1)
    list.libraryChanged(many, revision: 1)
    list.query = "word01"
    list.category = .general
    list.autoLearnedOnly = true
    list.autoLearnedOnly = false
    list.category = nil
    list.query = ""
    list.currentPage = 2
    list.localeChanged("zz_ZZ")
    _ = list.aliasesText(for: many[0].id)
    _ = list.exportableWords
    #expect(list.libraryPreparationCount == 1)
    // The filtered list did rebuild for those inputs: one hand-over plus six input changes
    // plus the locale.
    #expect(counter.builds == 8)
  }

  @Test("the export snapshot is the whole library's own words, whatever the search, pills and page show")
  func exportIgnoresSearchFiltersAndPaging() {
    // 200 "word" entries, every other one a Person: the search and the Person pill leave 100
    // matches, two pages. "zeta" is a Person the search hides; the Brand words the pill hides.
    let many = (0..<200).map {
      CustomWord(canonical: String(format: "word%03d", $0), category: $0.isMultiple(of: 2) ? .person : .brand)
    }
    let zeta = CustomWord(canonical: "zeta", category: .person)
    let library = many + [zeta, Self.shipped]
    let (list, _) = loaded(library)
    list.query = "word"
    list.category = .person
    list.currentPage = 1
    #expect(list.prepared.words.count == 100)
    #expect(list.currentPage == 1)
    let pageTwo = list.pagedWords
    #expect(pageTwo.first?.canonical == "word100" && pageTwo.count == 50)
    let pageOne = list.prepared.words.prefix(50)

    #expect(list.exportableWords == CustomWordsExportAction.exportableWords(from: library))
    #expect(list.exportableWords.count == 201)
    let exported = Set(list.exportableWords.map(\.id))
    #expect(pageOne.allSatisfy { exported.contains($0.id) })  // the page not on screen
    #expect(exported.contains(zeta.id))  // hidden by the search
    #expect(exported.contains(many[1].id))  // a Brand word, hidden by the pill
    #expect(!exported.contains(Self.shipped.id))  // built-in, never exported
  }

  @Test("a selected word the search hides is counted as hidden and stays selected")
  func hiddenSelectedSurvivesSearch() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    #expect(list.hiddenSelectedCount == 0)
    list.query = "zu"
    #expect(list.prepared.words.map(\.canonical) == ["zulu"])
    #expect(list.hiddenSelectedCount == 1)
    #expect(list.selectedIDs == [Self.zulu.id, Self.kubernetes.id])
    list.category = .person
    #expect(list.hiddenSelectedCount == 2)
    list.query = ""
    list.category = nil
    #expect(list.hiddenSelectedCount == 0)
  }

  @Test("selection by id survives paging and a page change does not count anything as hidden")
  func selectionSurvivesPaging() {
    let many = (0..<120).map { CustomWord(canonical: String(format: "w%03d", $0)) }
    let (list, _) = loaded(many)
    list.selectedIDs = [many[0].id, many[119].id]
    list.currentPage = 2
    #expect(list.selectedIDs.count == 2)
    #expect(list.hiddenSelectedCount == 0)
  }

  @Test("Show selected lists only the selected words and leaves the selection alone")
  func showSelectedRevealsHidden() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    list.query = "alpha"
    #expect(list.hiddenSelectedCount == 2)
    list.showSelectedOnly = true
    #expect(Set(list.prepared.words.map(\.id)) == [Self.zulu.id, Self.kubernetes.id])
    #expect(list.hiddenSelectedCount == 0)
    #expect(list.selectedIDs == [Self.zulu.id, Self.kubernetes.id])
    #expect(list.query == "alpha")
    list.showSelectedOnly = false
    #expect(list.prepared.words.map(\.canonical) == ["alpha"])
    #expect(list.hiddenSelectedCount == 2)
  }

  @Test("emptying the selection leaves the Show selected view")
  func emptySelectionLeavesShowSelected() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id]
    list.showSelectedOnly = true
    #expect(list.prepared.words.count == 1)
    list.selectedIDs = []
    #expect(!list.showSelectedOnly)
    #expect(list.prepared.words.count == Self.library.count)
  }

  @Test("a library refresh that removes a selected word drops it from Show selected and the selection")
  func refreshPrunesBeforeShowSelected() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    list.showSelectedOnly = true
    #expect(Set(list.prepared.words.map(\.id)) == [Self.zulu.id, Self.kubernetes.id])
    list.libraryChanged([Self.kubernetes, Self.alpha, Self.shipped], revision: 2)
    #expect(!list.prepared.words.contains { $0.id == Self.zulu.id })
    #expect(!list.selectedIDs.contains(Self.zulu.id))
    #expect(list.prepared.words.map(\.id) == [Self.kubernetes.id])
    #expect(list.selectedIDs == [Self.kubernetes.id])
  }

  @Test("deselecting one word in Show selected keeps its row listed until the view is left")
  func deselectInShowSelectedKeepsRow() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    list.showSelectedOnly = true
    list.selectedIDs.remove(Self.zulu.id)
    // Intended: the row stays so a stray untick can be undone; leaving the view refreshes it.
    #expect(Set(list.prepared.words.map(\.id)) == [Self.zulu.id, Self.kubernetes.id])
    list.showSelectedOnly = false
    list.showSelectedOnly = true
    #expect(list.prepared.words.map(\.id) == [Self.kubernetes.id])
  }

  @Test("search and the pills are paused in Show selected and apply when it is left")
  func filtersPausedInShowSelected() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    list.showSelectedOnly = true
    list.selectedIDs.remove(Self.zulu.id)
    list.query = "kub"
    list.category = .person
    list.autoLearnedOnly = true
    list.query = ""
    // The unticked row is still there to be ticked again.
    #expect(Set(list.prepared.words.map(\.id)) == [Self.zulu.id, Self.kubernetes.id])
    list.query = "kub"
    list.category = nil
    list.autoLearnedOnly = false
    list.showSelectedOnly = false
    #expect(list.prepared.words.map(\.id) == [Self.kubernetes.id])
  }

  @Test("the delete confirmation counts every selected word, hidden ones and Show selected included")
  func deleteCountIncludesHidden() {
    let (list, _) = loaded()
    list.selectedIDs = [Self.zulu.id, Self.kubernetes.id]
    list.query = "zu"
    #expect(list.hiddenSelectedCount == 1)
    // The sheet is handed `list.selectedIDs`; its title counts exactly those ids.
    #expect(BulkDeleteConfirmSheet.title(count: list.selectedIDs.count) == "Delete 2 words?")
    list.showSelectedOnly = true
    #expect(BulkDeleteConfirmSheet.title(count: list.selectedIDs.count) == "Delete 2 words?")
    #expect(list.selectedIDs.count == 2)
  }
}
