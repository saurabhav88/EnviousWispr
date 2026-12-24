import CryptoKit
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Observation
import os

/// Manages transcript history state, search, and persistence.
@MainActor @Observable
final class TranscriptCoordinator: HistoryExpiryPulseWriter, HistoryBrowserWriter {
  /// The unfiltered store, PRIVATE (#2087).
  ///
  /// Read-time expiry only works if consumers honour it, and every consumer
  /// reading this array directly bypassed it silently — the code compiled, the
  /// list rendered, and the only symptom was a held recovery still reachable
  /// past the 24 hours the user was promised. Three sites did exactly that.
  ///
  /// Guarding it was tried and is not enough: a scanner over the source can
  /// match a name, not a type, so it flags an unrelated `transcripts` elsewhere
  /// and misses a bare access from an extension. The compiler makes the mistake
  /// unavailable instead. Read `visibleTranscripts`; History lists rows through its catalog.
  @ObservationIgnored var catalogSession: HistoryCatalogSession?
  @ObservationIgnored private var latestCatalogTask: Task<Void, Never>?
  private struct PendingImportTiming {
    let sidecar: TranscriptTimingSidecar?
    let expectedAttemptID: UUID?
    let meetingID: UUID?

    init(sidecar: TranscriptTimingSidecar?, expectedAttemptID: UUID?, meetingID: UUID? = nil) {
      self.sidecar = sidecar
      self.expectedAttemptID = expectedAttemptID
      self.meetingID = meetingID
    }
  }

  /// Consulted before an opportunistic retry discards a meeting's `.timing-recovery` journal
  /// as `.skippedStale`, so another meeting's un-replayed launch receipt is never stripped (#5044).
  @ObservationIgnored
  var isMeetingTimingJournalProtected:
    (@MainActor (_ meetingID: UUID, _ rowID: UUID, _ attemptID: UUID?) -> Bool)?

  private struct PendingTimingLockKey: Hashable {
    let rowID: UUID
    let expectedAttemptID: UUID?
  }

  /// Retained timing settlements for imported rows whose row write is in flight or whose `.timings/`
  /// write transiently failed (e.g. disk full), keyed by row ID and attempt identity so stale
  /// retries cannot delete a newer transcription attempt's recovery record (#5044).
  @ObservationIgnored private var pendingTimingSettlements: [UUID: [PendingImportTiming]] = [:]
  @ObservationIgnored private var protectedPendingJournals: Set<PendingTimingLockKey> = []
  @ObservationIgnored private var heldInFlightJournalLockFDs:
    [PendingTimingLockKey: TranscriptTimingStore.InFlightJournalLock] = [:]
  @ObservationIgnored private var startupTimingRecoveryAttempted = false
  @ObservationIgnored private var startupTimingRecoveryCompleted = false
  @ObservationIgnored private var startupTimingRecoveryTask: Task<Void, Never>?

  private func upsertPendingTiming(
    _ entry: PendingImportTiming, for rowID: UUID, overwriteExistingAttempt: Bool
  ) {
    var list = pendingTimingSettlements[rowID] ?? []
    if let existingIdx = list.firstIndex(where: { $0.expectedAttemptID == entry.expectedAttemptID })
    {
      if overwriteExistingAttempt {
        list[existingIdx] = entry
      }
    } else {
      list.append(entry)
    }
    pendingTimingSettlements[rowID] = list
  }

  private func removePendingTiming(for rowID: UUID, expectedAttemptID: UUID?) {
    guard var list = pendingTimingSettlements[rowID] else { return }
    list.removeAll { $0.expectedAttemptID == expectedAttemptID }
    if list.isEmpty {
      pendingTimingSettlements.removeValue(forKey: rowID)
    } else {
      pendingTimingSettlements[rowID] = list
    }
  }

  private func startStartupTimingRecoveryTask() {
    guard startupTimingRecoveryTask == nil else { return }
    startupTimingRecoveryTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let result = await self.transactionExecutor.recoverStartupTiming()
      for record in result.records where !self.removedRowIDs.contains(record.rowID) {
        self.upsertPendingTiming(
          PendingImportTiming(
            sidecar: record.sidecar, expectedAttemptID: record.expectedAttemptID,
            meetingID: record.meetingID),
          for: record.rowID,
          overwriteExistingAttempt: false)
        self.markTimingSettled(for: record.rowID)
      }
      self.startupTimingRecoveryAttempted = true
      self.startupTimingRecoveryCompleted = result.reconciled
      self.startupTimingRecoveryTask = nil
    }
  }

  private func awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: Bool = false) async {
    if let task = startupTimingRecoveryTask {
      await task.value
    }
    let needsRun =
      !startupTimingRecoveryAttempted || (retryIfIncomplete && !startupTimingRecoveryCompleted)
    if needsRun {
      startStartupTimingRecoveryTask()
      if let task = startupTimingRecoveryTask {
        await task.value
      }
    }
  }

  #if DEBUG
    // periphery:ignore - test seam
    func waitForStartupTimingRecoveryForTesting() async {
      await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: true)
    }
  #endif

  /// Observed per-row revision bumped whenever `.timings/<rowID>.json` finishes settling, so
  /// open History views refresh subtitle export eligibility without closing and reopening (#5044).
  private(set) var timingRevisionByRowID: [UUID: Int] = [:]

  func timingRevision(for rowID: UUID) -> Int {
    timingRevisionByRowID[rowID, default: 0]
  }

  private func markTimingSettled(for rowID: UUID) {
    timingRevisionByRowID[rowID, default: 0] &+= 1
  }
  /// Hydrated History rows for the screens that show them (#4586 H2): one entry per row,
  /// observed one by one, so hydrating one row redraws only the views reading that row.
  @ObservationIgnored private let detailCache = HistoryDetailCache()
  @ObservationIgnored private let readSavedHistoryRow: @Sendable (UUID, Date) throws -> Transcript?
  @ObservationIgnored private let readCatalogProof:
    @Sendable (UUID) throws -> [HistoryCatalog.SourceVersion]
  @ObservationIgnored private var liveRowVersions: [UUID: UInt64] = [:]
  /// #4930 phase 2: the publication each finished dictation's commit made, by row id. A later
  /// refresh of that row is valid only while its token is still recorded here.
  @ObservationIgnored private var finishedTakePublications: [UUID: UInt64] = [:]
  @ObservationIgnored private var nextFinishedTakePublication: UInt64 = 0
  /// The newest admitted live commit that has not finished, kept from the admission turn so Quit
  /// can wait on that exact commit. History runs commands in order, so the newest finishing
  /// means every earlier live commit has.
  @ObservationIgnored private var latestLiveCommit:
    (serial: UInt64, receipt: SerialCommandDrain.Receipt<FinishedTakeCommit>)?
  @ObservationIgnored private var nextLiveCommitSerial: UInt64 = 0
  /// Quit's observers, each bound to the serial of the commit that was newest when it asked.
  @ObservationIgnored private var liveCommitWaiters:
    [UInt64: (serial: UInt64, finished: @MainActor () -> Void)] = [:]
  @ObservationIgnored private var nextLiveCommitWaiter: UInt64 = 0
  @ObservationIgnored private var publishedImportProofs: [UUID: [HistoryCatalog.SourceVersion]] =
    [:]

  func startHistoryCatalog() {
    guard let catalogSession else {
      loadIfNeeded()
      return
    }
    catalogSession.didUpdate = { [weak self] in self?.refreshLatestCatalogDictation() }
    catalogSession.start()
  }

  private func refreshLatestCatalogDictation() {
    guard let catalogSession else { return }
    latestCatalogTask?.cancel()
    latestCatalogTask = Task { [weak self, weak catalogSession] in
      guard let self, let catalogSession, catalogSession.status == .ready,
        let source = catalogSession.stableSourceRevision
      else { return }
      // #4586 H1: `page` no longer refuses a page after a content publish, so this scan checks
      // the content revision itself: a catalog rebuilt under the same source revision must not
      // let an old cursor walk the new catalog and name an older dictation.
      let content = catalogSession.revision
      let unchanged = {
        !Task.isCancelled && source == catalogSession.stableSourceRevision
          && content == catalogSession.revision
      }
      var cursor: HistoryCatalog.Cursor?
      repeat {
        guard let page = try? await catalogSession.page(.init(tab: .dictations), after: cursor),
          unchanged()
        else { return }
        for card in page.summaries where card.expiresAt == nil {
          guard let row = await loadCatalogDetail(card.key.id), unchanged() else { return }
          if Self.isReusableDictation(row, at: clock()) {
            catalogSession.updateLatestDictation(row.id)
            return
          }
        }
        cursor = page.continuation
      } while cursor != nil
      if unchanged() {
        catalogSession.updateLatestDictation(nil)
      }
    }
  }

  private func rowForCommand(_ id: UUID) async throws -> Transcript? {
    guard catalogSession != nil else { return currentRow(id: id) }
    guard !removedRowIDs.contains(id) else { return nil }
    let row = try await transactionExecutor.readHistoryRow(id: id, now: clock())
    try Task.checkCancellation()
    guard !removedRowIDs.contains(id), let row, HistoryRowVisibility.isVisible(row, at: clock())
    else { return nil }
    return row
  }

  /// Hydrate one current payload on demand. The live command array still owns newly
  /// published writes; a page never joins that array merely because it was browsed.
  func loadCatalogDetail(_ id: UUID, authoritative: Bool = false) async -> Transcript? {
    guard let catalogSession else { return currentRow(id: id) }
    if !authoritative, let row = verifiedRowForDelivery(id: id) { return row }
    let source = catalogSession.stableSourceRevision
    let revision = catalogSession.revision
    let reader = detailCache.read(id, revision: revision) {
      let now = clock()
      return Task { [transactionExecutor] in
        try? await transactionExecutor.readVerifiedHistoryRow(id: id, now: now)
      }
    }
    let payload = await reader.value
    detailCache.finishRead(id, revision: revision, reader)
    guard !Task.isCancelled, let payload, HistoryRowVisibility.isVisible(payload.row, at: clock()),
      !removedRowIDs.contains(id), stillCurrent(id, proof: payload.versions)
    else { return nil }
    detailCache.store(id, row: payload.row, proof: payload.versions, version: source)
    return payload.row
  }

  /// Keeps `id`'s payload out of eviction until the calling task is cancelled, which SwiftUI
  /// does when the view leaves the screen or its key changes. A view that shows a payload holds
  /// it, so browsing many other rows never turns an open transcript into the removed
  /// placeholder (Codex whole-diff r5): eviction changes no key that would reload it.
  ///
  /// #4586 H2: the hold is counted once and released exactly once. The wait is a task-local
  /// stream that never yields; its iteration ends when the task is cancelled, whether that
  /// happened before or during the wait. No sleeping loop.
  func holdCatalogDetail(_ id: UUID) async {
    detailCache.acquire(id)
    defer { detailCache.release(id) }
    let (held, continuation) = AsyncStream<Never>.makeStream(bufferingPolicy: .bufferingNewest(0))
    for await _ in held {}
    // Referenced after the wait, so the stream is not finished early by a released continuation.
    continuation.finish()
  }

  /// How many views hold `id`'s payload now. Tests only.
  func catalogDetailHoldCountForTesting(_ id: UUID) -> Int { detailCache.entry(id).holds }

  private var transcripts: [Transcript] = [] {
    // Every mutation (assignment, insert, subscript, removeAll) passes here, so the list key
    // sees it without each mutation site remembering to (#4001).
    didSet {
      transcriptsRevision &+= 1
      // #4586: the meeting-text cache follows live-row membership here, not a browse.
      pruneMeetingDocuments()
    }
  }
  /// Bumped on every change to `transcripts`: part of the kept list's key (#4001).
  private(set) var transcriptsRevision = 0
  /// #3972 R45: EnviousMeet's meetings, newest first, as its coordinator holds them durably
  /// (`MeetingCoordinator.meetings`, observable there). Every meeting is listed under
  /// Recordings from Start to deletion, with its History row when it has one. Nil (tests, or
  /// before wiring) lists meeting rows only.
  @ObservationIgnored var meetingRecords: (@MainActor () -> [MeetingRecord])?
  @ObservationIgnored var meetingRecord: (@MainActor (UUID) -> MeetingRecord?)?

  @ObservationIgnored private var prunedRevision = -1

  /// Drops meeting texts kept for rows that are neither live nor hydrated (#4586: pruning has an
  /// owner; it ran only inside the in-memory browse before). `force` after hydrated rows left.
  private func pruneMeetingDocuments(force: Bool = false) {
    guard force || prunedRevision != transcriptsRevision else { return }
    meetingPresenter.prune(keeping: transcripts + detailCache.payloadRows)
    prunedRevision = transcriptsRevision
  }

  func historyMeetingRecord(_ id: UUID) -> MeetingRecord? {
    if let meetingRecord { return meetingRecord(id) }
    return meetingRecords?().first(where: { $0.id == id })
  }

  /// The Escape Recovery redraw pulse and its follow-up sweep (#2087), its own owner since
  /// #4586 N6.
  @ObservationIgnored let expiry: HistoryExpiryPulse
  /// How meeting rows read on screen: echo choices, projections, previews, summaries and the
  /// meeting-text cache (#4586 N6).
  @ObservationIgnored let meetingPresenter: HistoryMeetingPresenter
  /// What each History tab shows and whether a shown result is current (#4586 N6).
  @ObservationIgnored let browser: HistoryBrowser

  @ObservationIgnored private let transactionExecutor: HistoryTransactionExecutor
  /// #3147: saved dictation recordings, changed only through this coordinator's command queue.
  /// Nil when no archive was given (tests that do not exercise recordings).
  @ObservationIgnored let recordings: DictationRecordings?
  @ObservationIgnored private let diskReconciler: HistoryDiskReconciler

  #if DEBUG
    var transactionExecutorForTesting: HistoryTransactionExecutor { transactionExecutor }
    var liveCommitWaiterCountForTesting: Int { liveCommitWaiters.count }
  #endif

  var diskReconcilerForTesting: HistoryDiskReconciler { diskReconciler }

  /// Escape Recovery telemetry emitters, injected (#2087).
  ///
  /// Seams rather than direct `TelemetryService.shared` calls, so a test can
  /// assert an event fired with the right take id and age WITHOUT reaching the
  /// network client — and so the events are observable at all, since the funnel
  /// is the instrument that decides whether this feature earns its keep.
  private let emitEscapeRecoveryKept: (_ ageMs: Int, _ takeID: String) -> Void
  private let emitEscapeRecoveryExpired: (_ ageMs: Int, _ takeID: String) -> Void
  private let emitEscapeRecoveryRestoredFromHistory: (_ ageMs: Int, _ takeID: String) -> Void
  private let recordEscapeRecoveryKeep: @MainActor (_ outcome: String, _ takeID: String?) -> Void
  /// #2811, phase 4 of #2807 §3e — same seam-not-direct-call reason as the escape-recovery
  /// emitters above, but with NO-OP defaults rather than a fallback to the shared service:
  /// these mirror `FileImportCoordinator`'s emitters for the same feature, and both screens'
  /// production wiring lives side by side in `WisprBootstrapper` (found by chunk review).
  private let emitRenameTelemetry: (_ outcome: TelemetryService.FileImportRenameOutcome) -> Void
  private let emitTurnsDisplayedTelemetry: () -> Void
  /// Documents whose turn view History has already drawn this launch (#2811 §3e).
  private var displayedTurnIDs: Set<UUID> = []
  /// Called after a row is deleted here, with its id. Set by the bootstrapper once both
  /// coordinators exist, since this one is built first: the file-import coordinator uses it
  /// to drop the audio it holds for a possible speaker retry on that row (#2811). Nothing
  /// else observes a deletion; the coordinator's own deleted-row notice stays derived.
  @ObservationIgnored var onRowDeleted: (@MainActor (UUID) -> Void)?
  /// Whether a file import is still settling the turn text of the row with this id: its
  /// cleanup running, or its speaker pass placing words onto freshly persisted turns
  /// (#2851 §3 D, cloud review of PR #2871; `FileImportCoordinator.isSettlingTurns(of:)`).
  /// Set by the bootstrapper like `onRowDeleted`; nil reads false. History's detail view asks
  /// it so a raw turn is not disclosed as "Not fully polished" before it is a verdict. The
  /// closure reads the import coordinator's observed state, so a redraw follows.
  @ObservationIgnored var isImportInProgress: (@MainActor (UUID) -> Bool)?
  /// #3972 R12: EnviousMeet is the one deletion authority for a meeting's row. History's delete
  /// of a meeting row hands the meeting id here instead of deleting; EnviousMeet marks the
  /// meeting, removes the row through `removeRow(id:)` and then the meeting folder. Nil (tests,
  /// or before wiring) deletes the row the ordinary way.
  /// True when EnviousMeet deleted the meeting (or a deletion it already owns is under way),
  /// false when it could not now (#4079); History says so. Awaited, never inferred from the
  /// list (#3147 PR2).
  @ObservationIgnored var deleteMeeting: (@MainActor (UUID) async -> Bool)?
  /// #3147 PR2: Delete recordings only for one meeting, as EnviousMeet reports it (active
  /// meetings are skipped, meetings with no audio left are already absent). Nil fails.
  @ObservationIgnored var deleteMeetingAudio: (@MainActor (UUID) async -> HistoryDeleteOutcome)?
  /// #3972 R19: called by Delete All with every meeting id among the rows, BEFORE the store is
  /// emptied, so each meeting is marked for deletion first and a crash cannot leave a finished
  /// meeting whose History row is gone.
  /// Returns false when any meeting could not be marked; Delete All then refuses its bulk
  /// removal, so no meeting is left with audio but no row and no mark to finish its deletion.
  /// Async (#4102): the marks are awaited, not waited for on the main actor.
  @ObservationIgnored var meetingsWillBeDeletedWithAll: (@MainActor ([UUID]) async -> Bool)?
  /// Preflights meeting playback silence for Delete All before entering History's FIFO.
  @ObservationIgnored var prepareMeetingSilenceForDeleteAll:
    (@MainActor () async -> (token: PlaybackArbiter.AllMeetingsHoldToken, unsilenced: Set<UUID>)?)?
  @ObservationIgnored var hasSilencingMeeting: (@MainActor () -> Bool)?
  /// #4001 H12: a History read that was still the current one has ended at least once this
  /// launch, successfully or not. It says an attempt finished, never that the rows are complete
  /// or that a given row is there. Never reset: later reads refresh rows in place.
  private(set) var historyReadFinished = false
  enum HistoryReadAvailability { case loading, ready, unavailable }
  private(set) var historyReadAvailability: HistoryReadAvailability = .loading

  /// Rows that are still OFFERED, at read time (#2087).
  ///
  /// Read-time expiry is authoritative: a pending row at or past its retention
  /// window is never rendered, searched or counted, whether or not the sweep
  /// that deletes its file has run. The sweep reclaims disk; this decides
  /// visibility. Tying visibility to the sweep would leave an expired row on
  /// screen whenever the sweep failed, threw, or had not run yet.
  var visibleTranscripts: [Transcript] {
    // Reading the pulse HERE is what makes the redraw work, and it is load
    // bearing rather than decorative. Observation invalidates a view when a
    // property the view READ changes; this result depends on `Date()`, which
    // Observation cannot see. Touching `expiryPulse` during the read makes
    // every consumer of this list a subscriber to the pulse automatically,
    // instead of relying on each view to remember to read a counter whose
    // relevance is not obvious from its name.
    _ = expiry.expiryPulse
    let now = clock()
    return transcripts.filter { HistoryRowVisibility.isVisible($0, at: now) }
  }

  /// The time the list, its counts and row visibility are judged at; tests set it to step
  /// across an expiry boundary without sleeping (#4001).
  @ObservationIgnored var clock: () -> Date = Date.init

  /// Where the held rows sit in `transcripts` and how many rows each meeting has, rebuilt only
  /// when the rows change (#4001), so counts and row lookups do not scan every row.
  private var rowIndex: RowIndex {
    let revision = transcriptsRevision
    if let kept = rowIndexCache, kept.revision == revision { return kept }
    let index = Self.makeRowIndex(transcripts, revision: revision)
    rowIndexCache = index
    return index
  }

  private nonisolated static func makeRowIndex(_ rows: [Transcript], revision: Int) -> RowIndex {
    var pending: [Int] = []
    var positions: [UUID: Int] = [:]
    var meetingRowCounts: [UUID: Int] = [:]
    for (i, row) in rows.enumerated() {
      if positions[row.id] == nil { positions[row.id] = i }
      if row.escapeRecoveredAt != nil { pending.append(i) }
      if let meetingID = row.meetingID { meetingRowCounts[meetingID, default: 0] += 1 }
    }
    return RowIndex(
      revision: revision, pending: pending, positions: positions, meetingRowCounts: meetingRowCounts
    )
  }

  private struct RowIndex: Sendable {
    let revision: Int
    let pending: [Int]
    let positions: [UUID: Int]
    /// How many rows each meeting has, held rows included.
    let meetingRowCounts: [UUID: Int]
  }

  @ObservationIgnored private var rowIndexCache: RowIndex?

  /// How many dictations exist: every completed row that is not an import, whatever the
  /// filter shows. Onboarding's success detector reads this one.
  var dictationCount: Int {
    _ = expiry.expiryPulse
    let now = Date()
    // #3972 R5: a meeting finishing during a practice take is not something the user dictated.
    return transcripts.filter {
      HistoryRowVisibility.isVisible($0, at: now) && $0.escapeRecoveredAt == nil && !$0.isImported
        && !$0.isMeeting
    }.count
  }

  /// How many rows a Delete All would actually take, from the user's point of
  /// view (#2087).
  ///
  /// Held recoveries are counted: with only held rows on screen a count that excluded them
  /// would read zero, so the dialog would offer to delete "all 0 transcripts" and then delete
  /// them. A confirmation must count what it is about to destroy.
  ///
  /// #3972 R45: a meeting that has no History row yet (recording, transcribing, failed) is
  /// deleted by Delete All too, so it is counted.
  var deletableCount: Int {
    // #4001: the view reads this on every redraw (the Delete All button and its confirmation
    // text), so it reads the row index instead of scanning every row: every row is visible
    // except the held rows whose time has run out.
    _ = expiry.expiryPulse
    let now = clock()
    let index = rowIndex
    var visibleCount = transcripts.count
    var meetingRowCounts = index.meetingRowCounts
    for i in index.pending where !HistoryRowVisibility.isVisible(transcripts[i], at: now) {
      visibleCount -= 1
      if let meetingID = transcripts[i].meetingID { meetingRowCounts[meetingID]? -= 1 }
    }
    return visibleCount
      + (meetingRecords?() ?? []).filter { record in
        !record.deletionRequested && (meetingRowCounts[record.id] ?? 0) == 0
      }.count
  }

  /// The Delete All confirmation, assembled HERE rather than in the view.
  ///
  /// Not a style preference. While the view interpolated a count of its own
  /// choosing, the correct count and the wrong one were both in scope and
  /// equally easy to type, and nothing a unit test can reach observed which was
  /// picked — a mutation swapping them survived the whole suite. Owning the
  /// sentence removes the choice from the call site and puts the decision
  /// somewhere a test can see it.
  var deleteAllConfirmationMessage: String {
    deleteAllConfirmationMessage(count: deletableCount)
  }

  func deleteAllConfirmation() async -> (message: String, source: UInt64?)? {
    guard let catalogSession else { return (deleteAllConfirmationMessage, nil) }
    guard let snapshot = try? await catalogSession.itemCount(now: clock()), snapshot.count > 0
    else { return nil }
    return (deleteAllConfirmationMessage(count: snapshot.count), snapshot.source)
  }

  private func deleteAllConfirmationMessage(count: Int) -> String {
    // "all 1 transcripts" is what centralising the sentence without reading it
    // produced, and a test then pinned it. One row is not a plural, and "all"
    // reads as boilerplate when there is nothing to be exhaustive about.
    //
    // #2807: Delete All is GLOBAL while the list can be filtered or searched, so the
    // sentence says that a hidden row goes too. The count is the global one for the same
    // reason: a confirmation must count what it is about to destroy, not what is on screen.
    //
    //
    // #3142: each branch is ONE whole localizable sentence. The count == 1 branch stays in
    // code (not catalog plural forms) because unit tests run outside the app bundle and
    // must still read the English a user sees; a language with more plural forms adds
    // them to the counted sentence in the catalog.
    guard count != 1 else {
      return String(
        localized:
          "This will permanently delete the only item in History, even if a filter or search is hiding it. This action cannot be undone.",
        comment:
          "Delete All confirmation in History when exactly one row exists (it may be hidden by a filter)."
      )
    }
    return String(
      localized:
        "This will permanently delete all \(String(count)) items in History, including any hidden by a filter or search. This action cannot be undone.",
      comment:
        "Delete All confirmation in History. %@ is how many rows will be deleted, including hidden ones. Never 1."
    )
  }

  /// Held rows IN MEMORY whose window has elapsed.
  ///
  /// The pulse's sweep trigger: a direct statement of "there is something to
  /// clean up", which cannot race the way a before/after comparison does.
  ///
  /// Says "in memory" precisely because that is what it reads. An earlier
  /// version of this comment claimed it represented files still on disk, which
  /// was wrong in a way that mattered: swept rows stayed in the array, so it
  /// never returned to zero and the pulse re-swept every minute.
  private var lapsedPendingCount: Int {
    let now = Date()
    return countPending(at: now, visible: false)
  }

  /// Live pending rows — a countdown still worth redrawing.
  private var livePendingCount: Int {
    let now = Date()
    return countPending(at: now, visible: true)
  }

  private func countPending(at now: Date, visible: Bool) -> Int {
    if let index = rowIndexCache, index.revision == transcriptsRevision {
      return index.pending.count(where: {
        HistoryRowVisibility.isVisible(transcripts[$0], at: now) == visible
      })
    }
    return transcripts.count(where: {
      $0.escapeRecoveredAt != nil && HistoryRowVisibility.isVisible($0, at: now) == visible
    })
  }

  /// - Parameters:
  ///   - pendingPulseInterval: how often a held row's countdown and expiry are
  ///     re-evaluated. One minute: the countdown is rendered in hours, so a
  ///     minute bounds staleness three orders of magnitude below the window it
  ///     measures, while costing one wakeup a minute and only while a row is
  ///     actually being held.
  ///   - pendingPulseSleep: the wait between pulses. Injected rather than
  ///     hard-coded so a test drives the loop on a signal instead of a real
  ///     clock — a clock-based test of this would be flaky by construction and
  ///     would take a day to exercise the case that matters.
  init(
    store: TranscriptStore,
    pendingPulseInterval: Duration = .seconds(60),
    pendingPulseSleep: (@Sendable (Duration) async -> Void)? = nil,
    emitEscapeRecoveryKept: ((_ ageMs: Int, _ takeID: String) -> Void)? = nil,
    emitEscapeRecoveryExpired: ((_ ageMs: Int, _ takeID: String) -> Void)? = nil,
    emitEscapeRecoveryRestoredFromHistory: ((_ ageMs: Int, _ takeID: String) -> Void)? = nil,
    recordEscapeRecoveryKeep: (@MainActor (_ outcome: String, _ takeID: String?) -> Void)? = nil,
    emitRenameTelemetry: @escaping (_ outcome: TelemetryService.FileImportRenameOutcome) -> Void =
      { _ in },
    emitTurnsDisplayedTelemetry: @escaping () -> Void = {},
    recordingArchive: RecordingArchive? = nil,
    encodeRecording: DictationRecordings.Encode? = nil
  ) {
    let transactionExecutor = HistoryTransactionExecutor(store: store)
    self.transactionExecutor = transactionExecutor
    self.readCatalogProof = store.historyRowProofReader()
    self.readSavedHistoryRow = store.historyRowReader()
    self.recordings = recordingArchive.map { archive in
      let exists: @MainActor (UUID) async throws -> Bool = {
        try await transactionExecutor.readRow(id: $0) != nil
      }
      let rows: @MainActor () async throws -> Set<UUID>? = { try await store.permanentRowIDs() }
      return encodeRecording.map {
        DictationRecordings(
          archive: archive, executor: transactionExecutor, permanentRowExists: exists,
          permanentRowIDs: rows, encode: $0)
      }
        ?? DictationRecordings(
          archive: archive, executor: transactionExecutor, permanentRowExists: exists,
          permanentRowIDs: rows)
    }
    self.diskReconciler = HistoryDiskReconciler(
      store: store, transactionExecutor: transactionExecutor)
    let expiry = HistoryExpiryPulse(
      pendingPulseInterval: pendingPulseInterval,
      pendingPulseSleep: pendingPulseSleep ?? { try? await Task.sleep(for: $0) })
    self.expiry = expiry
    let meetingPresenter = HistoryMeetingPresenter()
    self.meetingPresenter = meetingPresenter
    self.browser = HistoryBrowser(meetingPresenter: meetingPresenter, expiry: expiry)
    self.emitEscapeRecoveryKept =
      emitEscapeRecoveryKept
      ?? { ageMs, takeID in
        TelemetryService.shared.escapeRecoveryKept(ageMs: ageMs, takeID: takeID)
      }
    self.emitEscapeRecoveryExpired =
      emitEscapeRecoveryExpired
      ?? { ageMs, takeID in
        TelemetryService.shared.escapeRecoveryExpired(ageMs: ageMs, takeID: takeID)
      }
    self.emitEscapeRecoveryRestoredFromHistory =
      emitEscapeRecoveryRestoredFromHistory
      ?? { ageMs, takeID in
        TelemetryService.shared.escapeRecoveryRestored(
          source: .history, ageMs: ageMs, pasteResult: .pasted, takeID: takeID)
      }
    self.recordEscapeRecoveryKeep = recordEscapeRecoveryKeep ?? Self.logKeep
    self.emitRenameTelemetry = emitRenameTelemetry
    self.emitTurnsDisplayedTelemetry = emitTurnsDisplayedTelemetry
    // Held payloads and the latest dictation (Paste Last) stay past the cache limit.
    detailCache.keeps = { [weak self] id in id == self?.catalogSession?.latestDictation }
    detailCache.payloadsDropped = { [weak self] in self?.pruneMeetingDocuments(force: true) }
    expiry.writer = self
    browser.writer = self
    startStartupTimingRecoveryTask()
  }

  /// Report that a HELD recovery was pasted from History (#2087).
  ///
  /// `EscapeRecoveryRestoreSource` has two cases and only `.pill` had a
  /// producer, so every restore that went through History was invisible and the
  /// funnel understated the one number the feature is judged on. History's Paste
  /// button has shipped since chunk 10; nothing about it changed, it simply was
  /// never counted.
  ///
  /// Silent for an ordinary row and for a lapsed one. A row that is no longer
  /// offerable was refused by `textForDelivery` before this is reached, so
  /// reporting here would count a paste that did not happen.
  func reportRestoredFromHistory(_ transcript: Transcript) {
    guard
      let stampedAt = transcript.escapeRecoveredAt,
      let takeID = transcript.escapeRecoveryTakeID,
      HistoryRowVisibility.isVisible(transcript, at: Date())
    else { return }
    emitEscapeRecoveryRestoredFromHistory(
      Int(Date().timeIntervalSince(stampedAt) * 1000), takeID)
  }

  /// Sweep pending rows that aged out un-restored, reporting each (#2087).
  ///
  /// Read-time expiry already hides them, so this reclaims disk and produces the
  /// `expired` half of the ratio that judges the feature. The store returns ONLY
  /// rows that genuinely expired AND were actually deleted — a corrupt file is
  /// swept without a receipt, and a failed removal is not reported until it is
  /// confirmed gone, so a stuck file cannot re-emit the same expiry forever.
  ///
  /// Inert until activation: no pending rows exist to sweep.
  /// ASYNC, and off the main actor for the walk itself.
  ///
  /// `deleteExpiredPending` enumerates a directory and decodes one JSON file per
  /// pending row. Running that synchronously on `@MainActor` put a filesystem
  /// walk in front of History opening — the two loads beside it already hop off
  /// for exactly this reason, and the sweep had no business being the one thing
  /// that blocks the window.
  func sweepExpiredPending(now: Date = Date()) async {
    // #4075 S1: one command spanning the walk and its result, so no write or removal lands
    // between them.
    await transactionExecutor.admit { [self] in await performSweep(now: now) }
  }

  private func performSweep(now: Date) async {
    do {
      let swept = try await diskReconciler.sweep(now: now)
      // Evict on EVERY deletion, not only the telemetry-eligible ones. A
      // future-skewed or corrupt row is deleted without a receipt, and leaving
      // it in memory kept `lapsedPendingCount` above zero — so the pulse
      // re-walked the directory every minute for a file that was already gone.
      if !swept.deletedIDs.isEmpty {
        for id in swept.deletedIDs { finishedTakePublications[id] = nil }
        transcripts.removeAll { swept.deletedIDs.contains($0.id) }
      }
      // `walkComplete` FIRST, and it is not a formality: `unremovable == 0` has
      // two causes — the sweep saw everything and cleared it, or it could not
      // read the directory at all. The second masks work instead of proving
      // there is none, so acting on it would evict the only remaining record of
      // rows whose files are still there.
      //
      // Nothing resisted removal, so every not-live file this pass could see is
      // gone — which means a row still lapsed at this SAME `now` has no file at
      // all, and memory is simply stale. Dropping it is what makes the sweep
      // trigger return to zero.
      //
      // Without this the trigger never settles whenever an unrelated LIVE row
      // keeps the pulse running: the stale row is lapsed forever, so the
      // directory is walked every minute for the life of the app. `load()`
      // preserves rows absent from both namespaces, so this state is reachable
      // rather than theoretical.
      //
      // The same `now` the sweep used, never a fresh `Date()`. A row exactly on
      // its boundary would otherwise be live to the sweep and lapsed to this
      // line, and it would be evicted on the strength of a disagreement between
      // two clocks rather than a fact about the disk.
      if swept.walkComplete, swept.unremovable == 0 {
        transcripts.removeAll {
          $0.escapeRecoveredAt != nil && !HistoryRowVisibility.isVisible($0, at: now)
        }
      }
      for row in swept.expired {
        guard let takeID = row.takeID else { continue }
        // The row's REAL age, not the retention constant. A Mac left off for
        // three days sweeps rows that are 72 hours old, and the gap between
        // deadline and sweep is the part worth seeing.
        emitEscapeRecoveryExpired(Int(now.timeIntervalSince(row.stampedAt) * 1000), takeID)
      }
      // The sweep is where outstanding work is DISCOVERED, so it is what must
      // make sure the retry is running. Relying on the caller left this to
      // ordering luck: `load()` happens to arm afterwards, so a sweep reached
      // any other way could learn that a file resisted removal — or that it
      // could not look at all — and then have nothing scheduled to try again.
      // Idempotent: from inside the pulse's own loop the task already exists.
      expiry.startPulseIfNeeded()
    } catch {
      // A sweep that THREW measured nothing, so it must not read as a finished
      // one — same reasoning as an unreadable directory, one layer out.
      //
      // Gated with the success path for one reason: a superseded FAILURE landing
      // after a newer walk succeeded would mark the directory unread when it had
      // just been read. `startPulseIfNeeded` below is unconditional, so a genuine
      // failure still leaves a retry armed either way.
      expiry.startPulseIfNeeded()
      // History is a limb, not the heart. A failed sweep leaves rows the
      // read-time filter already hides.
      Task {
        await AppLogger.shared.log(
          "Failed to sweep expired pending transcripts: \(error)",
          level: .info, category: "TranscriptCoordinator"
        )
      }
    }
  }

  func loadIfNeeded() {
    diskReconciler.loadIfNeeded(effects: readEffects)
  }

  func load() {
    diskReconciler.load(effects: readEffects)
  }

  private var readEffects: HistoryDiskReconciler.ReadEffects {
    HistoryDiskReconciler.ReadEffects(
      rows: { [self] in transcripts },
      applyRows: { [self] rows, removedIDs in
        removedRowIDs.formUnion(removedIDs)
        voidPublicationsReplaced(by: rows)
        transcripts = rows
      },
      didApplyRead: { [self] in expiry.startPulseIfNeeded() },
      sweepBeforeRead: { [self] in await sweepExpiredPending() },
      didStartRead: { [self] in
        if historyReadAvailability == .unavailable { historyReadAvailability = .loading }
      },
      didReadAvailability: { [self] complete in
        historyReadAvailability = complete ? .ready : .unavailable
      },
      didFinishCurrentRead: { [self] in historyReadFinished = true })
  }

  /// Append a just-completed transcript to the in-memory cache.
  ///
  /// Precondition: the transcript has already been persisted by
  /// the finalization `save` closure. This method does no disk I/O. Caller
  /// must not invoke it twice for the same transcript — duplicate-ID
  /// protection would mask heart-path bugs.
  func append(_ transcript: Transcript) {
    diskReconciler.noteWritten(transcript.id)
    // By date, not at the top: a dictation is dated before its delivery suspends, so a newer
    // queued save can publish first (Codex review of the #4075 S7 fix).
    insertByDate(transcript)
    // A held row appended at runtime is the production route once the feature
    // is activated, and it arrives with a countdown already running. Without
    // this the pulse would only ever start at launch, so a recovery held during
    // a session would show a countdown frozen at the value it had when the row
    // appeared. No-op for an ordinary dictation, which carries no stamp.
    expiry.startPulseIfNeeded()
  }

  /// Thrown by an ordinary write to a row whose durable meeting write is still in flight.
  struct RowWriteInFlight: Error {}

  /// Save a row to disk AND show it, replacing an existing row with the same id.
  ///
  /// #2772: a file import writes TWICE under one id — the raw words the moment transcription
  /// lands, then the cleaned document when the cleanup finishes. `append` would have put two
  /// rows on screen for one recording, because it inserts unconditionally while the store,
  /// which names its file by id, was correctly overwriting. The two would then disagree
  /// until the next launch re-read the disk.
  ///
  /// Throws, deliberately. The import STOPS before polishing when the first write fails,
  /// which it cannot do if this swallows the error.
  func saveAndShow(
    _ transcript: Transcript, timingSidecar: TranscriptTimingSidecar? = nil
  ) async throws {
    // #3972 C4a: refused at admission, so ordinary writes admitted before a durable one stay
    // valid while later ones are refused until it lands.
    guard !transactionExecutor.isDurableWriteInFlight(transcript.id) else {
      throw RowWriteInFlight()
    }
    try Task.checkCancellation()
    _ = try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        if transcript.isImported {
          await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
        }
        let isImported = transcript.isImported
        let attemptID = transcript.importAttemptID
        let boundSidecar = isImported ? timingSidecar?.withAttemptID(attemptID) : nil
        let journalRecord = TranscriptTimingStore.PendingTimingRecord(
          rowID: transcript.id, expectedAttemptID: attemptID, sidecar: boundSidecar)
        let shouldJournalBeforeWrite: Bool
        var inFlightLock: TranscriptTimingStore.InFlightJournalLock?
        let admittedRootIdentity: TranscriptTimingStore.DirectoryIdentity?
        if isImported {
          admittedRootIdentity = transactionExecutor.transcriptRootIdentity()
          let hasTracked = !(pendingTimingSettlements[transcript.id]?.isEmpty ?? true)
          let hasOnDisk =
            hasTracked ? true : await transactionExecutor.hasAnyRowTimingFile(for: transcript.id)
          shouldJournalBeforeWrite = boundSidecar != nil || hasTracked || hasOnDisk
          if shouldJournalBeforeWrite {
            inFlightLock = await transactionExecutor.acquireInFlightJournalLock(
              for: transcript.id, expectedAttemptID: attemptID,
              expectedRootIdentity: admittedRootIdentity)
            if inFlightLock != nil || admittedRootIdentity == nil {
              try? await transactionExecutor.savePendingTiming(
                journalRecord,
                expectedRootIdentity: inFlightLock?.rootIdentity ?? admittedRootIdentity)
            }
          } else {
            inFlightLock = nil
          }
        } else {
          admittedRootIdentity = nil
          shouldJournalBeforeWrite = false
          inFlightLock = nil
        }
        let journalRootIdentity = inFlightLock?.rootIdentity ?? admittedRootIdentity
        let expectedRootForWrite = shouldJournalBeforeWrite ? journalRootIdentity : nil

        @MainActor func clearPreJournal() async {
          if shouldJournalBeforeWrite {
            _ = await transactionExecutor.clearPendingTiming(
              for: transcript.id, expectedAttemptID: attemptID, skipIfInFlight: false)
          }
          await transactionExecutor.releaseInFlightJournalLock(
            inFlightLock, for: transcript.id, expectedAttemptID: attemptID)
          inFlightLock = nil
        }

        @MainActor func resolveContentionFallback(
          _ outcome: TranscriptStore.Operations.RootCheckedSaveOutcome
        ) async throws -> Bool {
          switch outcome {
          case .saved:
            return true
          case .staleRoot:
            return false
          case .lockContended:
            await clearPreJournal()
            if case .saved = try await performWrite(
              transcript, insertIfAbsent: true,
              expectedRootIdentity: expectedRootForWrite,
              allowContendedDirectoryPin: true)
            {
              return true
            }
            return false
          }
        }

        let written: Bool
        do {
          let outcome = try await performWrite(
            transcript, insertIfAbsent: true, expectedRootIdentity: expectedRootForWrite)
          written = try await resolveContentionFallback(outcome)
        } catch {
          await clearPreJournal()
          if shouldJournalBeforeWrite && TranscriptTimingStore.isOutOfSpaceError(error) {
            let retryOutcome = try await performWrite(
              transcript, insertIfAbsent: true, expectedRootIdentity: expectedRootForWrite)
            written = try await resolveContentionFallback(retryOutcome)
          } else {
            throw error
          }
        }

        guard written else {
          await clearPreJournal()
          throw CocoaError(.fileWriteUnknown)
        }

        if isImported {
          do {
            _ = try await transactionExecutor.settleTiming(
              boundSidecar, forRowID: transcript.id,
              expectedAttemptID: attemptID, durable: true)
            removePendingTiming(for: transcript.id, expectedAttemptID: attemptID)
            _ = await transactionExecutor.clearPendingTiming(
              for: transcript.id, expectedAttemptID: attemptID, skipIfInFlight: false)
            markTimingSettled(for: transcript.id)
            await retryAllPendingTimingsInCommand()
          } catch {
            upsertPendingTiming(
              PendingImportTiming(sidecar: boundSidecar, expectedAttemptID: attemptID),
              for: transcript.id, overwriteExistingAttempt: true)
            try? await transactionExecutor.savePendingTiming(
              journalRecord, expectedRootIdentity: journalRootIdentity)
            Task {
              await AppLogger.shared.log(
                "timing sidecar save failed id=\(transcript.id) error=\(type(of: error))",
                level: .info, category: "TranscriptCoordinator")
            }
          }
          await transactionExecutor.releaseInFlightJournalLock(
            inFlightLock, for: transcript.id, expectedAttemptID: attemptID)
        } else if transcript.isMeeting {
          await retryAllPendingTimingsInCommand()
          await releasePendingTimingJournalLock(
            forRowID: transcript.id, expectedAttemptID: transcript.meetingTranscriptAttemptID)
        } else {
          await retryOtherPendingTimingsInCommand(excluding: transcript.id)
        }
      }
    }.get()
  }

  /// Retries any pending imported-file timing settlement inside an admitted History command (#5044).
  private func retryPendingTimingInCommand(for rowID: UUID) async {
    guard let pendingList = pendingTimingSettlements[rowID], !pendingList.isEmpty,
      !removedRowIDs.contains(rowID)
    else {
      return
    }
    for pending in pendingList {
      let key = PendingTimingLockKey(
        rowID: rowID, expectedAttemptID: pending.expectedAttemptID)
      do {
        let outcome = try await transactionExecutor.settleTiming(
          pending.sidecar, forRowID: rowID, expectedAttemptID: pending.expectedAttemptID,
          durable: true)
        switch outcome {
        case .saved:
          removePendingTiming(for: rowID, expectedAttemptID: pending.expectedAttemptID)
          _ = await transactionExecutor.clearPendingTiming(
            for: rowID, expectedAttemptID: pending.expectedAttemptID, skipIfInFlight: false)
          await releasePendingTimingJournalLock(
            forRowID: rowID, expectedAttemptID: pending.expectedAttemptID)
          markTimingSettled(for: rowID)
        case .skippedStale:
          guard !protectedPendingJournals.contains(key) else { continue }
          if let meetingID = pending.meetingID {
            let isProtected =
              isMeetingTimingJournalProtected?(meetingID, rowID, pending.expectedAttemptID) ?? true
            guard !isProtected else { continue }
          }
          let cleared = await transactionExecutor.clearPendingTiming(
            for: rowID, expectedAttemptID: pending.expectedAttemptID, skipIfInFlight: true,
            onlyIfStale: true)
          if cleared {
            removePendingTiming(for: rowID, expectedAttemptID: pending.expectedAttemptID)
            markTimingSettled(for: rowID)
          }
        }
      } catch {
        Task {
          await AppLogger.shared.log(
            "timing sidecar retry failed id=\(rowID) error=\(type(of: error))",
            level: .info, category: "TranscriptCoordinator")
        }
      }
    }
  }

  private func retryAllPendingTimingsInCommand() async {
    for pendingID in Array(pendingTimingSettlements.keys) {
      await retryPendingTimingInCommand(for: pendingID)
    }
  }

  private func retryOtherPendingTimingsInCommand(excluding skippedID: UUID) async {
    for pendingID in Array(pendingTimingSettlements.keys) where pendingID != skippedID {
      await retryPendingTimingInCommand(for: pendingID)
    }
  }

  /// Whether `rowID` currently has a `.pending` recovery journal for `expectedAttemptID` on disk (#5044).
  func hasPendingTimingJournal(for rowID: UUID, attemptID: UUID?) async -> Bool {
    await transactionExecutor.hasPendingTimingJournal(for: rowID, expectedAttemptID: attemptID)
  }

  /// Whether `rowID` currently has an unsettled imported timing sidecar awaiting retry (#5044).
  func hasPendingTimingSettlement(for rowID: UUID) -> Bool {
    if !startupTimingRecoveryCompleted { return true }
    return !(pendingTimingSettlements[rowID]?.isEmpty ?? true)
  }

  /// Retries pending imported timing settlements when `Clean it again`, edits, or History reads
  /// run after transient storage errors clear (#5044).
  func retryPendingTimingSettlements(for targetRowID: UUID? = nil) async {
    await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: true)
    if let targetRowID {
      guard !(pendingTimingSettlements[targetRowID]?.isEmpty ?? true) else { return }
    } else if pendingTimingSettlements.isEmpty {
      return
    }
    await transactionExecutor.admit { [self] in
      if let targetRowID {
        await retryPendingTimingInCommand(for: targetRowID)
      } else {
        await retryAllPendingTimingsInCommand()
      }
    }
  }

  /// Best-effort durable timing journal backup for meeting retries whose commit receipt had to
  /// drop optional timing metadata to let transcript text save cleanly (#5044). When
  /// `holdInFlightLock` is true, keeps an advisory in-flight lock until the row settles or aborts.
  func journalPendingTiming(
    _ sidecar: TranscriptTimingSidecar?, forRowID rowID: UUID, expectedAttemptID: UUID?,
    meetingID: UUID? = nil, holdInFlightLock: Bool = false
  ) async {
    await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
    guard !removedRowIDs.contains(rowID) else { return }
    let admittedRootIdentity = transactionExecutor.transcriptRootIdentity()
    let key = PendingTimingLockKey(rowID: rowID, expectedAttemptID: expectedAttemptID)
    if holdInFlightLock {
      protectedPendingJournals.insert(key)
      if heldInFlightJournalLockFDs[key] == nil,
        let lock = await transactionExecutor.acquireInFlightJournalLock(
          for: rowID, expectedAttemptID: expectedAttemptID,
          expectedRootIdentity: admittedRootIdentity)
      {
        heldInFlightJournalLockFDs[key] = lock
      }
      guard !removedRowIDs.contains(rowID) else {
        await releasePendingTimingJournalLock(
          forRowID: rowID, expectedAttemptID: expectedAttemptID)
        return
      }
    }
    let expectedRootIdentity = heldInFlightJournalLockFDs[key]?.rootIdentity ?? admittedRootIdentity
    let record = TranscriptTimingStore.PendingTimingRecord(
      rowID: rowID, expectedAttemptID: expectedAttemptID, sidecar: sidecar, meetingID: meetingID)
    upsertPendingTiming(
      PendingImportTiming(
        sidecar: sidecar, expectedAttemptID: expectedAttemptID, meetingID: meetingID),
      for: rowID, overwriteExistingAttempt: true)
    try? await transactionExecutor.savePendingTiming(
      record, expectedRootIdentity: expectedRootIdentity)
  }

  /// Releases any in-flight journal protection held for `(rowID, expectedAttemptID)` (#5044).
  func releasePendingTimingJournalLock(forRowID rowID: UUID, expectedAttemptID: UUID?) async {
    let key = PendingTimingLockKey(rowID: rowID, expectedAttemptID: expectedAttemptID)
    protectedPendingJournals.remove(key)
    if let lock = heldInFlightJournalLockFDs.removeValue(forKey: key) {
      await transactionExecutor.releaseInFlightJournalLock(
        lock, for: rowID, expectedAttemptID: expectedAttemptID)
    }
  }

  /// Discards an optional pending timing journal and releases its in-flight lock so a fallback
  /// text-only write can reclaim remaining space under disk exhaustion (#5044).
  func discardPendingTimingJournal(forRowID rowID: UUID, expectedAttemptID: UUID?) async {
    removePendingTiming(for: rowID, expectedAttemptID: expectedAttemptID)
    _ = await transactionExecutor.clearPendingTiming(
      for: rowID, expectedAttemptID: expectedAttemptID, skipIfInFlight: false)
    await releasePendingTimingJournalLock(forRowID: rowID, expectedAttemptID: expectedAttemptID)
  }

  private func releaseAllPendingTimingJournalLocks(forRowID rowID: UUID? = nil) async {
    let keys = Array(protectedPendingJournals.union(heldInFlightJournalLockFDs.keys))
    for key in keys where rowID == nil || key.rowID == rowID {
      await releasePendingTimingJournalLock(
        forRowID: key.rowID, expectedAttemptID: key.expectedAttemptID)
    }
  }

  /// Settles (writes or clears) an imported or meeting timing sidecar in History's serialized
  /// queue under the shared transcript-root lock (#5044).
  func settleTimingDurably(
    _ sidecar: TranscriptTimingSidecar?, forRowID rowID: UUID, expectedAttemptID: UUID?
  ) async throws {
    try Task.checkCancellation()
    _ = try await transactionExecutor.admit { [self, transactionExecutor] in
      await transactionExecutor.capture {
        await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
        _ = try await transactionExecutor.settleTiming(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttemptID, durable: true)
        if expectedAttemptID == nil {
          let attempts = pendingTimingSettlements[rowID] ?? []
          for pending in attempts {
            removePendingTiming(for: rowID, expectedAttemptID: pending.expectedAttemptID)
            await transactionExecutor.clearPendingTiming(
              for: rowID, expectedAttemptID: pending.expectedAttemptID)
          }
          await releaseAllPendingTimingJournalLocks(forRowID: rowID)
        } else {
          removePendingTiming(for: rowID, expectedAttemptID: expectedAttemptID)
          await transactionExecutor.clearPendingTiming(
            for: rowID, expectedAttemptID: expectedAttemptID)
          await releasePendingTimingJournalLock(
            forRowID: rowID, expectedAttemptID: expectedAttemptID)
        }
        await retryOtherPendingTimingsInCommand(excluding: rowID)
      }
    }.get()
    markTimingSettled(for: rowID)
  }

  /// One ordinary write, run as the head command: the file work on the storage worker, then
  /// the publication. Update-only when `insertIfAbsent` is false: a row no longer listed is
  /// not written and the answer is false.
  private func performWrite(
    _ transcript: Transcript, insertIfAbsent: Bool,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil,
    allowContendedDirectoryPin: Bool = false,
    canWrite: (@MainActor () -> Bool)? = nil
  ) async throws -> TranscriptStore.Operations.RootCheckedSaveOutcome {
    if !insertIfAbsent, try await rowForCommand(transcript.id) == nil {
      return .staleRoot
    }
    guard canWrite?() != false else { return .staleRoot }
    let writeOutcome = try await transactionExecutor.write(
      transcript, expectedRootIdentity: expectedRootIdentity,
      allowContendedDirectoryPin: allowContendedDirectoryPin)
    guard case .saved(let versions) = writeOutcome else { return writeOutcome }
    publishWritten(transcript, versions: versions)
    return writeOutcome
  }

  /// Publishes a row the storage worker just wrote: upsert by id, so a disk read that already
  /// saw the file cannot leave two rows. Stamped with the publication, with no read applied in
  /// between, so an in-flight `load()` cannot publish the version it read BEFORE this write.
  private func publishWritten(_ transcript: Transcript, versions: [HistoryCatalog.SourceVersion]?) {
    // Any other write to the row replaces what a finished take's refresh would target; the
    // live commit records its own token after this call.
    finishedTakePublications[transcript.id] = nil
    diskReconciler.noteWritten(transcript.id)
    if let existing = transcripts.firstIndex(where: { $0.id == transcript.id }) {
      recordPublishedVersion(transcript.id)
      transcripts[existing] = transcript
    } else {
      insertByDate(transcript)
    }
    publishedImportProofs[transcript.id] = versions
    expiry.startPulseIfNeeded()
  }

  // MARK: - Finished dictation commit (#4930 phase 2)

  /// The publication a finished dictation's commit made, and the commit's answer (both defined
  /// in Pipeline, where the kernel's wiring consumes them).
  typealias FinishedTakePublication = EnviousWisprPipeline.FinishedTakePublication
  typealias FinishedTakeCommit = EnviousWisprPipeline.FinishedTakeCommit

  /// What `enqueueFinishedTakeCommit` hands back: a refusal decided at admission, or the
  /// admitted command's receipt, retained before the caller first suspends (quit waits on it).
  struct FinishedTakeCommitTicket {
    let receipt: SerialCommandDrain.Receipt<FinishedTakeCommit>?
    fileprivate let refusal: FinishedTakeCommitError?
    /// Filled by the command with its measured intervals, saved or failed; nil when no command ran.
    let measured: MeasuredBox

    func result() async -> FinishedTakeCommit {
      if let refusal { return .failed(refusal) }
      guard let receipt else { return .failed(FinishedTakeCommitError.durableWriteInFlight) }
      return await receipt.result()
    }
  }

  @MainActor final class MeasuredBox { var timing: HistoryCommitTiming? }

  enum FinishedTakeCommitError: Error, Equatable {
    /// A durable meeting write to the same row id is still in flight.
    case durableWriteInFlight
    /// The transcript root was missing or replaced (Delete All) at write time.
    case staleRoot
    /// The shared-root lock was unavailable or stayed contended.
    case lockContended
  }

  /// #4930 phase 2: saves a finished dictation's row and shows it, as ONE History command.
  ///
  /// The write runs on History's storage worker (it froze the main thread when the kernel saved
  /// synchronously, ENVIOUSWISPR-B5), root-checked under the shared-root lock and failing closed;
  /// the row is published inside the same command, so a Delete All queued before it finishes
  /// first and one queued after it removes this row too. The receipt is returned in the
  /// admission turn, so quit can wait for this exact commit. A row id with a durable meeting
  /// write in flight is refused at admission, as History's own writes are.
  func enqueueFinishedTakeCommit(
    _ transcript: Transcript, pending: Bool
  ) -> FinishedTakeCommitTicket {
    if transactionExecutor.isDurableWriteInFlight(transcript.id) {
      return FinishedTakeCommitTicket(
        receipt: nil, refusal: .durableWriteInFlight, measured: MeasuredBox())
    }
    let admittedAt = ContinuousClock.now
    nextLiveCommitSerial &+= 1
    let serial = nextLiveCommitSerial
    let box = MeasuredBox()
    let receipt = transactionExecutor.enqueue { [self] () async -> FinishedTakeCommit in
      let startedAt = ContinuousClock.now
      func timing() -> HistoryCommitTiming {
        HistoryCommitTiming(
          queueMs: Self.milliseconds(startedAt - admittedAt),
          commitMs: Self.milliseconds(ContinuousClock.now - startedAt))
      }
      let commit: FinishedTakeCommit
      var measured: HistoryCommitTiming?
      do {
        switch try await transactionExecutor.writeFinishedTake(transcript, pending: pending) {
        case .saved(let versions):
          publishWritten(transcript, versions: versions)
          nextFinishedTakePublication &+= 1
          finishedTakePublications[transcript.id] = nextFinishedTakePublication
          let landed = timing()
          measured = landed
          let publication = FinishedTakePublication(
            rowID: transcript.id, pending: pending, token: nextFinishedTakePublication,
            timing: landed)
          commit = pending ? .savedPending(publication) : .saved(publication)
        case .staleRoot:
          commit = .failed(FinishedTakeCommitError.staleRoot)
        case .lockContended:
          commit = .failed(FinishedTakeCommitError.lockContended)
        }
      } catch {
        commit = .failed(error)
      }
      let elapsed = measured ?? timing()
      box.timing = elapsed
      Task {
        await AppLogger.shared.log(
          "History commit timing: queue=\(elapsed.queueMs)ms commit=\(elapsed.commitMs)ms "
            + "(\(pending ? "pending" : "permanent"), \(measured == nil ? "failed" : "saved"))",
          level: .info, category: "PipelineTiming")
      }
      if latestLiveCommit?.serial == serial { latestLiveCommit = nil }
      // History runs commands in order, so this commit finishing finishes every earlier one too.
      let ready = liveCommitWaiters.filter { $0.value.serial <= serial }
      for key in ready.keys { liveCommitWaiters[key] = nil }
      for waiter in ready.values { waiter.finished() }
      return commit
    }
    latestLiveCommit = (serial, receipt)
    return FinishedTakeCommitTicket(receipt: receipt, refusal: nil, measured: box)
  }

  /// Quit's door onto the admitted live commit (#4930 phase 2): `finished` runs once when the
  /// commit that is newest NOW completes (a commit admitted later is not waited for). Returns a
  /// cancel for it, or nil when none is in flight.
  func observeLiveCommitFinish(_ finished: @escaping @MainActor () -> Void)
    -> (@MainActor () -> Void)?
  {
    guard let newest = latestLiveCommit else { return nil }
    nextLiveCommitWaiter &+= 1
    let id = nextLiveCommitWaiter
    liveCommitWaiters[id] = (newest.serial, finished)
    return { [weak self] in self?.liveCommitWaiters[id] = nil }
  }

  nonisolated private static func milliseconds(_ duration: Duration) -> Int {
    let (seconds, attoseconds) = duration.components
    return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
  }

  /// Whether a finished take's publication is still the live one: its token is the row's
  /// recorded token, the row is still listed and not removed, and it is still in the namespace
  /// the commit wrote (a promoted Escape row has left `pending`).
  private func isLive(_ publication: FinishedTakePublication) -> Bool {
    guard finishedTakePublications[publication.rowID] == publication.token,
      !removedRowIDs.contains(publication.rowID),
      let row = transcripts.first(where: { $0.id == publication.rowID })
    else { return false }
    // An expired pending row is not live: read-time expiry hides it from History too.
    guard HistoryRowVisibility.isVisible(row, at: Date()) else { return false }
    // Redundant defense-in-depth: every promotion, replacement, or write already clears
    // finishedTakePublications[id] (checked above).
    return (row.escapeRecoveredAt != nil) == publication.pending
  }

  /// A disk read is about to replace the list. A take whose cached row that read replaces with
  /// different content (or drops) no longer owns it, so its token is voided and its late
  /// refresh cannot write metrics onto the replacement.
  private func voidPublicationsReplaced(by rows: [Transcript]) {
    guard !finishedTakePublications.isEmpty else { return }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for id in Array(finishedTakePublications.keys) {
      if let old = transcripts.first(where: { $0.id == id }),
        let new = rows.first(where: { $0.id == id }),
        let oldData = try? encoder.encode(old), oldData == (try? encoder.encode(new))
      {
        continue
      }
      finishedTakePublications[id] = nil
    }
  }

  /// #4930 phase 2: after delivery, refresh the delivered row's metrics. Metrics only, and
  /// only for the live publication the commit made: a row Delete All, a deletion, a
  /// replacement or a promotion has since removed or changed is never inserted or overwritten
  /// by this late callback. Answers whether the publication was live (the Escape offer is shown
  /// only then). A synchronous main-actor turn, so it cannot interleave with a History command's
  /// publication.
  private func applyFinishedTakeRefresh(
    _ publication: FinishedTakePublication?, with delivered: Transcript
  ) -> Bool {
    guard let publication, publication.rowID == delivered.id, isLive(publication),
      let index = transcripts.firstIndex(where: { $0.id == publication.rowID })
    else { return false }
    transcripts[index].metrics = delivered.metrics
    // The old completion append advanced the reconciler here: a History read that captured the
    // row before these metrics existed must not overwrite them when it applies.
    diskReconciler.noteWritten(publication.rowID)
    // Completion consumed the publication: the map holds in-flight takes only.
    finishedTakePublications[publication.rowID] = nil
    return true
  }

  /// #4930 phase 2: the delivery refresh as a History command, enqueued synchronously, so every
  /// earlier and later row command is ordered against it. `onLive` (the Escape offer) runs INSIDE
  /// the command when the publication was live, so no later command can delete or promote the
  /// row before the offer is shown. The receipt answers whether the publication was live.
  @discardableResult
  func enqueueFinishedTakeRefresh(
    _ publication: FinishedTakePublication?, with delivered: Transcript,
    onLive: (@MainActor () -> Void)? = nil
  ) -> SerialCommandDrain.Receipt<Bool> {
    transactionExecutor.enqueue { [self] in
      let live = applyFinishedTakeRefresh(publication, with: delivered)
      if live { onLive?() }
      return live
    }
  }

  /// A take that ended without consuming its publication (no completion, abandoned) can no
  /// longer use it.
  func retireFinishedTake(_ publication: FinishedTakePublication?) {
    guard let publication else { return }
    // Queued, so the clear cannot run ahead of the take's own refresh.
    _ = transactionExecutor.enqueue { [self] in
      if finishedTakePublications[publication.rowID] == publication.token {
        finishedTakePublications[publication.rowID] = nil
      }
    }
  }

  /// Re-reads, validates, and atomically replaces a permanent row under the shared
  /// transcript-root lock so concurrent external instances' edits are never overwritten (#5044).
  private func performConditionalReplacement(
    id: UUID,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity?,
    canWrite: (@Sendable () -> Bool)? = nil,
    transform: @escaping @Sendable (Transcript) throws -> Transcript?
  ) async throws -> Bool {
    guard canWrite?() != false else { return false }
    guard
      let (writtenRow, proof) = try await transactionExecutor.replaceRowIfUnchanged(
        id: id, expectedRootIdentity: expectedRootIdentity, canWrite: canWrite,
        transform: transform)
    else { return false }
    finishedTakePublications[writtenRow.id] = nil
    diskReconciler.noteWritten(writtenRow.id)
    if let existing = transcripts.firstIndex(where: { $0.id == writtenRow.id }) {
      recordPublishedVersion(writtenRow.id)
      transcripts[existing] = writtenRow
    } else {
      insertByDate(writtenRow)
    }
    publishedImportProofs[writtenRow.id] = proof
    if canWrite?() != false {
      expiry.startPulseIfNeeded()
    }
    return true
  }

  /// Puts a newly published row where its date places it, newest first, ahead of rows with
  /// the same date. A queued write lands after its worker finishes, so a newer dictation can
  /// already be on top by then; putting the row at the top would show it above that dictation
  /// until the next disk read (Codex History regrade 3, S7).
  private func recordPublishedVersion(_ id: UUID) {
    liveRowVersions[id] = catalogSession?.stableSourceRevision
    publishedImportProofs[id] = nil
    detailCache.clear(id)
  }

  private func insertByDate(_ transcript: Transcript) {
    recordPublishedVersion(transcript.id)
    let index =
      transcripts.firstIndex { $0.createdAt <= transcript.createdAt } ?? transcripts.endIndex
    transcripts.insert(transcript, at: index)
  }

  /// #3972 C4a: an EnviousMeet meeting's row, written durably (encode, `F_FULLFSYNC`, directory
  /// sync) OFF the main actor, then shown. EnviousMeet marks the meeting ready only after this
  /// returns, and its deletion awaits the commit that calls this, so no delete races the write.
  ///
  /// #4013 chunk 12B: with `naming`, the pass that proposed the row's automatic names, it
  /// returns what naming achieved in the row actually written, after the user's names were
  /// reconciled; `nil` without `naming`. A throw returns nothing.
  @discardableResult
  func saveAndShowDurably(
    _ transcript: Transcript, naming: SpeakerNamingPass? = nil,
    didPublish: (@MainActor (Transcript) -> Void)? = nil
  )
    async throws -> SpeakerNamingSummary?
  {
    guard !transactionExecutor.isDurableWriteInFlight(transcript.id) else {
      throw RowWriteInFlight()
    }
    // Registered at admission and held until its publication or failure, so ordinary writes
    // admitted after it are refused and those admitted before it stay valid.
    transactionExecutor.reserveDurableWrite(transcript.id)
    return try await transactionExecutor.admit { [self] in
      defer { transactionExecutor.finishDurableWrite(transcript.id) }
      return await transactionExecutor.capture {
        try await performDurableWrite(transcript, naming: naming, didPublish: didPublish)
      }
    }.get()
  }

  /// #3973 C2: a row as its file holds it, read in History's command order, so a write admitted
  /// before this read has landed. Nil when there is no file; throws when it cannot be read.
  func durableRow(id: UUID) async throws -> Transcript? {
    try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { try await transactionExecutor.readRow(id: id) }
    }.get()
  }

  private func performDurableWrite(
    _ incoming: Transcript, naming: SpeakerNamingPass?,
    didPublish: (@MainActor (Transcript) -> Void)?
  )
    async throws -> SpeakerNamingSummary?
  {
    // #4013 r2 item 4: the user's speaker names are carried over from the row as it is NOW,
    // read when this command runs, so a rename admitted while the meeting was processing is
    // kept. The reconciled row is what is written and what is shown. A row History has not
    // loaded (a launch replay of #3973 C2) is read from its file inside this same command; a
    // file that cannot be read fails the write rather than writing over it.
    let existing: Transcript?
    if catalogSession != nil {
      existing = try await transactionExecutor.readHistoryRow(
        id: incoming.id, now: clock(), includePending: false)
    } else if let row = currentRow(id: incoming.id) {
      existing = row
    } else {
      existing = try await transactionExecutor.readRow(id: incoming.id)
    }
    let transcript = existing.map { incoming.reconcilingSpeakerNames(withCurrent: $0) } ?? incoming
    // Calculated from this exact reconciled row, released only once it is written.
    let pending = naming.map {
      PendingSpeakerNamingSummary(proposed: incoming, reconciled: transcript, pass: $0)
    }
    try await transactionExecutor.writeDurably(transcript)
    finishedTakePublications[transcript.id] = nil
    diskReconciler.noteWritten(transcript.id)
    if let existing = transcripts.firstIndex(where: { $0.id == transcript.id }) {
      recordPublishedVersion(transcript.id)
      transcripts[existing] = transcript
    } else {
      insertByDate(transcript)
    }
    expiry.startPulseIfNeeded()
    didPublish?(transcript)
    return pending?.committed(.written)
  }

  /// Applies deterministic corrections only to the exact meeting row that was saved.
  func applyMeetingWordCorrections(
    to base: Transcript, text: String, turns: [Turn],
    canWrite: @escaping @MainActor () -> Bool,
    workerCanWrite: (@Sendable () -> Bool)? = nil
  ) async throws -> Bool {
    guard base.isMeeting, let generation = base.meetingTranscriptGeneration,
      canWrite(), !Task.isCancelled, workerCanWrite?() != false,
      !transactionExecutor.isDurableWriteInFlight(base.id)
    else { return false }
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        guard canWrite(), !Task.isCancelled, workerCanWrite?() != false,
          let current = try await rowForCommand(base.id),
          current.meetingTranscriptGeneration == generation
        else { return false }
        let expectedDigest = try await Self.canonicalDigest(base)
        guard try await Self.canonicalDigest(current) == expectedDigest else { return false }
        guard canWrite(), !Task.isCancelled, workerCanWrite?() != false else { return false }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let workerGuard: @Sendable () -> Bool = {
          !cancelled.withLock { $0 } && (workerCanWrite?() != false)
        }
        return try await withTaskCancellationHandler {
          try await performConditionalReplacement(
            id: base.id, expectedRootIdentity: nil, canWrite: workerGuard
          ) { liveRow in
            guard liveRow.meetingTranscriptGeneration == generation,
              try Self.canonicalDigestSync(liveRow) == expectedDigest
            else { return nil }
            return liveRow.withMeetingWordCorrections(text, turns: turns)
          }
        } onCancel: {
          cancelled.withLock { $0 = true }
        }
      }
    }.get()
  }

  #if DEBUG
    /// Replaces `Date()` for Keep's press and execution times.
    @ObservationIgnored var clockForTesting: (@MainActor () -> Date)?
  #endif

  /// Save a row that must ALREADY be in History, reporting whether it was.
  ///
  /// #2772: an import's two writes are minutes apart, and History is reachable the whole
  /// time. Between them the user can delete the raw row. `saveAndShow` INSERTS an id it does
  /// not find, so the second write put the row back and rewrote its file, undoing an
  /// explicit deletion with nothing on screen to say so. Found by the cloud review of
  /// PR #2786.
  ///
  /// Update-only by CONSTRUCTION rather than by a tombstone the caller has to remember to
  /// check: this method has no insert branch, so no future caller can reach one.
  ///
  /// The in-memory list is the oracle, not the disk. `delete` and `deleteAll` empty both on
  /// this actor, and the list is what the user is looking at.
  @discardableResult
  func updateExistingRow(_ transcript: Transcript) async throws -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(transcript.id) else {
      throw RowWriteInFlight()
    }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        if transcript.isImported {
          await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
        }
        // #4075 S1: prepared when it runs. A cleaned update owns its text and provenance; the
        // speaker fields, title and source link preserve whatever concurrent commands left.
        guard (try await rowForCommand(transcript.id)) != nil else { return false }
        let written = try await performConditionalReplacement(
          id: transcript.id, expectedRootIdentity: nil
        ) { liveRow in
          var candidate = transcript.carryingSpeakerFields(from: liveRow)
          if liveRow.isImported {
            guard candidate.importAttemptID == liveRow.importAttemptID else { return nil }
            candidate =
              candidate
              .renamed(to: liveRow.customTitle ?? "")
              .withSource(bookmark: liveRow.sourceBookmark, fingerprint: liveRow.sourceFingerprint)
          }
          return candidate
        }
        if written, transcript.isImported {
          await retryPendingTimingInCommand(for: transcript.id)
        }
        return written
      }
    }.get()
  }

  /// Keep new in History. Compare the displayed version in the same queue that commits it.
  func keepHistoryPolish(_ candidate: HistoryPolishCandidate) async throws -> Bool {
    let id = candidate.base.id
    guard !transactionExecutor.isDurableWriteInFlight(id) else { throw RowWriteInFlight() }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        guard let current = try await rowForCommand(id), current.escapeRecoveredAt == nil,
          candidate.matches(current)
        else { return false }
        if let meetingID = current.meetingID {
          // The completed view can temporarily show the prior attempt while its replacement
          // publishes. Only the generation the meeting has committed can accept Keep new.
          guard let info = meetingPresenter.meetingInfo?(meetingID),
            info.generation == current.meetingTranscriptGeneration
          else { return false }
        }
        return try await performConditionalReplacement(id: id, expectedRootIdentity: nil) {
          liveRow in
          guard liveRow.escapeRecoveredAt == nil, candidate.matches(liveRow) else { return nil }
          return liveRow.keepingHistoryPolish(
            candidate.text, turns: candidate.turns, provider: candidate.provider,
            model: candidate.model, egOneSize: candidate.egOneSize)
        }
      }
    }.get()
  }

  /// The speaker-fields write (#2810 addendum §3 E), and the one future rename write (phase
  /// 4) will share it. Runs inside `replaceRowIfUnchanged`'s shared root lock so concurrent
  /// external renames or retranscription commits preserve unowned fields (#5044).
  @discardableResult
  func mergeSpeakerFields(
    id: UUID, analysis: TranscriptSpeakerAnalysis, turns: [Turn]?,
    explicitRename: (speakerId: String, name: String)? = nil
  ) async throws -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(id) else { throw RowWriteInFlight() }
    try Task.checkCancellation()
    let rename = explicitRename.map { RenamePair(speakerId: $0.speakerId, name: $0.name) }
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        if let rename {
          switch try await performExplicitSpeakerRename(id: id, rename: rename) {
          case .removed: return false
          case .notRenamable: throw RenameNotSupported()
          case .saved: return true
          }
        }
        guard (try await rowForCommand(id)) != nil else { return false }
        let written = try await performConditionalReplacement(id: id, expectedRootIdentity: nil) {
          liveRow in
          liveRow.mergingSpeakerFields(analysis: analysis, turns: turns)
        }
        if written { await retryPendingTimingInCommand(for: id) }
        return written
      }
    }.get()
  }

  /// Thrown by a rename of a row that is still listed but no longer has speakers to rename.
  struct RenameNotSupported: Error {}

  private enum ExplicitRenameStatus {
    case saved
    case removed
    case notRenamable
  }

  /// The one locked explicit-speaker rename shared by `mergeSpeakerFields` and `renameSpeaker`.
  private func performExplicitSpeakerRename(
    id: UUID, rename: RenamePair
  ) async throws -> ExplicitRenameStatus {
    guard (try await rowForCommand(id)) != nil else { return .removed }
    let notRenamable = OSAllocatedUnfairLock(initialState: false)
    let saved = try await performConditionalReplacement(id: id, expectedRootIdentity: nil) {
      liveRow in
      guard liveRow.turns != nil, let analysis = liveRow.speakerAnalysis else {
        notRenamable.withLock { $0 = true }
        return nil
      }
      return liveRow.mergingSpeakerFields(
        analysis: analysis, turns: liveRow.turns,
        explicitRename: (rename.speakerId, rename.name))
    }
    if notRenamable.withLock({ $0 }) { return .notRenamable }
    return saved ? .saved : .removed
  }

  /// A rename's speaker and name, as one Sendable value.
  private struct RenamePair: Sendable {
    let speakerId: String
    let name: String
  }

  /// Whether a row is in History right now. The import's "Saved to History" badge asks this
  /// live rather than remembering that a write once succeeded (#2772): a row can be deleted
  /// at any moment after either of the import's writes, and a remembered success then
  /// describes a file that is gone.
  func hasRow(id: UUID) -> Bool {
    currentRow(id: id) != nil
  }

  /// The CURRENT row, read fresh from `transcripts` at call time — never a snapshot (#2811,
  /// phase 4 of #2807). Mirrors `hasRow(id:)`'s own "the in-memory list is the oracle"
  /// contract: a caller about to carry another writer's speaker fields forward, or decide
  /// whether a rename/retry is eligible, must read this rather than trust a value it captured
  /// earlier.
  func currentRow(id: UUID) -> Transcript? {
    let live: Transcript?
    if let index = rowIndexCache, index.revision == transcriptsRevision {
      live = index.positions[id].map { transcripts[$0] }
    } else {
      live = transcripts.first { $0.id == id }
    }
    guard let catalogSession else { return live }
    _ = catalogSession.revision
    _ = expiry.expiryPulse
    guard !removedRowIDs.contains(id) else { return nil }
    let source = catalogSession.stableSourceRevision
    if let live, HistoryRowVisibility.isVisible(live, at: clock()),
      (source != nil && liveRowVersions[id] == source)
        || stillCurrent(id, proof: publishedImportProofs[id])
    {
      return live
    }
    // Reading the entry's row subscribes a view to this row's entry only (#4586 H2).
    let entry = detailCache.entry(id)
    guard let detail = entry.row, HistoryRowVisibility.isVisible(detail, at: clock()),
      (source != nil && entry.version == source) || stillCurrent(id, proof: entry.proof)
    else { return nil }
    return detail
  }

  private func stillCurrent(_ id: UUID, proof: [HistoryCatalog.SourceVersion]?) -> Bool {
    guard let proof, proof.contains(where: { !$0.fingerprint.isEmpty }) else { return false }
    return (try? readCatalogProof(id)) == proof
  }

  enum VerifiedRowLoadResult: Sendable {
    case loaded(HistoryTransactionExecutor.VerifiedHistoryRowWithTiming)
    case missing
    case changedOrUnreadable
  }

  func verifiedRowWithTiming(id: UUID) async
    -> HistoryTransactionExecutor.VerifiedHistoryRowWithTiming?
  {
    await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: true)
    guard !removedRowIDs.contains(id) else { return nil }
    if !(pendingTimingSettlements[id]?.isEmpty ?? true) {
      await retryPendingTimingSettlements(for: id)
      guard !removedRowIDs.contains(id) else { return nil }
    }
    return try? await transactionExecutor.readVerifiedHistoryRowWithTiming(id: id, now: clock())
  }

  func loadVerifiedRowWithTiming(id: UUID) async -> VerifiedRowLoadResult {
    await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: true)
    guard !removedRowIDs.contains(id) else { return .missing }
    if !(pendingTimingSettlements[id]?.isEmpty ?? true) {
      await retryPendingTimingSettlements(for: id)
      guard !removedRowIDs.contains(id) else { return .missing }
    }
    do {
      if let verified = try await transactionExecutor.readVerifiedHistoryRowWithTiming(
        id: id, now: clock())
      {
        return .loaded(verified)
      }
      return .missing
    } catch {
      return .changedOrUnreadable
    }
  }

  func checkRowAndTimingProof(
    id: UUID, versions: [HistoryCatalog.SourceVersion],
    timingProof: TranscriptTimingStore.FileProof
  ) -> HistoryTransactionExecutor.RowAndTimingProofStatus {
    guard !removedRowIDs.contains(id) else { return .deleted }
    return transactionExecutor.checkRowAndTimingProof(
      id: id, versions: versions, timingProof: timingProof)
  }

  func verifyRowAndTimingProof(
    id: UUID, versions: [HistoryCatalog.SourceVersion],
    timingProof: TranscriptTimingStore.FileProof
  ) -> Bool {
    guard !removedRowIDs.contains(id) else { return false }
    return transactionExecutor.verifyRowAndTimingProof(
      id: id, versions: versions, timingProof: timingProof)
  }

  /// Reads the live `.timings/<id>.json` file proof off-main so UI menus can detect external
  /// sidecar writes that did not modify the row JSON itself (#5044).
  func currentTimingFileProof(for id: UUID) async -> TranscriptTimingStore.FileProof {
    guard !removedRowIDs.contains(id) else { return .absent }
    return await transactionExecutor.timingFileProof(for: id)
  }

  /// Synchronous delivery entry points verify only the few source attributes of a single
  /// payload before using it. A miss remains a refusal, never an unsaved-live snapshot.
  func verifiedRowForDelivery(id: UUID, fetchIfNeeded: Bool = false) -> Transcript? {
    guard catalogSession != nil else { return currentRow(id: id) }
    guard !removedRowIDs.contains(id), let expected = try? readCatalogProof(id),
      expected.contains(where: { !$0.fingerprint.isEmpty })
    else { return nil }
    let entry = detailCache.entry(id)
    if entry.proof == expected, let row = entry.row,
      HistoryRowVisibility.isVisible(row, at: clock())
    {
      return row
    }
    guard fetchIfNeeded else { return nil }
    return try? readSavedHistoryRow(id, clock())
  }

  /// The row's speaker names, with a name that is still being saved in place of the old one: Copy
  /// pressed right after typing it has it (#5655), as on Transcribe a File's Done step.
  func speakerNamesForDelivery(_ row: Transcript) -> [String: String] {
    var names = row.speakerNames ?? [:]
    for (speaker, sent) in namesOnTheWay where speaker.rowID == row.id {
      names[speaker.id] = sent.name
    }
    return names
  }

  private struct RowSpeaker: Hashable {
    let rowID: UUID
    let id: String
  }

  /// The write's answer takes a name away again, whether it landed or failed.
  @ObservationIgnored private var namesOnTheWay: [RowSpeaker: (name: String, request: UUID)] = [:]

  /// Renames a speaker id across every turn showing it, for a row History renders directly
  /// (#2811, phase 4 of #2807) — the History-side twin of `FileImportCoordinator
  /// .renameSpeaker`, both ordinary, symmetric callers of `mergeSpeakerFields` above. Re-reads
  /// the row's CURRENT analysis and turns TOGETHER, atomically, immediately before writing —
  /// never a value captured when a popover opened (§3 Design correction 2).
  ///
  /// `isMeeting` is the kind of the row the caller rendered (#3972 R19): a meeting row's rename
  /// emits no file-import telemetry. It comes from the caller because the row may already be
  /// gone when a late callback arrives, and a missing row has no kind to read.
  func renameSpeaker(id transcriptID: UUID, speakerId: String, name: String, isMeeting: Bool)
    async -> RenameFailure?
  {
    let emitRenameTelemetry: (TelemetryService.FileImportRenameOutcome) -> Void =
      isMeeting ? { _ in } : self.emitRenameTelemetry
    // #3972 C4a: refused at admission while a durable meeting write to this row is queued.
    guard !transactionExecutor.isDurableWriteInFlight(transcriptID), !Task.isCancelled else {
      emitRenameTelemetry(.failed)
      return RenameFailure(
        message: RenameFailure.couldNotSaveName,
        currentName: currentRow(id: transcriptID)?.speakerNames?[speakerId])
    }
    // #4075 S1: the row's analysis and turns are resolved when the command runs, so the
    // rename changes the named speaker only, on whatever earlier commands left.
    let rename = RenamePair(speakerId: speakerId, name: name)
    let speaker = RowSpeaker(rowID: transcriptID, id: speakerId)
    let request = UUID()
    namesOnTheWay[speaker] = (name, request)
    defer { if namesOnTheWay[speaker]?.request == request { namesOnTheWay[speaker] = nil } }
    let outcome = await transactionExecutor.admit { [self] () async -> RenameOutcome in
      do {
        switch try await performExplicitSpeakerRename(id: transcriptID, rename: rename) {
        case .removed: return .removed
        case .notRenamable: return .notRenamable
        case .saved: return .saved
        }
      } catch {
        return .failed
      }
    }
    switch outcome {
    case .saved:
      emitRenameTelemetry(.saved)
      return nil
    case .removed:
      emitRenameTelemetry(.failed)
      return RenameFailure(message: RenameFailure.recordingRemoved, currentName: nil)
    case .notRenamable:
      emitRenameTelemetry(.failed)
      return RenameFailure(message: RenameFailure.couldNotSaveName, currentName: nil)
    case .failed:
      emitRenameTelemetry(.failed)
      // The name as History holds it now, not as it was before the wait.
      return RenameFailure(
        message: RenameFailure.couldNotSaveName,
        currentName: currentRow(id: transcriptID)?.speakerNames?[speakerId])
    }
  }

  private enum RenameOutcome: Sendable { case saved, removed, notRenamable, failed }

  /// The rename popover closed on Escape or a blank name (plan §3d). Telemetry only.
  func noteRenameCancelled() {
    emitRenameTelemetry(.cancelled)
  }

  /// `noteRenameCancelled()` for a row History rendered: nothing for a meeting row (#3972
  /// R19). `isMeeting` comes from the caller, as in `renameSpeaker`.
  func noteRenameCancelled(isMeeting: Bool) {
    guard !isMeeting else { return }
    noteRenameCancelled()
  }

  /// History's detail view just drew a turn view for `id` (#2811 §3e). Reported once per
  /// document per launch; re-selecting the same row is not a new fact. Never for a meeting
  /// row (#3972 R19); `isMeeting` comes from the caller, as in `renameSpeaker`.
  func noteTurnsDisplayed(id: UUID, isMeeting: Bool) {
    guard !isMeeting else { return }
    guard displayedTurnIDs.insert(id).inserted else { return }
    emitTurnsDisplayedTelemetry()
  }

  /// The rows that name this meeting (normally one; an orphan's when its record is gone).
  func rowIDs(ofMeeting meetingID: UUID) -> [UUID] {
    transcripts.filter { $0.meetingID == meetingID }.map(\.id)
  }

  func savedRowIDs(ofMeeting meetingID: UUID) async throws -> [UUID] {
    guard catalogSession != nil else { return rowIDs(ofMeeting: meetingID) }
    return try await transactionExecutor.savedRowIDs(ofMeeting: meetingID, now: clock())
  }

  #if DEBUG
    func savedHistoryForDiagnostics() async throws -> [Transcript] {
      guard catalogSession != nil else { return visibleTranscripts }
      return try await transactionExecutor.readSavedHistory(now: clock())
    }

    func savedRowForDiagnostics(id: UUID) async throws -> Transcript? {
      try await rowForCommand(id)
    }
  #endif

  func loadCatalogOrphan(_ meetingID: UUID) async -> UUID? {
    guard let catalogSession,
      let summary = try? await catalogSession.summary(for: .init(tab: .meetings, id: meetingID)),
      let rowID = summary.rowID, let row = await loadCatalogDetail(rowID),
      row.meetingID == meetingID, historyMeetingRecord(meetingID) == nil
    else { return nil }
    return rowID
  }

  /// History's delete of one listed item. A meeting goes to EnviousMeet, the deletion
  /// authority of its row and its files (#3972 R12); the selection moves to the item beside it
  /// at once, because the meeting leaves the list only when EnviousMeet has removed it.
  func delete(_ item: HistoryListItem) async {
    switch item {
    case .transcript(let row):
      await delete(row)
    case .meeting(let meeting):
      if let deleteMeeting {
        if await !deleteMeeting(meeting.meetingID) { reportActionFailure(.delete) }
      } else if let row = meeting.row {
        await removeRowAnnouncing(row.id)
      }
    case .catalog:
      if await deleteHistoryItem(id: item.id, kind: .textAndRecordings) == .failed {
        reportActionFailure(.delete)
      }
    }
  }

  /// A History action that failed and the user has not dismissed yet (#4075 G10). The History
  /// window shows it; before, each failure only wrote a log line and a press looked ignored.
  enum ActionFailure: Equatable {
    case delete, keep, deleteAll
  }

  private(set) var actionFailure: ActionFailure?

  /// The History window's alert was dismissed.
  func dismissActionFailure() { actionFailure = nil }

  /// A History action owned elsewhere failed: a meeting's delete, run by EnviousMeet (#4079).
  func reportActionFailure(_ failure: ActionFailure) { actionFailure = failure }

  func delete(_ transcript: Transcript) async {
    // A meeting goes to EnviousMeet before any History command is admitted; its own History
    // removal joins the queue from there, so the queue is never held across that orchestration.
    if let meetingID = transcript.meetingID, let deleteMeeting {
      if await !deleteMeeting(meetingID) { reportActionFailure(.delete) }
      return
    }
    await removeRowAnnouncing(transcript.id)
  }

  // MARK: - History commands (#3147 PR2)

  /// Whether History may store a text preference on `row`: a permanent, visible dictation.
  /// Imports, meetings and held Escape-recovery rows have no preference.
  private func acceptsHistoryPreference(_ row: Transcript) -> Bool {
    !row.isImported && !row.isMeeting && row.escapeRecoveredAt == nil
      && HistoryRowVisibility.isVisible(row, at: clock())
  }

  /// Sets which text History shows and delivers for dictation `rowID` (Restore original text,
  /// Use polished text). One queued command that reads the row when it runs and changes only
  /// the preference. Nil when the row is gone or takes no preference; an unchanged preference
  /// writes nothing and still returns its change.
  func setHistoryPreferredVersion(
    _ version: Transcript.PreferredVersion?, for rowID: UUID
  ) async throws -> HistoryPreferenceChange? {
    guard !transactionExecutor.isDurableWriteInFlight(rowID) else { throw RowWriteInFlight() }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> HistoryPreferenceChange? in
        guard let current = try await rowForCommand(rowID), acceptsHistoryPreference(current) else {
          return nil
        }
        let change = HistoryPreferenceChange(
          rowID: rowID, before: current.preferredVersion, after: version)
        guard change.before != version else { return change }
        let atNow = clock()
        let saved = try await performConditionalReplacement(id: rowID, expectedRootIdentity: nil) {
          liveRow in
          guard !liveRow.isImported, !liveRow.isMeeting, liveRow.escapeRecoveredAt == nil,
            HistoryRowVisibility.isVisible(liveRow, at: atNow)
          else { return nil }
          return liveRow.preferring(version)
        }
        guard saved else { return nil }
        return change
      }
    }.get()
  }

  /// Puts back what `change` replaced, only while the row still holds `change.after`: a later
  /// different choice is never overwritten. False when nothing was put back.
  func undoHistoryPreference(_ change: HistoryPreferenceChange) async throws -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(change.rowID) else {
      throw RowWriteInFlight()
    }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> Bool in
        guard let current = try await rowForCommand(change.rowID),
          acceptsHistoryPreference(current),
          current.preferredVersion == change.after
        else { return false }
        guard change.before != change.after else { return true }
        let atNow = clock()
        return try await performConditionalReplacement(id: change.rowID, expectedRootIdentity: nil)
        {
          liveRow in
          guard !liveRow.isImported, !liveRow.isMeeting, liveRow.escapeRecoveredAt == nil,
            HistoryRowVisibility.isVisible(liveRow, at: atNow),
            liveRow.preferredVersion == change.after
          else { return nil }
          return liveRow.preferring(change.before)
        }
      }
    }.get()
  }

  /// One History deletion with what its owner actually did (#3147 selection mode). A meeting,
  /// or a row that belongs to one, goes to EnviousMeet outside any History command; a dictation
  /// or import is one queued command. Failures are returned, not reported here.
  func deleteHistoryItem(id: HistoryItemID, kind: HistoryDeleteKind) async
    -> HistoryDeleteOutcome
  {
    switch id {
    case .meeting(let meetingID):
      return await deleteMeetingItem(meetingID, kind: kind)
    case .transcript(let rowID):
      let row = await loadCatalogDetail(rowID)
      if let meetingID = row?.meetingID {
        return await deleteMeetingItem(meetingID, kind: kind)
      }
      switch kind {
      case .textAndRecordings: return await removeRowReporting(rowID)
      case .recordingsOnly: return await deleteRecordingReporting(rowID)
      }
    }
  }

  private func deleteMeetingItem(_ meetingID: UUID, kind: HistoryDeleteKind) async
    -> HistoryDeleteOutcome
  {
    switch kind {
    case .textAndRecordings:
      if let deleteMeeting { return await deleteMeeting(meetingID) ? .removed : .failed }
      // Unwired (tests): the meeting's rows go the ordinary way.
      let rowIDs = transcripts.filter { $0.meetingID == meetingID }.map(\.id)
      guard !rowIDs.isEmpty else { return .alreadyAbsent }
      var outcome = HistoryDeleteOutcome.alreadyAbsent
      for rowID in rowIDs {
        switch await removeRowReporting(rowID) {
        case .failed: outcome = .failed
        case .removed where outcome != .failed: outcome = .removed
        default: break
        }
      }
      return outcome
    case .recordingsOnly:
      guard let deleteMeetingAudio else { return .failed }
      return await deleteMeetingAudio(meetingID)
    }
  }

  /// The removal command with its announcement, returning its outcome instead of reporting it.
  private func removeRowReporting(_ id: UUID) async -> HistoryDeleteOutcome {
    guard !Task.isCancelled else { return .failed }
    let hold = await preflightSilenceForRowDeletion(id)
    if recordings?.arbiter != nil, hold == nil { return .failed }
    defer { hold?.release() }
    return await transactionExecutor.admit { [self] in
      await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
      do {
        let result = try await performRemovalWithCleanup(id)
        if result.removal == .removed { onRowDeleted?(id) }
        // Text gone but its recording left behind is not done: the item stays selected and a
        // retry finishes the cleanup (Codex r3).
        if result.recordingCleanupFailed { return .failed }
        return result.removal == .removed ? .removed : .alreadyAbsent
      } catch {
        return .failed
      }
    }
  }

  /// Delete recordings only for one row: a dictation's recording goes and its text stays. An
  /// import has no recording to delete; a dictation without one is already absent.
  private func deleteRecordingReporting(_ rowID: UUID) async -> HistoryDeleteOutcome {
    guard let recordings else { return .skipped }
    guard !Task.isCancelled else { return .failed }
    let hold = await recordings.beginDeletionSilencePreflight(rowID: rowID)
    if recordings.arbiter != nil, hold == nil {
      recordings.changes.changed(rowID)
      return .failed
    }
    defer { hold?.release() }
    return await transactionExecutor.admit { [self] in
      let row: Transcript
      do {
        guard let current = try await rowForCommand(rowID) else { return .alreadyAbsent }
        row = current
      } catch {
        return .failed
      }
      guard !row.isImported, !row.isMeeting else { return .skipped }
      guard await recordings.hasRecordingOrPendingInCommand(rowID: rowID) else {
        return .alreadyAbsent
      }
      do {
        try await recordings.deleteRecordingInCommand(rowID: rowID, reason: .deleted)
        return .removed
      } catch {
        return .failed
      }
    }
  }

  // MARK: - Imported transcripts (#3147 PR3)

  /// The import background speaker write: `mergeSpeakerFields` for a document whose import
  /// attempt is `expectedAttemptID`, refused (false) when the row's text has since been
  /// replaced by Transcribe again with, or the row is not an import.
  @discardableResult
  func mergeImportedSpeakerFields(
    id: UUID, expectedAttemptID: UUID?, analysis: TranscriptSpeakerAnalysis, turns: [Turn]?
  ) async throws -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(id) else { throw RowWriteInFlight() }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> Bool in
        guard let existing = try await rowForCommand(id), existing.isImported,
          existing.importAttemptID == expectedAttemptID
        else { return false }
        let written = try await performConditionalReplacement(id: id, expectedRootIdentity: nil) {
          liveRow in
          guard liveRow.isImported, liveRow.importAttemptID == expectedAttemptID else { return nil }
          return liveRow.mergingSpeakerFields(analysis: analysis, turns: turns)
        }
        if written { await retryPendingTimingInCommand(for: id) }
        return written
      }
    }.get()
  }

  /// Links import `rowID` to `bookmark` (Locate original, or a refreshed stale bookmark), only
  /// while the row still holds `expected`. A known fingerprint is never erased or replaced
  /// through the legacy route: `fingerprint` must equal the stored one when one is stored.
  /// A row without one (legacy) takes `fingerprint` only with `confirmedLegacy`.
  @discardableResult
  func setImportedSource(
    bookmark: Data, fingerprint: String?, for rowID: UUID, expected: ImportedSourceReference,
    confirmedLegacy: Bool
  ) async throws -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(rowID) else { throw RowWriteInFlight() }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> Bool in
        guard let current = try await rowForCommand(rowID), current.isImported,
          ImportedSourceReference(current) == expected
        else { return false }
        if let stored = current.sourceFingerprint {
          guard fingerprint == stored else { return false }
        } else {
          guard confirmedLegacy else { return false }
        }
        onImportedContentWillChange?(rowID)
        let written = try await performConditionalReplacement(id: rowID, expectedRootIdentity: nil)
        {
          liveRow in
          guard liveRow.isImported, ImportedSourceReference(liveRow) == expected else { return nil }
          if let stored = liveRow.sourceFingerprint {
            guard fingerprint == stored else { return nil }
          } else {
            guard confirmedLegacy else { return nil }
          }
          return liveRow.withSource(
            bookmark: bookmark, fingerprint: fingerprint ?? liveRow.sourceFingerprint)
        }
        if written { await retryPendingTimingInCommand(for: rowID) }
        return written
      }
    }.get()
  }

  /// The newest replacement ticket per row; a commit with any other ticket is stale.
  @ObservationIgnored private let replacementTickets = OSAllocatedUnfairLock<[UUID: UUID]>(
    initialState: [:])

  private func replacementTicket(for rowID: UUID) -> UUID? {
    replacementTickets.withLock { $0[rowID] }
  }

  private func setReplacementTicket(_ ticket: UUID?, for rowID: UUID) {
    replacementTickets.withLock { $0[rowID] = ticket }
  }

  /// Starts Transcribe again with for import `rowID` (after the user confirmed): records the
  /// row's current state so the commit can refuse if anything changed. Nil when the row is
  /// gone or not an import. A newer ticket for the same row makes an older one stale.
  func beginImportedReplacement(for rowID: UUID) async throws -> ImportedReplacementTicket? {
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> ImportedReplacementTicket? in
        guard let current = try await rowForCommand(rowID), current.isImported else { return nil }
        // Reserved before the digest (Codex PR3 r2): a Cancel while it is computed wins.
        let requestID = UUID()
        setReplacementTicket(requestID, for: rowID)
        let digest = try await rowDigest(current)
        guard replacementTicket(for: rowID) == requestID else { return nil }
        return ImportedReplacementTicket(
          rowID: rowID, requestID: requestID, attemptID: UUID(), expectedRowDigest: digest,
          source: ImportedSourceReference(current))
      }
    }.get()
  }

  /// Replaces import `ticket.rowID`'s content with `result` (a fresh transcription of the same
  /// file) in one write, keeping its id, date, file name, source link and preference, and
  /// minting `ticket.attemptID`. False when the ticket is stale, the row is gone, or its stored
  /// state or source changed since the ticket. Stops the row's players first.
  @discardableResult
  func commitImportedReplacement(
    _ result: Transcript, timingSidecar: TranscriptTimingSidecar? = nil,
    ticket: ImportedReplacementTicket
  )
    async throws -> Bool
  {
    guard !transactionExecutor.isDurableWriteInFlight(ticket.rowID) else {
      throw RowWriteInFlight()
    }
    try Task.checkCancellation()
    return try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture { () async throws -> Bool in
        await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
        guard replacementTicket(for: ticket.rowID) == ticket.requestID,
          let current = try await rowForCommand(ticket.rowID), current.isImported,
          ImportedSourceReference(current) == ticket.source
        else { return false }
        let digest = try await rowDigest(current)
        // Checked again after the digest's await: a Cancel during it wins (Codex PR3 r2).
        guard digest == ticket.expectedRowDigest,
          replacementTicket(for: ticket.rowID) == ticket.requestID
        else { return false }
        let boundSidecar = timingSidecar?.withAttemptID(ticket.attemptID)
        let hasTracked = !(pendingTimingSettlements[ticket.rowID]?.isEmpty ?? true)
        let hasOnDisk =
          hasTracked
          ? true : await transactionExecutor.hasAnyRowTimingFile(for: ticket.rowID)
        guard replacementTicket(for: ticket.rowID) == ticket.requestID else { return false }
        let shouldJournalBeforeWrite = boundSidecar != nil || hasTracked || hasOnDisk
        let journalRecord = TranscriptTimingStore.PendingTimingRecord(
          rowID: ticket.rowID, expectedAttemptID: ticket.attemptID, sidecar: boundSidecar)
        let admittedRootIdentity = transactionExecutor.transcriptRootIdentity()
        var inFlightLock: TranscriptTimingStore.InFlightJournalLock?
        if shouldJournalBeforeWrite {
          inFlightLock = await transactionExecutor.acquireInFlightJournalLock(
            for: ticket.rowID, expectedAttemptID: ticket.attemptID,
            expectedRootIdentity: admittedRootIdentity)
          if inFlightLock != nil || admittedRootIdentity == nil {
            try? await transactionExecutor.savePendingTiming(
              journalRecord,
              expectedRootIdentity: inFlightLock?.rootIdentity ?? admittedRootIdentity)
          }
        } else {
          inFlightLock = nil
        }
        let journalRootIdentity = inFlightLock?.rootIdentity ?? admittedRootIdentity
        guard replacementTicket(for: ticket.rowID) == ticket.requestID else {
          if shouldJournalBeforeWrite {
            _ = await transactionExecutor.clearPendingTiming(
              for: ticket.rowID, expectedAttemptID: ticket.attemptID, skipIfInFlight: false)
          }
          await transactionExecutor.releaseInFlightJournalLock(
            inFlightLock, for: ticket.rowID, expectedAttemptID: ticket.attemptID)
          return false
        }
        onImportedContentWillChange?(ticket.rowID)
        let expectedSource = ticket.source
        let expectedDigest = ticket.expectedRowDigest
        let attemptID = ticket.attemptID
        let ticketsLock = replacementTickets
        let lockedRowID = ticket.rowID
        let lockedRequestID = ticket.requestID
        let isTicketValid: @Sendable () -> Bool = {
          ticketsLock.withLock { $0[lockedRowID] == lockedRequestID }
        }
        let buildReplacement: @Sendable (Transcript) throws -> Transcript? = { liveRow in
          guard liveRow.isImported,
            ImportedSourceReference(liveRow) == expectedSource,
            try Self.canonicalDigestSync(liveRow.renamed(to: "")) == expectedDigest
          else { return nil }
          return liveRow.replacingImportedContent(from: result, attemptID: attemptID)
        }
        let written: Bool
        do {
          written = try await performConditionalReplacement(
            id: ticket.rowID,
            expectedRootIdentity: journalRootIdentity,
            canWrite: isTicketValid,
            transform: buildReplacement)
        } catch {
          if shouldJournalBeforeWrite {
            _ = await transactionExecutor.clearPendingTiming(
              for: ticket.rowID, expectedAttemptID: ticket.attemptID, skipIfInFlight: false)
          }
          await transactionExecutor.releaseInFlightJournalLock(
            inFlightLock, for: ticket.rowID, expectedAttemptID: ticket.attemptID)
          inFlightLock = nil
          if shouldJournalBeforeWrite && TranscriptTimingStore.isOutOfSpaceError(error) {
            written = try await performConditionalReplacement(
              id: ticket.rowID,
              expectedRootIdentity: journalRootIdentity,
              canWrite: isTicketValid,
              transform: buildReplacement)
          } else {
            throw error
          }
        }
        guard written else {
          if shouldJournalBeforeWrite {
            _ = await transactionExecutor.clearPendingTiming(
              for: ticket.rowID, expectedAttemptID: ticket.attemptID, skipIfInFlight: false)
          }
          await transactionExecutor.releaseInFlightJournalLock(
            inFlightLock, for: ticket.rowID, expectedAttemptID: ticket.attemptID)
          return false
        }
        do {
          _ = try await transactionExecutor.settleTiming(
            boundSidecar, forRowID: ticket.rowID,
            expectedAttemptID: ticket.attemptID, durable: true)
          removePendingTiming(for: ticket.rowID, expectedAttemptID: ticket.attemptID)
          _ = await transactionExecutor.clearPendingTiming(
            for: ticket.rowID, expectedAttemptID: ticket.attemptID, skipIfInFlight: false)
          markTimingSettled(for: ticket.rowID)
          await retryAllPendingTimingsInCommand()
        } catch {
          upsertPendingTiming(
            PendingImportTiming(sidecar: boundSidecar, expectedAttemptID: ticket.attemptID),
            for: ticket.rowID, overwriteExistingAttempt: true)
          try? await transactionExecutor.savePendingTiming(
            journalRecord, expectedRootIdentity: journalRootIdentity)
          Task {
            await AppLogger.shared.log(
              "timing sidecar replace failed id=\(ticket.rowID) error=\(type(of: error))",
              level: .info, category: "TranscriptCoordinator")
          }
        }
        await transactionExecutor.releaseInFlightJournalLock(
          inFlightLock, for: ticket.rowID, expectedAttemptID: ticket.attemptID)
        setReplacementTicket(nil, for: ticket.rowID)
        return true
      }
    }.get()
  }

  /// Makes any outstanding replacement ticket for `rowID` stale (Cancel, deletion).
  func invalidateImportedReplacement(for rowID: UUID) {
    setReplacementTicket(nil, for: rowID)
  }

  /// Called inside the command, before an import's content or source changes or the row is
  /// removed, so its players stop first (wired to the playback arbiter). Nil in tests.
  @ObservationIgnored var onImportedContentWillChange: (@MainActor (UUID) -> Void)?

  /// A canonical digest of a stored row, the base a replacement ticket compares against. The
  /// title is left out (#4611): a rename during Transcribe again with is independent of the
  /// content, and the commit keeps the current title. Every other change still refuses it.
  private func rowDigest(_ row: Transcript) async throws -> String {
    #if DEBUG
      await rowDigestWillRunForTesting?()
    #endif
    return try await Self.canonicalDigest(row.renamed(to: ""))
  }

  /// Renames import `id` (#4611): trimmed, capped at 120 characters, and an empty title goes
  /// back to the file name. False when a meeting's durable write holds the row, the row is
  /// gone or is not an import, or the save fails. No telemetry: titles stay on the Mac.
  @discardableResult
  func renameTitle(id: UUID, title: String) async -> Bool {
    guard !transactionExecutor.isDurableWriteInFlight(id), !Task.isCancelled else { return false }
    return await transactionExecutor.admit { [self] () async -> Bool in
      do {
        guard (try await rowForCommand(id))?.isImported == true else { return false }
        return try await performConditionalReplacement(id: id, expectedRootIdentity: nil) {
          liveRow in
          guard liveRow.isImported else { return nil }
          return liveRow.renamed(to: title)
        }
      } catch {
        return false
      }
    }
  }

  #if DEBUG
    /// Holds a replacement's digest step so a test can cancel during it.
    @ObservationIgnored var rowDigestWillRunForTesting: (@MainActor () async -> Void)?
  #endif

  private nonisolated static func canonicalDigestSync(_ row: Transcript) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let data = try encoder.encode(row)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// Its encoded JSON with sorted keys, hashed off the main actor.
  private static func canonicalDigest(_ row: Transcript) async throws -> String {
    try await Task.detached(priority: .userInitiated) {
      try canonicalDigestSync(row)
    }.value
  }

  private func preflightSilenceForRowDeletion(_ id: UUID) async
    -> PlaybackArbiter.DeletionHoldToken?
  {
    await recordings?.beginRowDeletionSilencePreflight(rowID: id)
  }

  /// One removal command with its announcement. A row already absent from History and from
  /// both folders is a no-op: nothing is published and nothing is announced.
  private func removeRowAnnouncing(_ id: UUID) async {
    guard !Task.isCancelled else { return }
    let hold = await preflightSilenceForRowDeletion(id)
    if recordings?.arbiter != nil, hold == nil {
      reportDeleteFailure(DictationRecordings.SilenceTimeoutError())
      return
    }
    defer { hold?.release() }
    // #4075 S1: the announcement and the failure are handled inside the command, before the
    // next command prepares, so a queued re-insertion cannot run ahead of them.
    await transactionExecutor.admit { [self] in
      await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
      do {
        if try await performRemoval(id) == .removed { onRowDeleted?(id) }
      } catch {
        reportDeleteFailure(error)
      }
    }
  }

  private func reportDeleteFailure(_ error: any Error) {
    actionFailure = .delete
    Task {
      await AppLogger.shared.log(
        "Failed to delete transcript: \(error)",
        level: .info, category: "TranscriptCoordinator"
      )
    }
  }

  /// Text for a Copy or Paste started from History, or `nil` if the row is no
  /// longer being offered (#2087).
  ///
  /// A view holds the row it was RENDERED with, which is a snapshot. For an
  /// ordinary dictation that is harmless. For a held recovery it is not: the
  /// offer can lapse between the row appearing and the button being pressed, and
  /// pasting from the snapshot would hand back text the user was told had gone —
  /// the one thing the 24-hour promise says will not happen.
  ///
  /// Re-reads by id rather than trusting the caller's copy, so a row deleted in
  /// another pane is also refused. Inert, not merely harmless.
  /// The live, verified History row for an action on a card drawn from catalog display data
  /// (#4609): read from disk when no payload is cached, so an older card never needs a hydrated
  /// detail. Nil when the row is gone, changed out from under History, or not visible.
  func liveHistoryRow(id: UUID) -> Transcript? {
    guard let row = verifiedRowForDelivery(id: id, fetchIfNeeded: true),
      HistoryRowVisibility.isVisible(row, at: clock())
    else { return nil }
    return row
  }

  /// The text a dictation card delivers (#4609, Codex grounded r1 finding 1): one verified
  /// on-demand read with the same visibility and preferred-text rules as `textForDelivery`, and
  /// no second cache-only lookup. Without a catalog session it is `textForDelivery` of the row.
  func dictationTextForDelivery(id: UUID) -> String? {
    guard catalogSession != nil else { return currentRow(id: id).flatMap { textForDelivery($0) } }
    guard !removedRowIDs.contains(id), let current = liveHistoryRow(id: id) else { return nil }
    return current.historyText
  }

  func textForDelivery(_ transcript: Transcript) -> String? {
    if transcript.isMeeting {
      // #3972 R19: read again by id, and only the visible turns; nil when the row is gone,
      // its meeting facts are unknown, or every line is hidden.
      guard let current = verifiedRowForDelivery(id: transcript.id) else { return nil }
      return MeetingHistoryPresentation.deliveryText(
        current, projection: meetingPresenter.meetingProjection(of: current), timesOn: false)
    }
    // #4075 R5: the row as it is now, never the caller's copy. History Paste reads this after
    // hiding the app, and an import's cleanup or a deletion can land in that wait.
    if let current = verifiedRowForDelivery(id: transcript.id) {
      // #3147 §3.4: History delivers the row's preferred text (original or polished).
      return HistoryRowVisibility.isVisible(current, at: Date()) ? current.historyText : nil
    }
    // Not in History. A held recovery that is gone has lapsed, and a row History held and
    // removed was deleted: both are refused. A dictation History never held (the live pane's
    // copy when its save failed) keeps the text it showed.
    guard catalogSession == nil, transcript.escapeRecoveredAt == nil,
      !removedRowIDs.contains(transcript.id)
    else {
      return nil
    }
    return transcript.displayText
  }

  /// Rows History held and then removed this session (#4075 R5), so delivery refuses a copy of
  /// one instead of treating it like a dictation History never held.
  private var removedRowIDs: Set<UUID> = []

  /// The newest dictation the menu bar and the Paste/Copy Last Dictation shortcuts may offer
  /// again (#3106), or nil when there is none.
  ///
  /// Read from every visible row, NOT a History tab's list: those shortcuts work from any app, so
  /// what History's own filter or search happens to show must not decide which text they reuse.
  /// Returns the full `displayText`; the menu shortens it for display.
  ///
  /// A SNAPSHOT for rendering. Acting on it goes through `lastDictationTextForReuse(id:)`,
  /// which reads the row again at that moment.
  func lastPasteableDictation() -> (id: UUID, text: String)? {
    let now = Date()
    let newest = transcripts.first { Self.isReusableDictation($0, at: now) }
      .flatMap { verifiedRowForDelivery(id: $0.id) }
    let saved =
      catalogSession?.status == .ready
      ? catalogSession?.latestDictation.flatMap { verifiedRowForDelivery(id: $0) } : nil
    let row = [newest, saved].compactMap { $0 }.filter { Self.isReusableDictation($0, at: now) }
      .max { $0.createdAt < $1.createdAt }
    guard let row else {
      return nil
    }
    #if DEBUG
      if Self.reuseInputFault == .dropNextSampledRow {
        Self.reuseInputFault = nil
        Self.droppedReuseRowID = row.id
      }
    #endif
    return (row.id, row.displayText)
  }

  /// The text to reuse for row `id`, read fresh at call time, or nil if that row may no longer
  /// be reused (#3106): deleted, expired, or no longer eligible.
  ///
  /// Deliberately separate from `textForDelivery(_:)`, which serves History's own buttons and
  /// must keep offering imported and held rows there. Reuse is narrower: only a dictation the
  /// user actually made and received.
  func lastDictationTextForReuse(id: UUID) -> String? {
    var row = verifiedRowForDelivery(id: id)
    #if DEBUG
      // The sampled row, gone from the rows this ONE read sees: the same read a deletion after
      // the menu rendered would meet.
      if let dropped = Self.droppedReuseRowID, dropped == id {
        Self.droppedReuseRowID = nil
        row = nil
      }
    #endif
    guard let row,
      Self.isReusableDictation(row, at: Date())
    else { return nil }
    return row.displayText
  }

  /// One eligibility rule for both queries above, applied at the time of each read, so the two
  /// cannot disagree about the same row in the same state. The row can still change between the
  /// menu's read and the action's: an edit or deletion in between is meant to make the action
  /// refuse it.
  ///
  /// - Imported rows are files put through Transcribe a File, not something the user said.
  /// - Held rows (`escapeRecoveredAt`) are cancelled takes that were never delivered; offering
  ///   one here would paste words the user chose to throw away.
  /// - Whitespace-only text would paste nothing visible. Checked, never trimmed: the text that
  ///   is reused is exactly the text that was delivered.
  static func isReusableDictation(_ row: Transcript, at now: Date) -> Bool {
    HistoryRowVisibility.isVisible(row, at: now)
      && !isImportedForReuse(row)
      // #3972 R5: a meeting is never the last dictation to paste again.
      && !row.isMeeting
      && row.escapeRecoveredAt == nil
      && !row.displayText.allSatisfy(\.isWhitespace)
  }

  private static func isImportedForReuse(_ row: Transcript) -> Bool {
    #if DEBUG
      if reuseInputFault == .importedOnly { return true }
    #endif
    return row.isImported
  }

  #if DEBUG
    /// #3106 Live UAT input seams, armed ONLY through `DebugFaultEndpoint` (a DEBUG build launched
    /// with `EW_FAULT_INJECTION=1`). They fault the INPUT to the real eligibility check and the
    /// real read-by-id, never the outcome, and never touch stored History.
    enum ReuseInputFault: Equatable {
      /// Every row reads as imported to the eligibility check: History with only imported rows.
      case importedOnly
      /// One-shot: the next row the menu (or a chord) samples is missing from the next read of
      /// that id, as if it were deleted after the menu rendered.
      case dropNextSampledRow
    }
    static var reuseInputFault: ReuseInputFault?
    private(set) static var droppedReuseRowID: UUID?

    static func clearReuseInputFault() {
      reuseInputFault = nil
      droppedReuseRowID = nil
    }
  #endif

  /// Everything the pill needs to restore a held row, or nil if it may not be
  /// restored (#2087).
  ///
  /// ONE authority rather than three lookups at the call site, because the
  /// refusal must be indivisible: text, age and join key have to describe the
  /// SAME row at the SAME instant, and a caller that fetched them separately
  /// could paste text while reporting a different row's age — or, worse, paste a
  /// row that lapsed between the second lookup and the third.
  ///
  /// Refuses on the same rule `textForDelivery` uses, and for the same reason: a
  /// recovery can lapse between the pill appearing and the press, and pasting a
  /// snapshot would hand back text the user was told had gone.
  func restorableHeldRow(id: UUID) -> (text: String, stampedAt: Date, takeID: String?)? {
    let now = Date()
    guard
      let row = verifiedRowForDelivery(id: id, fetchIfNeeded: true),
      let stampedAt = row.escapeRecoveredAt,
      HistoryRowVisibility.isVisible(row, at: now)
    else { return nil }
    return (row.displayText, stampedAt, row.escapeRecoveryTakeID)
  }

  /// Make a held recovery permanent (#2087).
  ///
  /// Inert, not merely harmless, when the row is no longer offerable: the store
  /// revalidates and silently ignores a row that expired between render and
  /// click, so a Keep press arriving a moment too late writes nothing rather
  /// than resurrecting text the user was told had gone.
  ///
  /// The in-memory row is replaced only after the store call returns, and it is
  /// replaced rather than mutated because `Transcript` is immutable. Idempotent:
  /// a second Keep finds no pending file and changes nothing.
  func keep(_ transcript: Transcript) async {
    guard transcript.escapeRecoveredAt != nil, !Task.isCancelled else { return }
    // #4075 S1: the press time, for the kept event's age; eligibility is judged when the
    // command runs.
    let pressedAt = now()
    await transactionExecutor.admit { [self] in await performKeep(transcript, pressedAt: pressedAt)
    }
  }

  private func performKeep(_ transcript: Transcript, pressedAt: Date) async {
    // A Keep of a row an earlier command removed: refused, never written back.
    let current: Transcript?
    do {
      current = try await rowForCommand(transcript.id)
    } catch {
      actionFailure = .keep
      return
    }
    guard let current else {
      recordEscapeRecoveryKeep("refused-not-offerable", transcript.escapeRecoveryTakeID)
      return
    }
    // A second Keep of a row an earlier command already promoted: done, not refused.
    if current.escapeRecoveredAt == nil {
      recordEscapeRecoveryKeep("already-permanent", transcript.escapeRecoveryTakeID)
      return
    }
    let id = transcript.id
    let executedAt = now()
    do {
      // Only on a CONFIRMED promotion. The store silently ignores a row that
      // expired between render and click, and clearing the stamp anyway would
      // put an expired recovery on screen as permanent History — resurrecting
      // in the UI precisely the text the store just refused to write.
      guard
        let result = try await transactionExecutor.promote(id: id, now: executedAt)
      else {
        // The refusal is the interesting case and it was the silent one: the
        // user pressed Keep, the row lapsed a moment earlier, and nothing
        // anywhere recorded that the press happened. That is precisely the
        // report a support conversation starts from.
        recordEscapeRecoveryKeep("refused-not-offerable", transcript.escapeRecoveryTakeID)
        return
      }
      // #2087: only on a CONFIRMED promotion, and only with the persisted take
      // id. A `kept` event for a row that was not promoted would overstate the
      // one ratio this funnel exists to measure. #4075 S1: the take id and stamp are the
      // promoted recovery's own, and the age runs to the press, not to the write.
      if let takeID = result.pending.escapeRecoveryTakeID,
        let stamped = result.pending.escapeRecoveredAt
      {
        emitEscapeRecoveryKept(Int(pressedAt.timeIntervalSince(stamped) * 1000), takeID)
        recordEscapeRecoveryKeep("kept", takeID)
      } else {
        // Promoted, but with nothing to join it to. The user keeps their text
        // either way — this records the bookkeeping gap rather than letting the
        // Keep disappear from the count it belongs in.
        recordEscapeRecoveryKeep("kept-unreported", nil)
      }
      finishedTakePublications[id] = nil
      guard let index = transcripts.firstIndex(where: { $0.id == id }) else { return }
      diskReconciler.noteWritten(id)
      recordPublishedVersion(id)
      transcripts[index] = result.promoted
      expiry.refreshDiskStateThenStopIfIdle()
    } catch {
      actionFailure = .keep
      Task {
        await AppLogger.shared.log(
          "Failed to keep transcript: \(error)",
          level: .info, category: "TranscriptCoordinator"
        )
      }
    }
  }

  /// The coordinator's clock for Keep, so a test can tell the press from the execution.
  private func now() -> Date {
    #if DEBUG
      if let clock = clockForTesting { return clock() }
    #endif
    return Date()
  }

  /// One line per Keep press, on every outcome including the refusals.
  ///
  /// Founder 2026-08-18, on the sibling Undo path: we must be able to tell after
  /// the fact how often this is used and when it fails. Telemetry answers that
  /// across users; this answers it for the ONE user in front of you, which is
  /// the only thing a support conversation can read. Shape only — no transcript
  /// and no text — and `take` is our own opaque join key.
  private static func logKeep(outcome: String, takeID: String?) {
    let take = takeID ?? "MISSING (keep not reported to telemetry)"
    Task {
      await AppLogger.shared.log(
        "escape recovery keep: outcome=\(outcome) take=\(take)",
        level: .info, category: "EscapeRecovery"
      )
    }
  }

  /// Removes one row from disk and from the list (#2807). Announces nothing: `delete(_:)`
  /// announces for History's own deletes, and EnviousMeet calls this as the deletion authority
  /// of a meeting's row (#3972 R12), so it must not call back. Throws when the file is still
  /// there.
  /// Removes a row without announcing it (EnviousMeet's own removals). One queued command.
  func removeRow(id: UUID) async throws {
    try Task.checkCancellation()
    let hold = await preflightSilenceForRowDeletion(id)
    if recordings?.arbiter != nil, hold == nil {
      throw DictationRecordings.SilenceTimeoutError()
    }
    defer { hold?.release() }
    _ = try await transactionExecutor.admit { [self] in
      await transactionExecutor.capture {
        await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
        return try await performRemoval(id)
      }
    }.get()
  }

  enum Removal: Sendable, Equatable { case removed, alreadyAbsent }

  /// The removal command: both copies on the storage worker, then the publication. A row
  /// absent from History and confirmed absent from both folders is `alreadyAbsent`, and
  /// changes nothing on screen.
  private func performRemoval(_ id: UUID) async throws -> Removal {
    try await performRemovalWithCleanup(id).removal
  }

  /// `performRemoval` with whether the row's recording cleanup failed (the text can still have
  /// gone), for History's deletion outcomes (#3147 PR2).
  private func performRemovalWithCleanup(_ id: UUID) async throws
    -> (removal: Removal, recordingCleanupFailed: Bool)
  {
    let known = try await rowForCommand(id)
    let listed = known != nil
    // #3147: meetings and imports never have a dictation recording, so their removal never
    // depends on the dictation archive. Decided from the row before its text goes.
    let mayHaveRecording = known.map { $0.meetingID == nil && !$0.isImported } ?? true
    // #3147 PR3: an import's players stop and its pending Transcribe again goes stale first.
    if known?.isImported == true {
      onImportedContentWillChange?(id)
      setReplacementTicket(nil, for: id)
    }
    await releaseAllPendingTimingJournalLocks(forRowID: id)
    let existed = try await transactionExecutor.remove(id: id)
    // The files are gone: a late delivery refresh must not touch the row while the recording
    // cleanup below suspends and the old list is still visible.
    finishedTakePublications[id] = nil
    // #3147: a dictation's recording goes with it, also when the text was already gone (a
    // leftover). A failure is reported, never hidden behind the text's removal; launch
    // reconciliation removes the leftover later.
    let recordingCleanupFailed = mayHaveRecording ? !(await forgetRecording(of: id)) : false
    guard listed || existed else { return (.alreadyAbsent, recordingCleanupFailed) }
    transcripts.removeAll { $0.id == id }
    liveRowVersions[id] = nil
    publishedImportProofs[id] = nil
    detailCache.clear(id)
    pendingTimingSettlements.removeValue(forKey: id)
    removedRowIDs.insert(id)
    meetingPresenter.setShowEcho(false, rowID: id)
    expiry.refreshDiskStateThenStopIfIdle()
    return (.removed, recordingCleanupFailed)
  }

  func deleteAll(confirmedSource: UInt64? = nil) async {
    guard !Task.isCancelled else { return }
    let dictPreflight = await recordings?.beginAllDictationsSilencePreflight()
    defer { dictPreflight?.token.release() }
    if let dictPreflight, !dictPreflight.unsilenced.isEmpty {
      actionFailure = .deleteAll
      return
    }
    let transcriptPreflight = await recordings?.beginAllTranscriptsSilencePreflight()
    defer { transcriptPreflight?.token.release() }
    if let transcriptPreflight, !transcriptPreflight.unsilenced.isEmpty {
      actionFailure = .deleteAll
      return
    }
    let meetingPreflight = await prepareMeetingSilenceForDeleteAll?()
    defer { meetingPreflight?.token.release() }
    if let meetingPreflight, !meetingPreflight.unsilenced.isEmpty {
      actionFailure = .deleteAll
      return
    }
    // #4075 S1: admitted behind earlier commands. Its marking, handoff and publication are one
    // command: History's queue stays held while the meeting marks are awaited (#4102), so later
    // saves, removals and a second Delete All wait behind it, while the main actor keeps running.
    await transactionExecutor.admit { [self] in
      await awaitStartupTimingRecoveryIfNeeded(retryIfIncomplete: false)
      await performDeleteAll(confirmedSource: confirmedSource)
    }
  }

  private func performDeleteAll(confirmedSource: UInt64?) async {
    guard recordings?.hasSilencingDictation() != true,
      recordings?.hasSilencingTranscript() != true,
      !(hasSilencingMeeting?() ?? false)
    else {
      actionFailure = .deleteAll
      return
    }
    // #3972 R45: every meeting goes too, also one with no History row yet.
    let allRows: [Transcript]
    if let catalogSession {
      guard catalogSession.status == .ready, let source = catalogSession.stableSourceRevision,
        source == confirmedSource,
        let saved = try? await transactionExecutor.allRowsForGlobalDeletion(),
        source == catalogSession.stableSourceRevision
      else {
        actionFailure = .deleteAll
        return
      }
      allRows = saved
    } else {
      allRows = transcripts
    }
    var meetingIDs = allRows.compactMap(\.meetingID)
    for record in meetingRecords?() ?? [] where !meetingIDs.contains(record.id) {
      meetingIDs.append(record.id)
    }
    if !meetingIDs.isEmpty, let marking = meetingsWillBeDeletedWithAll,
      await marking(meetingIDs) == false
    {
      actionFailure = .deleteAll
      Task {
        await AppLogger.shared.log(
          "Delete All refused: a meeting could not be marked for deletion",
          level: .info, category: "TranscriptCoordinator")
      }
      return
    }
    // #3147 PR3: every import's players stop and pending Transcribe again runs go stale first.
    for row in allRows where row.isImported { onImportedContentWillChange?(row.id) }
    replacementTickets.withLock { $0.removeAll() }
    await releaseAllPendingTimingJournalLocks()
    do {
      try transactionExecutor.deleteAll()
      // Only once the delete is confirmed (a refusal, e.g. lock contention, moved no file and
      // leaves every row live), with no suspension since it returned: every publication is
      // void, so a delivery refresh landing while the recordings are removed and the old list
      // is still visible touches nothing.
      // Redundant for rejecting a late refresh (performDeleteAll holds transactionExecutor before
      // transcripts.removeAll() and removedRowIDs make isLive(_:) return false), though removeAll()
      // still retires the deleted rows' in-flight tokens from finishedTakePublications immediately.
      finishedTakePublications.removeAll()
      // #3147: every recording goes with the rows. A failure is reported as a failed Delete All
      // after the text is gone; launch reconciliation removes what is left.
      do {
        try await recordings?.removeAllInCommand()
      } catch {
        actionFailure = .deleteAll
        Task {
          await AppLogger.shared.log(
            "Delete All left dictation recordings: \(type(of: error))",
            level: .info, category: "TranscriptCoordinator")
        }
      }
      let removedIDs = allRows.map(\.id)
      transcripts.removeAll()
      liveRowVersions.removeAll()
      publishedImportProofs.removeAll()
      detailCache.clearAll()
      pendingTimingSettlements.removeAll()
      removedRowIDs.formUnion(removedIDs)
      meetingPresenter.clearEcho()
      // The same announcement `delete(_:)` makes, per row, after the list is already empty
      // (found by cloud review, round 3: this route bypassed it).
      for id in removedIDs { onRowDeleted?(id) }
      expiry.refreshDiskStateThenStopIfIdle()
    } catch {
      actionFailure = .deleteAll
      Task {
        await AppLogger.shared.log(
          "Failed to delete all transcripts: \(error)",
          level: .info, category: "TranscriptCoordinator"
        )
      }
    }
  }

  /// Inside a removal command: withdraws and deletes the row's recording, reporting a failure.
  /// False when the recording could not be removed (reported as a delete failure as before).
  @discardableResult
  private func forgetRecording(of id: UUID) async -> Bool {
    guard let recordings else { return true }
    do {
      try await recordings.forgetInCommand(rowID: id)
      return true
    } catch {
      actionFailure = .delete
      Task {
        await AppLogger.shared.log(
          "Deleted transcript left its recording: \(type(of: error))",
          level: .info, category: "TranscriptCoordinator")
      }
      return false
    }
  }

  // MARK: - Escape Recovery expiry pulse (#2087)

  /// `HistoryExpiryPulseWriter`: what the pulse reads and runs on this writer's held rows.
  func pendingPulseHasWork() -> Bool {
    diskReconciler.pendingPulseHasWork(liveInMemory: livePendingCount)
  }

  func pendingSweepIsDue() -> Bool {
    diskReconciler.pendingSweepIsDue(lapsedInMemory: lapsedPendingCount, now: Date())
  }

  func invalidateDiskState() {
    diskReconciler.invalidateDiskState()
  }

  #if DEBUG
    /// The unfiltered rows. Only for assertions about state the read-time
    /// filter deliberately HIDES — an expired row that must keep its stamp, for
    /// instance. Anything a user would see is asserted through
    /// `visibleTranscripts`, which is what production reads.
    // periphery:ignore - test seam
    var rawTranscriptsForTesting: [Transcript] { transcripts }

    /// The pulse's sweep trigger, so a test can assert it returns to zero
    /// after a sweep rather than keeping the directory walk alive.
    // periphery:ignore - test seam
    var lapsedPendingCountForTesting: Int { lapsedPendingCount }
  #endif

  /// Bulk fixture seam, available in BOTH configurations (#3013). It used to sit
  /// inside the `#if DEBUG` block above, so the Release run of the 25,000-row
  /// History cost test fell back to `saveAndShow` once per row (25,000 disk
  /// writes and front-inserts before the stopwatch started): 276 s on the hosted
  /// Release lane against 0.2 s in Debug (2026-09-16). The other Debug-only
  /// helpers stay where they are; only the seam the test needs in both
  /// configurations is here.
  // periphery:ignore - test seam
  func setTranscriptsForTesting(_ rows: [Transcript]) {
    transcripts = rows
    diskReconciler.invalidateReadCache()
    expiry.startPulseIfNeeded()
  }
}

/// Why the History list is empty (#2807). Each case has a different fix, so each gets its own
/// sentence.
enum HistoryEmptyState: Equatable, Sendable {
  /// Nothing has ever been recorded or imported.
  case nothingYet
  /// Rows exist, none of them a dictation.
  case noDictations
  /// Rows exist, none of them a Transcribe a File transcript.
  case noTranscripts
  /// Rows exist, no meeting (#3972 R34).
  case noRecordings
  /// Rows exist, none matching the search.
  case noMatches
}

/// One History list item's identity (#3972 R45): a dictation or an import by its row's id, a
/// meeting by its MEETING id, from Start to deletion (its row, when it exists, has another id).
enum HistoryItemID: Hashable, Sendable {
  case transcript(UUID)
  case meeting(UUID)
}

/// A meeting as History lists it: EnviousMeet's record, and its History row once one exists.
/// Either can be missing: a meeting still recording has no row, a row whose meeting folder is
/// gone has no record.
struct HistoryMeetingItem: Sendable {
  let meetingID: UUID
  let record: MeetingRecord?
  let row: Transcript?

  var createdAt: Date { record?.createdAt ?? row?.createdAt ?? .distantPast }
}

/// One item of the History list (#3972 R45).
enum HistoryListItem: Identifiable, Sendable {
  case transcript(Transcript)
  case meeting(HistoryMeetingItem)
  case catalog(HistoryCatalog.Summary)

  var id: HistoryItemID {
    switch self {
    case .transcript(let row): return .transcript(row.id)
    case .meeting(let meeting): return .meeting(meeting.meetingID)
    case .catalog(let summary):
      return summary.key.tab == .meetings ? .meeting(summary.key.id) : .transcript(summary.key.id)
    }
  }

  var createdAt: Date {
    switch self {
    case .transcript(let row): return row.createdAt
    case .meeting(let meeting): return meeting.createdAt
    case .catalog(let summary): return summary.date
    }
  }

  /// The History row behind the item, if it has one.
  var row: Transcript? {
    switch self {
    case .transcript(let row): return row
    case .meeting(let meeting): return meeting.row
    case .catalog: return nil
    }
  }
}

/// #4930 phase 2: Quit's bounded wait for an admitted live History commit, composed with the
/// existing asynchronous AppKit quit reply.
///
/// Every Quit request has one owner until its reply. It closes new takes when Quit is asked
/// (reopened on denial). With a live commit in flight it answers "later" and ends when that
/// commit finishes or the one-shot deadline (monotonic, started at the ask) passes, whichever
/// is first. It then forwards to the existing quit owner
/// (the dictionary), which keeps its refusal behaviour. With no commit in flight it forwards at
/// once but still owns the request until the dictionary's reply, so a repeated Quit joins it.
/// It never waits for other History work beyond the commit's own place in History's order, and
/// never for `untilIdle`. The commit's finish is observed through a callback that the deadline
/// cancels, so nothing stays parked on the commit afterwards.
///
/// #4930 phase 6 adds the learning memory as a second participant of the same wait. The first
/// request also closes the dictionary and the memory (reopened on denial) and selects the
/// memory's accepted tail beside the History commit. Both are observed at once against the one
/// absolute deadline. At the deadline both observers are detached and `expire` releases the
/// dictionary actions already waiting on the memory; the accepted writes may finish on their
/// own. A memory that is slow or failed adds no veto: only the dictionary's own reply can say no.
/// The snippet store is the third participant, selected and observed the same way; its save
/// finishing before or after the cutoff changes only how long Quit waits, never its answer.
@MainActor
final class LiveCommitQuitWait {
  typealias Reply = @MainActor (Bool) -> Void

  private let deadline: Duration
  private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
  /// The clock the absolute deadline is compared with (tests move it).
  private let now: @MainActor () -> ContinuousClock.Instant
  private var pending = false

  init(
    deadline: Duration = .seconds(2),
    sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
      try await ContinuousClock().sleep(until: $0)
    },
    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    self.deadline = deadline
    self.sleep = sleep
    self.now = now
  }

  /// The wait's one-shot: `fire` (the commit finished, or the deadline) resumes the waiter once
  /// and stops the timer, and remembers a fire that came before the waiter parked.
  @MainActor private final class OneShot {
    var continuation: UnsafeContinuation<Void, Never>?
    var timer: Task<Void, Never>?
    var fired = false
    /// Participants still unfinished; the wait ends when the last one finishes.
    var remaining = 0
    func finishOne() {
      remaining -= 1
      if remaining <= 0 { fire() }
    }
    func fire() {
      fired = true
      timer?.cancel()
      continuation?.resume()
      continuation = nil
    }
  }

  /// The request's own state: whether the one reply was given, and whether it closed new takes.
  @MainActor private final class Request {
    var replied = false
    var closedAdmission = false
  }

  /// Returns true when Quit may proceed now. Otherwise false, and `reply` is called once.
  /// `observeFinish` is `TranscriptCoordinator.observeLiveCommitFinish` and `observeMemory`
  /// `LearnMemory.observeAcceptedTail`, `observeSnippets` the snippet store's; each returns nil
  /// when nothing is pending. `forward` is
  /// the existing quit owner's `requestQuit`. `closeAdmission` closes dictation, the dictionary
  /// and the memory; `reopenAdmission` runs when a request that closed them ends in a denial.
  /// `expire` runs at the deadline only, to release waits on the memory.
  func request(
    observeFinish: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?,
    observeMemory: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?,
    observeSnippets: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?,
    closeAdmission: @MainActor (
      _ deadline: ContinuousClock.Instant, _ now: @escaping @MainActor () -> ContinuousClock.Instant
    ) -> Void,
    reopenAdmission: @escaping @MainActor () -> Void,
    expire: @escaping @MainActor () -> Void,
    forward: @escaping @MainActor (@escaping Reply) -> Bool,
    confirm: @escaping @MainActor (
      _ deadline: ContinuousClock.Instant, _ finish: @escaping Reply
    ) -> Bool = { _, _ in true },
    reply: @escaping Reply
  ) -> Bool {
    guard !pending else { return false }
    pending = true
    let state = Request()
    let deliverFinal: Reply = { [self] proceed in
      guard !state.replied else { return }
      state.replied = true
      pending = false
      if !proceed && state.closedAdmission { reopenAdmission() }
      reply(proceed)
    }
    // Every pending Quit refuses new takes, so none can start while AppKit awaits the reply.
    state.closedAdmission = true
    // The deadline instant is fixed now, with the commit selected, so a busy main actor delaying
    // the timer Task cannot stretch the wait. The stores that hold waits enforce it themselves.
    let deadlineAt = now().advanced(by: deadline)
    closeAdmission(deadlineAt, now)
    let answer: Reply = { proceed in
      guard proceed else {
        deliverFinal(false)
        return
      }
      if confirm(deadlineAt, deliverFinal) {
        deliverFinal(true)
      }
    }
    let wait = OneShot()
    var cancels: [@MainActor () -> Void] = []
    // A completion that arrives after the deadline, before the timer callback got its turn, is
    // an expiry: waits on the memory are released in the same turn, before they resume.
    func completed() {
      if now() >= deadlineAt, !wait.fired {
        for cancel in cancels { cancel() }
        expire()
        wait.fire()
        return
      }
      wait.finishOne()
    }
    // Every participant is selected now, in this turn, before anything can be admitted after.
    func select(_ observe: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?) {
      wait.remaining += 1
      if let cancel = observe({ completed() }) {
        cancels.append(cancel)
      } else {
        wait.remaining -= 1
      }
    }
    select(observeFinish)
    select(observeMemory)
    select(observeSnippets)
    guard !cancels.isEmpty else {
      // Nothing in flight: ask the dictionary now, keeping `pending = true` across both
      // `forward` and `confirm` until final immediate `true` or async `deliverFinal`.
      if forward(answer) {
        if confirm(deadlineAt, deliverFinal) {
          guard !state.replied else { return true }
          state.replied = true
          pending = false
          return true
        }
        return false
      }
      return false
    }
    wait.timer = Task { @MainActor [sleep] in
      try? await sleep(deadlineAt)
      guard !Task.isCancelled else { return }
      for cancel in cancels { cancel() }
      expire()
      wait.fire()
    }
    Task { @MainActor [self] in
      await waitForFinish(wait)
      if forward(answer) { answer(true) }
    }
    return false
  }

  private func waitForFinish(_ wait: OneShot) async {
    guard !wait.fired else { return }
    await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
      wait.continuation = continuation
    }
  }
}
