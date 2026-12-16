import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Observation

/// One Settings window's search (#3482 plan §3.3, §3.4): what was typed, the ranked places, the
/// selected result and whether the dropdown is open. Window-local and owned by the window view, so
/// two windows never share a query. It never navigates; the window turns a chosen result into a
/// guarded navigation and resets the search only when that navigation commits.
@MainActor
@Observable
final class SettingsSearchModel {
  /// The index search answers from (#3545 plan §3.5). Opening the window (or the first non-empty
  /// query) builds a title-only index off the main actor (#4772); it answers while the full index
  /// (with the bundled vocabulary) loads, and the full index then replaces it and the current
  /// query runs again.
  enum IndexState {
    case notLoaded
    /// The title-only index is being built off the main actor; nothing answers yet, so the panel
    /// shows no rows and never "No settings match" (#4772). On a Mac that lists German, each
    /// German lookup re-reads the whole strings table, so this build took 1.6 s on an M5 Max and
    /// froze the window when it ran on the first keystroke (ENVIOUSWISPR-92).
    case preparingTitles
    /// Answering from the title-only index while the full index loads.
    case loading(titleOnly: SettingsSearchIndex)
    case ready(SettingsSearchIndex)
    /// The vocabulary could not be used: the title-only index answers for this window.
    case titleOnly(SettingsSearchIndex)
  }

  /// The index answering now, nil until the title-only index has been built.
  var answeringIndex: SettingsSearchIndex? {
    switch indexState {
    case .notLoaded, .preparingTitles: nil
    case .loading(let index), .ready(let index), .titleOnly(let index): index
    }
  }

  /// The dropdown and its outside-click surface show: the panel is open, an index answers, and
  /// there is visible content (results or "No settings match"), so an invisible surface never
  /// swallows clicks on the window (#4772, #4928).
  var showsPanel: Bool {
    isPanelPresented && answeringIndex != nil && (!results.isEmpty || showsNoResults)
  }

  /// The meaning pass (plan §3.7 item 8): while it runs, word results with no rows on screen yet
  /// wait for it (`heldWordResults`, #5406), and so does a final "no results", until the pass
  /// completes, is skipped or is abandoned at its deadline (#3545).
  enum MeaningPass: Equatable {
    case pending
    case completed
    case skipped
    /// The pass ran past `meaningDeadline`: the word results are final for this search, and the
    /// work still running can no longer change them.
    case abandoned
  }

  /// The longest a meaning pass (encoding, the vector view and scoring, once the model is loaded)
  /// may hold the first rows (#5406), "No settings match" and the result-count announcement (#3545
  /// plan §3.5). An explicit wait cap (founder 2026-10-09): the p99 of 29 ordinary process-cold passes that included the
  /// model load, 713.4 ms, measured on an M5 Max in a Debug test process by
  /// `scripts/settings-map/meaning-deadline-campaign.sh`
  /// (`.validation/runs/20261009-003707-3545-meaning-deadline`; 30 warm passes p99 11.0 ms). A
  /// pass no longer waits for the load (see `MeaningModel`), so the cap guards an encoder that
  /// stalls; after it, meaning stays off for that window session. The 8 GB M1 floor is unmeasured.
  static let meaningDeadline: Duration = .milliseconds(714)

  struct WordSearchOutput: Equatable, Sendable {
    let results: [SettingsSearchResult]
    let wordCount: Int
  }

  typealias WordSearchExecutor = @Sendable (
    _ query: String,
    _ index: SettingsSearchIndex,
    _ isCancelled: @escaping @Sendable () -> Bool
  ) async -> WordSearchOutput?

  private(set) var query = ""
  private(set) var results: [SettingsSearchResult] = []
  /// #5230: the latest ranked answer before `hiddenEntries` applies, so a permission change can
  /// show or hide a result again without rescoring or moving it.
  @ObservationIgnored private var rankedResults: [SettingsSearchResult] = []
  /// #5406: this search's word results while the meaning pass that orders them runs and no row is
  /// on screen. They show if the pass ends without an order of its own.
  @ObservationIgnored private var heldWordResults: [SettingsSearchResult]?
  /// Follows the top result until the person moves it; then stays on that entry by id while it
  /// is still a result.
  private(set) var selectedEntryID: String?
  private(set) var isPanelPresented = false
  private(set) var indexState: IndexState = .notLoaded
  private(set) var meaningPass: MeaningPass = .skipped
  /// True while off-main word scoring is in flight for the current query request (#4928).
  private(set) var isWordSearchPending = false

  /// The meaning model's load (founder 2026-10-09, #3545): a search never waits for it. While it
  /// loads, searches answer by words alone; when it is ready, the search on screen runs again
  /// with meaning. However long the load takes, it is never given up, so nobody has to reopen the
  /// window or the app to get meaning back.
  enum MeaningModel: Equatable {
    case notLoaded
    case loading
    case ready
  }

  private(set) var meaningModel: MeaningModel = .notLoaded
  /// Identifies the current load request; a window close moves it on, so an older request's
  /// answer never writes this window session's state.
  private var meaningLoadAttempt = 0
  /// Increments on every query change and reset; work for an older generation is dropped.
  private(set) var generation = 0

  private var selectionMovedByUser = false
  private var announcement: Task<Void, Never>?
  private let loadIndex: @Sendable () async -> SettingsSearchIndex?
  /// Builds the title-only index, before the full index exists. Always called off the main
  /// actor (`buildTitles`, #4772).
  private let titleIndex: @Sendable () -> SettingsSearchIndex
  /// Runs word scoring off the main actor (#4928).
  private let wordSearch: WordSearchExecutor
  private var wordSearchID = 0
  private var wordSearchTask: Task<Void, Never>?
  private var indexVersion = 0
  private var completedWordResults:
    (generation: Int, indexVersion: Int, query: String, output: WordSearchOutput)?
  @ObservationIgnored var wordSearchReturned: (@MainActor (_ used: Bool) -> Void)?
  /// Consulted before revealing a previously hidden pending panel (#4928), so delayed FocusState
  /// updates or focus/modal changes outside SwiftUI cannot expose a panel over another control.
  @ObservationIgnored var canPresentPendingPanel: @MainActor () -> Bool = { true }
  /// #5230: entries whose control the page does not draw right now, left out of every result
  /// list. The catalog never reads live state, so the window sets this.
  @ObservationIgnored var hiddenEntries: @MainActor () -> Set<SettingsMapID> = { [] }
  /// The meaning pass (plan §3.7a): nil means words only. Skipped for the rest of the window
  /// session after any skip the worker reports.
  private let meaningWorker: SettingsSearchMeaningWorker?
  private var meaningSkipped = false
  private var meaningView: SettingsSearchPlaceVectors.View?
  private var meaningTask: Task<Void, Never>?
  /// Identifies the running pass. A query change, a reset, an index swap or a new pass moves it
  /// on, so work for an older pass never writes state, even for the same query generation.
  private var meaningPassID = 0
  private var meaningDeadlineTask: Task<Void, Never>?
  /// Returns when a pass's deadline has passed; tests pass a gate they open.
  private let meaningDeadlineElapses: @Sendable () async -> Void
  /// The worker reset a window close asked for; the next pass waits for it, so a reopened window
  /// never asks the worker before its transient failure is cleared.
  private var workerReset: Task<Void, Never>?
  /// Test seam (#3545 T8): called each time a pass's work returns, with whether it was used. A
  /// pass abandoned at its deadline still reports here when its late work ends.
  @ObservationIgnored var meaningWorkReturned: (@MainActor (_ used: Bool) -> Void)?
  /// Test seam (#5171): called each time a release of the worker's place-vector rows returns, with
  /// whether that release dropped them.
  @ObservationIgnored var meaningSourceReleaseReturned: (@MainActor (_ released: Bool) -> Void)?
  @ObservationIgnored var beforeMeaningCompletionForTesting: (@MainActor () async -> Void)? = nil
  /// Encoding plus scoring time of the last completed meaning pass, for `meaning_elapsed_ms`.
  private(set) var meaningElapsedMilliseconds: Double?

  // MARK: Telemetry (plan §8.1)

  /// One attempt: from the first non-empty query until a committed navigation or a dismissal.
  struct Attempt: Equatable {
    /// Share usage metrics was on when it began and has not been switched off since.
    var eligible: Bool
    /// The last query/result snapshot the panel presented; frozen while the panel is closed.
    var query = ""
    var resultCount = 0
    var meaningPending = false
    var meaningElapsedMilliseconds: Double?
    var frozen = false
    /// Pre-deduplication folded word count from the word search for this snapshot (#4928).
    var wordCount: Int?
    /// #4843: some of this search's text came from an EnviousWispr dictation into our own app.
    /// Sticky until the attempt ends; a dictated search sends counts only, never its words.
    var dictated = false
  }

  private(set) var attempt: Attempt?
  /// #4843: the text of the last few dictations EnviousWispr delivered into its own windows while
  /// this model was listening, folded by `foldedForMatch`, kept in memory and never sent or
  /// logged. A key paste into our own app can land after the delivery notice, so a search's text
  /// is matched against these. Hand-pasted text follows the same search checks.
  @ObservationIgnored private(set) var recentDictations: [String] = []
  static let recentDictationsKept = 8
  /// #4843: whether a dictation is recording, transcribing or polishing now. A take stays active
  /// until its delivery returns, so a field change while it is true may be that take's paste
  /// (including a direct write that sends no delivery notice). The window sets it.
  @ObservationIgnored var dictationInFlight: @MainActor () -> Bool = { false }
  /// Reads "Share usage metrics" now; the window sets it once its settings are in scope.
  @ObservationIgnored var usageMetricsOn: @MainActor () -> Bool
  private let emitFinished: @MainActor (SettingsSearchFinished) -> Void
  private let announce: @MainActor (String) -> Void
  private let announcementDelay: Duration

  /// `loadIndex` builds the index off the main actor and answers nil when the vocabulary cannot
  /// be used. `announce` speaks the result count after typing pauses.
  init(
    loadIndex: @escaping @Sendable () async -> SettingsSearchIndex?,
    titleIndex: @escaping @Sendable () -> SettingsSearchIndex = SettingsSearchModel
      .windowTitleIndex,
    wordSearch: @escaping WordSearchExecutor = SettingsSearchModel.defaultWordSearch,
    meaningWorker: SettingsSearchMeaningWorker? = nil,
    meaningDeadlineElapses: @escaping @Sendable () async -> Void = {
      try? await Task.sleep(for: SettingsSearchModel.meaningDeadline)
    },
    usageMetricsOn: @escaping @MainActor () -> Bool = { false },
    emitFinished: @escaping @MainActor (SettingsSearchFinished) -> Void = { _ in },
    announce: @escaping @MainActor (String) -> Void,
    announcementDelay: Duration = .milliseconds(700)
  ) {
    self.loadIndex = loadIndex
    self.titleIndex = titleIndex
    self.wordSearch = wordSearch
    self.usageMetricsOn = usageMetricsOn
    self.emitFinished = emitFinished
    self.meaningWorker = meaningWorker
    self.meaningDeadlineElapses = meaningDeadlineElapses
    meaningPass = meaningWorker == nil ? .skipped : .completed
    self.announce = announce
    self.announcementDelay = announcementDelay
  }

  nonisolated static func defaultWordSearch(
    query: String, index: SettingsSearchIndex, isCancelled: @escaping @Sendable () -> Bool
  ) -> WordSearchOutput? {
    guard let found = index.resultsAndWordCount(for: query, isCancelled: isCancelled) else {
      return nil
    }
    return WordSearchOutput(results: found.results, wordCount: found.wordCount)
  }

  /// The title-only index for this app's languages: the same inputs as the full index.
  nonisolated static func windowTitleIndex() -> SettingsSearchIndex {
    SettingsSearchIndex.titleOnly(
      appLanguage: Bundle.main.preferredLocalizations.first ?? "en",
      preferredLanguages: Locale.preferredLanguages)
  }

  /// The search everyone sees in the app: English, the app language and the Mac's supported
  /// preferred languages, frozen when the index is built.
  static func live(announce: @escaping @MainActor (String) -> Void) -> SettingsSearchModel {
    SettingsSearchModel(
      loadIndex: {
        // The interface language the app launched in (interface-localization.md FACT:
        // app-language-drives-locale-current), one of `SettingsSearchVocabulary.interfaceLanguages`.
        let appLanguage = Bundle.main.preferredLocalizations.first ?? "en"
        switch SettingsSearchIndex.load(
          appLanguage: appLanguage, preferredLanguages: Locale.preferredLanguages)
        {
        case .success(let index):
          #if DEBUG
            if !index.leftOut.isEmpty {
              let leftOut = index.leftOut
              Task {
                await AppLogger.shared.log(
                  "Settings search vocabulary: left out \(leftOut.count) broken part(s): \(leftOut.joined(separator: "; "))",
                  level: .info, category: "SettingsSearch")
              }
            }
          #endif
          return index
        case .failure(let error):
          #if DEBUG
            Task {
              await AppLogger.shared.log(
                "Settings search index unavailable: \(error)", level: .info,
                category: "SettingsSearch")
            }
          #endif
          return nil
        }
      },
      meaningWorker: .bundled(),
      emitFinished: { TelemetryService.shared.settingsSearchFinished($0) },
      announce: announce)
  }

  // MARK: - What the panel shows

  /// The selected result, when it is one of the results on screen.
  var selectedResult: SettingsSearchResult? {
    results.first { $0.entryID == selectedEntryID }
  }

  /// "No settings match" shows for an empty answer from any index once word scoring and the
  /// meaning pass, if running, have finished: never a blank panel while work runs (#3545, #4928).
  var showsNoResults: Bool {
    guard !query.isEmpty, answeringIndex != nil, !isWordSearchPending else { return false }
    return results.isEmpty && meaningPass != .pending
  }

  // MARK: - Typing

  /// The field's text changed. A non-empty query opens the panel; an empty one closes it.
  func setQuery(_ text: String) {
    guard text != query else { return }
    query = text
    generation &+= 1
    selectionMovedByUser = false
    results = []
    rankedResults = []
    selectedEntryID = nil
    completedWordResults = nil
    meaningElapsedMilliseconds = nil
    cancelAnnouncement()
    cancelMeaning()
    cancelWordSearch()
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      finish(endedBy: .queryEmpty)
      isPanelPresented = false
      return
    }
    if attempt == nil { attempt = Attempt(eligible: usageMetricsOn()) }
    if dictationInFlight() || containsRecentDictation(text) { attempt?.dictated = true }
    isPanelPresented = true
    attempt?.frozen = false
    refresh()
    recordSnapshot()
  }

  /// Starts building the title-only index off the main actor, once per model (#4772). The window
  /// calls it when it appears, so the index is usually ready before the first keystroke; the first
  /// query calls it too.
  func prepareIndex() {
    guard case .notLoaded = indexState else { return }
    indexState = .preparingTitles
    let build = titleIndex
    Task { [weak self] in
      let titles = await Self.buildTitles(build)
      self?.titlesBuilt(titles)
    }
  }

  /// Runs the title-only build on the concurrent pool, never on the main actor (#4772).
  @concurrent
  private static func buildTitles(
    _ build: @Sendable () -> SettingsSearchIndex
  ) async -> SettingsSearchIndex {
    build()
  }

  /// Runs full-index loading explicitly on the concurrent pool (#4928).
  @concurrent
  private static func buildFullIndex(
    _ load: @Sendable () async -> SettingsSearchIndex?
  ) async -> SettingsSearchIndex? {
    await load()
  }

  /// The title-only index exists: it answers the query on screen now (the live query and
  /// generation, not the one typed when the build started).
  private func titlesBuilt(_ titles: SettingsSearchIndex) {
    guard case .preparingTitles = indexState else { return }
    indexState = .loading(titleOnly: titles)
    indexVersion &+= 1
    completedWordResults = nil
    if searchExpected { requestFullIndex() }
    refresh()
    recordSnapshot()
  }

  /// The full index loads once, off the main actor, and only when someone searches or is about to
  /// (`prepareForSearch`): it repeats the per-language lookups, so a window opened without a search
  /// never pays for it (#4772).
  private(set) var fullIndexRequested = false
  private var searchExpected = false

  /// The person clicked the search field or pressed Command-F (#5406): load the full index and the
  /// meaning model now, so the first answer is more often already the final one. Focus alone is no
  /// sign of a search: a Settings window that opens gives this field focus by itself.
  func prepareForSearch() {
    searchExpected = true
    prepareIndex()
    if answeringIndex != nil { requestFullIndex() }
    if let worker = meaningWorker, !meaningSkipped { startMeaningLoad(worker) }
  }

  private func requestFullIndex() {
    guard !fullIndexRequested else { return }
    fullIndexRequested = true
    let load = loadIndex
    Task { [weak self] in
      let index = await Self.buildFullIndex(load)
      self?.indexLoaded(index)
    }
  }

  private func refresh() {
    prepareIndex()
    guard let index = answeringIndex,
      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return }
    requestFullIndex()
    startWordSearch(index: index)
  }

  /// The full index arrived (or could not be built): it replaces the title-only answers by running
  /// the CURRENT query again; a cleared query stays cleared and a closed panel stays closed.
  private func indexLoaded(_ index: SettingsSearchIndex?) {
    guard case .loading(let titles) = indexState else { return }
    guard let index else {
      // The title-only index keeps answering for this window; its answer is now final.
      indexState = .titleOnly(titles)
      recordSnapshot()
      return
    }
    indexState = .ready(index)
    indexVersion &+= 1
    guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      completedWordResults = nil
      return
    }
    cancelMeaning()
    startWordSearch(index: index)
    recordSnapshot()
  }

  private func startWordSearch(index: SettingsSearchIndex) {
    cancelAnnouncement()
    wordSearchTask?.cancel()
    wordSearchID &+= 1
    let searchID = wordSearchID
    let queryGeneration = generation
    let targetIndexVersion = indexVersion
    let text = query
    let executor = wordSearch
    isWordSearchPending = true
    wordSearchTask = Task { [weak self] in
      guard !Task.isCancelled else {
        self?.wordSearchReturned?(false)
        return
      }
      let output = await Self.runWordSearch(executor, query: text, index: index)
      self?.wordSearchFinished(
        output, searchID: searchID, generation: queryGeneration, indexVersion: targetIndexVersion)
    }
  }

  @concurrent
  private static func runWordSearch(
    _ executor: WordSearchExecutor,
    query: String,
    index: SettingsSearchIndex
  ) async -> WordSearchOutput? {
    guard !Task.isCancelled else { return nil }
    return await executor(query, index) { Task.isCancelled }
  }

  private func cancelWordSearch() {
    wordSearchID &+= 1
    wordSearchTask?.cancel()
    wordSearchTask = nil
    isWordSearchPending = false
  }

  private func wordSearchFinished(
    _ output: WordSearchOutput?, searchID: Int, generation: Int, indexVersion: Int
  ) {
    let isCurrentRequest =
      searchID == wordSearchID && generation == self.generation && indexVersion == self.indexVersion
    guard isCurrentRequest, let output else {
      wordSearchReturned?(false)
      return
    }
    let wasShowing = showsPanel
    wordSearchReturned?(true)
    wordSearchTask = nil
    isWordSearchPending = false
    completedWordResults = (
      generation: generation, indexVersion: indexVersion, query: query, output: output
    )
    deliver(output.results, for: generation, wasShowing: wasShowing)
  }

  /// Word results for `generation`. While a meaning pass runs and no row is on screen, they wait
  /// for its order, at most until its deadline, so the first rows shown are the ordered ones
  /// (#5406). Without a pass they show at once.
  private func deliver(
    _ wordResults: [SettingsSearchResult], for generation: Int, wasShowing: Bool
  ) {
    guard generation == self.generation else { return }
    // Pending first, so the snapshot shows never record an unfinished search as finished.
    startMeaning(wordResults, for: generation)
    if meaningPass == .pending, results.isEmpty, !wordResults.isEmpty {
      heldWordResults = wordResults
      recordSnapshot()
      return
    }
    show(wordResults, for: generation, wasShowing: wasShowing)
  }

  /// Results for `generation`; a stale generation is dropped. Delivery never opens the panel.
  private func show(
    _ newResults: [SettingsSearchResult], for generation: Int, wasShowing: Bool? = nil
  ) {
    guard generation == self.generation else { return }
    let previouslyShowing = wasShowing ?? showsPanel
    heldWordResults = nil
    // Every answer passes here (titles, words, meaning), so a chosen first row never moves.
    let ranked = SettingsSearchIndex.withChosenFirst(newResults, for: query)
    // A later answer to the same search (the full index, the meaning pass) never moves a row the
    // person can see: shown rows stay as they are and new places go below them (#5406).
    rankedResults =
      previouslyShowing && !results.isEmpty
      ? Self.keepingShownRows(rankedResults, adding: ranked) : ranked
    applyHiddenEntries()
    guard reconcilePendingPanelPresentation(wasShowing: previouslyShowing) else { return }
    recordSnapshot()
    scheduleAnnouncement(for: generation)
  }

  /// `shown` unchanged, then the places in `ranked` it does not have, up to the result cap.
  static func keepingShownRows(
    _ shown: [SettingsSearchResult], adding ranked: [SettingsSearchResult]
  ) -> [SettingsSearchResult] {
    let shownIDs = Set(shown.map(\.entryID))
    let room = max(0, SettingsSearchIndex.resultCap - shown.count)
    return shown + ranked.filter { !shownIDs.contains($0.entryID) }.prefix(room)
  }

  /// `results` is the ranked answer minus the entries the page does not draw now (#5230).
  /// Returns whether the visible list changed.
  @discardableResult private func applyHiddenEntries() -> Bool {
    let before = results.map(\.entryID)
    let hidden = hiddenEntries()
    results =
      hidden.isEmpty
      ? rankedResults
      : rankedResults.filter { SettingsMapID(rawValue: $0.entryID).map { !hidden.contains($0) } ?? true }
    if !selectionMovedByUser || selectedResult == nil {
      selectionMovedByUser = false
      selectedEntryID = results.first?.entryID
    }
    return results.map(\.entryID) != before
  }

  /// A permission changed under an open search: show or hide its actions without a new query.
  /// Nothing is recorded or announced when the visible list stays the same.
  func permissionVisibilityChanged() {
    guard isPanelPresented else { return }
    let previouslyShowing = showsPanel
    guard applyHiddenEntries(), reconcilePendingPanelPresentation(wasShowing: previouslyShowing)
    else { return }
    recordSnapshot()
    scheduleAnnouncement(for: generation)
  }

  /// If a previously hidden pending panel would just now become visible while search focus or
  /// key/modal window state is gone, dismiss it instead of appearing over another control (#4928).
  private func reconcilePendingPanelPresentation(wasShowing: Bool) -> Bool {
    guard isPanelPresented, !wasShowing, showsPanel, !canPresentPendingPanel() else {
      return true
    }
    dismissPanel()
    recordSnapshot()
    return false
  }

  // MARK: - Keyboard

  /// Up (-1) or Down (+1) through the visible results, stopping at either end.
  func moveSelection(by step: Int) {
    guard isPanelPresented, !results.isEmpty else { return }
    let current = results.firstIndex { $0.entryID == selectedEntryID } ?? 0
    let next = min(max(current + step, 0), results.count - 1)
    selectedEntryID = results[next].entryID
    selectionMovedByUser = true
  }

  /// Return: the request for the selected visible result, or nil (a closed panel shows nothing,
  /// so Return never chooses a hidden result).
  func requestForSelection() -> SettingsSearchRequest? {
    guard let entryID = selectedResult?.entryID else { return nil }
    return request(for: entryID)
  }

  /// Return in the field: only a result the person can see (a Return before results exist does
  /// nothing, so it never opens a result that was not on screen).
  func submit() -> SettingsSearchRequest? {
    requestForSelection()
  }

  /// A result row clicked.
  func request(for entryID: String) -> SettingsSearchRequest? {
    guard isPanelPresented, results.contains(where: { $0.entryID == entryID }) else { return nil }
    // A permission can change before the window's change callback runs (#5230).
    if let id = SettingsMapID(rawValue: entryID), hiddenEntries().contains(id) { return nil }
    return SettingsSearchRequest(entryID: entryID)
  }

  // MARK: - Panel and reset

  /// An outside click: close the panel; keep the query, results and selection.
  func dismissPanel() {
    isPanelPresented = false
    attempt?.frozen = true
    cancelAnnouncement()
  }

  /// Keyboard focus left the search field. A dropdown that has not shown any visible content
  /// (waiting for the title-only index or first word results) closes, keeping the search for Cmd+F,
  /// so it never appears later over the control the person moved to (#4772, #4928). A dropdown
  /// that is showing keeps its own rule: focus stays in it (§3.4).
  func searchFocusLeft() {
    guard isPanelPresented, !showsPanel else { return }
    dismissPanel()
  }

  /// Typing or Cmd+F with a retained non-empty search shows it again.
  func reopenPanel() {
    guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    applyHiddenEntries()  // a permission may have changed while the panel was closed (#5230)
    isPanelPresented = true
    attempt?.frozen = false
    recordSnapshot()
  }

  // MARK: - Telemetry (plan §8.1)

  /// Share usage metrics changed: switching it off invalidates the attempt for good.
  func usageMetricsChanged(isOn: Bool) {
    if !isOn { attempt?.eligible = false }
  }

  /// The panel's current query/result snapshot, kept while it is presented.
  private func recordSnapshot() {
    guard var current = attempt, !current.frozen, isPanelPresented, !query.isEmpty else { return }
    if let cached = completedWordResults,
      cached.generation == generation,
      cached.indexVersion == indexVersion,
      cached.query == query
    {
      current.wordCount = cached.output.wordCount
    } else if current.query != query {
      current.wordCount = nil
    }
    current.query = query
    current.resultCount = results.count
    // Results still coming (index loading, word search running, or meaning pass running) or not
    // available at all: the attempt can only end as abandoned, never as "found nothing" with its
    // text. While the full index loads, title-only answers can still change, so the attempt is not
    // yet final either way: it is recorded as pending, as before.
    switch indexState {
    case .ready, .titleOnly: current.meaningPending = isWordSearchPending || meaningPass == .pending
    case .notLoaded, .preparingTitles, .loading: current.meaningPending = true
    }
    current.meaningElapsedMilliseconds =
      meaningPass == .completed ? meaningElapsedMilliseconds : nil
    attempt = current
  }

  /// Ends the attempt with one row (deduplicated: a finished attempt is gone). A committed
  /// navigation passes how it ended; the sidebar also passes the page and tab it opened.
  func finish(
    endedBy: SettingsSearchFinished.EndedBy, sidebarPage: String? = nil, sidebarTab: String? = nil
  ) {
    guard let ended = attempt else { return }
    attempt = nil
    guard ended.eligible, usageMetricsOn(), !ended.query.isEmpty else { return }
    let outcome = Self.outcome(endedBy: endedBy, snapshot: ended)
    emitFinished(
      SettingsSearchFinished(
        outcome: outcome, endedBy: endedBy, resultCount: ended.resultCount,
        appLanguage: appLanguageCode, meaningElapsedMilliseconds: ended.meaningElapsedMilliseconds,
        sidebarPage: sidebarPage, sidebarTab: sidebarTab,
        typedQuery: ended.dictated ? nil : ended.query,
        typedQueryWordCount: ended.wordCount ?? Int.max))
  }

  static func outcome(
    endedBy: SettingsSearchFinished.EndedBy, snapshot: Attempt
  ) -> SettingsSearchFinished.Outcome {
    switch endedBy {
    case .searchResult:
      return .resultChosen
    case .sidebar:
      if snapshot.resultCount > 0 { return .sidebarBypass }
      return snapshot.meaningPending ? .abandoned : .zeroResults
    case .externalDestination, .escape, .clear, .queryEmpty, .windowClose:
      if snapshot.meaningPending { return .abandoned }
      return snapshot.resultCount == 0 ? .zeroResults : .abandoned
    }
  }

  private var appLanguageCode: String {
    if let index = answeringIndex { return index.appLanguage }
    let launched = Bundle.main.preferredLocalizations.first ?? "en"
    return SettingsSearchVocabulary.interfaceLanguages.contains(launched) ? launched : "en"
  }

  // MARK: - Meaning pass

  /// Encodes the typed text off the main actor and orders the word results by meaning, adding
  /// places only the meaning model found (shown without a hint). See `deliver` for what shows
  /// while it runs.
  private func startMeaning(_ wordResults: [SettingsSearchResult], for generation: Int) {
    guard let worker = meaningWorker, !meaningSkipped, case .ready(let index) = indexState else {
      meaningPass = .skipped
      return
    }
    guard meaningModel == .ready else {
      // The words answer now; meaning joins when its model is ready.
      meaningPass = .skipped
      startMeaningLoad(worker)
      return
    }
    meaningPassID &+= 1
    let pass = meaningPassID
    meaningPass = .pending
    meaningElapsedMilliseconds = nil
    let text = query
    let languages = Self.meaningLanguages(index)
    let appLanguage = index.appLanguage
    let cachedView = meaningView
    let workerReset = workerReset
    // The deadline is the model's own task: it never waits on the worker, so an encoder that does
    // not return cannot hold the panel.
    let deadline = meaningDeadlineElapses
    meaningDeadlineTask = Task { [weak self] in
      guard !Task.isCancelled else { return }
      await deadline()
      guard !Task.isCancelled else { return }
      self?.meaningExpired(pass)
    }
    meaningTask = Task { [weak self] in
      // A cancelled task still enters; work for a pass that is no longer wanted stops before
      // each costly stage (the load, the encoder, the vector view, scoring) and says so once.
      guard !Task.isCancelled, self?.isCurrent(pass) == true else {
        self?.meaningWorkReturned?(false)
        return
      }
      await workerReset?.value
      guard !Task.isCancelled, self?.isCurrent(pass) == true else {
        self?.meaningWorkReturned?(false)
        return
      }
      // §8.1 meaning_elapsed_ms is query encoding plus scoring only: the model load and the
      // vector view's construction are excluded.
      if case .skipped = await worker.ensureLoaded() {
        self?.meaningFinished(nil, skipped: true, pass: pass)
        return
      }
      guard !Task.isCancelled, self?.isCurrent(pass) == true else {
        self?.meaningWorkReturned?(false)
        return
      }
      let encodeStart = ContinuousClock.now
      let outcome = await worker.encode(text, generation: generation)
      let encodeTime = encodeStart.duration(to: .now)
      switch outcome {
      case .stale:
        self?.meaningWorkReturned?(false)
      case .skipped:
        self?.meaningFinished(nil, skipped: true, pass: pass)
      case .vector(_, let values):
        guard !Task.isCancelled, self?.isCurrent(pass) == true else {
          self?.meaningWorkReturned?(false)
          return
        }
        var view = cachedView
        // The load whose rows built `view` in this pass; the model releases them once it accepts
        // the view (#5171). Nil when the view was already cached.
        var sourcePreparation: Int?
        if view == nil, let source = await worker.placeVectorSource {
          guard !Task.isCancelled, self?.isCurrent(pass) == true else {
            self?.meaningWorkReturned?(false)
            return
          }
          let places = source.vectors
          view = await Self.buildMeaningView(
            places: places, appLanguage: appLanguage, vocabularyLanguages: languages)
          if view != nil { sourcePreparation = source.preparation }
        }
        guard let view else {
          self?.meaningFinished(nil, skipped: true, pass: pass)
          return
        }
        guard !Task.isCancelled, self?.isCurrent(pass) == true else {
          self?.meaningWorkReturned?(false)
          return
        }
        let hits = wordResults.map {
          SettingsSearchWordHit(entryID: $0.entryID, coverage: $0.coverage, score: $0.score)
        }
        // Scoring, fusion, and catalog-row mapping off the main actor; pass is checked on return.
        let outcome = await Self.scoreAndMapMeaning(
          view: view, values: values, hits: hits, wordResults: wordResults)
        if let before = self?.beforeMeaningCompletionForTesting { await before() }
        switch outcome {
        case .invalidVector:
          // A bad vector: words only for this window.
          self?.meaningFinished(nil, skipped: true, pass: pass)
        case .keptWordOrder(let scoreDuration):
          self?.meaningFinished(
            nil, skipped: false, view: view, sourcePreparation: sourcePreparation,
            elapsed: encodeTime + scoreDuration, pass: pass)
        case .reranked(let mapped, let scoreDuration):
          self?.meaningFinished(
            mapped, skipped: false, view: view, sourcePreparation: sourcePreparation,
            elapsed: encodeTime + scoreDuration, pass: pass)
        }
      }
    }
  }

  private enum MeaningScoreOutcome: Sendable {
    case invalidVector
    case keptWordOrder(scoreDuration: Duration)
    case reranked([SettingsSearchResult], scoreDuration: Duration)
  }

  @concurrent
  private static func buildMeaningView(
    places: SettingsSearchPlaceVectors,
    appLanguage: String,
    vocabularyLanguages: [String]
  ) async -> SettingsSearchPlaceVectors.View? {
    places.view(
      entryIDs: SettingsSearchCatalog.entries.map(\.id), appLanguage: appLanguage,
      vocabularyLanguages: vocabularyLanguages)
  }

  @concurrent
  private static func scoreAndMapMeaning(
    view: SettingsSearchPlaceVectors.View,
    values: [Float],
    hits: [SettingsSearchWordHit],
    wordResults: [SettingsSearchResult]
  ) async -> MeaningScoreOutcome {
    let scoreStart = ContinuousClock.now
    guard let similarities = view.similarities(query: values) else { return .invalidVector }
    let ranked = SettingsSearchMeaningFusion.rank(wordHits: hits, similarities: similarities)
    let scoreDuration = scoreStart.duration(to: .now)
    guard let ranked else { return .keptWordOrder(scoreDuration: scoreDuration) }
    return .reranked(results(from: ranked, words: wordResults), scoreDuration: scoreDuration)
  }

  /// Starts the meaning model's load once per window session; a load already running is shared.
  private func startMeaningLoad(_ worker: SettingsSearchMeaningWorker) {
    guard meaningModel == .notLoaded else { return }
    meaningModel = .loading
    meaningLoadAttempt &+= 1
    let attempt = meaningLoadAttempt
    let workerReset = workerReset
    Task { [weak self] in
      await workerReset?.value
      // A request a later window close replaced never starts a load: a failure it left in the
      // worker would reach the next window session.
      guard self?.meaningLoadAttempt == attempt, self?.meaningModel == .loading else { return }
      let readiness = await worker.ensureLoaded()
      self?.meaningLoadFinished(readiness, attempt: attempt)
    }
  }

  /// The load ended. Ready: the search on screen runs again with meaning (a cleared search stays
  /// cleared, a closed panel stays closed). Failed: words only for this window session.
  private func meaningLoadFinished(
    _ readiness: SettingsSearchMeaningWorker.Readiness, attempt: Int
  ) {
    guard attempt == meaningLoadAttempt, meaningModel == .loading else { return }
    switch readiness {
    case .ready:
      meaningModel = .ready
      guard case .ready(let index) = indexState,
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return }
      if isWordSearchPending {
        // The in-flight word search will start meaning upon delivery.
        return
      }
      if let cached = completedWordResults,
        cached.generation == generation,
        cached.indexVersion == indexVersion,
        cached.query == query
      {
        cancelAnnouncement()
        cancelMeaning()
        startMeaning(cached.output.results, for: generation)
        recordSnapshot()
        if meaningPass != .pending {
          scheduleAnnouncement(for: generation)
        }
        return
      }
      cancelMeaning()
      startWordSearch(index: index)
      recordSnapshot()
    case .skipped:
      meaningModel = .notLoaded
      meaningSkipped = true
    }
  }

  /// Whether `pass` is the pass the panel is waiting on. Every write a pass makes checks this.
  private func isCurrent(_ pass: Int) -> Bool {
    pass == meaningPassID && meaningPass == .pending
  }

  private func meaningFinished(
    _ fused: [SettingsSearchResult]?, skipped: Bool, view: SettingsSearchPlaceVectors.View? = nil,
    sourcePreparation: Int? = nil, elapsed: Duration? = nil, pass: Int
  ) {
    let used = isCurrent(pass)
    defer { meaningWorkReturned?(used) }
    guard used else { return }
    meaningDeadlineTask?.cancel()
    meaningDeadlineTask = nil
    if skipped { meaningSkipped = true }
    if let view { meaningView = view }
    // The current pass installed a usable projection built from the worker's rows: the model never
    // reads them again (the view is kept for the model's life), so the worker may drop them.
    if !skipped, meaningView != nil, let sourcePreparation {
      releaseMeaningSource(preparation: sourcePreparation)
    }
    meaningElapsedMilliseconds = elapsed.map {
      Double($0.components.seconds) * 1_000 + Double($0.components.attoseconds) / 1e15
    }
    let wasShowing = showsPanel
    meaningPass = skipped ? .skipped : .completed
    if let answer = fused ?? heldWordResults {
      show(answer, for: generation, wasShowing: wasShowing)
    } else if reconcilePendingPanelPresentation(wasShowing: wasShowing) {
      recordSnapshot()
      // The pass ended without new results: the word results are final, so say how many.
      scheduleAnnouncement(for: generation)
    }
  }

  /// Asks the worker to drop the place-vector rows of `preparation` (#5171), on its own task so it
  /// never runs inside result delivery. The worker ignores a release for rows it no longer holds.
  private func releaseMeaningSource(preparation: Int) {
    guard let worker = meaningWorker else { return }
    Task { [weak self] in
      let released = await worker.releasePlaceVectors(preparation: preparation)
      self?.meaningSourceReleaseReturned?(released)
    }
  }

  /// The pass ran past its deadline: the word results are final now, and the meaning pass is off
  /// for the rest of this window session, like any other transient failure (#3545 plan §3.5,
  /// G6); a window close clears it. A load still running goes on and serves the next session.
  /// The work stops at its next check, and nothing it returns is used.
  private func meaningExpired(_ pass: Int) {
    guard isCurrent(pass) else { return }
    let wasShowing = showsPanel
    meaningSkipped = true
    meaningDeadlineTask = nil
    meaningTask?.cancel()
    meaningTask = nil
    meaningPass = .abandoned
    meaningElapsedMilliseconds = nil
    if let held = heldWordResults {
      show(held, for: generation, wasShowing: wasShowing)
      return
    }
    guard reconcilePendingPanelPresentation(wasShowing: wasShowing) else { return }
    recordSnapshot()
    scheduleAnnouncement(for: generation)
  }

  private func cancelMeaning() {
    heldWordResults = nil
    meaningPassID &+= 1
    meaningTask?.cancel()
    meaningTask = nil
    meaningDeadlineTask?.cancel()
    meaningDeadlineTask = nil
    let next = generation
    if let worker = meaningWorker { Task { await worker.advance(to: next) } }
    if !meaningSkipped, meaningWorker != nil { meaningPass = .completed }
  }

  /// The meaning view uses the window's active-language snapshot (plan §3.7a): English, the app
  /// language and the Mac's supported preferred languages, the same set as the word leg.
  static func meaningLanguages(_ index: SettingsSearchIndex) -> [String] {
    index.languages
  }

  /// Fused order back to result rows: word results keep their scores and hints; a place only the
  /// meaning model found has no hint (it matched no authored word).
  nonisolated static func results(
    from fused: [SettingsSearchFusedResult], words: [SettingsSearchResult]
  ) -> [SettingsSearchResult] {
    let byID = Dictionary(words.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
    let kinds = SettingsSearchCatalog.kindsByID
    return fused.compactMap { item in
      if let word = byID[item.entryID] { return word }
      guard let kind = kinds[item.entryID] else { return nil }
      return SettingsSearchResult(
        entryID: item.entryID, kind: kind, coverage: 0, score: 0, hint: nil)
    }
  }

  /// Escape, the clear button, a committed navigation or the window closing. `endedBy` finishes
  /// the attempt first (nil when the caller already finished it, as a navigation commit does).
  func reset(endedBy: SettingsSearchFinished.EndedBy? = nil) {
    if let endedBy { finish(endedBy: endedBy) }
    query = ""
    results = []
    rankedResults = []
    selectedEntryID = nil
    completedWordResults = nil
    meaningElapsedMilliseconds = nil
    selectionMovedByUser = false
    isPanelPresented = false
    generation &+= 1
    cancelAnnouncement()
    cancelMeaning()
    cancelWordSearch()
    if endedBy == .windowClose {
      // #4843: the remembered dictation texts live only while the window is open.
      recentDictations.removeAll()
      startNewWindowSession()
    }
  }

  /// A closed window's transient meaning failure is retried in the next window session (#3545
  /// plan §3.5): the skip clears here, and the worker's after the reset task this queues, which
  /// the next pass waits for. A load still running is kept, never started twice.
  private func startNewWindowSession() {
    meaningSkipped = false
    // Readiness is checked again after the queued worker reset: a transient failure may have
    // discarded the encoder, and any reload must leave word answers final. A load still running
    // is shared by the worker, and the old request's answer is ignored.
    meaningModel = .notLoaded
    meaningLoadAttempt &+= 1
    guard let worker = meaningWorker else { return }
    let previous = workerReset
    workerReset = Task {
      await previous?.value
      await worker.resetTransientFailure()
    }
  }

  // MARK: - Announcement

  private func scheduleAnnouncement(for generation: Int) {
    cancelAnnouncement()
    let delay = announcementDelay
    announcement = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self, generation == self.generation,
        !self.isWordSearchPending,
        self.isPanelPresented, !self.results.isEmpty || self.meaningPass != .pending
      else { return }
      self.announce(SettingsSearchCopy.resultCount(self.results.count))
    }
  }

  private func cancelAnnouncement() {
    announcement?.cancel()
    announcement = nil
  }
}

// MARK: - Dictated text (#4843)

extension SettingsSearchModel: PasteCompletionObserver {
  /// A dictation was delivered. Only one delivered into our own app can be in this search: it
  /// marks an open search as dictated and is remembered for a search whose text lands after it.
  /// Marking a search when the dictation went into another of our fields is the safe direction.
  func pasteCompleted(_ event: PasteCompletionEvent) {
    guard AppBundleIdentity.isOurs(event.destinationBundleID) else { return }
    let text = Self.foldedForMatch(event.pastedText)
    guard !text.isEmpty else { return }
    recentDictations.append(text)
    if recentDictations.count > Self.recentDictationsKept {
      recentDictations.removeFirst(recentDictations.count - Self.recentDictationsKept)
    }
    if attempt != nil { attempt?.dictated = true }
  }

  /// Lowercased with every run of white space (a single-line field turns line breaks into
  /// spaces) as one space, trimmed.
  static func foldedForMatch(_ text: String) -> String {
    text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private func containsRecentDictation(_ text: String) -> Bool {
    guard !recentDictations.isEmpty else { return false }
    let folded = Self.foldedForMatch(text)
    return recentDictations.contains { folded.contains($0) }
  }
}
