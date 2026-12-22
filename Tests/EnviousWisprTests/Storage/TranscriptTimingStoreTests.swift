import Darwin
@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprStorage

/// Verifies durable timing sidecar persistence (`0o700`/`.metadata_never_index`/`0o600`),
/// shared transcript-root `flock` protection, stale-attempt cleanup, `Operations.remove` /
/// `deleteAll` atomicity, and `HistoryCatalogSources` / `HistoryCatalogSession` isolation (#5044).
#if DEBUG
@MainActor
@Suite("TranscriptTimingStore", .tags(.productOutcome, .localParallel))
struct TranscriptTimingStoreTests {

  private struct Sandbox {
    let parent: URL
    var transcripts: URL { parent.appendingPathComponent("transcripts", isDirectory: true) }
    var meetings: URL { parent.appendingPathComponent("Meetings", isDirectory: true) }
    var catalog: URL { parent.appendingPathComponent("catalog", isDirectory: true) }

    init() {
      parent = TestTemporaryDirectory.url
        .appendingPathComponent("5044-timings-\(UUID().uuidString)", isDirectory: true)
      try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: parent)
    }
  }

  private func makeImportedTranscript(
    id: UUID = UUID(), text: String = "Hello world.", attemptID: UUID = UUID()
  ) -> (row: Transcript, sidecar: TranscriptTimingSidecar) {
    let row = Transcript(
      id: id, text: text, importedFileName: "clip.wav", processedText: text,
      importAttemptID: attemptID)
    let sidecar = TranscriptTimingSidecar(
      attemptID: attemptID,
      textSHA256: MeetingDocumentHash.sha256(text),
      mediaEndMs: 2_000,
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: 5, startMs: 100, endMs: 500, provenance: .word, trackID: 0),
        TranscriptTimingSidecar.Span(
          utf16Start: 6, utf16End: 12, startMs: 550, endMs: 1_200, provenance: .word, trackID: 0),
      ])
    return (row, sidecar)
  }

  @Test("durable settle enforces 0o700/0o600/Spotlight marker and tracks live file proof")
  func durableSettleAndFileProof() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)

    let outcome = try ops.settle(sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    #expect(outcome == .saved)

    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    let targetURL = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcripts)
    let markerURL = timingsDir.appendingPathComponent(".metadata_never_index")

    #expect(FileManager.default.fileExists(atPath: markerURL.path))
    var dirInfo = stat()
    #expect(lstat(timingsDir.path, &dirInfo) == 0)
    #expect((dirInfo.st_mode & 0o777) == 0o700)

    var fileInfo = stat()
    #expect(lstat(targetURL.path, &fileInfo) == 0)
    #expect((fileInfo.st_mode & 0o777) == 0o600)

    guard case .loaded(let loadedSidecar, let loadedProof, _) = ops.loadValidated(for: row) else {
      Issue.record("Expected clean timing load")
      return
    }
    #expect(loadedSidecar == sidecar)
    #expect(loadedProof == ops.fileProof(for: row.id))

    // Cooperating-instance rewrite updates proof cleanly.
    let updatedOutcome = try ops.settle(
      sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    #expect(updatedOutcome == .saved)
    let afterRewriteProof = ops.fileProof(for: row.id)
    #expect(afterRewriteProof != loadedProof)

    // Clearing sidecar when a new accepted attempt has no timing removes file cleanly.
    let clearOutcome = try ops.settle(
      nil, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    #expect(clearOutcome == .saved)
    #expect(ops.fileProof(for: row.id) == .absent)
  }

  @Test("settle refuses stale attempts without creating .timings and respects shared root flock")
  func staleRefusalAndLockContention() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, sidecar) = makeImportedTranscript()

    // No permanent row on disk -> skippedStale, .timings directory is never created lazily.
    let missingOutcome = try ops.settle(
      sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    #expect(missingOutcome == .skippedStale)
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    #expect(!FileManager.default.fileExists(atPath: timingsDir.path))

    try store.save(row)
    let wrongAttempt = UUID()
    let staleAttemptOutcome = try ops.settle(
      sidecar.withAttemptID(wrongAttempt), forRowID: row.id, expectedAttemptID: wrongAttempt)
    #expect(staleAttemptOutcome == .skippedStale)
    #expect(!FileManager.default.fileExists(atPath: timingsDir.path))

    // Holding the shared transcript-root lock blocks timing mutation cleanly.
    let lockPath = sandbox.parent.appendingPathComponent(AppConstants.transcriptsDeleteAllLockName)
    let fd = Darwin.open(lockPath.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    defer { Darwin.close(fd) }

    #expect(throws: (any Error).self) {
      _ = try ops.settle(sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    }
  }

  @Test("Operations.remove unlinks sidecar including alreadyAbsent rows and Delete All cleans .timings")
  func deleteAndDeleteAllCleanup() async throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }

    let store = TranscriptStore(directory: sandbox.transcripts, cleansLeftovers: false)
    let ops = store.timingOperations()
    let (row1, sidecar1) = makeImportedTranscript()
    let (row2, sidecar2) = makeImportedTranscript()
    try store.save(row1)
    try store.save(row2)
    _ = try ops.settle(sidecar1, forRowID: row1.id, expectedAttemptID: row1.importAttemptID)
    _ = try ops.settle(sidecar2, forRowID: row2.id, expectedAttemptID: row2.importAttemptID)

    // Remove row1 deletes both .timings/<row1>.json and row1 JSON.
    let existed = try store.operations().remove(id: row1.id)
    #expect(existed == true)
    #expect(ops.fileProof(for: row1.id) == .absent)

    // Orphan sidecar cleanup when row JSON was already absent still unlinks .timings/<id>.json.
    let orphanRowURL = sandbox.transcripts.appendingPathComponent("\(row2.id.uuidString).json")
    try FileManager.default.removeItem(at: orphanRowURL)
    let orphanExisted = try store.operations().remove(id: row2.id)
    #expect(orphanExisted == false)
    #expect(ops.fileProof(for: row2.id) == .absent)

    // Recreate sidecar then Delete All removes `.timings/` atomically via transcript-root handoff.
    let (row3, sidecar3) = makeImportedTranscript()
    try store.save(row3)
    _ = try ops.settle(sidecar3, forRowID: row3.id, expectedAttemptID: row3.importAttemptID)
    try store.deleteAll()
    await store.deletionCleanupForTesting?.value
    #expect(ops.fileProof(for: row3.id) == .absent)
    #expect(
      !FileManager.default.fileExists(
        atPath: TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts).path))
  }

  @Test("HistoryCatalogSources and HistoryCatalogSession ignore .timings folder and sidecars")
  func catalogWatcherIsolation() async throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }

    let changes = HistorySourceChanges()
    let store = TranscriptStore(directory: sandbox.transcripts, historyChanges: changes)
    let meetings = MeetingStore(root: sandbox.meetings, historyChanges: changes)
    let sources = store.historyCatalogSources(meetings: meetings)

    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    let recoveryDir = TranscriptTimingStore.timingRecoveryDirectory(in: sandbox.transcripts)
    let dummyID = UUID()
    let sidecarURL = TranscriptTimingStore.timingURL(for: dummyID, in: sandbox.transcripts)
    let pendingURL = TranscriptTimingStore.pendingTimingURL(
      for: dummyID, expectedAttemptID: UUID(), in: sandbox.transcripts)
    let markerURL = timingsDir.appendingPathComponent(".metadata_never_index")

    #expect(sources.scope(forPath: timingsDir.path) == nil)
    #expect(sources.scope(forPath: recoveryDir.path) == nil)
    #expect(sources.scope(forPath: pendingURL.path) == nil)
    #expect(sources.scope(forPath: markerURL.path) == nil)
    #expect(sources.scope(forPath: sidecarURL.path) == nil)

    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)

    let session = HistoryCatalogSession(
      changes: changes, sources: sources, directory: sandbox.catalog)
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()

    let countBefore = try await session.itemCount(now: Date())
    #expect(countBefore?.count == 1)

    // Writing `.timings/` and `<rowID>.json` triggers zero catalog rebuilds.
    let outcome = try store.timingOperations().settle(
      sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID)
    #expect(outcome == .saved)
    await session.waitForIndexingForTesting()

    let countAfter = try await session.itemCount(now: Date())
    #expect(countAfter?.count == 1)
  }

  @Test("concurrent timing file replacement retries cleanly or reports changedDuringRead")
  func concurrentTimingFileReplacement() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, initialSidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(try ops.settle(initialSidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    let replacementSidecar = TranscriptTimingSidecar(
      attemptID: initialSidecar.attemptID,
      textSHA256: initialSidecar.textSHA256,
      mediaEndMs: 3_000,
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: 5, startMs: 200, endMs: 700, provenance: .word, trackID: 0)
      ])
    let targetURL = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcripts)

    // Single mid-read replacement retries and loads the replacement sidecar with its matching proof.
    var singleHookCalls = 0
    let retried = ops.loadValidated(for: row) {
      singleHookCalls += 1
      if singleHookCalls == 1 {
        let encoded = try! JSONEncoder().encode(replacementSidecar)
        try! encoded.write(to: targetURL, options: .atomic)
      }
    }
    guard case .loaded(let resolvedSidecar, let resolvedProof, _) = retried else {
      Issue.record("Expected retry after single concurrent write to resolve cleanly")
      return
    }
    #expect(singleHookCalls == 2)
    #expect(resolvedSidecar == replacementSidecar)
    #expect(resolvedProof == ops.fileProof(for: row.id))

    // Persistent concurrent writes across every retry return .changedDuringRead rather than a
    // mismatched nil sidecar paired with the newer proof.
    var alwaysHookCalls = 0
    let conflicted = ops.loadValidated(for: row) {
      alwaysHookCalls += 1
      let dynamicSidecar = TranscriptTimingSidecar(
        attemptID: initialSidecar.attemptID,
        textSHA256: initialSidecar.textSHA256,
        mediaEndMs: 3_000 + alwaysHookCalls,
        spans: replacementSidecar.spans)
      let encoded = try! JSONEncoder().encode(dynamicSidecar)
      try! encoded.write(to: targetURL, options: .atomic)
    }
    #expect(conflicted == .changedDuringRead)
    #expect(alwaysHookCalls == 3)
  }

  @Test("sibling custom-named stores under one parent isolate delete locks and handoff folders (#5044)")
  func siblingStoresIsolateDeleteLock() async throws {
    let parent = TestTemporaryDirectory.url
      .appendingPathComponent("5044-sibling-locks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }

    let dirA = parent.appendingPathComponent("store-a", isDirectory: true)
    let dirB = parent.appendingPathComponent("store-b", isDirectory: true)
    let storeA = TranscriptStore(directory: dirA, cleansLeftovers: false)
    let storeB = TranscriptStore(directory: dirB, cleansLeftovers: false)
    let (rowA, sidecarA) = makeImportedTranscript()
    let (rowB, sidecarB) = makeImportedTranscript()
    try storeA.save(rowA)
    try storeB.save(rowB)

    // Produce a real leftover handoff folder for `storeA`, then hold `storeA`'s flock.
    storeA.deleteAllFaultsForTesting = [.replacement, .restore]
    #expect(throws: (any Error).self) { try storeA.deleteAll() }
    let initialSiblings = try FileManager.default.contentsOfDirectory(atPath: parent.path)
    let aHandoffs = initialSiblings.filter { $0.hasPrefix(".transcripts-handoff-") }
    #expect(aHandoffs.count == 1)
    let aHandoffURL = parent.appendingPathComponent(aHandoffs[0], isDirectory: true)

    let lockURLA = TranscriptStore.sharedRootLockURL(besides: dirA)
    #expect(lockURLA != TranscriptStore.sharedRootLockURL(besides: dirB))
    let fd = Darwin.open(lockURLA.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)

    // Sibling `storeB` startup leftover cleanup must NOT touch `storeA`'s handoff folder, even
    // while `storeB` acquires its own independent lock.
    let siblingCleaner = TranscriptStore(directory: dirB, cleansLeftovers: true)
    await siblingCleaner.leftoverCleanupForTesting?.value
    #expect(FileManager.default.fileExists(atPath: aHandoffURL.path))

    // Sibling `storeB` settles and deletes cleanly with zero contention on `storeA`'s lock.
    #expect(
      try storeB.timingOperations().settle(
        sidecarB, forRowID: rowB.id, expectedAttemptID: rowB.importAttemptID) == .saved)
    #expect(try storeB.operations().remove(id: rowB.id) == true)

    // Meanwhile another caller targeting the SAME `storeA` still sees the lock contention.
    #expect(throws: (any Error).self) {
      _ = try storeA.timingOperations().settle(
        sidecarA, forRowID: rowA.id, expectedAttemptID: rowA.importAttemptID)
    }
    #expect(throws: (any Error).self) {
      _ = try storeA.operations().remove(id: rowA.id)
    }

    // Releasing `storeA`'s lock lets `storeA`'s own startup cleanup finish removing `storeA`'s handoff.
    Darwin.close(fd)
    let ownerCleaner = TranscriptStore(directory: dirA, cleansLeftovers: true)
    await ownerCleaner.leftoverCleanupForTesting?.value
    #expect(!FileManager.default.fileExists(atPath: aHandoffURL.path))
  }

  @Test("ENOTDIR on blocked .timings path does not block History row deletion or nil timing settle (#5044)")
  func enotdirOnTimingsDoesNotBlockRemovalOrNilSettle() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let pendingDir = sandbox.transcripts.appendingPathComponent("pending", isDirectory: true)
    try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)

    // Plain dictation (both permanent and pending copy) and an imported row.
    let dictation = Transcript(text: "Quick note")
    let (imported, _) = makeImportedTranscript()
    try store.save(dictation)
    try Data("pending".utf8).write(
      to: pendingDir.appendingPathComponent("\(dictation.id.uuidString).json"))
    try store.save(imported)

    // Replace `.timings` with a regular file so every `lstat(.timings/<id>.json)` fails with ENOTDIR.
    let timingsBlocker = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    try Data("blocked".utf8).write(to: timingsBlocker)
    #expect(ops.fileProof(for: dictation.id) == .unreadable(ENOTDIR))

    // Deleting both ordinary dictation (including its pending copy) and imported rows succeeds.
    #expect(try store.operations().remove(id: dictation.id) == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(dictation.id.uuidString).json").path))
    #expect(
      !FileManager.default.fileExists(
        atPath: pendingDir.appendingPathComponent("\(dictation.id.uuidString).json").path))

    #expect(try store.operations().remove(id: imported.id) == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(imported.id.uuidString).json").path))

    // Clearing a nil sidecar on an existing row also treats ENOTDIR as already absent.
    let second = Transcript(
      id: UUID(), text: "Hello", importedFileName: "clip.wav", importAttemptID: UUID())
    try store.save(second)
    #expect(try ops.settle(nil, forRowID: second.id, expectedAttemptID: second.importAttemptID) == .saved)
  }

  @Test("single-row deletion succeeds without lock creation when disk/parent refuses O_CREAT on timing-free rows (#5044)")
  func deleteRowWithoutTimingSucceedsWhenLockCannotBeCreated() async throws {
    // 1. Plain dictation row with no `.timings` and no pre-created lock file still deletes when
    //    creating the lock file fails (e.g. full disk / read-only parent).
    let sandbox = Sandbox()
    defer {
      _ = chmod(sandbox.parent.path, 0o700)
      sandbox.cleanup()
    }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let dictation = Transcript(text: "Dictation without subtitles")
    try store.save(dictation)

    let lockPath = TranscriptStore.sharedRootLockURL(besides: sandbox.transcripts).path
    #expect(!FileManager.default.fileExists(atPath: lockPath))
    #expect(chmod(sandbox.parent.path, 0o500) == 0)

    #expect(try store.operations().remove(id: dictation.id) == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(dictation.id.uuidString).json").path))

    // 2. When a timing sidecar DOES exist while lock creation fails, deletion still refuses
    //    rather than risking an orphaned timing sidecar.
    let sandbox2 = Sandbox()
    defer {
      _ = chmod(sandbox2.parent.path, 0o700)
      sandbox2.cleanup()
    }
    let store2 = TranscriptStore(directory: sandbox2.transcripts)
    // A late start-up pass could make the lock file again after this test removes it.
    try #require(await store2.waitForTimingReconciliation())
    let (imported, sidecar) = makeImportedTranscript()
    try store2.save(imported)
    #expect(
      try store2.timingOperations().settle(
        sidecar, forRowID: imported.id, expectedAttemptID: imported.importAttemptID) == .saved)
    let lockURL2 = TranscriptStore.sharedRootLockURL(besides: sandbox2.transcripts)
    try? FileManager.default.removeItem(at: lockURL2)
    #expect(chmod(sandbox2.parent.path, 0o500) == 0)

    #expect(throws: (any Error).self) {
      _ = try store2.operations().remove(id: imported.id)
    }
    #expect(
      FileManager.default.fileExists(
        atPath: sandbox2.transcripts.appendingPathComponent("\(imported.id.uuidString).json").path))
  }

  @Test("single-row deletion removes orphaned temporary timing files under lock while keeping sibling temp files (#5044)")
  func removeUnlinksOrphanedTemporaryTimingFiles() async throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    // A late start-up pass would sweep the orphaned `.tmp` files that this test makes.
    try #require(await store.waitForTimingReconciliation())
    let (rowA, sidecarA) = makeImportedTranscript()
    let (rowB, _) = makeImportedTranscript()
    try store.save(rowA)
    try store.save(rowB)
    #expect(
      try store.timingOperations().settle(
        sidecarA, forRowID: rowA.id, expectedAttemptID: rowA.importAttemptID) == .saved)

    let orphanTmpA = TranscriptTimingStore.timingStagingDirectory(
      for: rowA.id, in: sandbox.transcripts
    ).appendingPathComponent(".\(rowA.id.uuidString).\(UUID().uuidString).tmp")
    let orphanTmpB = TranscriptTimingStore.timingStagingDirectory(
      for: rowB.id, in: sandbox.transcripts
    ).appendingPathComponent(".\(rowB.id.uuidString).\(UUID().uuidString).tmp")
    try FileManager.default.createDirectory(
      at: orphanTmpA.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: orphanTmpB.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("orphanA".utf8).write(to: orphanTmpA)
    try Data("orphanB".utf8).write(to: orphanTmpB)

    #expect(try store.operations().remove(id: rowA.id) == true)
    #expect(TranscriptTimingStore.fileProof(for: rowA.id, in: sandbox.transcripts) == .absent)
    #expect(!FileManager.default.fileExists(atPath: orphanTmpA.path))
    #expect(FileManager.default.fileExists(atPath: orphanTmpB.path))

    // If lock creation fails while an orphaned `.tmp` file exists for rowB, deletion refuses
    // instead of abandoning that `.tmp` file.
    let sandbox2 = Sandbox()
    defer {
      _ = chmod(sandbox2.parent.path, 0o700)
      sandbox2.cleanup()
    }
    let store2 = TranscriptStore(directory: sandbox2.transcripts)
    try #require(await store2.waitForTimingReconciliation())
    let (rowC, _) = makeImportedTranscript()
    try store2.save(rowC)
    let stagingDirC = TranscriptTimingStore.timingStagingDirectory(
      for: rowC.id, in: sandbox2.transcripts)
    try FileManager.default.createDirectory(at: stagingDirC, withIntermediateDirectories: true)
    let orphanTmpC = stagingDirC.appendingPathComponent(".\(rowC.id.uuidString).\(UUID().uuidString).tmp")
    try Data("orphanC".utf8).write(to: orphanTmpC)
    let lockURL2 = TranscriptStore.sharedRootLockURL(besides: sandbox2.transcripts)
    try? FileManager.default.removeItem(at: lockURL2)
    #expect(chmod(sandbox2.parent.path, 0o500) == 0)

    #expect(throws: (any Error).self) {
      _ = try store2.operations().remove(id: rowC.id)
    }
    #expect(FileManager.default.fileExists(atPath: orphanTmpC.path))
  }

  @Test("failed transcript delete restores timing sidecar and unreadable .timings still allows dictation delete (#5044)")
  func failedTranscriptDeleteRestoresTimingAndUnreadableTimingsAllowsDictationDelete() throws {
    // 1. Locked imported transcript: `transcripts/` is read-only (`0o500`) while `.timings/`
    //    remains writable (`0o700`). Deleting the imported row fails, keeps the transcript JSON,
    //    AND atomically restores `.timings/<id>.json` with no leftover `.deleting-*.tmp` file.
    let sandbox = Sandbox()
    defer {
      _ = chmod(sandbox.transcripts.path, 0o700)
      sandbox.cleanup()
    }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (imported, sidecar) = makeImportedTranscript()
    try store.save(imported)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: imported.id, expectedAttemptID: imported.importAttemptID) == .saved)
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    #expect(chmod(sandbox.transcripts.path, 0o500) == 0)

    #expect(throws: (any Error).self) {
      _ = try store.operations().remove(id: imported.id)
    }
    #expect(chmod(sandbox.transcripts.path, 0o700) == 0)
    #expect(
      FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(imported.id.uuidString).json").path))
    #expect(
      TranscriptTimingStore.loadValidated(for: imported, in: sandbox.transcripts).sidecar == sidecar)
    let remainingStagingDir = TranscriptTimingStore.timingStagingDirectory(
      for: imported.id, in: sandbox.transcripts)
    #expect(!FileManager.default.fileExists(atPath: remainingStagingDir.path))

    // 2. Unreadable `.timings/` (`0o000`): deleting an otherwise writable plain dictation row
    //    skips scanning `.timings/` and succeeds, while deleting the imported row still fails.
    let dictation = Transcript(text: "Plain dictation without subtitles")
    try store.save(dictation)
    #expect(chmod(timingsDir.path, 0o000) == 0)
    defer { _ = chmod(timingsDir.path, 0o700) }

    #expect(try store.operations().remove(id: dictation.id) == true)
    #expect(
      !FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(dictation.id.uuidString).json").path))

    #expect(throws: (any Error).self) {
      _ = try store.operations().remove(id: imported.id)
    }
    #expect(
      FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(imported.id.uuidString).json").path))
  }

  @Test("reopening store reconciles interrupted staged deletions: restores live rows and removes orphans (#5044)")
  func interruptedDeletionReconcilesStagedTimingOnReopen() async throws {
    // 1. Live row survives a crash/force-quit between staging timing and deleting the row JSON:
    //    reopening the store restores `.timings/<id>.json` intact and clears `.deleting-*.tmp`.
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let (liveRow, sidecar) = makeImportedTranscript()
    do {
      let store = TranscriptStore(directory: sandbox.transcripts)
      await store.timingReconciliationForTesting?.value
      try store.save(liveRow)
      #expect(
        try store.timingOperations().settle(
          sidecar, forRowID: liveRow.id, expectedAttemptID: liveRow.importAttemptID) == .saved)
      try store.timingOperations().savePendingTiming(
        TranscriptTimingStore.PendingTimingRecord(
          rowID: liveRow.id, expectedAttemptID: liveRow.importAttemptID, sidecar: sidecar))
      _ = try TranscriptTimingStore.stageRowTimingForRemoval(
        for: liveRow.id, in: sandbox.transcripts)
      #expect(TranscriptTimingStore.fileProof(for: liveRow.id, in: sandbox.transcripts) == .absent)
    }

    let reopened = TranscriptStore(directory: sandbox.transcripts)
    await reopened.timingReconciliationForTesting?.value
    #expect(
      TranscriptTimingStore.loadValidated(for: liveRow, in: sandbox.transcripts).sidecar == sidecar)
    let restoredPending = reopened.timingOperations().loadPendingTimingRecords()
    #expect(restoredPending.count == 1)
    #expect(restoredPending.first?.rowID == liveRow.id)
    #expect(restoredPending.first?.expectedAttemptID == liveRow.importAttemptID)
    let liveStagingDir = TranscriptTimingStore.timingStagingDirectory(
      for: liveRow.id, in: sandbox.transcripts)
    let liveRecoveryRowDir = TranscriptTimingStore.pendingTimingRowDirectory(
      for: liveRow.id, in: sandbox.transcripts)
    #expect(!FileManager.default.fileExists(atPath: liveStagingDir.path))
    let remainingRecoveryTmp = (try? FileManager.default.contentsOfDirectory(atPath: liveRecoveryRowDir.path))?
      .filter { $0.contains(".deleting-") } ?? []
    #expect(remainingRecoveryTmp.isEmpty)

    // 2. When the row JSON WAS already deleted before exit, reopening discards `.deleting-*.tmp`
    //    without leaving orphaned timing files.
    let sandbox2 = Sandbox()
    defer { sandbox2.cleanup() }
    let (deletedRow, deletedSidecar) = makeImportedTranscript()
    let store2 = TranscriptStore(directory: sandbox2.transcripts)
    await store2.timingReconciliationForTesting?.value
    try store2.save(deletedRow)
    #expect(
      try store2.timingOperations().settle(
        deletedSidecar, forRowID: deletedRow.id, expectedAttemptID: deletedRow.importAttemptID)
        == .saved)
    _ = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: deletedRow.id, in: sandbox2.transcripts)
    try FileManager.default.removeItem(
      at: sandbox2.transcripts.appendingPathComponent("\(deletedRow.id.uuidString).json"))

    let reopened2 = TranscriptStore(directory: sandbox2.transcripts)
    await reopened2.timingReconciliationForTesting?.value
    #expect(
      TranscriptTimingStore.fileProof(for: deletedRow.id, in: sandbox2.transcripts) == .absent)
    let deletedStagingDir = TranscriptTimingStore.timingStagingDirectory(
      for: deletedRow.id, in: sandbox2.transcripts)
    #expect(!FileManager.default.fileExists(atPath: deletedStagingDir.path))
  }

  @Test("clearPendingTiming checks attempt identity under shared lock and .timing-recovery stays lazy (#5044)")
  func clearPendingTimingRespectsAttemptIdentityAndLazyRecoveryDir() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let recoveryDir = TranscriptTimingStore.timingRecoveryDirectory(in: sandbox.transcripts)
    #expect(!FileManager.default.fileExists(atPath: recoveryDir.path))
    #expect(ops.loadPendingTimingRecords().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: recoveryDir.path))

    let attempt1 = UUID()
    let attempt2 = UUID()
    let (row, sidecar2) = makeImportedTranscript(attemptID: attempt2)
    try ops.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: row.id, expectedAttemptID: attempt2, sidecar: sidecar2))
    #expect(FileManager.default.fileExists(atPath: recoveryDir.path))

    // Clearing attempt1 or mismatched attempt identity leaves attempt2's journal intact.
    ops.clearPendingTiming(for: row.id, expectedAttemptID: attempt1)
    #expect(ops.loadPendingTimingRecords().count == 1)
    #expect(ops.loadPendingTimingRecords().first?.expectedAttemptID == attempt2)

    // Matching attempt identity clears attempt2 cleanly.
    ops.clearPendingTiming(for: row.id, expectedAttemptID: attempt2)
    #expect(ops.loadPendingTimingRecords().isEmpty)
  }

  @Test("reconcileStagedRemovals preserves staged timing file when rename fails under folder ACL (#5044)")
  func reconcilePreservesStagedTimingWhenRenameBlockedByACL() throws {
    let sandbox = Sandbox()
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    func clearTimingsACL() {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", timingsDir.path]
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      clearTimingsACL()
      sandbox.cleanup()
    }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
    let staged = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    let stagedURL = try #require(staged.stagedURL)

    // Block `add_file` on `.timings/` (denying `rename` while still allowing `unlink`).
    let aclProc = Process()
    aclProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    aclProc.arguments = ["+a", "user:\(NSUserName()) deny add_file", timingsDir.path]
    try aclProc.run()
    aclProc.waitUntilExit()
    #expect(aclProc.terminationStatus == 0)

    #expect(!TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(FileManager.default.fileExists(atPath: stagedURL.path))
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcripts) == .absent)

    // Removing the ACL lets the next recovery pass restore `.timings/<id>.json` intact.
    clearTimingsACL()
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)
  }

  @Test(
    "Retried delete preserves pre-existing .deleting-*.tmp recovery files across failed delete and removes them once delete commits (#5044)"
  )
  func retriedDeletePreservesStagedRecoveryFilesUntilCommit() throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(try ops.settle(sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    let firstStage = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    let firstStagedURL = try #require(firstStage.stagedURL)
    #expect(FileManager.default.fileExists(atPath: firstStagedURL.path))

    // Second delete attempt (while pre-existing `.deleting-*.tmp` is the sole recovery copy)
    // must keep `firstStagedURL` intact if the second delete also fails/restores.
    let secondStage = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    #expect(secondStage.stagedURL == nil)
    #expect(secondStage.preExistingStaged.contains { $0.originalURL == firstStagedURL })
    TranscriptTimingStore.restoreStagedRowTiming(secondStage)
    #expect(FileManager.default.fileExists(atPath: firstStagedURL.path))

    // Reconcile recovers `firstStagedURL` back to `.timings/<id>.json`.
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(!FileManager.default.fileExists(atPath: firstStagedURL.path))
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)

    // Once delete commits, pre-existing staged recovery files are cleaned up.
    let stageAgain = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    let secondRecovered = try #require(stageAgain.stagedURL)
    let thirdStage = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    try TranscriptTimingStore.commitStagedRowTimingRemoval(thirdStage)
    #expect(!FileManager.default.fileExists(atPath: secondRecovered.path))
  }

  @Test(
    "acquireInFlightJournalLock respects shared Delete All lock and never creates .timing-recovery inside replacement folder (#5044)"
  )
  func acquireInFlightJournalLockRespectsDeleteAllLock() throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, _) = makeImportedTranscript()
    try store.save(row)

    var callbackRan = false
    var acquiredDuringDeleteAll: TranscriptTimingStore.InFlightJournalLock?
    var recoveryDirExistedDuringDeleteAll = true
    store.deleteAllReplacementReadyForTesting = {
      callbackRan = true
      acquiredDuringDeleteAll = TranscriptTimingStore.acquireInFlightJournalLock(
        for: UUID(), expectedAttemptID: UUID(), in: sandbox.transcripts)
      let recoveryDir = TranscriptTimingStore.timingRecoveryDirectory(in: sandbox.transcripts)
      recoveryDirExistedDuringDeleteAll = FileManager.default.fileExists(atPath: recoveryDir.path)
    }

    try store.deleteAll()
    awaitCleanupIfNeeded(of: store)
    #expect(callbackRan)
    #expect(acquiredDuringDeleteAll == nil)
    #expect(!recoveryDirExistedDuringDeleteAll)
  }

  private func awaitCleanupIfNeeded(of store: TranscriptStore) {
    _ = store.deletionCleanupForTesting
  }

  @Test(
    "Immutable pre-existing staged timing file fails row deletion BEFORE removing transcript JSON (#5044)"
  )
  func immutableStagedTimingFailsBeforeDeletingTranscript() throws {
    let sandbox = try Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
    let staged = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcripts)
    let stagedURL = try #require(staged.stagedURL)

    func setImmutable(_ flag: String, at url: URL) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
      proc.arguments = [flag, url.path]
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      setImmutable("nouchg", at: stagedURL)
      sandbox.cleanup()
    }

    setImmutable("uchg", at: stagedURL)
    let rowURL = sandbox.transcripts.appendingPathComponent("\(row.id.uuidString).json")
    #expect(throws: (any Error).self) {
      try store.operations().remove(id: row.id)
    }
    #expect(FileManager.default.fileExists(atPath: rowURL.path))
    #expect(FileManager.default.fileExists(atPath: stagedURL.path))

    setImmutable("nouchg", at: stagedURL)
    let removed = try store.operations().remove(id: row.id)
    #expect(removed)
    #expect(!FileManager.default.fileExists(atPath: rowURL.path))
    #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
  }

  @Test(
    "Plain dictation deletion bypasses held root lock while imported deletion retries transient contention (#5044)"
  )
  func dictationDeleteSucceedsWhileSharedLockHeldAndImportedDeleteRetriesTransientContention()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)

    let dictation = Transcript(text: "Ordinary dictation row")
    let (imported, sidecar) = makeImportedTranscript()
    try store.save(dictation)
    try store.save(imported)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: imported.id, expectedAttemptID: imported.importAttemptID) == .saved)

    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcripts)
    let lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(lockFD >= 0)
    #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)

    // 1. Plain dictation deletes cleanly without blocking on or failing from the held shared lock.
    let ops = store.operations()
    let dictationRemoved = try ops.remove(id: dictation.id)
    #expect(dictationRemoved)
    #expect(
      !FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(dictation.id.uuidString).json").path))

    // 2. Imported row deletion off-main retries transient contention and completes after unlock.
    TranscriptStore.setDeleteAllLockContentionHookForTesting(besides: sandbox.transcripts) {
      flock(lockFD, LOCK_UN)
      Darwin.close(lockFD)
    }
    defer { TranscriptStore.setDeleteAllLockContentionHookForTesting(besides: sandbox.transcripts, nil) }
    let importedRemoved = try await Task.detached(priority: .userInitiated) {
      try ops.remove(id: imported.id)
    }.value
    #expect(importedRemoved)
    #expect(
      FileManager.default.fileExists(
        atPath: sandbox.transcripts.appendingPathComponent("\(imported.id.uuidString).json").path)
        == false)
    #expect(TranscriptTimingStore.fileProof(for: imported.id, in: sandbox.transcripts) == .absent)
  }

  private func measureStagingSelectedDeletions() throws -> Duration {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    try FileManager.default.createDirectory(at: timingsDir, withIntermediateDirectories: true)

    // Seed 2,000 unrelated timing sidecar files in `.timings/`.
    let dummyData = Data("{}".utf8)
    for _ in 0..<2_000 {
      let url = timingsDir.appendingPathComponent("\(UUID().uuidString).json")
      FileManager.default.createFile(atPath: url.path, contents: dummyData)
    }

    var targetRows: [Transcript] = []
    targetRows.reserveCapacity(100)
    for _ in 0..<100 {
      let (row, sidecar) = makeImportedTranscript()
      try store.save(row)
      #expect(
        try store.timingOperations().settle(
          sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
      targetRows.append(row)
    }

    let ops = store.operations()
    let elapsed = try ContinuousClock().measure {
      for row in targetRows {
        let removed = try ops.remove(id: row.id)
        #expect(removed)
      }
    }
    for row in targetRows {
      #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcripts) == .absent)
    }
    return elapsed
  }

  @Test(
    "Staging selected timing deletions clears target timing files (#5044)"
  )
  func stagingSelectedDeletionsClearsTargetTimingFiles() throws {
    _ = try measureStagingSelectedDeletions()
  }

  @Test(
    "Staging selected timing deletions completes without scanning unrelated timing files (#5044)",
    .tags(.realBoundary), .realBoundaryRun
  )
  func stagingSelectedDeletionsDoesNotScanUnrelatedTimingFiles() throws {
    let elapsed = try measureStagingSelectedDeletions()
    #expect(elapsed < .seconds(2))
  }

  @Test(
    "Operations.remove restores transcript row intact when timing staging delete fails under ACL (#5044)"
  )
  func failedTimingCommitUnderStagingDeleteACLRestoresTranscriptRow() async throws {
    let sandbox = Sandbox()
    let stagingDir = sandbox.transcripts
      .appendingPathComponent(".timings", isDirectory: true)
      .appendingPathComponent(".staging", isDirectory: true)
    func clearStagingACL() {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", stagingDir.path]
      try? proc.run()
      proc.waitUntilExit()
      if let children = try? FileManager.default.subpathsOfDirectory(atPath: stagingDir.path) {
        for rel in children.reversed() {
          let child = stagingDir.appendingPathComponent(rel)
          let childProc = Process()
          childProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
          childProc.arguments = ["-N", child.path]
          try? childProc.run()
          childProc.waitUntilExit()
        }
      }
    }
    defer {
      clearStagingACL()
      sandbox.cleanup()
    }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    let aclProc = Process()
    aclProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    aclProc.arguments = [
      "+a", "user:\(NSUserName()) deny delete,delete_child,file_inherit,directory_inherit",
      stagingDir.path,
    ]
    try aclProc.run()
    aclProc.waitUntilExit()
    #expect(aclProc.terminationStatus == 0)

    #expect(throws: (any Error).self) {
      try store.operations().remove(id: row.id)
    }

    let restoredRows = try await store.loadAll()
    let restoredRow = try #require(restoredRows.first { $0.id == row.id })
    #expect(restoredRow.id == row.id)
    #expect(restoredRow.text == row.text)

    clearStagingACL()
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)
  }

  @Test(
    "reconcileStagedRemovals finishes interrupted timed row deletes without stranding hidden copies (#5044)"
  )
  func reconcileStagedRemovalsFinishesInterruptedTimedRowDeleteWithoutStrandingHiddenCopy()
    async throws
  {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let meetings = MeetingStore(root: sandbox.meetings)
    let catalogSources = HistoryCatalogSources(
      transcriptDirectory: sandbox.transcripts,
      readTranscript: { _ in nil },
      meetings: meetings)

    // Case 1: Crash after staging timing + row JSON, before timing removal ran.
    let (row1, sidecar1) = makeImportedTranscript()
    try store.save(row1)
    #expect(
      try store.timingOperations().settle(
        sidecar1, forRowID: row1.id, expectedAttemptID: row1.importAttemptID) == .saved)
    let stagedTiming1 = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row1.id, in: sandbox.transcripts)
    let rowDir1 = try TranscriptTimingStore.prepareRowDeletionStagingDir(
      for: row1.id, in: sandbox.transcripts)
    let stagedRow1 = TranscriptTimingStore.stagedRowDeletionURL(
      for: row1.id, isPending: false, rollbackID: UUID().uuidString, in: rowDir1)
    #expect(catalogSources.scope(forPath: stagedRow1.path) == nil)
    let canonicalRow1 = sandbox.transcripts.appendingPathComponent("\(row1.id.uuidString).json")
    try FileManager.default.moveItem(at: canonicalRow1, to: stagedRow1)

    #expect(stagedTiming1.hasAnyStagedFiles)
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(try await store.loadAll().isEmpty)
    #expect(FileManager.default.fileExists(atPath: stagedRow1.path) == false)
    #expect(TranscriptTimingStore.fileProof(for: row1.id, in: sandbox.transcripts) == .absent)

    // Case 2: Crash after commitStagedRowTimingRemoval deleted timing, before row .tmp unlink.
    let (row2, _) = makeImportedTranscript()
    try store.save(row2)
    let rowDir2 = try TranscriptTimingStore.prepareRowDeletionStagingDir(
      for: row2.id, in: sandbox.transcripts)
    let stagedRow2 = TranscriptTimingStore.stagedRowDeletionURL(
      for: row2.id, isPending: false, rollbackID: UUID().uuidString, in: rowDir2)
    let canonicalRow2 = sandbox.transcripts.appendingPathComponent("\(row2.id.uuidString).json")
    try FileManager.default.moveItem(at: canonicalRow2, to: stagedRow2)

    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(try await store.loadAll().isEmpty)
    #expect(FileManager.default.fileExists(atPath: stagedRow2.path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.rowDeletionStagingRoot(in: sandbox.transcripts).path) == false)
  }

  @Test(
    "reconcileStagedRemovals restores staged transcript row when timing delete fails under ACL (#5044)"
  )
  func reconcileStagedRemovalsRestoresStagedRowWhenTimingDeleteFailsUnderACL() async throws {
    let sandbox = Sandbox()
    let stagingDir = TranscriptTimingStore.timingStagingRoot(in: sandbox.transcripts)
    func clearStagingACL() {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", stagingDir.path]
      try? proc.run()
      proc.waitUntilExit()
      if let children = try? FileManager.default.subpathsOfDirectory(atPath: stagingDir.path) {
        for rel in children.reversed() {
          let child = stagingDir.appendingPathComponent(rel)
          let childProc = Process()
          childProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
          childProc.arguments = ["-N", child.path]
          try? childProc.run()
          childProc.waitUntilExit()
        }
      }
    }
    defer {
      clearStagingACL()
      sandbox.cleanup()
    }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    let aclProc = Process()
    aclProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    aclProc.arguments = [
      "+a", "user:\(NSUserName()) deny delete,delete_child,file_inherit,directory_inherit",
      stagingDir.path,
    ]
    try aclProc.run()
    aclProc.waitUntilExit()
    #expect(aclProc.terminationStatus == 0)

    _ = try TranscriptTimingStore.stageRowTimingForRemoval(for: row.id, in: sandbox.transcripts)
    let rowDir = try TranscriptTimingStore.prepareRowDeletionStagingDir(
      for: row.id, in: sandbox.transcripts)
    let stagedRow = TranscriptTimingStore.stagedRowDeletionURL(
      for: row.id, isPending: false, rollbackID: UUID().uuidString, in: rowDir)
    let canonicalRow = sandbox.transcripts.appendingPathComponent("\(row.id.uuidString).json")
    try FileManager.default.moveItem(at: canonicalRow, to: stagedRow)

    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts) == false)
    let loadedRows = try await store.loadAll()
    #expect(loadedRows.map(\.id) == [row.id])
    #expect(FileManager.default.fileExists(atPath: stagedRow.path) == false)

    clearStagingACL()
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)
  }

  @Test(
    "Failed delete with blocked row restore records rollback intent and recovers both row and timing on relaunch (#5044)"
  )
  func failedDeleteWithBlockedRowRestoreRecoversBothRowAndTimingOnRelaunch() async throws {
    let sandbox = Sandbox()
    let stagingDir = TranscriptTimingStore.timingStagingRoot(in: sandbox.transcripts)
    func clearACL(at url: URL) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", url.path]
      try? proc.run()
      proc.waitUntilExit()
      if let children = try? FileManager.default.subpathsOfDirectory(atPath: url.path) {
        for rel in children.reversed() {
          let child = url.appendingPathComponent(rel)
          let childProc = Process()
          childProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
          childProc.arguments = ["-N", child.path]
          try? childProc.run()
          childProc.waitUntilExit()
        }
      }
    }
    defer {
      clearACL(at: sandbox.transcripts)
      clearACL(at: stagingDir)
      sandbox.cleanup()
    }

    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    let stagingACL = Process()
    stagingACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
    stagingACL.arguments = [
      "+a", "user:\(NSUserName()) deny delete,delete_child,file_inherit,directory_inherit",
      stagingDir.path,
    ]
    try stagingACL.run()
    stagingACL.waitUntilExit()
    #expect(stagingACL.terminationStatus == 0)

    let transcriptsAddACL = Process()
    transcriptsAddACL.executableURL = URL(fileURLWithPath: "/bin/chmod")
    transcriptsAddACL.arguments = [
      "+a", "user:\(NSUserName()) deny add_file",
      sandbox.transcripts.path,
    ]
    try transcriptsAddACL.run()
    transcriptsAddACL.waitUntilExit()
    #expect(transcriptsAddACL.terminationStatus == 0)

    #expect(throws: (any Error).self) {
      try store.operations().remove(id: row.id)
    }

    let canonicalRow = sandbox.transcripts.appendingPathComponent("\(row.id.uuidString).json")
    #expect(FileManager.default.fileExists(atPath: canonicalRow.path) == false)
    let rowStagingDir = TranscriptTimingStore.rowDeletionStagingDirectory(
      for: row.id, in: sandbox.transcripts)
    let stagedNames = (try? FileManager.default.contentsOfDirectory(atPath: rowStagingDir.path)) ?? []
    #expect(stagedNames.contains(where: { $0.contains(".row-restoring-") }))

    clearACL(at: sandbox.transcripts)
    clearACL(at: stagingDir)
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    let restoredRows = try await store.loadAll()
    #expect(restoredRows.map(\.id) == [row.id])
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.rowDeletionStagingRoot(in: sandbox.transcripts).path) == false)
  }

  @Test(
    "Failed pending-journal cleanup during Operations.remove preserves valid .timings sidecar (#5044)"
  )
  func failedJournalCleanupDuringDeletePreservesValidTimingSidecar() async throws {
    let sandbox = Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    let rowRecoveryDir = TranscriptTimingStore.pendingTimingRowDirectory(
      for: row.id, in: sandbox.transcripts)
    func clearRecoveryACL() {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", rowRecoveryDir.path]
      try? proc.run()
      proc.waitUntilExit()
      if let children = try? FileManager.default.subpathsOfDirectory(atPath: rowRecoveryDir.path) {
        for rel in children.reversed() {
          let child = rowRecoveryDir.appendingPathComponent(rel)
          let childProc = Process()
          childProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
          childProc.arguments = ["-N", child.path]
          try? childProc.run()
          childProc.waitUntilExit()
        }
      }
    }
    defer {
      clearRecoveryACL()
      sandbox.cleanup()
    }

    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
    let pendingRecord = TranscriptTimingStore.PendingTimingRecord(
      rowID: row.id, expectedAttemptID: row.importAttemptID, sidecar: sidecar)
    try TranscriptTimingStore.savePendingTiming(pendingRecord, in: sandbox.transcripts)

    let aclProc = Process()
    aclProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    aclProc.arguments = [
      "+a", "user:\(NSUserName()) deny delete,delete_child,file_inherit,directory_inherit",
      rowRecoveryDir.path,
    ]
    try aclProc.run()
    aclProc.waitUntilExit()
    #expect(aclProc.terminationStatus == 0)

    #expect(throws: (any Error).self) {
      try store.operations().remove(id: row.id)
    }

    let remainingRows = try await store.loadAll()
    #expect(remainingRows.map(\.id) == [row.id])
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcripts).sidecar == sidecar)
  }

  @Test("isOutOfSpaceError recognizes typed MeetingStore sync ENOSPC/EDQUOT errors (#5044)")
  func isOutOfSpaceErrorRecognizesTypedSyncErrors() {
    #expect(TranscriptTimingStore.isOutOfSpaceError(MeetingStore.StoreError.syncFailed(ENOSPC)))
    #expect(TranscriptTimingStore.isOutOfSpaceError(MeetingStore.StoreError.syncFailed(EDQUOT)))
    #expect(
      TranscriptTimingStore.isOutOfSpaceError(
        MeetingStore.CompactionError.fileStepFailed(
          stage: "sync", file: "seg.m4a", errno: ENOSPC)))
    #expect(
      TranscriptTimingStore.isOutOfSpaceError(
        NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
    #expect(TranscriptTimingStore.isOutOfSpaceError(CocoaError(.fileWriteOutOfSpace)))
    #expect(TranscriptTimingStore.isOutOfSpaceError(MeetingStore.StoreError.syncFailed(EIO)) == false)
    #expect(TranscriptTimingStore.isOutOfSpaceError(MeetingStore.StoreError.meetingMissing) == false)
  }

  @Test(
    "Timed row deletion succeeds when add_subdirectory is denied and still rolls back on immutable timing (#5044)"
  )
  func timedRowDeletionSucceedsWithoutSubdirectoryAllocationAndPreservesRollback() async throws {
    let sandbox = try Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let row = Transcript(
      text: "Zero mkdir delete row", importedFileName: "zero-mkdir.wav", importAttemptID: UUID())
    let immutableRow = Transcript(
      text: "Protected under no-mkdir", importedFileName: "protected-nomkdir.wav",
      importAttemptID: UUID())
    let rowSidecar = TranscriptTimingSidecar(
      attemptID: row.importAttemptID,
      textSHA256: MeetingDocumentHash.sha256(row.text),
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: row.text.utf16.count, startMs: 0, endMs: 1_000,
          provenance: .word, trackID: 0)
      ])
    let immutableSidecar = TranscriptTimingSidecar(
      attemptID: immutableRow.importAttemptID,
      textSHA256: MeetingDocumentHash.sha256(immutableRow.text),
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: immutableRow.text.utf16.count, startMs: 0, endMs: 1_000,
          provenance: .word, trackID: 0)
      ])

    try store.save(row)
    try store.save(immutableRow)
    #expect(
      try store.timingOperations().settle(
        rowSidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
    #expect(
      try store.timingOperations().settle(
        immutableSidecar, forRowID: immutableRow.id, expectedAttemptID: immutableRow.importAttemptID)
        == .saved)

    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    let immutableTimingURL = TranscriptTimingStore.timingURL(
      for: immutableRow.id, in: sandbox.transcripts)

    func runChmod(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    func runChflags(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/chflags")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      runChflags(["nouchg", immutableTimingURL.path])
      runChmod(["-N", timingsDir.path])
      runChmod(["-N", sandbox.transcripts.path])
      sandbox.cleanup()
    }

    // Remove unused per-row staging dir created during setup if any, then deny add_subdirectory.
    runChmod(["+a", "user:\(NSUserName()) deny add_subdirectory", timingsDir.path])
    runChmod(["+a", "user:\(NSUserName()) deny add_subdirectory", sandbox.transcripts.path])

    // 1. Normal timed delete must succeed with zero new subdirectory creation.
    #expect(try store.operations().remove(id: row.id))
    #expect(
      TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcripts) == .absent)
    let afterFirstDelete = try await store.loadAll()
    #expect(afterFirstDelete.map(\.id) == [immutableRow.id])

    // 2. When timing file is immutable while add_subdirectory is denied, delete must throw and
    // restore BOTH the row JSON and `.timings/<id>.json`.
    runChflags(["uchg", immutableTimingURL.path])
    #expect(throws: (any Error).self) {
      try store.operations().remove(id: immutableRow.id)
    }
    let afterFailedDelete = try await store.loadAll()
    #expect(afterFailedDelete.map(\.id) == [immutableRow.id])
    #expect(
      TranscriptTimingStore.loadValidated(for: immutableRow, in: sandbox.transcripts).sidecar
        == immutableSidecar)
  }

  @Test(
    "reconcileStagedRemovals sweeps abandoned write temps without disturbing live pending journals (#5044)"
  )
  func reconcileStagedRemovalsSweepsAbandonedWriteTempsWithoutTouchToLiveJournals() throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let fm = FileManager.default
    let orphanID = UUID()
    let liveID = UUID()

    let orphanStageDir = TranscriptTimingStore.timingStagingDirectory(
      for: orphanID, in: sandbox.transcripts)
    let orphanRecoveryDir = TranscriptTimingStore.pendingTimingRowDirectory(
      for: orphanID, in: sandbox.transcripts)
    try fm.createDirectory(at: orphanStageDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: orphanRecoveryDir, withIntermediateDirectories: true)

    let abandonedTimingTmp = orphanStageDir.appendingPathComponent(
      ".\(orphanID.uuidString).\(UUID().uuidString).tmp")
    let abandonedPendingTmp = orphanRecoveryDir.appendingPathComponent(
      ".pending-timing-\(orphanID.uuidString)-legacy.\(UUID().uuidString).tmp")
    try Data("orphan-timing-tmp".utf8).write(to: abandonedTimingTmp)
    try Data("orphan-pending-tmp".utf8).write(to: abandonedPendingTmp)

    let liveSidecar = TranscriptTimingSidecar(
      attemptID: nil,
      textSHA256: MeetingDocumentHash.sha256("Live pending journal"),
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: 20, startMs: 0, endMs: 1_000, provenance: .word, trackID: 0)
      ])
    try TranscriptTimingStore.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: liveID, expectedAttemptID: nil, sidecar: liveSidecar),
      in: sandbox.transcripts)

    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(fm.fileExists(atPath: abandonedTimingTmp.path) == false)
    #expect(fm.fileExists(atPath: abandonedPendingTmp.path) == false)
    #expect(fm.fileExists(atPath: orphanStageDir.path) == false)
    #expect(fm.fileExists(atPath: orphanRecoveryDir.path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: liveID, expectedAttemptID: nil, in: sandbox.transcripts).path))
  }

  @Test(
    "Timed row deletion never reports success while a staged row copy stays in a non-deletable staging directory (#5044)"
  )
  func timedRowDeletionHandlesDenyDeleteChildOnRowStagingDirWithoutOrphanedRow() async throws {
    let sandbox = try Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let row = Transcript(
      text: "Deny delete child staged row fallback", importedFileName: "acl-stage.wav",
      importAttemptID: UUID())
    let blockedRow = Transcript(
      text: "Both dirs deny delete child rollback", importedFileName: "acl-both.wav",
      importAttemptID: UUID())
    let rowSidecar = TranscriptTimingSidecar(
      attemptID: row.importAttemptID,
      textSHA256: MeetingDocumentHash.sha256(row.text),
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: row.text.utf16.count, startMs: 0, endMs: 1_000,
          provenance: .word, trackID: 0)
      ])
    let blockedSidecar = TranscriptTimingSidecar(
      attemptID: blockedRow.importAttemptID,
      textSHA256: MeetingDocumentHash.sha256(blockedRow.text),
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: blockedRow.text.utf16.count, startMs: 0, endMs: 1_000,
          provenance: .word, trackID: 0)
      ])
    try store.save(row)
    try store.save(blockedRow)
    #expect(
      try store.timingOperations().settle(
        rowSidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)
    #expect(
      try store.timingOperations().settle(
        blockedSidecar, forRowID: blockedRow.id, expectedAttemptID: blockedRow.importAttemptID)
        == .saved)

    let rowStagingRoot = TranscriptTimingStore.rowDeletionStagingRoot(in: sandbox.transcripts)
    try FileManager.default.createDirectory(at: rowStagingRoot, withIntermediateDirectories: true)

    func runChmod(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      runChmod(["-N", rowStagingRoot.path])
      runChmod(["-N", sandbox.transcripts.path])
      sandbox.cleanup()
    }

    // 1. Denying `delete_child` on `.deleting-rows` triggers in-place fallback and deletes cleanly.
    runChmod(["+a", "user:\(NSUserName()) deny delete_child", rowStagingRoot.path])
    #expect(try store.operations().remove(id: row.id))
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcripts) == .absent)
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.rowDeletionStagingDirectory(
          for: row.id, in: sandbox.transcripts).path) == false)

    // 2. Denying `delete_child` on BOTH `.deleting-rows` and `transcripts/` throws without hiding
    // or discarding the readable transcript or its timing sidecar.
    runChmod(["+a", "user:\(NSUserName()) deny delete_child", sandbox.transcripts.path])
    #expect(throws: (any Error).self) {
      try store.operations().remove(id: blockedRow.id)
    }
    let persistedAfter = try await store.loadAll()
    #expect(persistedAfter.map(\.id) == [blockedRow.id])
    #expect(
      TranscriptTimingStore.loadValidated(for: blockedRow, in: sandbox.transcripts).sidecar
        == blockedSidecar)
  }

  @Test(
    "fileProof and loadValidated reflect chmod 000 unreadability and refresh on chmod 0600 restore (#5044)"
  )
  func fileProofDistinguishesUnreadablePermissionsAndDetectsCtimeRestore() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, sidecar) = makeImportedTranscript()
    try store.save(row)
    #expect(try ops.settle(sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    let targetURL = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcripts)
    let initialProof = ops.fileProof(for: row.id)
    defer { _ = Darwin.chmod(targetURL.path, 0o600) }

    // 1. `chmod 000` makes `fileProof` and `loadValidated` return `.unreadable` instead of `.present`.
    #expect(Darwin.chmod(targetURL.path, 0o000) == 0)
    let deniedProof = ops.fileProof(for: row.id)
    #expect(deniedProof.isUnreadable)
    guard case .loaded(let deniedSidecar, let loadedDeniedProof, _) = ops.loadValidated(for: row) else {
      Issue.record("Expected loaded(.unreadable) when file permissions deny read")
      return
    }
    #expect(deniedSidecar == nil)
    #expect(loadedDeniedProof.isUnreadable)

    // 2. Restoring `0600` makes `loadValidated` succeed again with a `.present` proof.
    #expect(Darwin.chmod(targetURL.path, 0o600) == 0)
    guard case .loaded(let restoredSidecar, let restoredProof, let restoredReadFailed) = ops.loadValidated(for: row) else {
      Issue.record("Expected readable sidecar after chmod 0600")
      return
    }
    #expect(restoredReadFailed == false)
    #expect(restoredSidecar == sidecar)
    #expect(restoredProof != deniedProof)

    // 3. Even between two readable modes (0644 -> 0600), `ctime` updates `FileProof.present`.
    usleep(5_000)
    #expect(Darwin.chmod(targetURL.path, 0o644) == 0)
    let proof644 = ops.fileProof(for: row.id)
    #expect(proof644 != initialProof)
    usleep(5_000)
    #expect(Darwin.chmod(targetURL.path, 0o600) == 0)
    let proof600Again = ops.fileProof(for: row.id)
    #expect(proof600Again != proof644)
  }

  @Test(
    "reconcileStagedRemovals skips full transcript scan by default and reconciles in-place dotfiles via catalog pass (#5044)"
  )
  func reconcileStagedRemovalsDefersInPlaceScanToCatalogDiscovery() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    try FileManager.default.createDirectory(at: sandbox.transcripts, withIntermediateDirectories: true)
    let meetings = MeetingStore(root: sandbox.meetings)
    let catalogSources = HistoryCatalogSources(
      transcriptDirectory: sandbox.transcripts, readTranscript: { _ in nil }, meetings: meetings)

    let deletedID = UUID()
    let stagedURL = TranscriptTimingStore.stagedInPlaceRowDeletionURL(
      for: deletedID, isPending: false, in: sandbox.transcripts)
    try Data("{\"id\":\"\(deletedID.uuidString)\"}".utf8).write(to: stagedURL)

    // Default reconciliation avoids scanning `transcripts/` when no timing/deletion staging dir exists.
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(FileManager.default.fileExists(atPath: stagedURL.path))

    // Explicit `includeInPlaceRowScan` OR single catalog `paths` pass cleans the orphan dotfile.
    _ = try catalogSources.paths(requireMeetings: false)
    #expect(FileManager.default.fileExists(atPath: stagedURL.path) == false)
  }

  @Test(
    "Directory at sidecar path preserves matching unreadable proof across fileProof and loadValidated (#5044)"
  )
  func directoryAtSidecarPathReturnsConsistentUnreadableProof() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.timingOperations()
    let (row, _) = makeImportedTranscript()
    try store.save(row)

    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    let timingPath = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcripts)
    try FileManager.default.createDirectory(at: timingPath, withIntermediateDirectories: true)
    #expect(FileManager.default.fileExists(atPath: timingsDir.path))

    let proof = ops.fileProof(for: row.id)
    #expect(proof == .unreadable(EISDIR))
    guard case .loaded(let sidecar, let loadProof, let readFailed) = ops.loadValidated(for: row) else {
      Issue.record("Expected loaded(.unreadable(EISDIR)) for directory at timing path")
      return
    }
    #expect(sidecar == nil)
    #expect(loadProof == proof)
    #expect(readFailed)
  }

  @Test(
    "Operations.remove deletes timed row without listing .timings even when directory listing and add_subdirectory are denied (#5044)"
  )
  func removeTimedRowSucceedsWithoutListingTimingsDirectory() async throws {
    let sandbox = Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)

    func runChmod(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      runChmod(["-N", timingsDir.path])
      sandbox.cleanup()
    }

    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    // Remove unused `.staging` folder if created so in-place fallback path in `.timings/` executes,
    // and deny both `list` and `add_subdirectory` on `.timings/`. Any per-row `contentsOfDirectory`
    // call on `.timings/` would now fail with EACCES.
    runChmod(["+a", "user:\(NSUserName()) deny list,add_subdirectory", timingsDir.path])

    #expect(throws: (any Error).self) {
      _ = try FileManager.default.contentsOfDirectory(atPath: timingsDir.path)
    }
    #expect(try store.operations().remove(id: row.id))
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcripts) == .absent)
    #expect(try await store.loadAll().isEmpty)
  }

  @Test(
    "savePendingTiming rejects stale root identity after another instance completes Delete All (#5044)"
  )
  func savePendingTimingRejectsStaleRootIdentityAfterDeleteAll() throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let storeA = TranscriptStore(directory: sandbox.transcripts)
    let storeB = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    try storeA.save(row)

    let lock = try #require(
      TranscriptTimingStore.acquireInFlightJournalLock(
        for: row.id, expectedAttemptID: row.importAttemptID, in: sandbox.transcripts))
    defer { _ = Darwin.close(lock.fd) }

    try storeB.deleteAll()
    awaitCleanupIfNeeded(of: storeB)

    let record = TranscriptTimingStore.PendingTimingRecord(
      rowID: row.id, expectedAttemptID: row.importAttemptID, sidecar: sidecar)
    #expect(throws: (any Error).self) {
      try TranscriptTimingStore.savePendingTiming(
        record, in: sandbox.transcripts, expectedRootIdentity: lock.rootIdentity)
    }
    let recoveryDir = TranscriptTimingStore.timingRecoveryDirectory(in: sandbox.transcripts)
    #expect(FileManager.default.fileExists(atPath: recoveryDir.path) == false)
  }

  @Test(
    "reconcileStagedRemovals notifies HistorySourceChanges when restoring a staged transcript row (#5044)"
  )
  func reconcileStagedRemovalsNotifiesHistoryChangesOnRowRestore() async throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    try #require(await store.waitForTimingReconciliation())
    let (row, _) = makeImportedTranscript()
    try store.save(row)

    let rowDir = try TranscriptTimingStore.prepareRowDeletionStagingDir(
      for: row.id, in: sandbox.transcripts)
    let stagedURL = TranscriptTimingStore.stagedRowRestorationURL(
      for: row.id, isPending: false, rollbackID: UUID().uuidString, in: rowDir)
    let canonicalURL = sandbox.transcripts.appendingPathComponent("\(row.id.uuidString).json")
    try FileManager.default.moveItem(at: canonicalURL, to: stagedURL)

    // The publisher finishes its stream on deinit, so a missing notice also ends the check.
    let notices: AsyncStream<HistorySourceChanges.Change>
    do {
      let changes = HistorySourceChanges()
      notices = changes.changes
      try #require(
        TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts, historyChanges: changes),
        "Restore failed (staged: \(FileManager.default.fileExists(atPath: stagedURL.path)), canonical: \(FileManager.default.fileExists(atPath: canonicalURL.path)))")
    }
    #expect(FileManager.default.fileExists(atPath: canonicalURL.path))

    var received: [HistorySourceChanges.Change] = []
    for await notice in notices { received.append(notice) }
    #expect(received.contains { change in
      guard case .settled(_, let scope) = change else { return false }
      return scope == .transcript(row.id) || scope == .all
    }, "Expected History settlement for \(row.id), received \(received)")
  }

  @Test(
    "Operations.remove clears all 4 fixed in-place staging slots without creating UUID-suffixed leftovers (#5044)"
  )
  func removeTimedRowClearsFourOccupiedInPlaceSlotsWithoutMintingUUIDSuffixes() async throws {
    let sandbox = Sandbox()
    let store = TranscriptStore(directory: sandbox.transcripts)
    let (row, sidecar) = makeImportedTranscript()
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcripts)
    func runChmod(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      runChmod(["-N", timingsDir.path])
      sandbox.cleanup()
    }

    try store.save(row)
    #expect(
      try store.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: row.importAttemptID) == .saved)

    let slotNames = [
      ".\(row.id.uuidString).deleting.tmp",
      ".\(row.id.uuidString).deleting-1.tmp",
      ".\(row.id.uuidString).deleting-2.tmp",
      ".\(row.id.uuidString).deleting-3.tmp",
    ]
    for name in slotNames {
      try Data("occupied-slot".utf8).write(to: timingsDir.appendingPathComponent(name))
    }
    runChmod(["+a", "user:\(NSUserName()) deny add_subdirectory", timingsDir.path])

    #expect(try store.operations().remove(id: row.id))
    runChmod(["-N", timingsDir.path])
    let remaining = (try? FileManager.default.contentsOfDirectory(atPath: timingsDir.path)) ?? []
    #expect(remaining.filter { $0.contains(row.id.uuidString) }.isEmpty)
    #expect(try await store.loadAll().isEmpty)
  }

  @Test(
    "reconcileStagedRemovals and Operations.remove clean abandoned unlocked in-flight locks while keeping live locks (#5044)"
  )
  func abandonedInFlightLocksAreSweptWithoutTouchingHeldLocks() async throws {
    let sandbox = Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)

    let (recoveredRow, _) = makeImportedTranscript()
    let (deletedRow, _) = makeImportedTranscript()
    let (liveRow, _) = makeImportedTranscript()
    try store.save(recoveredRow)
    try store.save(deletedRow)
    try store.save(liveRow)

    let recoveryDir = TranscriptTimingStore.timingRecoveryDirectory(in: sandbox.transcripts)
    let rowDirs = [recoveredRow, deletedRow].map {
      TranscriptTimingStore.pendingTimingRowDirectory(for: $0.id, in: sandbox.transcripts)
    }
    for dir in rowDirs {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    let recoveredLockURL = TranscriptTimingStore.inFlightLockURL(
      for: recoveredRow.id, expectedAttemptID: recoveredRow.importAttemptID, in: sandbox.transcripts)
    let deletedLockURL = TranscriptTimingStore.inFlightLockURL(
      for: deletedRow.id, expectedAttemptID: deletedRow.importAttemptID, in: sandbox.transcripts)
    FileManager.default.createFile(atPath: recoveredLockURL.path, contents: Data())
    FileManager.default.createFile(atPath: deletedLockURL.path, contents: Data())

    let liveLock = try #require(
      TranscriptTimingStore.acquireInFlightJournalLock(
        for: liveRow.id, expectedAttemptID: liveRow.importAttemptID, in: sandbox.transcripts))
    let liveLockURL = TranscriptTimingStore.inFlightLockURL(
      for: liveRow.id, expectedAttemptID: liveRow.importAttemptID, in: sandbox.transcripts)
    defer {
      TranscriptTimingStore.releaseInFlightJournalLock(
        liveLock.fd, for: liveRow.id, expectedAttemptID: liveRow.importAttemptID,
        in: sandbox.transcripts)
    }

    // Remove `deletedRow` via Operations.remove when only its abandoned lock exists.
    #expect(try store.operations().remove(id: deletedRow.id))
    #expect(FileManager.default.fileExists(atPath: deletedLockURL.path) == false)
    #expect(FileManager.default.fileExists(atPath: liveLockURL.path))

    // Run startup recovery reconciliation: `recoveredRow`'s unlocked lock and empty folder
    // disappear while `liveRow`'s flock-held lock remains untouched and recovery stays complete.
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(FileManager.default.fileExists(atPath: recoveredLockURL.path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingRowDirectory(
          for: recoveredRow.id, in: sandbox.transcripts
        ).path) == false)
    #expect(FileManager.default.fileExists(atPath: liveLockURL.path))
    #expect(FileManager.default.fileExists(atPath: recoveryDir.path))
  }

  @Test(
    "Retrying Operations.remove clears staged .row-restoring copies before reconciliation (#5044)"
  )
  func retryingRemoveClearsStagedRestoringRowCopiesBeforeReconciliation() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)

    // 1. Failed rollback left transcript in `.deleting-rows/<id>/.<id>.row-restoring-*.tmp`
    // while its `.timings/<id>.json` sidecar still exists.
    let (row1, sidecar1) = makeImportedTranscript()
    try store.save(row1)
    #expect(
      try store.timingOperations().settle(
        sidecar1, forRowID: row1.id, expectedAttemptID: row1.importAttemptID) == .saved)
    let rowDir1 = try TranscriptTimingStore.prepareRowDeletionStagingDir(
      for: row1.id, in: sandbox.transcripts)
    let restoring1 = TranscriptTimingStore.stagedRowRestorationURL(
      for: row1.id, isPending: false, rollbackID: UUID().uuidString, in: rowDir1)
    let canonical1 = sandbox.transcripts.appendingPathComponent("\(row1.id.uuidString).json")
    try FileManager.default.moveItem(at: canonical1, to: restoring1)

    #expect(try store.operations().remove(id: row1.id))
    #expect(FileManager.default.fileExists(atPath: restoring1.path) == false)
    #expect(TranscriptTimingStore.fileProof(for: row1.id, in: sandbox.transcripts) == .absent)
    #expect(TranscriptTimingStore.reconcileStagedRemovals(in: sandbox.transcripts))
    #expect(try await store.loadAll().isEmpty)

    // 2. Same retry after timing sidecar was already committed, including in-place fallback copy
    // even when directory listing (`list` ACL) is denied on `transcripts/`.
    func runChmod(_ args: [String]) {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = args
      try? proc.run()
      proc.waitUntilExit()
    }
    let (row2, _) = makeImportedTranscript()
    try store.save(row2)
    let inPlaceRestoring2 = TranscriptTimingStore.stagedInPlaceRowRestorationURL(
      for: row2.id, isPending: false, in: sandbox.transcripts)
    let canonical2 = sandbox.transcripts.appendingPathComponent("\(row2.id.uuidString).json")
    try FileManager.default.moveItem(at: canonical2, to: inPlaceRestoring2)

    runChmod(["+a", "user:\(NSUserName()) deny list", sandbox.transcripts.path])
    defer { runChmod(["-N", sandbox.transcripts.path]) }

    #expect(try store.operations().remove(id: row2.id))
    runChmod(["-N", sandbox.transcripts.path])
    #expect(FileManager.default.fileExists(atPath: inPlaceRestoring2.path) == false)
    #expect(
      TranscriptTimingStore.reconcileStagedRemovals(
        in: sandbox.transcripts, includeInPlaceRowScan: true))
    #expect(try await store.loadAll().isEmpty)
  }

  @Test("clearPendingTiming with onlyIfStale preserves journal if another instance committed the attempt (#5044)")
  func clearPendingTimingOnlyIfStaleKeepsJournalWhenConcurrentInstanceCommitsAttempt() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let timingOps = store.timingOperations()
    let ops = store.operations()

    let attemptA = UUID()
    let rowID = UUID()
    let rawA = "Attempt A original text."
    let rowA = Transcript(
      id: rowID, text: rawA, duration: 2, backendType: .parakeet, importedFileName: "race.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:aa", importAttemptID: attemptA)
    try ops.save(rowA)

    let attemptB = UUID()
    let rawB = "Attempt B concurrent text."
    let rowB = Transcript(
      id: rowID, text: rawB, duration: 2, backendType: .parakeet, importedFileName: "race.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:aa", importAttemptID: attemptB)
    let sidecarB = TranscriptTimingSidecar(
      attemptID: attemptB, textSHA256: MeetingDocumentHash.sha256(rawB), mediaEndMs: 2_000,
      spans: [
        TranscriptTimingSidecar.Span(
          utf16Start: 0, utf16End: rawB.utf16.count, startMs: 0, endMs: 1_800,
          provenance: .word, trackID: 0)
      ])
    try timingOps.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: rowID, expectedAttemptID: attemptB, sidecar: sidecarB))

    // Another instance commits `rowB` (`attemptB`), fails timing settle, and releases its lock.
    try ops.save(rowB)
    #expect(
      timingOps.clearPendingTiming(
        for: rowID, expectedAttemptID: attemptB, skipIfInFlight: true, onlyIfStale: true) == false)
    #expect(timingOps.hasPendingTimingJournal(for: rowID, expectedAttemptID: attemptB))

    // Once a newer attempt `attemptC` commits, `onlyIfStale: true` deletes the now-stale journal.
    let attemptC = UUID()
    let rowC = Transcript(
      id: rowID, text: "Attempt C newer text.", duration: 2, backendType: .parakeet,
      importedFileName: "race.wav", sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:aa",
      importAttemptID: attemptC)
    try ops.save(rowC)
    #expect(
      timingOps.clearPendingTiming(
        for: rowID, expectedAttemptID: attemptB, skipIfInFlight: true, onlyIfStale: true))
    #expect(timingOps.hasPendingTimingJournal(for: rowID, expectedAttemptID: attemptB) == false)
  }

  @Test("Operations.replaceIfUnchangedWithProof retries brief root lock contention and honors late canWrite false (#5044)")
  func replaceIfUnchangedWithProofRetriesBriefSharedRootLockContention() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcripts)
    let ops = store.operations()

    let row = Transcript(
      text: "Before lock contention.", duration: 2, backendType: .parakeet,
      importedFileName: "lock-retry.wav", importAttemptID: UUID())
    try ops.save(row)

    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcripts)
    let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX) == 0)

    let cancelled = try await Task.detached {
      try ops.replaceIfUnchangedWithProof(
        id: row.id, canWrite: { false },
        transform: { $0.replacingImportedContent(from: Transcript(text: "Cancelled"), attemptID: UUID()) })?.row
    }.value
    #expect(cancelled == nil)
    #expect(try store.rowReader()(row.id)?.text == "Before lock contention.")

    TranscriptStore.setDeleteAllLockContentionHookForTesting(besides: sandbox.transcripts) {
      flock(fd, LOCK_UN)
      close(fd)
    }
    defer { TranscriptStore.setDeleteAllLockContentionHookForTesting(besides: sandbox.transcripts, nil) }

    let replacement = try await Task.detached {
      try ops.replaceIfUnchangedWithProof(
        id: row.id, canWrite: { true },
        transform: { $0.replacingImportedContent(from: Transcript(text: "After retry."), attemptID: UUID()) })?.row
    }.value
    #expect(replacement?.text == "After retry.")
    #expect(try store.rowReader()(row.id)?.text == "After retry.")
  }

  @Test("Operations.save rejects stale expectedRootIdentity after another store runs deleteAll (#5044)")
  func operationsSaveRejectsStaleRootIdentityAfterDeleteAll() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let storeA = TranscriptStore(directory: sandbox.transcripts)
    let storeB = TranscriptStore(directory: sandbox.transcripts)
    let existing = Transcript(
      text: "Existing.", duration: 1, backendType: .parakeet,
      importedFileName: "old.wav", importAttemptID: UUID())
    try storeA.save(existing)

    let capturedIdentity = try #require(storeA.timingOperations().directoryIdentity())
    try storeB.deleteAll()

    let freshImport = Transcript(
      text: "Fresh timed import.", duration: 2, backendType: .parakeet,
      importedFileName: "fresh.wav", importAttemptID: UUID())
    let wrote = try storeA.operations().save(
      freshImport, expectedRootIdentity: capturedIdentity)
    #expect(wrote == false)
    #expect(try storeB.rowReader()(freshImport.id) == nil)
  }
}
#endif
