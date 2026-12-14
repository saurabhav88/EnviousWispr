import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import EnviousWisprStorage
import Foundation

/// The app side of saved dictation recordings (#3147 §3.1 "Archive durability"): every change
/// to the archive goes through History's one command queue (`HistoryTransactionExecutor.admit`),
/// so a save, a deletion and a late encode can never overtake each other.
///
/// How one recording is kept:
/// 1. A command mints a ticket for the row (its new audio generation). The hand-off enqueues that
///    command before it returns, so every History command admitted afterwards runs after it.
/// 2. Encoding runs OUTSIDE the queue, at utility priority, into the archive's own partial path,
///    so History is never held while audio compresses.
/// 3. A second command publishes it only if the ticket is still current and the permanent row
///    file still exists. Otherwise it removes only its own partial file.
///
/// Every deletion (audio only, the row, Delete All) withdraws the row's ticket first, so an
/// encode that finishes later is discarded instead of bringing audio back. A newer ticket for
/// the same row replaces an older one, so an older encode can never overwrite newer audio.
///
/// The producer is the dictation kernel (`DictationRecordingSink`): one request per take whose
/// ordinary permanent save returned successfully, carrying the raw capture and the recording
/// preference frozen at take start. Every deletion command stops that recording's players through
/// the shared now-playing owner (`arbiter`, wired by the composition root) before any file goes.
@MainActor final class DictationRecordings: DictationRecordingSink {
  /// One admitted audio operation: the row and the generation it was admitted under.
  struct Ticket: Sendable, Equatable {
    let rowID: UUID
    let generation: UInt64
  }

  /// What became of one `record` call.
  enum Outcome: Sendable, Equatable {
    case stored
    case storedWithoutTimings
    /// The row or its audio was deleted, or a newer recording replaced it, while encoding ran.
    case discarded
    /// Encoding or publication failed; `saveFailed` is recorded for the row.
    case failed
    /// Recordings were off for this take; `recordingsOff` is recorded for the row.
    case recordedOff
  }

  typealias Encode = @Sendable (_ samples: [Float], _ destination: URL) throws -> Void

  private let archive: RecordingArchive
  private let executor: HistoryTransactionExecutor
  /// Whether the permanent row file exists now (`HistoryTransactionExecutor.readRow`).
  private let permanentRowExists: @MainActor (UUID) async throws -> Bool
  /// Ids of every permanent row file, nil when that cannot be certified.
  private let permanentRowIDs: @MainActor () async throws -> Set<UUID>?
  private let encode: Encode

  /// The one generation authority: the current ticket generation per row. A row with no entry
  /// has no admitted encode, so nothing may be published for it.
  private var generations: [UUID: UInt64] = [:]
  /// Which rows' recordings changed, for History views (#3147 chunk 4).
  let changes = DictationRecordingChanges()
  /// The shared now-playing owner; every deletion stops the recording's players first.
  var arbiter: PlaybackArbiter?
  /// #4799: whether History's Save audio is copying this row's recording now. Automatic
  /// removal skips such a row (the next sweep takes it); the user's own deletions still win.
  /// Set by the composition root; the default exports nothing.
  var isExporting: @MainActor (UUID) -> Bool = { _ in false }
  private var nextGeneration: UInt64 = 0
  private var startup: SerialCommandDrain.Receipt<Void>?

  init(
    archive: RecordingArchive,
    executor: HistoryTransactionExecutor,
    permanentRowExists: @escaping @MainActor (UUID) async throws -> Bool,
    permanentRowIDs: @escaping @MainActor () async throws -> Set<UUID>?,
    encode: @escaping Encode = { samples, destination in
      _ = try SpeechAudioEncoder.encode(samples: samples, purpose: .dictation, to: destination)
    }
  ) {
    self.archive = archive
    self.executor = executor
    self.permanentRowExists = permanentRowExists
    self.permanentRowIDs = permanentRowIDs
    self.encode = encode
  }

  /// The take-start recording preference both dictation kernels read (#3147 D1): App Settings >
  /// Recordings' switch, read live each time it is asked, so the next accepted take sees a
  /// change at once. The kernel freezes the answer for that take.
  static func livePreference(_ settings: SettingsManager) -> @MainActor () -> Bool {
    { [settings] in settings.saveDictationRecordings }
  }

  // MARK: - Launch

  /// Once per launch, before any recording is admitted: removes encodes the last run left
  /// behind, then removes recordings whose text row no longer exists. One History command, so no
  /// deletion can interleave. `record` waits for it, so cleanup never races an encode.
  func start() {
    guard startup == nil else { return }
    // Enqueued now, so it runs before any recording admitted after launch.
    startup = executor.enqueue { [self] in
      await launchCleanup()
      await loadPresence()
    }
  }

  /// One listing of the recordings folder, so History knows which cards have a recording before
  /// it draws them (#4611). A failed listing leaves every card unknown, which draws the player
  /// space as before.
  private func loadPresence() async {
    guard let ids = try? await archive.index() else { return }
    changes.noteIndex(ids)
  }

  /// Awaitable completion of `start()`, for callers and tests that need the cleanup finished.
  func waitForStartup() async {
    await startup?.result()
  }

  private func launchCleanup() async {
    do {
      let removed = try await archive.removeInterruptedPartials()
      if removed > 0 { log("removed \(removed) interrupted recording encodes") }
    } catch {
      log("interrupted encode cleanup failed: \(type(of: error))")
    }
    // The recordings are listed BEFORE the rows. Every listed recording was published while its
    // permanent row existed, and no row can be removed while this command holds the queue, so a
    // listed recording whose row is missing from the later listing is a true orphan.
    let recorded: Set<UUID>
    let rows: Set<UUID>
    do {
      recorded = try await archive.recordedRowIDs()
      guard let listed = try await permanentRowIDs() else {
        log("recording reconciliation skipped: History rows could not be certified")
        return
      }
      rows = listed
    } catch {
      log("recording reconciliation skipped: \(type(of: error))")
      return
    }
    var removed = 0
    for id in recorded.subtracting(rows) where generations[id] == nil {
      do {
        try await archive.forget(rowID: id)
        removed += 1
      } catch {
        log("orphan recording kept: \(type(of: error))")
      }
    }
    if removed > 0 { log("removed \(removed) recordings whose text row is gone") }
  }

  // MARK: - Keeping a recording

  /// Encodes and publishes recordings that are still being worked on, so a test (or quit) can
  /// wait for them. Each removes itself when done.
  private var inFlight: [Int: Task<Outcome, Never>] = [:]
  private var submissionCount = 0

  /// The dictation pipeline's hand-off (`DictationRecordingSink`). Returns at once: the ticket is
  /// minted NOW, on the main actor, before any later History command can run, so a deletion
  /// that follows always withdraws it; encoding and publication run on their own task.
  func submit(_ request: DictationRecordingRequest) {
    let rowID = request.rowID
    let admission = executor.enqueue { [self] in mintTicket(for: rowID) }
    submissionCount += 1
    let key = submissionCount
    let task = Task { [self] () -> Outcome in
      let ticket = await admission.result()
      let outcome =
        request.recordingsOn
        ? await run(
          ticket, samples: request.samples,
          timing: DictationTimingBuilder.timing(
            for: request.asr, recordingSampleCount: request.samples.count))
        : await recordOff(ticket)
      inFlight[key] = nil
      return outcome
    }
    inFlight[key] = task
  }

  /// Waits for every submitted recording to finish.
  func waitForSubmissions() async {
    while let task = inFlight.values.first { _ = await task.value }
  }

  /// Encodes `samples` for `rowID` and publishes it if the row and its audio are still current
  /// when encoding ends. Never call it from inside a History command: it admits commands of its
  /// own. The ticket is minted at the call.
  @discardableResult
  func record(rowID: UUID, samples: [Float], timing: RecordingTiming?) async -> Outcome {
    let ticket = await executor.admit { [self] in mintTicket(for: rowID) }
    return await run(ticket, samples: samples, timing: timing)
  }

  /// Recordings were off when the take started: nothing is encoded; the row records why, unless
  /// a later deletion or newer recording already decided its state.
  private func recordOff(_ ticket: Ticket) async -> Outcome {
    await waitForStartup()
    return await executor.admit { [self] in
      guard isCurrent(ticket), (try? await permanentRowExists(ticket.rowID)) == true else {
        return .discarded
      }
      generations[ticket.rowID] = nil
      do {
        try await archive.recordAbsence(.recordingsOff, for: ticket.rowID)
        changes.changed(ticket.rowID)
        return .recordedOff
      } catch {
        log("recordings-off reason not recorded: \(type(of: error))")
        return .failed
      }
    }
  }

  private func run(_ ticket: Ticket, samples: [Float], timing: RecordingTiming?) async -> Outcome {
    await waitForStartup()
    let rowID = ticket.rowID

    let partial: URL
    do {
      partial = try await archive.partialURL(for: rowID)
    } catch {
      return await executor.admit { [self] in await failed(ticket, partial: nil, error) }
    }
    let encode = encode
    let encoded = await Task.detached(priority: .utility) {
      Result { try encode(samples, partial) }
    }.value

    return await executor.admit { [self] in
      guard isCurrent(ticket) else {
        try? await archive.discardPartial(partial)
        return .discarded
      }
      #if DEBUG
        await rowCheckWillRunForTesting?()
      #endif
      // The row check suspends; the ticket stays current across it only because every
      // generation write runs inside a History command, and this command holds the queue.
      guard (try? await permanentRowExists(rowID)) == true else {
        try? await archive.discardPartial(partial)
        if isCurrent(ticket) { generations[rowID] = nil }
        return .discarded
      }
      if case .failure(let error) = encoded {
        return await failed(ticket, partial: partial, error)
      }
      do {
        let stored = try await archive.store(rowID: rowID, fileURL: partial, timing: timing)
        changes.changed(rowID)
        if isCurrent(ticket) { generations[rowID] = nil }
        return stored == .stored ? .stored : .storedWithoutTimings
      } catch {
        return await failed(ticket, partial: partial, error)
      }
    }
  }

  /// Every generation write happens inside an admitted History command (this one, the
  /// publication and failure paths, and the *InCommand deletions), so no write can interleave
  /// with another command's suspension.
  private func mintTicket(for rowID: UUID) -> Ticket {
    nextGeneration += 1
    generations[rowID] = nextGeneration
    return Ticket(rowID: rowID, generation: nextGeneration)
  }

  private func isCurrent(_ ticket: Ticket) -> Bool {
    generations[ticket.rowID] == ticket.generation
  }

  /// Inside a command: a current ticket whose encode or publication failed records `saveFailed`;
  /// a stale one changes nothing. Its partial file is removed either way.
  private func failed(_ ticket: Ticket, partial: URL?, _ error: any Error) async -> Outcome {
    if let partial { try? await archive.discardPartial(partial) }
    guard isCurrent(ticket) else { return .discarded }
    // #4930 phase 2: the absence reason is metadata about a row, so the permanent row is
    // checked here, in the owning command, before it is written. After Delete All (or a
    // deletion) a failed recording, including one that failed before any partial file existed,
    // leaves no audio and no reason behind.
    guard (try? await permanentRowExists(ticket.rowID)) == true else {
      if isCurrent(ticket) { generations[ticket.rowID] = nil }
      return .discarded
    }
    generations[ticket.rowID] = nil
    log("recording not saved: \(type(of: error))")
    do {
      try await archive.recordAbsence(.saveFailed, for: ticket.rowID)
      changes.changed(ticket.rowID)
    } catch {
      log("recording failure not recorded: \(type(of: error))")
    }
    return .failed
  }

  // MARK: - Commands for History, Settings and retention

  struct SilenceTimeoutError: Error {}

  /// Deletes one recording and keeps its text, recording `reason`.
  func deleteRecording(rowID: UUID, reason: RecordingAbsence) async throws {
    let hold = await beginDeletionSilencePreflight(rowID: rowID)
    if arbiter != nil, hold == nil {
      changes.changed(rowID)
      throw SilenceTimeoutError()
    }
    defer { hold?.release() }
    try await executor.admit { [self] in
      await executor.capture { try await deleteRecordingInCommand(rowID: rowID, reason: reason) }
    }.get()
  }

  func beginDeletionSilencePreflight(rowID: UUID) async -> PlaybackArbiter.DeletionHoldToken? {
    await arbiter?.beginSilencePreflight(for: .dictation(rowID))
  }

  func beginRowDeletionSilencePreflight(rowID: UUID) async -> PlaybackArbiter.DeletionHoldToken? {
    await arbiter?.beginSilencePreflight(for: [.dictation(rowID), .transcript(rowID)])
  }

  func beginAllDictationsSilencePreflight() async -> (
    token: PlaybackArbiter.AllDictationsHoldToken, unsilenced: Set<UUID>
  )? {
    await arbiter?.beginAllDictationsSilencePreflight()
  }

  func beginAllTranscriptsSilencePreflight() async -> (
    token: PlaybackArbiter.AllTranscriptsHoldToken, unsilenced: Set<UUID>
  )? {
    await arbiter?.beginAllTranscriptsSilencePreflight()
  }

  func hasSilencingDictation() -> Bool {
    !(arbiter?.silencingDictationIDs().isEmpty ?? true)
  }

  func hasSilencingTranscript() -> Bool {
    !(arbiter?.silencingTranscriptIDs().isEmpty ?? true)
  }

  /// Why retention removes a recording on its own.
  enum AutomaticRemoval: Sendable, Equatable {
    /// The keep period, in days, that expired it.
    case expired(days: Int)
    /// The storage warning threshold's automatic mode.
    case removedForSpace
  }

  enum AutomaticRemovalOutcome: Sendable, Equatable {
    case removed
    /// No longer eligible when its turn came: kept, playing, re-recording, already gone, or the
    /// policy changed.
    case skipped
    case failed
  }

  /// Retention's one way to remove a dictation recording (#3147 §3.1): a History command that
  /// rechecks everything a scan may have gotten stale before any file goes. Inside the command,
  /// in order: the recording must still exist and not be kept (archive reads; Keep changes run
  /// on this same queue, so they cannot interleave); `stillNeeded` may do its own async check
  /// (storage pressure measured now); then, after the last suspension and in the same turn as
  /// the deletion's first step, there must be no encode in flight, no player playing it, and
  /// `stillEligible` (the policy read now) must still say remove. Then it takes the same
  /// deletion path as the user's own Delete.
  func removeAutomatically(
    rowID: UUID, as removal: AutomaticRemoval,
    stillNeeded: @escaping @MainActor () async -> Bool = { true },
    stillEligible: @escaping @MainActor () -> Bool
  ) async -> AutomaticRemovalOutcome {
    if arbiter?.isSilencing(.dictation(rowID)) == true {
      guard await arbiter?.waitForSilence(for: .dictation(rowID)) ?? true else { return .failed }
    }
    enum Step {
      case outcome(AutomaticRemovalOutcome)
      case needsSilenceWait(PlaybackArbiter.DeletionHoldToken?)
    }
    func attempt() async -> Step {
      let result = await executor.admit { [self] () async -> Result<Step, any Error> in
        await executor.capture {
          guard await archive.url(for: rowID) != nil, try await !archive.isPinned(rowID),
            await stillNeeded()
          else { return Step.outcome(.skipped) }
          #if DEBUG
            await automaticRemovalWillDecideForTesting?()
          #endif
          // No suspension from here to the deletion's first step (ticket withdrawn, playback
          // stopped): a policy change or a Play after this point waits for the command.
          guard generations[rowID] == nil, stillEligible(),
            arbiter?.isPlaying(.dictation(rowID)) != true, !isExporting(rowID)
          else { return Step.outcome(.skipped) }
          let hold = arbiter?.beginDeletionHold(.dictation(rowID))
          arbiter?.stopForDeletion(.dictation(rowID))
          if arbiter?.isSilencing(.dictation(rowID)) == true {
            return Step.needsSilenceWait(hold)
          }
          defer { hold?.release() }
          switch removal {
          case .expired(let days):
            try await deleteRecordingInCommand(rowID: rowID, reason: .expired, expiredAfterDays: days)
          case .removedForSpace:
            try await deleteRecordingInCommand(rowID: rowID, reason: .removedForSpace)
          }
          return Step.outcome(.removed)
        }
      }
      switch result {
      case .success(let step): return step
      case .failure(let error):
        log("automatic recording removal failed: \(type(of: error))")
        return .outcome(.failed)
      }
    }

    switch await attempt() {
    case .outcome(let outcome): return outcome
    case .needsSilenceWait(let hold):
      defer { hold?.release() }
      guard await arbiter?.waitForSilence(for: .dictation(rowID)) ?? true else { return .failed }
      switch await attempt() {
      case .outcome(let outcome): return outcome
      case .needsSilenceWait(let secondHold):
        secondHold?.release()
        return .failed
      }
    }
  }

  /// What became of Settings' Delete all dictation recordings.
  struct BulkDeletion: Sendable, Equatable {
    /// Recordings removed; nil when the count before or after could not be read.
    let removed: Int?
    /// Recordings still there after a failure; nil when they could not be counted.
    let remaining: Int?
    /// Any step failed: an audio file stayed, or the recorded reasons could not be written even
    /// though every audio file went. Independent of `remaining`.
    let failed: Bool
  }

  /// Settings' "Delete all dictation recordings": every recording's audio goes, every text row
  /// stays, and each affected row records `.deleted` (unlike text Delete All, which forgets the
  /// rows). Kept recordings go too: this is the user's own explicit deletion. One History
  /// command: the rows with an encode in flight are noted, every ticket is withdrawn (a late
  /// encode discards its own partial file), every dictation player stops, the archive removes,
  /// and each noted row whose text still exists records `.deleted` too, so History never shows
  /// it as unexplained. Other recorded reasons (recordings off) stay. Any failure is reported.
  func deleteAllRecordingsKeepingText() async -> BulkDeletion {
    let preflight = await beginAllDictationsSilencePreflight()
    defer { preflight?.token.release() }
    return await executor.admit { [self] () async -> BulkDeletion in
      arbiter?.stopAllDictationsForDeletion()
      var excluded = preflight?.unsilenced ?? []
      if let liveSilencing = arbiter?.silencingDictationIDs() {
        excluded.formUnion(liveSilencing)
      }
      var inFlight: Set<UUID> = []
      for rowID in Array(generations.keys) where !excluded.contains(rowID) {
        generations.removeValue(forKey: rowID)
        inFlight.insert(rowID)
      }
      defer {
        changes.changedAll()
        Task { await loadPresence() }
      }
      let before = try? await archive.index().count
      var failed = !excluded.isEmpty
      var removed: Int?
      do {
        removed = try await archive.deleteAll(reason: .deleted, excluding: excluded)
      } catch {
        failed = true
        log("delete all recordings failed: \(type(of: error))")
      }
      for rowID in inFlight {
        do {
          guard try await permanentRowExists(rowID), await archive.url(for: rowID) == nil else {
            continue
          }
          try await archive.recordAbsence(.deleted, for: rowID)
        } catch {
          failed = true
          log("delete all recordings: reason not recorded \(type(of: error))")
        }
      }
      let remaining = try? await archive.index().count
      if remaining != 0 { failed = true }
      if failed, let before, let remaining { removed = max(0, before - remaining) }
      if failed, before == nil { removed = nil }
      return BulkDeletion(removed: removed, remaining: remaining, failed: failed)
    }
  }

  func pin(rowID: UUID) async throws {
    try await executor.admit { [self] in
      await executor.capture {
        defer { changes.changed(rowID) }
        try await archive.pin(rowID: rowID)
      }
    }.get()
  }

  func unpin(rowID: UUID) async throws {
    try await executor.admit { [self] in
      await executor.capture {
        defer { changes.changed(rowID) }
        try await archive.unpin(rowID: rowID)
      }
    }.get()
  }

  /// What History shows for one dictation's recording. Reads the archive and the file's own
  /// length off the main actor; a read failure is `.unreadable`, never an absence.
  func status(for rowID: UUID) async -> DictationRecordingStatus {
    let archive = archive
    do {
      guard let url = await archive.url(for: rowID) else {
        return .absent(try await archive.recordedAbsence(for: rowID))
      }
      let pinned = try await archive.isPinned(rowID)
      let durationMs = try await Task.detached(priority: .userInitiated) {
        try DictationPlaybackAudio(url: url).durationMs
      }.value
      return .available(url: url, durationMs: durationMs, pinned: pinned)
    } catch {
      return .unreadable
    }
  }

  // MARK: - Save audio (#4799)

  /// One file on disk, by identity: the same path can later hold another file.
  struct FileStamp: Sendable, Equatable {
    // periphery:ignore - field of a synthesized Equatable; it takes part in equality
    let device: Int
    // periphery:ignore - field of a synthesized Equatable; it takes part in equality
    let fileNumber: UInt64
    // periphery:ignore - field of a synthesized Equatable; it takes part in equality
    let size: UInt64
    // periphery:ignore - field of a synthesized Equatable; it takes part in equality
    let modified: Date

    /// The file's identity now; nil when it is gone or cannot be read.
    static func read(_ url: URL) -> FileStamp? {
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let device = (attributes[.systemNumber] as? NSNumber)?.intValue,
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
        let size = (attributes[.size] as? NSNumber)?.uint64Value,
        let modified = attributes[.modificationDate] as? Date
      else { return nil }
      return FileStamp(device: device, fileNumber: fileNumber, size: size, modified: modified)
    }
  }

  /// What History's Save audio copies, frozen when the save was admitted.
  struct ExportSnapshot: Sendable, Equatable {
    let rowID: UUID
    let url: URL
    let file: FileStamp
    /// The playback arbiter's deletion fence for this row and for Delete All when admitted;
    /// nil without an arbiter.
    let deletions: Int?
    let epoch: Int?
  }

  /// Whether an admitted snapshot can still be published.
  enum ExportCheck: Sendable, Equatable {
    case deliverable
    /// A deletion ran since admission, or the file is gone.
    case deleted
    /// Another file is at that path now (a newer take, or an outside change).
    case changed
  }

  /// Admits one Save audio: runs on History's command queue, so a deletion or Delete All
  /// already asked for settles first. Nil when the row has no recording or its file does not
  /// read as audio (what `status(for:)` calls unavailable), so a stale menu never saves a
  /// broken copy.
  func exportSnapshot(rowID: UUID) async -> ExportSnapshot? {
    await executor.admit { [self] () async -> ExportSnapshot? in
      guard let url = await archive.url(for: rowID), let file = FileStamp.read(url) else {
        return nil
      }
      // History's own answer, so Save audio is offered exactly when the card says available;
      // the file it read must be the file stamped.
      guard case .available(let available, _, _) = await status(for: rowID), available == url,
        FileStamp.read(url) == file
      else { return nil }
      return ExportSnapshot(
        rowID: rowID, url: url, file: file,
        deletions: arbiter?.deletionCount(for: .dictation(rowID)), epoch: arbiter?.dictationEpoch)
    }
  }

  /// The commit check, with no suspension: every recording deletion moves the arbiter's fence
  /// before any file goes (`deleteRecordingInCommand`, `forgetInCommand`, `removeAllInCommand`,
  /// `deleteAllRecordingsKeepingText`), and the file's identity catches a replaced file.
  func isStillDeliverable(_ snapshot: ExportSnapshot) -> ExportCheck {
    if let deletions = snapshot.deletions,
      arbiter?.deletionCount(for: .dictation(snapshot.rowID)) != deletions
    {
      return .deleted
    }
    if let epoch = snapshot.epoch, arbiter?.dictationEpoch != epoch { return .deleted }
    guard let now = FileStamp.read(snapshot.url) else { return .deleted }
    return now == snapshot.file ? .deliverable : .changed
  }

  /// The saved sentence timings of one dictation's recording, read off the main actor. `nil`
  /// when the recording has no timing file.
  func timing(for rowID: UUID) async throws -> RecordingTiming? {
    try await archive.timing(for: rowID)
  }

  // MARK: - Inside an admitted History command (never admit again from these)

  /// Whether `rowID` has a saved recording now, or an encode still holding a ticket that could
  /// publish one (#3147 PR2: Delete recordings only must withdraw it).
  func hasRecordingOrPendingInCommand(rowID: UUID) async -> Bool {
    if generations[rowID] != nil { return true }
    return await archive.url(for: rowID) != nil
  }

  /// Audio-only deletion. The ticket is withdrawn before the files go, so a late encode cannot
  /// bring the recording back even if the removal fails.
  func deleteRecordingInCommand(
    rowID: UUID, reason: RecordingAbsence, expiredAfterDays: Int? = nil
  ) async throws {
    arbiter?.stopForDeletion(.dictation(rowID))
    guard arbiter?.isSilencing(.dictation(rowID)) != true else { throw SilenceTimeoutError() }
    generations[rowID] = nil
    // Playback stops and goes silent before any file goes, and never resumes from this file.
    defer { changes.changed(rowID) }
    try await archive.delete(rowID: rowID, reason: reason, expiredAfterDays: expiredAfterDays)
  }

  /// The text row was removed (or was already gone): its recording, Keep mark and recorded
  /// reason go too.
  func forgetInCommand(rowID: UUID) async throws {
    arbiter?.stopForDeletion(.dictation(rowID))
    guard arbiter?.isSilencing(.dictation(rowID)) != true else { throw SilenceTimeoutError() }
    generations[rowID] = nil
    defer { changes.changed(rowID) }
    try await archive.forget(rowID: rowID)
  }

  /// Delete All removed every text row: every ticket is withdrawn and the archive emptied.
  func removeAllInCommand(excluding: Set<UUID> = []) async throws {
    #if DEBUG
      await allRemovalWillRunForTesting?()
    #endif
    arbiter?.stopAllDictationsForDeletion()
    var excluded = excluding
    if let liveSilencing = arbiter?.silencingDictationIDs() {
      excluded.formUnion(liveSilencing)
    }
    for rowID in Array(generations.keys) where !excluded.contains(rowID) {
      generations.removeValue(forKey: rowID)
    }
    defer {
      changes.changedAll()
      Task { await loadPresence() }
    }
    try await archive.removeEverything(excluding: excluded)
    if !excluded.isEmpty { throw SilenceTimeoutError() }
  }

  #if DEBUG
    /// Runs inside a publication command after its ticket check and before its row check, so a
    /// test can hold that suspension while a newer take is handed over.
    var rowCheckWillRunForTesting: (@MainActor () async -> Void)?
    /// Runs inside an automatic removal after its archive reads and before its final checks, so
    /// a test can change the policy or start playback in that window.
    var automaticRemovalWillDecideForTesting: (@MainActor () async -> Void)?
    /// Runs at the start of Delete All's recording removal: the text files are already gone and
    /// the old list is still visible, so a test can act in that window (#4930).
    var allRemovalWillRunForTesting: (@MainActor () async -> Void)?
  #endif

  private func log(_ message: String) {
    Task { await AppLogger.shared.log(message, level: .info, category: "DictationRecordings") }
  }
}
