import EnviousWisprCore
import EnviousWisprStorage
import Foundation

@MainActor final class HistoryTransactionExecutor {
  private let store: TranscriptStore
  /// #4075 S1: the one serial queue History's blocking file work runs on, off the main actor
  /// and in the order it was asked for. Work sent here captures only Sendable values and
  /// storage operations, never `store` itself, which is main-actor state.
  private let storageWorker = DispatchQueue(label: "com.enviouswispr.history.files", qos: .utility)

  /// #3972 C4a: a row whose durable meeting write is in flight. Ordinary writes to it are
  /// refused until it lands, so neither write can publish over the other on disk or in the list.
  private var durableWritesInFlight: Set<UUID> = []

  init(store: TranscriptStore) {
    self.store = store
  }

  func isDurableWriteInFlight(_ id: UUID) -> Bool {
    durableWritesInFlight.contains(id)
  }

  func reserveDurableWrite(_ id: UUID) {
    durableWritesInFlight.insert(id)
  }

  func finishDurableWrite(_ id: UUID) {
    durableWritesInFlight.remove(id)
  }

  func write(
    _ transcript: Transcript,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil,
    allowContendedDirectoryPin: Bool = false
  ) async throws -> TranscriptStore.Operations.RootCheckedSaveOutcome {
    let operations = store.operations()
    #if DEBUG
      let willWrite = ordinaryWriteWillStartForTesting
      let didWrite = ordinaryWriteDidFinishForTesting
      let injectedError = ordinaryWriteErrorForTesting
    #endif
    return try await runOnStorageWorker {
      #if DEBUG
        willWrite?()
        if let error = injectedError?(transcript) { throw error }
      #endif
      let outcome = try operations.saveWithProof(
        transcript, expectedRootIdentity: expectedRootIdentity,
        allowContendedDirectoryPin: allowContendedDirectoryPin)
      if case .saved = outcome {
        #if DEBUG
          didWrite?()
        #endif
      }
      return outcome
    }
  }

  /// #4930 phase 2: a finished dictation's row, on the storage worker: the current transcript
  /// root is read there and the write is root-checked under the shared-root lock, failing
  /// closed when the lock is unavailable. `pending` writes an Escape Recovery row.
  func writeFinishedTake(
    _ transcript: Transcript, pending: Bool
  ) async throws -> TranscriptStore.Operations.RootCheckedSaveOutcome {
    let operations = store.operations()
    let timing = store.timingOperations()
    return try await runOnStorageWorker {
      #if DEBUG
        // #4930 Live UAT: `EW_FAULT_INJECTION=1 EW_FAULT_HISTORY_COMMIT_DELAY_MS=<ms>` holds a
        // finished take's write on the storage worker, to stage a slow commit (Quit before and
        // past its deadline, paste waiting on History).
        let env = ProcessInfo.processInfo.environment
        if env["EW_FAULT_INJECTION"] == "1",
          let ms = env["EW_FAULT_HISTORY_COMMIT_DELAY_MS"].flatMap(UInt32.init), ms > 0
        {
          usleep(min(ms, 10_000) * 1_000)
        }
      #endif
      guard let root = timing.directoryIdentity() else { return .staleRoot }
      return pending
        ? try operations.savePendingWithProof(transcript, expectedRootIdentity: root)
        : try operations.saveWithProof(
          transcript, expectedRootIdentity: root, failClosedWhenLockUnavailable: true)
    }
  }

  func replaceRowIfUnchanged(
    id: UUID,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil,
    canWrite: (@Sendable () -> Bool)? = nil,
    transform: @escaping @Sendable (Transcript) throws -> Transcript?
  ) async throws -> (row: Transcript, versions: [HistoryCatalog.SourceVersion]?)? {
    let operations = store.operations()
    #if DEBUG
      let willWrite = ordinaryWriteWillStartForTesting
      let didWrite = ordinaryWriteDidFinishForTesting
      let injectedError = ordinaryWriteErrorForTesting
    #endif
    return try await runOnStorageWorker {
      #if DEBUG
        willWrite?()
      #endif
      guard
        let result = try operations.replaceIfUnchangedWithProof(
          id: id, expectedRootIdentity: expectedRootIdentity, canWrite: canWrite,
          transform: { liveRow in
            guard let next = try transform(liveRow) else { return nil }
            #if DEBUG
              if let error = injectedError?(next) { throw error }
            #endif
            return next
          })
      else { return nil }
      #if DEBUG
        didWrite?()
      #endif
      return result
    }
  }

  func writeDurably(_ transcript: Transcript) async throws {
    let write = store.durableWriter()
    #if DEBUG
      let willWrite = durableWriteWillStartForTesting
    #endif
    // On the storage worker, not a plain Task: this type is @MainActor and a plain Task inherits
    // it, while the write encodes and blocks on two disk flushes. Awaited at once, so it neither
    // outlives nor reorders the commit. Once sent it runs to its end, so a cancelled caller
    // still gets the real result and the bookkeeping below.
    try await runOnStorageWorker {
      #if DEBUG
        willWrite?()
      #endif
      try write(transcript)
    }
  }

  func remove(id: UUID) async throws -> Bool {
    let operations = store.operations()
    return try await runOnStorageWorker { try operations.remove(id: id) }
  }

  func promote(id: UUID, now: Date) async throws -> Promotion? {
    let operations = store.operations()
    return try await runOnStorageWorker {
      try operations.promote(id: id, now: now).map { Promotion($0.pending, $0.promoted) }
    }
  }

  func allRowsForGlobalDeletion() async throws -> [Transcript] { try await store.loadAll() }

  func savedRowIDs(ofMeeting id: UUID, now: Date) async throws -> [UUID] {
    let read = try await readCompleteHistory(now: now)
    return read.permanent.filter { $0.meetingID == id }.map(\.id)
  }

  #if DEBUG
    func readSavedHistory(now: Date) async throws -> [Transcript] {
      let read = try await readCompleteHistory(now: now)
      let permanent = Set(read.permanent.map(\.id))
      let pending = read.pending.filter { !permanent.contains($0.id) }
      return (read.permanent + pending).sorted { $0.createdAt > $1.createdAt }
    }
  #endif

  private func readCompleteHistory(now: Date) async throws -> TranscriptHistoryRead {
    let read = try await store.readHistory(now: now)
    guard read.isComplete, read.freshness != nil else { throw CocoaError(.fileReadUnknown) }
    return read
  }

  func deleteAll() throws {
    try store.deleteAll()
  }

  /// What a Keep's storage work confirmed: the pending row it judged live, and the permanent
  /// row it wrote.
  struct Promotion: Sendable {
    let pending: Transcript
    let promoted: Transcript
    init(_ pending: Transcript, _ promoted: Transcript) {
      self.pending = pending
      self.promoted = promoted
    }
  }

  /// Runs `work` on the storage worker and resumes with its result. The main actor is never
  /// blocked waiting for it, and caller cancellation does not withdraw work already sent.
  /// #3973 C2: one permanent row as its file holds it now (`TranscriptStore.rowReader`).
  func readRow(id: UUID) async throws -> Transcript? {
    let read = store.rowReader()
    return try await runOnStorageWorker { try read(id) }
  }

  func readHistoryRow(id: UUID, now: Date, includePending: Bool = true) async throws -> Transcript? {
    let read = store.historyRowReader(includePending: includePending)
    return try await runOnStorageWorker { try read(id, now) }
  }

  struct VerifiedHistoryRow: Sendable {
    let row: Transcript
    let versions: [HistoryCatalog.SourceVersion]
  }

  struct VerifiedHistoryRowWithTiming: Sendable {
    let row: Transcript
    let versions: [HistoryCatalog.SourceVersion]
    let timingSidecar: TranscriptTimingSidecar?
    let timingProof: TranscriptTimingStore.FileProof
    let timingReadFailed: Bool

    init(
      row: Transcript, versions: [HistoryCatalog.SourceVersion],
      timingSidecar: TranscriptTimingSidecar?, timingProof: TranscriptTimingStore.FileProof,
      timingReadFailed: Bool = false
    ) {
      self.row = row
      self.versions = versions
      self.timingSidecar = timingSidecar
      self.timingProof = timingProof
      self.timingReadFailed = timingReadFailed
    }
  }

  var timingOperations: TranscriptTimingStore.Operations {
    store.timingOperations()
  }

  func readVerifiedHistoryRow(id: UUID, now: Date) async throws -> VerifiedHistoryRow? {
    let read = store.historyRowReader()
    let proof = store.historyRowProofReader()
    return try await runOnStorageWorker {
      let versions = try proof(id)
      let row = try read(id, now)
      guard versions == (try proof(id)) else { throw CocoaError(.fileReadUnknown) }
      return row.map { VerifiedHistoryRow(row: $0, versions: versions) }
    }
  }

  func readVerifiedHistoryRowWithTiming(id: UUID, now: Date) async throws
    -> VerifiedHistoryRowWithTiming?
  {
    let read = store.historyRowReader()
    let proof = store.historyRowProofReader()
    let timingOps = store.timingOperations()
    return try await runOnStorageWorker {
      let versions = try proof(id)
      guard let row = try read(id, now) else { return nil }
      guard
        case .loaded(let timingSidecar, let timingProof, let timingReadFailed) =
          timingOps.loadValidated(for: row),
        versions == (try proof(id)),
        timingProof == timingOps.fileProof(for: id)
      else {
        throw CocoaError(.fileReadUnknown)
      }
      return VerifiedHistoryRowWithTiming(
        row: row, versions: versions, timingSidecar: timingSidecar, timingProof: timingProof,
        timingReadFailed: timingReadFailed)
    }
  }

  /// Reads the current `.timings/<id>.json` proof off the main actor (#5044).
  func timingFileProof(for id: UUID) async -> TranscriptTimingStore.FileProof {
    let timingOps = store.timingOperations()
    return (try? await runOnStorageWorker { timingOps.fileProof(for: id) }) ?? .absent
  }

  func settleTiming(
    _ sidecar: TranscriptTimingSidecar?, forRowID rowID: UUID, expectedAttemptID: UUID?,
    durable: Bool = true
  ) async throws -> TranscriptTimingStore.SaveOutcome {
    let timingOps = store.timingOperations()
    return try await runOnStorageWorker {
      try timingOps.settle(
        sidecar, forRowID: rowID, expectedAttemptID: expectedAttemptID, durable: durable)
    }
  }

  func transcriptRootIdentity() -> TranscriptTimingStore.DirectoryIdentity? {
    store.timingOperations().directoryIdentity()
  }

  func savePendingTiming(
    _ record: TranscriptTimingStore.PendingTimingRecord,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil
  ) async throws {
    let timingOps = store.timingOperations()
    #if DEBUG
      let didSave = pendingTimingDidSaveForTesting
    #endif
    try await runOnStorageWorker {
      try timingOps.savePendingTiming(record, expectedRootIdentity: expectedRootIdentity)
      #if DEBUG
        didSave?()
      #endif
    }
  }

  func acquireInFlightJournalLock(
    for rowID: UUID, expectedAttemptID: UUID?,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil
  ) async -> TranscriptTimingStore.InFlightJournalLock? {
    let timingOps = store.timingOperations()
    return try? await runOnStorageWorker {
      timingOps.acquireInFlightJournalLock(
        for: rowID, expectedAttemptID: expectedAttemptID,
        expectedRootIdentity: expectedRootIdentity)
    }
  }

  func releaseInFlightJournalLock(
    _ lock: TranscriptTimingStore.InFlightJournalLock?, for rowID: UUID, expectedAttemptID: UUID?
  ) async {
    guard let lock else { return }
    let timingOps = store.timingOperations()
    _ = try? await runOnStorageWorker {
      timingOps.releaseInFlightJournalLock(lock.fd, for: rowID, expectedAttemptID: expectedAttemptID)
    }
  }

  @discardableResult
  func clearPendingTiming(
    for rowID: UUID, expectedAttemptID: UUID?, skipIfInFlight: Bool = false,
    onlyIfStale: Bool = false
  ) async -> Bool {
    let timingOps = store.timingOperations()
    return (try? await runOnStorageWorker {
      timingOps.clearPendingTiming(
        for: rowID, expectedAttemptID: expectedAttemptID, skipIfInFlight: skipIfInFlight,
        onlyIfStale: onlyIfStale)
    }) ?? false
  }

  func hasPendingTimingJournal(for rowID: UUID, expectedAttemptID: UUID?) async -> Bool {
    let timingOps = store.timingOperations()
    return (try? await runOnStorageWorker {
      timingOps.hasPendingTimingJournal(for: rowID, expectedAttemptID: expectedAttemptID)
    }) ?? false
  }

  func hasAnyRowTimingFile(for rowID: UUID) async -> Bool {
    let timingOps = store.timingOperations()
    return (try? await runOnStorageWorker {
      timingOps.hasAnyRowTimingFile(for: rowID)
    }) ?? true
  }

  func recoverStartupTiming() async -> (
    records: [TranscriptTimingStore.PendingTimingRecord], reconciled: Bool
  ) {
    var reconciled = await store.waitForTimingReconciliation()
    let timingOps = store.timingOperations()
    if !reconciled {
      reconciled = (try? await runOnStorageWorker { timingOps.reconcileStagedRemovals() }) ?? false
    }
    let (records, journalsComplete) =
      (try? await runOnStorageWorker {
        timingOps.loadPendingTimingRecordsWithStatus()
      }) ?? ([], false)
    return (records, reconciled && journalsComplete)
  }

  enum RowAndTimingProofStatus: Equatable, Sendable {
    case unchanged
    case changed
    case deleted
  }

  func checkRowAndTimingProof(
    id: UUID, versions: [HistoryCatalog.SourceVersion],
    timingProof: TranscriptTimingStore.FileProof
  ) -> RowAndTimingProofStatus {
    let proof = store.historyRowProofReader()
    let liveVersions: [HistoryCatalog.SourceVersion]
    do {
      liveVersions = try proof(id)
    } catch {
      return .changed
    }
    guard liveVersions.contains(where: { !$0.fingerprint.isEmpty }) else {
      return .deleted
    }
    guard liveVersions == versions else { return .changed }
    let timingOps = store.timingOperations()
    return timingOps.fileProof(for: id) == timingProof ? .unchanged : .changed
  }

  func verifyRowAndTimingProof(
    id: UUID, versions: [HistoryCatalog.SourceVersion],
    timingProof: TranscriptTimingStore.FileProof
  ) -> Bool {
    checkRowAndTimingProof(id: id, versions: versions, timingProof: timingProof) == .unchanged
  }

  private func runOnStorageWorker<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      storageWorker.async { continuation.resume(with: Result { try work() }) }
    }
  }

  // MARK: - History transaction queue (#4075 S1)

  /// The FIFO every History command runs through. Its mechanism and reasons live in
  /// `SerialCommandDrain`, shared with the dictionary (#4086).
  private let commands = SerialCommandDrain()

  /// Admits `body` behind every earlier command, synchronously, before the caller first
  /// suspends, and returns its result once it has run.
  func admit<Value: Sendable>(_ body: @escaping @MainActor () async -> Value) async
    -> Value
  {
    await enqueue(body).result()
  }

  /// #3147: admits `body` NOW, synchronously, and returns its receipt to await later. For a
  /// caller that must take its place in the queue before returning, without awaiting (the
  /// dictation pipeline's recording hand-off).
  func enqueue<Value: Sendable>(_ body: @escaping @MainActor () async -> Value)
    -> SerialCommandDrain.Receipt<Value>
  {
    let receipt = commands.enqueue(body)
    #if DEBUG
      commandsAdmittedForTesting += 1
      didAdmitForTesting?(commandsAdmittedForTesting)
    #endif
    return receipt
  }

  func capture<Value: Sendable>(_ work: () async throws -> Value) async -> Result<
    Value, any Error
  > {
    do { return .success(try await work()) } catch { return .failure(error) }
  }

  #if DEBUG
    /// Runs on the durable write's worker thread just before it writes, so a test can hold a
    /// write while it is registered in flight.
    var durableWriteWillStartForTesting: (@Sendable () -> Void)?
    /// Commands admitted so far, so a test knows a caller reached the queue.
    private(set) var commandsAdmittedForTesting = 0
    /// Told the new count after each admission, so a test waits on the admission itself.
    var didAdmitForTesting: (@MainActor (Int) -> Void)?
    /// Runs on the storage worker just before an ordinary write, so a test can hold one.
    var ordinaryWriteWillStartForTesting: (@Sendable () -> Void)?
    /// Runs on the storage worker just after an ordinary write's file landed, before its
    /// publication, so a test can hold that window.
    var ordinaryWriteDidFinishForTesting: (@Sendable () -> Void)?
    /// Runs on the storage worker right after `savePendingTiming` persists a journal (#5044).
    var pendingTimingDidSaveForTesting: (@Sendable () -> Void)?
    /// Returns an injected error before `operations.save(transcript)` runs in `#if DEBUG` tests (#5044).
    var ordinaryWriteErrorForTesting: (@Sendable (Transcript) -> (any Error)?)?
    /// Whether a command is running or waiting.
    var hasQueuedCommandsForTesting: Bool { commands.isBusy }
  #endif
}
