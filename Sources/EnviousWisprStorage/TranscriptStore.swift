import Darwin
import EnviousWisprCore
import Foundation

/// Persists transcripts as JSON files in Application Support.
///
/// Privacy posture (V3 audit #561 / #562):
/// - Directory created at 0700 (owner-only access). Re-enforced at every init
///   in case a backup restore or user action loosened permissions.
/// - Each file written at 0600 by setting POSIX permissions immediately after
///   the atomic write succeeds.
/// - `.metadata_never_index` marker dropped at directory creation so Spotlight
///   does not index transcript text.
@MainActor
public final class TranscriptStore {
  private let directory: URL
  private let historyChanges: HistorySourceChanges?
  private let timingReconciliationTask: Task<Bool, Never>

  /// Which spools are still on disk, or `nil` when that cannot be determined
  /// (#2186). Injected so the sweep's spool guard is testable and so a test
  /// store pointed at a temp directory does not read the USER'S real spool
  /// directory — the production default reaches `AppConstants.appSupportURL`,
  /// which every test would otherwise share.
  private let liveSpoolIDs: @Sendable () -> Set<String>?

  public convenience init() {
    self.init(historyChanges: nil)
  }

  package init(historyChanges: HistorySourceChanges?) {
    self.historyChanges = historyChanges
    directory = AppConstants.appSupportURL
      .appendingPathComponent(AppConstants.transcriptsDir, isDirectory: true)
    liveSpoolIDs = Self.spoolIDsFromDisk
    Self.prepareDirectory(at: directory)
    Self.prepareSharedRootLock(besides: directory)
    let timingReconciliation = Self.scheduleTimingReconciliation(
      in: directory, historyChanges: historyChanges)
    self.timingReconciliationTask = timingReconciliation
    #if DEBUG
      timingReconciliationForTesting = Task { _ = await timingReconciliation.value }
    #endif
    Self.scheduleMigration(in: directory)
    _ = Self.scheduleLeftoverCleanup(besides: directory)
  }

  // Tests only. Reached via `@testable import EnviousWisprStorage`.
  // Production uses the default `init()` so the store always points at
  // `AppConstants.appSupportURL/transcripts`. Keeping this `internal`
  // means a production call site cannot mis-point the store. Periphery
  // scans `--exclude-tests` so this init appears unused from production;
  // the annotation suppresses that false positive.
  // periphery:ignore
  internal init(
    directory: URL,
    liveSpoolIDs: @escaping @Sendable () -> Set<String>? = { [] },
    cleansLeftovers: Bool = false, historyChanges: HistorySourceChanges? = nil
  ) {
    self.directory = directory
    self.historyChanges = historyChanges
    // Defaults to EMPTY, not to the disk reader: a test store must never touch
    // the user's real spool directory, and "no spools" is the state every
    // existing pending test already assumes.
    self.liveSpoolIDs = liveSpoolIDs
    Self.prepareDirectory(at: directory)
    let timingReconciliation = Self.scheduleTimingReconciliation(
      in: directory, historyChanges: historyChanges)
    self.timingReconciliationTask = timingReconciliation
    #if DEBUG
      timingReconciliationForTesting = Task { _ = await timingReconciliation.value }
    #endif
    Self.scheduleMigration(in: directory)
    // #4001 H7: off by default, because a test store's parent is the shared temporary folder;
    // a test that wants the start-up cleanup gives its store a private parent and opts in.
    if cleansLeftovers {
      let cleanup = Self.scheduleLeftoverCleanup(besides: directory)
      #if DEBUG
        leftoverCleanupForTesting = cleanup
      #endif
    }
  }

  /// Save a transcript to disk at 0600.
  ///
  /// Writes to a temp file at 0600 first via `Foundation.open(... 0o600)`
  /// then renames into place. Mirrors the pattern in `KeychainManager.store`
  /// and avoids the brief world-readable window that `Data.write(.atomic)`
  /// + post-write chmod creates.
  public func save(_ transcript: Transcript) throws {
    try operations().save(transcript)
  }

  /// #4075 S1: the blocking file work of ordinary History commands (save, Keep's promotion,
  /// delete), as plain values so History's storage worker can run it off the main actor. It
  /// holds the two folder locations only, never this main-actor store. `save`,
  /// `promotePending` and `delete(id:)` below run through these same bodies, so each
  /// operation has one implementation.
  package struct Operations: Sendable {
    let directory: URL
    let pendingDirectory: URL
    let historyChanges: HistorySourceChanges?

    /// See `TranscriptStore.save`.
    package func save(_ transcript: Transcript) throws {
      _ = try save(transcript, expectedRootIdentity: nil)
    }

    /// Saves `transcript` directly, or inside the shared transcript-root `flock` lock when
    /// `expectedRootIdentity` must be verified against concurrent `Delete All` folder replacement
    /// (returning `false` without touching disk on mismatch) (#5044).
    private func withWriteLock<T>(
      shouldContinue: (@Sendable () -> Bool)? = nil,
      _ body: () throws -> T
    ) throws -> T {
      let lockFD: Int32?
      switch TranscriptStore.acquireDeleteAllLockWithRetry(
        besides: directory, shouldContinue: shouldContinue)
      {
      case .acquired(let fd):
        lockFD = fd
      case .contended:
        throw CocoaError(
          .fileWriteUnknown,
          userInfo: [
            NSFilePathErrorKey: TranscriptStore.sharedRootLockURL(besides: directory).path
          ])
      case .unavailable:
        lockFD = nil
      }
      defer {
        if let lockFD { close(lockFD) }
      }
      return try body()
    }

    private func writeLocked(
      _ transcript: Transcript,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity?,
      liveCommit: Bool = false
    ) throws -> (saved: Bool, versions: [HistoryCatalog.SourceVersion]?) {
      if let expectedRootIdentity,
        TranscriptTimingStore.directoryIdentity(of: directory) != expectedRootIdentity
      {
        return (false, nil)
      }
      historyChanges?.begin()
      defer { historyChanges?.finish(.transcript(transcript.id)) }
      if let expectedRootIdentity {
        guard
          try TranscriptStore.writePinned(
            transcript, into: directory, expectedRootIdentity: expectedRootIdentity,
            liveCommit: liveCommit)
        else {
          return (false, nil)
        }
      } else {
        try TranscriptStore.write(transcript, into: directory)
      }
      let versions =
        transcript.isImported
        ? (try? TranscriptStore.readRowProof(
          directory: directory, pendingDirectory: pendingDirectory, id: transcript.id))
        : nil
      return (true, versions)
    }

    /// #4930 phase 2: a pending (Escape Recovery) row, written like `savePending` but under the
    /// shared-root lock and only into the transcript root `expectedRootIdentity` names. Fails
    /// closed: an unavailable or contended lock is `.lockContended`, a replaced root `.staleRoot`.
    package func savePendingWithProof(
      _ transcript: Transcript,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity
    ) throws -> RootCheckedSaveOutcome {
      let lockFD: Int32
      switch TranscriptStore.acquireDeleteAllLockWithRetry(besides: directory) {
      case .acquired(let fd): lockFD = fd
      case .unavailable, .contended: return .lockContended
      }
      defer { close(lockFD) }
      guard TranscriptTimingStore.directoryIdentity(of: directory) == expectedRootIdentity else {
        return .staleRoot
      }
      historyChanges?.begin()
      defer { historyChanges?.finish(.transcript(transcript.id)) }
      // Pinned like `saveWithProof`: the pending folder is made and written through the root
      // directory that was verified, and a root that moved meanwhile reports `.staleRoot`.
      guard
        try TranscriptStore.writePinned(
          transcript, into: directory, expectedRootIdentity: expectedRootIdentity,
          subdirectory: AppConstants.pendingTranscriptsDir, liveCommit: true)
      else { return .staleRoot }
      return .saved(nil)
    }

    /// The pending row's file work for `savePending`: the synchronous, unlocked path replay uses.
    /// The live kernel writes through `savePendingWithProof`'s pinned path instead.
    package func writePendingFile(_ transcript: Transcript) throws {
      historyChanges?.begin()
      defer { historyChanges?.finish(.transcript(transcript.id)) }
      TranscriptStore.prepareDirectory(at: pendingDirectory, dropSpotlightMarker: false)
      try TranscriptStore.write(transcript, into: pendingDirectory)
    }

    package enum RootCheckedSaveOutcome: Sendable {
      case saved([HistoryCatalog.SourceVersion]?)
      case staleRoot
      case lockContended
    }

    @discardableResult
    package func save(
      _ transcript: Transcript,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity?
    ) throws -> Bool {
      switch try saveWithProof(transcript, expectedRootIdentity: expectedRootIdentity) {
      case .saved:
        return true
      case .staleRoot:
        return false
      case .lockContended:
        throw CocoaError(
          .fileWriteUnknown,
          userInfo: [
            NSFilePathErrorKey: TranscriptStore.sharedRootLockURL(besides: directory).path
          ])
      }
    }

    package func saveWithProof(
      _ transcript: Transcript,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity?,
      allowContendedDirectoryPin: Bool = false,
      failClosedWhenLockUnavailable: Bool = false
    ) throws -> RootCheckedSaveOutcome {
      guard let expectedRootIdentity else {
        return .saved(try writeLocked(transcript, expectedRootIdentity: nil).versions)
      }
      let lockFD: Int32?
      switch TranscriptStore.acquireDeleteAllLockWithRetry(besides: directory) {
      case .acquired(let fd):
        lockFD = fd
      case .unavailable:
        // #4930: a live dictation commit refuses rather than writing without the lock.
        guard !failClosedWhenLockUnavailable else { return .lockContended }
        lockFD = nil
      case .contended:
        guard allowContendedDirectoryPin else { return .lockContended }
        lockFD = nil
      }
      defer {
        if let lockFD { close(lockFD) }
      }
      let (saved, versions) = try writeLocked(
        transcript, expectedRootIdentity: expectedRootIdentity,
        liveCommit: failClosedWhenLockUnavailable)
      return saved ? .saved(versions) : .staleRoot
    }

    /// Re-reads the permanent row `id` and atomically writes `transform(liveRow)` inside the
    /// shared transcript-root `flock` lock. Returns `nil` without touching disk when the row is
    /// missing/unreadable, `expectedRootIdentity` no longer matches (e.g. after `Delete All`),
    /// or `transform` declines the write (#5044).
    package func replaceIfUnchanged(
      id: UUID,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil,
      canWrite: (@Sendable () -> Bool)? = nil,
      transform: @Sendable (Transcript) throws -> Transcript?
    ) throws -> Transcript? {
      try replaceIfUnchangedWithProof(
        id: id, expectedRootIdentity: expectedRootIdentity, canWrite: canWrite,
        transform: transform)?.row
    }

    package func replaceIfUnchangedWithProof(
      id: UUID,
      expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity? = nil,
      canWrite: (@Sendable () -> Bool)? = nil,
      transform: @Sendable (Transcript) throws -> Transcript?
    ) throws -> (row: Transcript, versions: [HistoryCatalog.SourceVersion]?)? {
      guard canWrite?() != false else { return nil }
      do {
        return try withWriteLock(shouldContinue: canWrite) {
          if let expectedRootIdentity,
            TranscriptTimingStore.directoryIdentity(of: directory) != expectedRootIdentity
          {
            return nil
          }
          let url = directory.appendingPathComponent("\(id.uuidString).json")
          var info = stat()
          guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
          }
          let data = try Data(contentsOf: url)
          let liveRow = try JSONDecoder().decode(Transcript.self, from: data)
          guard liveRow.id == id, let replacement = try transform(liveRow) else {
            return nil
          }
          guard canWrite?() != false else { return nil }
          historyChanges?.begin()
          defer { historyChanges?.finish(.transcript(id)) }
          try TranscriptStore.write(replacement, into: directory)
          let versions =
            replacement.isImported
            ? (try? TranscriptStore.readRowProof(
              directory: directory, pendingDirectory: pendingDirectory, id: replacement.id))
            : nil
          return (replacement, versions)
        }
      } catch {
        if canWrite?() == false { return nil }
        throw error
      }
    }

    /// See `TranscriptStore.promotePending`: judged at `now`, permanent written first.
    package func promotePending(id: UUID, now: Date) throws -> Bool {
      try promote(id: id, now: now) != nil
    }

    /// `promotePending`, returning the pending row it judged live and the permanent row it
    /// wrote, so the caller publishes and reports what was actually promoted (#4075 S1).
    package func promote(id: UUID, now: Date) throws -> (
      pending: Transcript, promoted: Transcript
    )? {
      let pendingURL = pendingDirectory.appendingPathComponent("\(id.uuidString).json")
      guard
        let transcript = TranscriptStore.decodeCandidate(
          at: pendingURL, now: now, retention: AppConstants.pendingTranscriptRetention
        ).liveTranscript
      else {
        // Already promoted, never existed, expired, or invalid. All are no-ops
        // for an idempotent operation — but the caller is TOLD, so it can leave
        // its own state alone rather than assuming a promotion happened.
        return nil
      }
      historyChanges?.begin()
      defer { historyChanges?.finish(.transcript(id)) }
      let promoted = transcript.promotedFromPending()
      try save(promoted)
      try? FileManager.default.removeItem(at: pendingURL)
      return (transcript, promoted)
    }

    /// See `TranscriptStore.delete(id:)`: both copies attempted, then both checked.
    package func delete(id: UUID) throws {
      _ = try remove(id: id)
    }

    private static func rowMayHaveSubtitleTiming(permanentURL: URL, pendingURL: URL) -> Bool {
      var sawPresentCopy = false
      for target in [permanentURL, pendingURL] {
        var info = stat()
        if lstat(target.path, &info) != 0 {
          if errno == ENOENT { continue }
          return true
        }
        sawPresentCopy = true
        guard let data = try? Data(contentsOf: target),
          let row = try? JSONDecoder().decode(Transcript.self, from: data)
        else {
          return true
        }
        if row.isImported || row.isMeeting, row.escapeRecoveredAt == nil {
          return true
        }
      }
      return !sawPresentCopy
    }

    /// `delete(id:)`, also reporting whether either copy was there before it ran (#4075 S1).
    /// False only when both paths were confirmed absent beforehand; a path whose state cannot
    /// be read counts as present, so "nothing to delete" is never a guess.
    /// Acquires the shared transcript-root lock and uses two-phase timing removal only when the
    /// row may carry subtitle timing, restoring `.timings/<id>.json` if deleting either row copy
    /// fails and avoiding `.timings/` scans for plain dictations (#5044).
    package func remove(id: UUID) throws -> Bool {
      historyChanges?.begin()
      defer { historyChanges?.finish(.transcript(id)) }
      let url = directory.appendingPathComponent("\(id.uuidString).json")
      let pendingURL = pendingDirectory.appendingPathComponent("\(id.uuidString).json")
      let existed = [url, pendingURL].contains { target in
        var info = stat()
        return lstat(target.path, &info) == 0 || errno != ENOENT
      }
      let mayHaveTiming = Self.rowMayHaveSubtitleTiming(permanentURL: url, pendingURL: pendingURL)

      let lockFD: Int32?
      let skipTimingCleanup: Bool
      if !mayHaveTiming {
        lockFD = nil
        skipTimingCleanup = true
      } else {
        switch TranscriptStore.acquireDeleteAllLockWithRetry(besides: directory) {
        case .acquired(let fd):
          lockFD = fd
          skipTimingCleanup = false
        case .contended:
          throw CocoaError(
            .fileWriteUnknown,
            userInfo: [
              NSFilePathErrorKey: TranscriptStore.sharedRootLockURL(besides: directory).path
            ])
        case .unavailable(let err):
          let hasStagedRows =
            (try? TranscriptTimingStore.existingStagedRowDeletionURLs(
              for: id, in: directory, pendingDirectory: pendingDirectory
            ).isEmpty) != true
          if TranscriptTimingStore.hasAnyRowTimingFile(for: id, in: directory) || hasStagedRows {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
          }
          lockFD = nil
          skipTimingCleanup = true
        }
      }
      defer {
        if let lockFD { close(lockFD) }
      }

      let preExistingStagedRowURLs: [URL] =
        skipTimingCleanup
        ? []
        : try TranscriptTimingStore.existingStagedRowDeletionURLs(
          for: id, in: directory, pendingDirectory: pendingDirectory)
      let existedUnderLock =
        existed || !preExistingStagedRowURLs.isEmpty
        || [url, pendingURL].contains { target in
          var info = stat()
          return lstat(target.path, &info) == 0 || errno != ENOENT
        }

      let stagedTiming: TranscriptTimingStore.StagedRowTimingRemoval? =
        skipTimingCleanup
        ? nil
        : try TranscriptTimingStore.stageRowTimingForRemoval(for: id, in: directory)

      if let stagedTiming, stagedTiming.hasAnyStagedFiles {
        // Stage row copies inside `.deleting-rows/<id>/` (falling back to zero-allocation in-place
        // dot-files inside the existing folder when mkdir fails under ENOSPC/permissions) so we
        // can restore both row JSON and timing sidecar on commit failure or relaunch (#5044).
        let rollbackID = UUID().uuidString
        var movedRowFiles: [(originalURL: URL, stagedURL: URL, isPending: Bool)] = []
        let stagedRowDirForRollback = try? TranscriptTimingStore.prepareRowDeletionStagingDir(
          for: id, in: directory)
        do {
          let stagedRowURL =
            stagedRowDirForRollback.map {
              TranscriptTimingStore.stagedRowDeletionURL(
                for: id, isPending: false, rollbackID: rollbackID, in: $0)
            }
            ?? TranscriptTimingStore.stagedInPlaceRowDeletionURL(
              for: id, isPending: false, in: directory)
          let stagedPendingURL =
            stagedRowDirForRollback.map {
              TranscriptTimingStore.stagedRowDeletionURL(
                for: id, isPending: true, rollbackID: rollbackID, in: $0)
            }
            ?? TranscriptTimingStore.stagedInPlaceRowDeletionURL(
              for: id, isPending: true, in: pendingDirectory)
          let targets: [(originalURL: URL, stagedURL: URL, isPending: Bool)] = [
            (url, stagedRowURL, false),
            (pendingURL, stagedPendingURL, true),
          ]
          var failures: [Error] = []
          for pair in targets {
            var origInfo = stat()
            if lstat(pair.originalURL.path, &origInfo) == 0 {
              guard
                TranscriptTimingStore.checkExtendedAccess(
                  at: pair.stagedURL.deletingLastPathComponent(),
                  flags: Int32(_RMFILE_OK | _WRITE_OK | _EXECUTE_OK)),
                TranscriptTimingStore.checkExtendedAccess(
                  at: pair.originalURL, flags: Int32(_DELETE_OK))
              else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
              }
            }
            do {
              try FileManager.default.moveItem(at: pair.originalURL, to: pair.stagedURL)
              movedRowFiles.append(pair)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
              continue
            } catch {
              failures.append(error)
            }
          }
          for pair in targets {
            var info = stat()
            if lstat(pair.originalURL.path, &info) == 0 {
              throw failures.first ?? CocoaError(.fileWriteUnknown)
            }
            if errno != ENOENT {
              throw failures.first ?? NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
          }
          for pair in movedRowFiles {
            guard
              TranscriptTimingStore.checkExtendedAccess(
                at: pair.stagedURL, flags: Int32(_DELETE_OK)),
              TranscriptTimingStore.checkExtendedAccess(
                at: pair.stagedURL.deletingLastPathComponent(), flags: Int32(_RMFILE_OK))
            else {
              throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
          }
          for staleURL in preExistingStagedRowURLs {
            var staleInfo = stat()
            if lstat(staleURL.path, &staleInfo) == 0 {
              guard
                TranscriptTimingStore.checkExtendedAccess(at: staleURL, flags: Int32(_DELETE_OK)),
                TranscriptTimingStore.checkExtendedAccess(
                  at: staleURL.deletingLastPathComponent(), flags: Int32(_RMFILE_OK))
              else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
              }
            } else if errno != ENOENT {
              throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
          }
          try TranscriptTimingStore.commitStagedRowTimingRemoval(stagedTiming)
        } catch {
          for pair in movedRowFiles.reversed() {
            var currentStagedURL = pair.stagedURL
            let restoringURL =
              stagedRowDirForRollback.map {
                TranscriptTimingStore.stagedRowRestorationURL(
                  for: id, isPending: pair.isPending, rollbackID: rollbackID, in: $0)
              }
              ?? TranscriptTimingStore.stagedInPlaceRowRestorationURL(
                for: id, isPending: pair.isPending,
                in: pair.stagedURL.deletingLastPathComponent())
            if Foundation.rename(pair.stagedURL.path, restoringURL.path) == 0 {
              currentStagedURL = restoringURL
            }
            try? FileManager.default.moveItem(at: currentStagedURL, to: pair.originalURL)
          }
          if stagedRowDirForRollback != nil {
            TranscriptTimingStore.cleanupRowDeletionStagingDir(for: id, in: directory)
          }
          TranscriptTimingStore.restoreStagedRowTiming(stagedTiming)
          throw error
        }
        var cleanupFailures: [Error] = []
        for stagedCopyURL in movedRowFiles.map(\.stagedURL) + preExistingStagedRowURLs {
          do {
            try FileManager.default.removeItem(at: stagedCopyURL)
          } catch let error as CocoaError where error.code == .fileNoSuchFile {
            continue
          } catch {
            cleanupFailures.append(error)
          }
        }
        var remainingRowFiles: [(originalURL: URL, stagedURL: URL, isPending: Bool)] = []
        var survivingPreExisting = false
        var lstatErrno: Int32?
        for pair in movedRowFiles {
          var info = stat()
          if lstat(pair.stagedURL.path, &info) == 0 {
            remainingRowFiles.append(pair)
          } else if errno != ENOENT {
            lstatErrno = lstatErrno ?? errno
          }
        }
        for staleURL in preExistingStagedRowURLs {
          var info = stat()
          if lstat(staleURL.path, &info) == 0 {
            survivingPreExisting = true
          } else if errno != ENOENT {
            lstatErrno = lstatErrno ?? errno
          }
        }
        if !remainingRowFiles.isEmpty || survivingPreExisting || lstatErrno != nil {
          for pair in remainingRowFiles.reversed() {
            var currentStagedURL = pair.stagedURL
            let restoringURL =
              stagedRowDirForRollback.map {
                TranscriptTimingStore.stagedRowRestorationURL(
                  for: id, isPending: pair.isPending, rollbackID: rollbackID, in: $0)
              }
              ?? TranscriptTimingStore.stagedInPlaceRowRestorationURL(
                for: id, isPending: pair.isPending,
                in: pair.stagedURL.deletingLastPathComponent())
            if Foundation.rename(pair.stagedURL.path, restoringURL.path) == 0 {
              currentStagedURL = restoringURL
            }
            try? FileManager.default.moveItem(at: currentStagedURL, to: pair.originalURL)
          }
          if stagedRowDirForRollback != nil {
            TranscriptTimingStore.cleanupRowDeletionStagingDir(for: id, in: directory)
          }
          if let firstFailure = cleanupFailures.first {
            throw firstFailure
          }
          if let lstatErrno {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(lstatErrno))
          }
          throw CocoaError(.fileWriteUnknown)
        }
        if stagedRowDirForRollback != nil || !preExistingStagedRowURLs.isEmpty {
          TranscriptTimingStore.cleanupRowDeletionStagingDir(for: id, in: directory)
        }
        return existedUnderLock
      }

      do {
        // Attempt BOTH row paths and any prior staged copies before inspecting any of them,
        // so one failure cannot leave another copy or `.row-restoring-*` clone behind (#5044).
        let deleteTargets = [url, pendingURL] + preExistingStagedRowURLs
        var failures: [Error] = []
        for target in deleteTargets {
          do {
            try FileManager.default.removeItem(at: target)
          } catch let error as CocoaError where error.code == .fileNoSuchFile {
            continue
          } catch {
            failures.append(error)
          }
        }
        // #4075 S1: only a CONFIRMED absence clears a failure. `fileExists` reads false for a
        // path it cannot inspect, which is not proof the copy is gone.
        for target in deleteTargets {
          var info = stat()
          if lstat(target.path, &info) == 0 {
            throw failures.first ?? CocoaError(.fileWriteUnknown)
          }
          if errno != ENOENT {
            throw failures.first ?? NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
        }
      } catch {
        if let stagedTiming {
          TranscriptTimingStore.restoreStagedRowTiming(stagedTiming)
        }
        throw error
      }

      if !preExistingStagedRowURLs.isEmpty {
        TranscriptTimingStore.cleanupRowDeletionStagingDir(for: id, in: directory)
      }
      if let stagedTiming {
        try TranscriptTimingStore.commitStagedRowTimingRemoval(stagedTiming)
      }
      return existedUnderLock
    }
  }

  /// The operations for this store's folders, for History's storage worker.
  package func operations() -> Operations {
    Operations(
      directory: directory, pendingDirectory: pendingDirectory, historyChanges: historyChanges)
  }

  /// Non-main timing sidecar operations bound to this store's `transcripts/` root (#5044).
  package func timingOperations() -> TranscriptTimingStore.Operations {
    TranscriptTimingStore.Operations(transcriptDirectory: directory, historyChanges: historyChanges)
  }

  /// A writer that saves like `save`, then flushes to stable storage: the file with
  /// `F_FULLFSYNC` (`fsync` where the volume does not support it) and the directory, so the
  /// rename survives power loss. For an EnviousMeet meeting row (#3972 C4a), whose meeting is
  /// marked ready only after the write returns. `@Sendable` and self-contained (it captures the
  /// directory only), so the caller runs the encode and both flushes off the main actor. Throws
  /// when either flush fails; the row may then be on disk but is not promised.
  public func durableWriter() -> @Sendable (Transcript) throws -> Void {
    let directory = directory
    #if DEBUG
      let didOpen = durableWriteDidOpenForTesting
      return { [historyChanges] transcript in
        historyChanges?.begin()
        defer { historyChanges?.finish(.transcript(transcript.id)) }
        try Self.write(transcript, into: directory, durable: true, didOpen: didOpen)
      }
    #else
      return { [historyChanges] transcript in
        historyChanges?.begin()
        defer { historyChanges?.finish(.transcript(transcript.id)) }
        try Self.write(transcript, into: directory, durable: true)
      }
    #endif
  }

  package func historyRowReader(
    includePending: Bool = true
  ) -> @Sendable (UUID, Date) throws -> Transcript? {
    let permanent = rowReader()
    let pending = pendingDirectory
    let proof = historyRowProofReader()
    return { id, now in
      let before = try proof(id)
      let row: Transcript?
      if let saved = try permanent(id) {
        guard saved.id == id else { throw CocoaError(.fileReadCorruptFile) }
        row = saved
      } else if includePending {
        let file = pending.appendingPathComponent("\(id.uuidString).json")
        do {
          row = try Self.historyPendingRow(at: file, now: now)
        } catch CocoaError.fileReadNoSuchFile {
          row = nil
        }
      } else {
        row = nil
      }
      guard before == (try proof(id)) else { throw CocoaError(.fileReadUnknown) }
      return row
    }
  }

  private nonisolated static func readRowProof(
    directory: URL, pendingDirectory: URL, id: UUID
  ) throws -> [HistoryCatalog.SourceVersion] {
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw CocoaError(.fileReadUnknown)
    }
    let name = "\(id.uuidString).json"
    return try [directory, pendingDirectory].map {
      try HistoryCatalog.SourceVersion.read($0.appendingPathComponent(name))
    }
  }

  package func historyRowProofReader() -> @Sendable (UUID) throws -> [HistoryCatalog.SourceVersion]
  {
    let directory = directory
    let pending = pendingDirectory
    return { id in
      try Self.readRowProof(directory: directory, pendingDirectory: pending, id: id)
    }
  }

  /// #3973 C2: a reader of one permanent row's file, self-contained like `durableWriter` so the
  /// caller runs it off the main actor. Nil when no file has that id; throws when the file is
  /// there but cannot be read or decoded.
  package func historyCatalogSources(meetings: MeetingStore) -> HistoryCatalogSources {
    HistoryCatalogSources(
      transcriptDirectory: directory, readTranscript: rowReader(), meetings: meetings)
  }

  public func rowReader() -> @Sendable (UUID) throws -> Transcript? {
    let directory = directory
    return { id in
      let url = directory.appendingPathComponent("\(id.uuidString).json")
      let data: Data
      do {
        data = try Data(contentsOf: url)
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return nil
      }
      return try JSONDecoder().decode(Transcript.self, from: data)
    }
  }

  // MARK: - Pending (Escape Recovery) namespace — #2087
  //
  // Pending rows live in a CHILD directory rather than being flagged by a
  // field. That is the fail-closed property AND the rollback property:
  // `loadAll()` above enumerates one level and keeps only `.json` files, so a
  // subdirectory is invisible to it and to every build that predates this
  // feature. A malformed pending row therefore cannot leak into permanent
  // History; the worst it can do is be ignored and swept.

  private var pendingDirectory: URL {
    directory.appendingPathComponent(
      AppConstants.pendingTranscriptsDir, isDirectory: true)
  }

  /// Save a not-yet-permanent Escape Recovery row. Same 0600 temp-then-rename
  /// write as `save`, into the 0700 pending child.
  public func savePending(_ transcript: Transcript) throws {
    try operations().writePendingFile(transcript)
  }

  /// Pending rows that are still restorable at `now`, newest first.
  ///
  /// FAIL-CLOSED, and deliberately not "whatever is on disk": the namespace
  /// makes a row pending, but this method decides whether it is still OFFERED.
  /// A row is admitted only when it carries a non-nil `escapeRecoveredAt`, that
  /// instant is not implausibly in the future, and the retention window has not
  /// elapsed. Missing, malformed and expired rows are never returned — so a
  /// stale sweep cannot make an expired row visible, and a corrupt one cannot
  /// impersonate a fresh one.
  public func loadPending(now: Date = Date()) async throws -> [Transcript] {
    let dir = pendingDirectory
    guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
    let retention = AppConstants.pendingTranscriptRetention
    // `Task.detached` (task-detached-proof): a plain `Task` would inherit this
    // type's `@MainActor` isolation and run the directory walk plus one decode
    // per pending row on the main thread; `withTaskGroup` buys nothing for a
    // single unit of work; and `@concurrent` cannot apply because the method
    // belongs to a `@MainActor` class whose callers are main-actor UI code.
    // Every captured value is Sendable, matching the existing `loadAll` shape
    // directly above.
    return try await Task.detached(priority: .userInitiated) {
      Self.decodePending(in: dir, now: now, retention: retention)
        .compactMap(\.liveTranscript)
        .sorted { $0.createdAt > $1.createdAt }
    }.value
  }

  /// Every decodable pending row's recovery session id, expiry IGNORED (#2087).
  ///
  /// Exists for exactly one caller: crash-recovery de-duplication. A saved row
  /// proves its spool was already recovered, and that stays true forever — so
  /// filtering by expiry here would let a spool whose row aged out get replayed
  /// a second time, handing the user a duplicate dictation exactly 24 hours
  /// later. A bug that is correct for a day and then not is worse than one that
  /// is always wrong, because nothing in testing will catch it.
  ///
  /// Deliberately returns ONLY the ids, not the rows: this is a de-dup key
  /// source, and returning transcripts would invite a caller to render an
  /// expired row that `loadPending` exists to hide.
  public func pendingRecoverySessionIDs() async throws -> Set<String> {
    let dir = pendingDirectory
    guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
    return try await Task.detached(priority: .userInitiated) {
      Self.decodeAnyPendingIdentities(in: dir)
    }.value
  }

  /// Every recovery session id this store has already turned into text, across
  /// BOTH namespaces (#2087).
  ///
  /// The de-dup authority for launch recovery, and it lives here rather than as
  /// a union assembled at the call site so that "already recovered" has one
  /// definition. A caller that remembered `loadAll` and forgot `pending/` would
  /// replay an escape-recovered spool a second time and hand the user the same
  /// dictation twice — and that omission is invisible in review, because the
  /// half-answer looks complete.
  public func allRecoveredSessionIDs() async throws -> Set<String> {
    let permanent = Set((try await loadAll()).compactMap(\.recoverySessionID))
    return try await permanent.union(pendingRecoverySessionIDs())
  }

  /// Make a pending row permanent.
  ///
  /// **Revalidates before writing.** A Keep press can arrive after the row has
  /// expired between render and click, so this repeats the admission check
  /// rather than trusting the caller — the same reason the plan requires Undo
  /// to be inert rather than merely harmless. A non-live row is silently
  /// ignored: it has already stopped being offered, so there is nothing to
  /// report to a user who can no longer see it.
  ///
  /// Ordering: the promoted copy is written to the root namespace FIRST, then
  /// the pending file is removed, so a crash between the two leaves the
  /// permanent row present rather than losing the text. Idempotent.
  ///
  /// - Returns: whether a row was actually promoted. The caller needs this: a
  ///   `Void` return makes "ignored because it expired" indistinguishable from
  ///   "promoted", and a UI that cleared its held marker on the strength of a
  ///   silent no-op would show an expired row as permanent — resurrecting on
  ///   screen exactly the text this method refused to write.
  @discardableResult
  public func promotePending(id: UUID, now: Date = Date()) throws -> Bool {
    try operations().promotePending(id: id, now: now)
  }

  /// Sweep pending rows that are no longer live, and RETURN ONLY THE GENUINELY
  /// EXPIRED ONES THAT WERE ACTUALLY DELETED.
  ///
  /// Two distinctions this method exists to keep, both of which produce wrong
  /// telemetry if collapsed:
  ///
  /// - **Expired is not invalid.** A corrupt, unstamped, future-dated or
  ///   misnamed file is swept but produces no receipt, because
  ///   `escape_recovery.expired` means "the user let a real recovery lapse",
  ///   not "a file was unreadable".
  /// - **Deleted is not attempted.** Removal is best-effort, so a row is
  ///   reported only once its file is confirmed gone. Otherwise a failing
  ///   delete would re-emit the same expiry event on every future sweep,
  ///   forever.
  /// ASYNC and detached, matching `loadPending` directly above.
  ///
  /// This enumerates a directory and decodes one JSON file per pending row. On
  /// a `@MainActor` type that work runs on the main thread unless it is
  /// explicitly moved off, and a caller doing it while opening History puts a
  /// filesystem walk in front of the window appearing.
  @discardableResult
  public func deleteExpiredPending(now: Date = Date()) async throws -> PendingSweepResult {
    // COALESCED, not skipped.
    //
    // `load()` and the expiry pulse can both reach this, and two overlapping
    // walks double-reported an expiry — one row counted twice in the funnel the
    // feature is judged by.
    //
    // Two attempts to elect a single winner at the DELETION both failed, and
    // the measurements are why this coalesces instead. Reporting on "the file
    // is now absent" cannot tell "I removed it" from "the other sweep did":
    // 5 rows produced 6 receipts. Reporting only on `removeItem` success was no
    // better — `FileManager` treats an already-absent file as the goal
    // achieved, so both callers succeed: still 6, a different row each run.
    // Switching to `unlink(2)` made it WORSE (7), and also broke sweeping of a
    // corrupt entry that is a DIRECTORY, which `unlink` cannot remove.
    //
    // A LATECOMER AWAITS THE WINNER AND THEN RUNS ITS OWN PASS.
    //
    // Returning immediately made `await deleteExpiredPending()` a lie: the
    // caller resumed while the sweep was still running, so `load()` could read
    // rows that were about to be deleted.
    //
    // Returning the winner's EMPTINESS was a second, quieter defect. The
    // latecomer carries its own, LATER clock. A row that crosses its deadline
    // while the winner is walking is classified live by that walk, so
    // discarding the latecomer's pass strands the file and its expiry receipt
    // — and `lapsedPendingCount` then reaches zero, stopping the pulse that
    // would have retried. The second pass is duplicate-safe: the winner's
    // deletions are already gone from disk, so it can only pick up rows that
    // lapsed since.
    while let existing = inFlightSweep {
      _ = await existing.value
    }
    let dir = pendingDirectory
    guard FileManager.default.fileExists(atPath: dir.path) else {
      return PendingSweepResult(deletedIDs: [], expired: [])
    }
    let retention = AppConstants.pendingTranscriptRetention
    // #2186: the CLOSURE crosses onto the detached walk, never its result.
    // Local review, P2: calling it here ran the read on the MAIN ACTOR, and the
    // production implementation does far more than read — it creates the
    // recovery directory, chmods it, writes metadata, then enumerates and sorts
    // every spool. That is a filesystem stall in front of app launch and of
    // every retry pulse, in the one method whose whole design is to keep the
    // walk off the main actor. `@Sendable` is what makes moving it legal.
    let readSpoolIDs = liveSpoolIDs
    // The ROOT namespace, so the sweep can tell a genuinely expired row from a
    // shadow left behind by a promotion that already succeeded.
    let root = directory
    #if DEBUG
      let gate = Self.sweepGateForTesting
    #endif
    let walk = Task.detached(priority: .utility) { [historyChanges] in
      #if DEBUG
        // Held open by a test so the coalescing contract is observable: without
        // it, awaiting both callers cannot distinguish "the latecomer waited"
        // from "the winner finished first anyway".
        await gate?()
      #endif
      // #4656: the History writer fence opens only right before the first removal attempt. The
      // walk itself only reads, and an always-open fence made every launch with a `pending/`
      // folder withdraw History's certificate and queue a second full re-check of every source
      // even when nothing was removed. Any attempt, failed or not, still settles as `.all`.
      var opened = false
      defer { if opened { historyChanges?.finish(.all) } }
      return Self.sweepExpired(
        in: dir, permanentDir: root, now: now, retention: retention,
        spoolIDs: readSpoolIDs(),
        beforeRemoval: {
          guard !opened else { return }
          opened = true
          historyChanges?.begin()
        })
    }
    sweepGeneration &+= 1
    let generation = sweepGeneration
    // The claim is released INSIDE this task, before it completes, so a waiter
    // resuming from `existing.value` can never see a stale one. Releasing it in
    // the caller's `defer` instead leaves a window between the walk finishing
    // and the caller resuming, and in that window the loop above reads a
    // COMPLETED task: awaiting it returns without suspending, so the loop spins
    // on the main actor and never yields to the caller that would clear it.
    let sweep = Task { @MainActor [weak self] in
      let result = await walk.value
      self?.releaseSweep(generation: generation)
      return result
    }
    inFlightSweep = sweep
    return await sweep.value
  }

  /// Releases the in-flight claim only if it is still ours.
  ///
  /// A generation check rather than an identity one, because a sweep cannot
  /// name its own task from inside its own closure. Clearing unconditionally
  /// would un-flag a NEWER sweep and let a third caller start an overlapping
  /// walk — the exact double-reporting this coalescing exists to prevent.
  private func releaseSweep(generation: UInt64) {
    guard sweepGeneration == generation else { return }
    inFlightSweep = nil
  }

  /// The sweep a latecomer coalesces onto.
  private var inFlightSweep: Task<PendingSweepResult, Never>?

  /// Names each claim so `releaseSweep` can tell its own from a successor's.
  private var sweepGeneration: UInt64 = 0

  #if DEBUG
    /// Blocks the detached walk so a test can observe sweep ordering.
    nonisolated(unsafe) static var sweepGateForTesting: (@Sendable () async -> Void)?
  #endif

  /// `nonisolated` so the walk genuinely leaves the main actor. A detached task
  /// calling back into an isolated method would hop straight back and block
  /// exactly what it was meant to protect.
  /// The `recoverySessionID`s of every spool still on disk, or `nil` when the
  /// directory could not be listed (#2186).
  ///
  /// `nil` is a THIRD answer and the caller must keep it that way: an unlistable
  /// directory is not an empty one, and flattening it into `[]` is what would
  /// delete a row's dedup proof at exactly the moment we cannot see the spool it
  /// protects. `RecoverySpoolStore` already draws this distinction by throwing.
  /// The recovery id the DE-DUP READER would see for this file (#2186).
  ///
  /// Asks the file with the same permissive decode `decodeAnyPendingIdentities`
  /// uses, because the sweep's question is that reader's question: would
  /// deleting this file remove a de-dup key? An `.invalid` candidate carries no
  /// transcript by design, so the enum cannot answer, and returning `nil` for it
  /// deleted precisely the rows the reader honours — a future-skewed stamp, a
  /// missing stamp, a filename mismatch. Each is a real row whose audio was
  /// already turned into text, and dropping its key replays that spool.
  ///
  /// Only reached for `.invalid`; the other cases answer from the enum.
  private nonisolated static func recoverySessionID(of url: URL) -> String? {
    guard let data = try? Data(contentsOf: url),
      let transcript = try? JSONDecoder().decode(Transcript.self, from: data)
    else { return nil }
    return transcript.recoverySessionID
  }

  /// A pending row is a shadow only when the permanent row names the same
  /// transcript and the same recovery session. A matching filename alone is
  /// not identity: a corrupt pending filename can collide with an unrelated
  /// permanent row, and deleting it would discard the de-dup proof for its
  /// still-live spool (#2256).
  private nonisolated static func hasPermanentTwin(
    for candidate: PendingCandidate, in permanentDir: URL
  ) -> Bool {
    guard
      let pendingData = try? Data(contentsOf: candidate.url),
      let pending = try? JSONDecoder().decode(Transcript.self, from: pendingData),
      let permanentData = try? Data(
        contentsOf: permanentDir.appendingPathComponent(candidate.url.lastPathComponent)),
      let permanent = try? JSONDecoder().decode(Transcript.self, from: permanentData)
    else { return false }
    return pending.id == permanent.id && pending.recoverySessionID == permanent.recoverySessionID
  }

  private nonisolated static func spoolIDsFromDisk() -> Set<String>? {
    guard let ids = try? RecoverySpoolStore().listSpoolSessionIDs() else { return nil }
    return Set(ids)
  }

  private nonisolated static func sweepExpired(
    in dir: URL, permanentDir: URL, now: Date, retention: TimeInterval,
    spoolIDs: Set<String>?, beforeRemoval: () -> Void = {}
  ) -> PendingSweepResult {
    let fm = FileManager.default
    var reported: [ExpiredPendingRow] = []
    var deleted: Set<UUID> = []
    var clearedShadows = 0
    var unremovable = 0
    // An unreadable directory is reported as an INCOMPLETE walk, never as an
    // empty one. Swallowing it into `[]` produced `unremovable == 0`, which the
    // caller reads as proof the directory is clean — so it would drop the rows
    // that were its only other record and stop retrying, while the files it
    // could not even see remained.
    guard let candidates = pendingCandidates(in: dir, now: now, retention: retention) else {
      return PendingSweepResult(
        deletedIDs: [], expired: [], unremovable: 0, walkComplete: false)
    }
    // #2186: counted from the SAME enumeration that decides what to delete, so
    // the two can never disagree about one directory. Taken before the loop
    // because the loop only visits `!isLive` rows and leaves live ones
    // untouched — there is nothing later that could change this number.
    // #2186: a pending row is the PROOF that its spool was already recovered —
    // `allRecoveredSessionIDs()` reads exactly these rows, and its own doc
    // comment ignores expiry for that reason: "filtering by expiry here would
    // let a spool whose row aged out get replayed a second time, handing the
    // user a duplicate dictation exactly 24 hours later."
    //
    // So DELETING an expired row while its spool is still on disk is what
    // resurrects a dictation the user CANCELLED. Cloud review found that as a P1
    // against an earlier design that ordered the sweep after the recovery scan;
    // ordering only narrows the window, because the scan can abort before taking
    // its snapshot and a wedged replay can block the sweep for a whole session.
    //
    // Skipping instead removes the hazard STRUCTURALLY: no ordering, no signal,
    // no waiting. A row whose spool survives is retained until recovery clears
    // that spool, which is bounded — recovery scans at launch and on wake.
    //
    // FAIL CLOSED. `nil` means the spool directory could not be listed, which is
    // NOT the same as "no spools"; treating it as empty is what would delete the
    // proof precisely when we cannot see what it protects. Rows carrying no
    // recovery id are unaffected either way — nothing can replay them.

    // A successful Keep writes the permanent row before it best-effort removes
    // the pending one. Clear any true shadows before taking the live count: a
    // leftover live copy must neither be re-offered nor keep the pulse walking
    // the directory until its original deadline (#2256).
    var sweepCandidates: [PendingCandidate] = []
    var survivingLiveShadows: [PendingCandidate] = []
    for candidate in candidates {
      guard hasPermanentTwin(for: candidate, in: permanentDir) else {
        sweepCandidates.append(candidate)
        continue
      }
      beforeRemoval()
      try? fm.removeItem(at: candidate.url)
      if fm.fileExists(atPath: candidate.url.path) {
        unremovable += 1
        if candidate.isLive { survivingLiveShadows.append(candidate) }
      } else {
        // This file disappeared, but its transcript did not: the permanent
        // twin is the surviving record. `deletedIDs` is consumed as an
        // in-memory eviction channel, so putting the shared id there removes
        // the row the user just kept from History until the next load.
        clearedShadows += 1
      }
    }
    var liveCandidates = sweepCandidates.filter(\.isLive)
    liveCandidates.append(contentsOf: survivingLiveShadows)
    let remainingLive = liveCandidates.count
    let nextLiveDeadline = liveCandidates.compactMap { $0.deadline(retention: retention) }.min()
    var retainedForSpool = 0
    for candidate in sweepCandidates where !candidate.isLive {
      // #2186: this row is the only proof its spool was already recovered.
      // Delete it while the spool survives and the next scan replays that spool
      // as a fresh dictation — handing back the take the user CANCELLED. Retain
      // instead; recovery clears the spool at launch or on wake, and the row
      // goes on the pass after that. `nil` (directory unlistable) retains too.
      // The enum answers for `.live`/`.expired`; `.invalid` carries no
      // transcript by design, so ask the FILE with the de-dup reader's own
      // permissive decode. Anything that reader would count, this must protect.
      if let session = candidate.recoverySessionID ?? recoverySessionID(of: candidate.url),
        spoolIDs.map({ $0.contains(session) }) ?? true
      {
        retainedForSpool += 1
        continue
      }
      // `removeItem`, NOT `unlink`. A corrupt entry can be a DIRECTORY named
      // `<uuid>.json` — `decodePending` classifies it `.invalid` and the sweep
      // must clear it or it accumulates forever. `unlink(2)` fails on a
      // directory, so switching to it silently stopped sweeping exactly the
      // case that motivated this branch; a chunk-1 test caught it.
      //
      // Reporting is safe on the existence check because sweeps cannot overlap
      // (see the flag in `deleteExpiredPending`). Without that guarantee this is
      // NOT a winner election: "the file is now absent" cannot distinguish "I
      // removed it" from "the other sweep did", and two sweeps both report.
      beforeRemoval()
      try? fm.removeItem(at: candidate.url)
      let id = UUID(uuidString: candidate.url.deletingPathExtension().lastPathComponent)
      // Report only once the file is confirmed gone, so a failed removal is
      // retried on the next sweep instead of re-emitting the same expiry event
      // on every sweep forever.
      //
      // A survivor is announced rather than passed over in silence. The caller
      // cannot see this from its own list — an in-memory row can outlive its
      // file — so silence here is what forced it to guess, and the guess it had
      // to make was "retry while memory still holds the row", which never ends.
      //
      // Counted WITHOUT consulting `id`: a corrupt entry whose name is not a
      // UUID has no identity to report, and keying this on identity stranded
      // exactly those files while reporting that the directory was clean.
      guard !fm.fileExists(atPath: candidate.url.path) else {
        unremovable += 1
        continue
      }
      // EVERY deletion, including the invalid rows that earn no receipt.
      // The caller evicts from memory on this set: reporting only the
      // telemetry-eligible rows left a future-skewed or corrupt row sitting
      // in memory after its file was gone, so the sweep trigger never
      // returned to zero and the directory was re-walked every minute.
      if let id { deleted.insert(id) }
      if let receipt = candidate.expiredReceipt { reported.append(receipt) }
    }
    // #2087, cloud review: an INTERRUPTED WRITE leaves the whole transcript on
    // disk under a name this sweep cannot see. `write` is temp-then-rename into
    // `.<id>.tmp`, and `pendingCandidates` filters `pathExtension == "json"`, so
    // a process killed between fill and rename strands a complete pending
    // transcript that no later sweep ever enumerates. It outlives the 24-hour
    // window indefinitely, which is precisely what the setting's copy and the
    // help centre both say does not happen. 0600 inside a 0700 directory, so it
    // is not exposed — but retained is retained, and the promise is about time.
    //
    // Age-gated by the RETENTION WINDOW rather than swept on sight, because a
    // `.tmp` is also what a healthy write in progress looks like: a live one is
    // seconds old, and nothing legitimate leaves one for a day. Using the same
    // constant as the rows themselves means there is one number to reason about.
    if let strays = try? fm.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
    {
      for stray in strays where stray.pathExtension == "tmp" {
        let modified = (try? stray.resourceValues(forKeys: [.contentModificationDateKey]))?
          .contentModificationDate
        // No readable date means no evidence it is stale, so it is left alone:
        // deleting a file that might be a write in flight is the worse error.
        guard let modified, now.timeIntervalSince(modified) >= retention else { continue }
        beforeRemoval()
        try? fm.removeItem(at: stray)
        if fm.fileExists(atPath: stray.path) { unremovable += 1 }
      }
    }
    return PendingSweepResult(
      deletedIDs: deleted, expired: reported, unremovable: unremovable,
      remainingLive: remainingLive, retainedForSpool: retainedForSpool,
      nextLiveDeadline: nextLiveDeadline, clearedShadows: clearedShadows)
  }

  /// Why a pending file is or is not still offered.
  ///
  /// Modelled as an enum with payloads rather than a struct plus a flag so an
  /// `.invalid` file **cannot carry a transcript at all**. An earlier revision
  /// fabricated a stand-in `Transcript` (with an invented UUID) for unreadable
  /// files; nothing consumed it, and a future consumer could have mistaken the
  /// invented identity for a real one. Making it unrepresentable is cheaper
  /// than remembering not to trust it.
  private nonisolated enum PendingCandidate {
    /// Decodes, correctly named, stamped, inside the retention window.
    case live(url: URL, transcript: Transcript)
    /// A valid row whose window elapsed. The ONLY case that earns a receipt.
    case expired(url: URL, transcript: Transcript)
    /// Unreadable, undecodable, unstamped, future-stamped, or filename/id
    /// mismatch. Swept, never offered, never reported as an expiry.
    case invalid(url: URL)

    var url: URL {
      switch self {
      case .live(let url, _), .expired(let url, _), .invalid(let url): return url
      }
    }

    var liveTranscript: Transcript? {
      if case .live(_, let transcript) = self { return transcript }
      return nil
    }

    /// The spool this row proves was already recovered, if it names one (#2186).
    ///
    /// `.invalid` CANNOT answer from the enum — it carries a URL and no
    /// transcript, deliberately, so an unreadable file can never present a
    /// fabricated identity. But `decodeAnyPendingIdentities` counts an invalid
    /// row's `recoverySessionID` anyway, and says why: *"a row we refuse to count
    /// here becomes a spool we replay again, which is a duplicate dictation."*
    ///
    /// So the sweep must ask the FILE, not this enum, for the invalid case —
    /// see `recoverySessionID(of:)`. Returning `nil` here made the sweep delete
    /// exactly the rows whose ids the de-dup reader honours: a future-skewed
    /// stamp, a missing stamp, or a filename mismatch, each of which is a real
    /// row whose audio was already transcribed. Cloud review, P1.
    var recoverySessionID: String? {
      switch self {
      case .live(_, let t), .expired(_, let t): return t.recoverySessionID
      case .invalid: return nil
      }
    }

    /// Non-nil only for a genuinely expired row, which is what makes a false
    /// `escape_recovery.expired` event structurally impossible.
    var expiredReceipt: ExpiredPendingRow? {
      guard case .expired(_, let transcript) = self,
        let stamped = transcript.escapeRecoveredAt
      else { return nil }
      return ExpiredPendingRow(
        id: transcript.id, takeID: transcript.escapeRecoveryTakeID, stampedAt: stamped)
    }

    var isLive: Bool { liveTranscript != nil }

    /// When this row stops being offered (#2186). Nil unless it is still live
    /// and carries a stamp, so it can never invent a deadline for a row that
    /// has no clock.
    func deadline(retention: TimeInterval) -> Date? {
      guard let stamped = liveTranscript?.escapeRecoveredAt else { return nil }
      return stamped.addingTimeInterval(retention)
    }
  }

  /// `nil` means the directory could NOT be read, which is not the same fact as
  /// "the directory is empty" and must not be flattened into it.
  ///
  /// A caller deciding whether cleanup is finished reads an unreadable directory
  /// as a clean one, stops retrying, and drops the rows that were its only other
  /// record — so the distinction has to survive as far as that decision.
  private nonisolated static func pendingCandidates(
    in directory: URL, now: Date, retention: TimeInterval
  ) -> [PendingCandidate]? {
    pendingListing(in: directory, now: now, retention: retention)?.candidates
  }

  /// `pendingCandidates`, plus whether any file failed to READ (#4001 H9). Such a file is
  /// `.invalid` like a malformed one, but its failure may pass with no entry change, so History
  /// must not reuse a read that missed it. Recorded from this read, never from a later probe.
  private nonisolated static func pendingListing(
    in directory: URL, now: Date, retention: TimeInterval
  ) -> (candidates: [PendingCandidate], readFailed: Bool)? {
    pendingListing(
      in: directory, now: now, retention: retention, checkCancellation: {})
  }

  private nonisolated static func pendingListing(
    in directory: URL, now: Date, retention: TimeInterval,
    checkCancellation: () throws -> Void
  ) rethrows -> (candidates: [PendingCandidate], readFailed: Bool)? {
    try checkCancellation()
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return nil }
    var readFailed = false
    let candidates =
      try files
      .filter { $0.pathExtension == "json" }
      .map { url -> PendingCandidate in
        try checkCancellation()
        guard let data = try? Data(contentsOf: url) else {
          readFailed = true
          return .invalid(url: url)
        }
        return decodeCandidate(data: data, at: url, now: now, retention: retention)
      }
    try checkCancellation()
    return (candidates, readFailed)
  }

  /// Visibility callers, for whom an unreadable directory and an empty one mean
  /// the same thing: show nothing. Only the sweep needs them distinguished.
  private nonisolated static func decodePending(
    in directory: URL, now: Date, retention: TimeInterval
  ) -> [PendingCandidate] {
    pendingCandidates(in: directory, now: now, retention: retention) ?? []
  }

  /// Recovery session ids of every pending file that DECODES, regardless of
  /// expiry, stamp validity or filename agreement (#2087).
  ///
  /// Deliberately more permissive than `decodeCandidate`. That function decides
  /// what may be OFFERED to the user and is fail-closed for good reason. This one
  /// answers a different question — "was this spool already recovered?" — where
  /// fail-closed points the OTHER way: a row we refuse to count here becomes a
  /// spool we replay again, which is a duplicate dictation. A row that decodes at
  /// all is proof enough that its audio was already turned into text.
  private nonisolated static func decodeAnyPendingIdentities(in directory: URL) -> Set<String> {
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return [] }
    // A BARE decoder, matching `write(_:into:)`'s bare `JSONEncoder()`. Setting
    // `.iso8601` here (copied from the marker code, where this type owns both
    // sides) made every row fail to decode and returned an empty set — which
    // reads exactly like "no pending rows" and would have silently restored the
    // duplicate-replay bug this function exists to fix.
    let decoder = JSONDecoder()
    var ids: Set<String> = []
    for url in files where url.pathExtension == "json" {
      guard let data = try? Data(contentsOf: url),
        let transcript = try? decoder.decode(Transcript.self, from: data),
        let recoveryID = transcript.recoverySessionID
      else { continue }
      ids.insert(recoveryID)
    }
    return ids
  }

  /// A read-only ID lookup using the same admission and identity policy as the pending list.
  nonisolated static func historyPendingRow(at url: URL, now: Date) throws -> Transcript? {
    let data = try Data(contentsOf: url)
    return decodeCandidate(
      data: data, at: url, now: now, retention: AppConstants.pendingTranscriptRetention
    )
    .liveTranscript
  }

  private nonisolated static func decodeCandidate(
    at url: URL, now: Date, retention: TimeInterval
  ) -> PendingCandidate {
    // Unreadable-but-present is `.invalid`, NOT skipped. Returning nil here
    // meant such a file was never offered and never swept, so it accumulated
    // forever while the retention contract claimed otherwise.
    guard let data = try? Data(contentsOf: url) else { return .invalid(url: url) }
    return decodeCandidate(data: data, at: url, now: now, retention: retention)
  }

  private nonisolated static func decodeCandidate(
    data: Data, at url: URL, now: Date, retention: TimeInterval
  ) -> PendingCandidate {
    guard let transcript = try? JSONDecoder().decode(Transcript.self, from: data) else {
      return .invalid(url: url)
    }
    // The filename is the lookup key every other method uses, so a row whose
    // embedded id disagrees with its filename is unreachable by
    // `promotePending` and would sit forever being offered and never restorable.
    guard url.deletingPathExtension().lastPathComponent == transcript.id.uuidString else {
      return .invalid(url: url)
    }
    guard let stamped = transcript.escapeRecoveredAt else { return .invalid(url: url) }
    // #2087: the admission RULE lives in `PendingAdmission` so this and the
    // replayer's pre-ASR gate cannot drift. They did drift once — the replayer
    // checked elapsed time and forgot future skew.
    switch PendingAdmission.verdict(stampedAt: stamped, now: now, retention: retention) {
    case .corrupt: return .invalid(url: url)
    case .live: return .live(url: url, transcript: transcript)
    case .expired: return .expired(url: url, transcript: transcript)
    }
  }

  /// Atomically writes `transcript` inside an open FD for `directory` verified to match
  /// `expectedRootIdentity`, unlinking from the old directory if `Delete All` replaces the path
  /// mid-write (#5044).
  private nonisolated static func writePinned(
    _ transcript: Transcript,
    into directory: URL,
    expectedRootIdentity: TranscriptTimingStore.DirectoryIdentity,
    subdirectory: String? = nil,
    liveCommit: Bool = false
  ) throws -> Bool {
    let data = try JSONEncoder().encode(transcript)
    let dirFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard dirFD >= 0 else {
      if errno == ENOENT { return false }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { Darwin.close(dirFD) }
    guard TranscriptTimingStore.directoryIdentity(ofFD: dirFD) == expectedRootIdentity else {
      return false
    }
    // A row for a child folder (pending) is written through the PINNED root: the folder is made
    // and opened relative to `dirFD`, never by path, so a root moved after the check above
    // cannot be recreated by preparing the child.
    var writeFD = dirFD
    if let subdirectory {
      guard mkdirat(dirFD, subdirectory, 0o700) == 0 || errno == EEXIST else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      let childFD = openat(dirFD, subdirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard childFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      fchmod(childFD, 0o700)
      writeFD = childFD
    }
    defer { if writeFD != dirFD { Darwin.close(writeFD) } }
    let tmpName = ".\(transcript.id.uuidString).\(UUID().uuidString).tmp"
    let finalName = "\(transcript.id.uuidString).json"
    let tmpFD = openat(writeFD, tmpName, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
    guard tmpFD >= 0 else {
      if errno == ENOENT,
        TranscriptTimingStore.directoryIdentity(of: directory) != expectedRootIdentity
      {
        return false
      }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    do {
      let fh = FileHandle(fileDescriptor: tmpFD, closeOnDealloc: true)
      try fh.write(contentsOf: data)
      try fh.close()
      if liveCommit { Self.historyWriteKillPointForUAT("before_rename") }
      guard renameat(writeFD, tmpName, writeFD, finalName) == 0 else {
        let code = errno
        _ = unlinkat(writeFD, tmpName, 0)
        if code == ENOENT,
          TranscriptTimingStore.directoryIdentity(of: directory) != expectedRootIdentity
        {
          return false
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
      }
    } catch {
      _ = unlinkat(writeFD, tmpName, 0)
      throw error
    }
    // The held child folder must still be the root's own `pending` entry: a folder moved
    // mid-write would take the renamed file with it and report a save nobody can find.
    var held = stat()
    var named = stat()
    if let subdirectory,
      fstat(writeFD, &held) != 0
        || fstatat(dirFD, subdirectory, &named, AT_SYMLINK_NOFOLLOW) != 0
        || held.st_dev != named.st_dev || held.st_ino != named.st_ino
    {
      _ = unlinkat(writeFD, finalName, 0)
      return false
    }
    if TranscriptTimingStore.directoryIdentity(of: directory) != expectedRootIdentity {
      _ = unlinkat(writeFD, finalName, 0)
      return false
    }
    if liveCommit { Self.historyWriteKillPointForUAT("after_rename") }
    return true
  }

  /// #4930 Live UAT: `EW_FAULT_INJECTION=1 EW_FAULT_HISTORY_COMMIT_KILL=before_rename|after_rename`
  /// ends the process at once at that point of a live dictation commit's row write (not a
  /// later rewrite of the row), to stage a forced exit on each side of the atomic rename.
  /// Compiled out of Release.
  private nonisolated static func historyWriteKillPointForUAT(_ point: String) {
    #if DEBUG
      let env = ProcessInfo.processInfo.environment
      guard env["EW_FAULT_INJECTION"] == "1", env["EW_FAULT_HISTORY_COMMIT_KILL"] == point else {
        return
      }
      // `_exit` ends the process synchronously; a self-sent SIGKILL can let this thread run on
      // through the rename first (observed in Live UAT).
      _exit(137)
    #endif
  }

  /// Shared 0600 temp-then-rename write used by `save` and `savePending`.
  private nonisolated static func write(
    _ transcript: Transcript, into directory: URL, durable: Bool = false,
    didOpen: (@Sendable () -> Void)? = nil
  ) throws {
    let url = directory.appendingPathComponent("\(transcript.id.uuidString).json")
    let data = try JSONEncoder().encode(transcript)
    // #3972 C4a: one temporary file per write, never per row. A durable meeting write runs off
    // the main actor and may overlap an ordinary save of another row's or the same row's file;
    // a shared name let one truncate or rename the other's bytes. Still `.tmp`, so the stray
    // sweep above ages out a write a crash interrupted.
    let tmpURL = directory.appendingPathComponent(
      ".\(transcript.id.uuidString).\(UUID().uuidString).tmp")
    let fm = FileManager.default
    do {
      let fd = Foundation.open(tmpURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
      guard fd >= 0 else {
        // #1167: preserve the POSIX errno so a best-effort caller can classify
        // disk-full / permission / read-only rather than collapsing them.
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      didOpen?()
      try fh.write(contentsOf: data)
      if durable, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
      try fh.close()
      if fm.fileExists(atPath: url.path) {
        _ = try fm.replaceItemAt(url, withItemAt: tmpURL)
      } else {
        try fm.moveItem(at: tmpURL, to: url)
      }
      if durable { try syncDirectory(directory) }
    } catch {
      try? fm.removeItem(at: tmpURL)
      throw error
    }
  }

  private nonisolated static func syncDirectory(_ directory: URL) throws {
    let fd = Foundation.open(directory.path, O_RDONLY)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    defer { Foundation.close(fd) }
    if fsync(fd) != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
  }

  /// Exposes directory fsync to `TranscriptTimingStore` so `.timings/` and `transcripts/`
  /// share the exact same durability barrier (#5044).
  package nonisolated static func syncFolder(_ directory: URL) throws {
    try syncDirectory(directory)
  }

  private struct DeleteAllNamespace {
    let parent: URL
    let lockURL: URL
    let handoffPrefix: String
    let deletingPrefix: String
  }

  /// Derives the lock file and temporary Delete All folder prefixes for `directory`: preserves the
  /// canonical names for `transcripts` while keeping sibling test/auxiliary stores under one
  /// parent strictly isolated under their own lock and handoff/deleting prefixes (#4075 G1, #5044).
  private nonisolated static func deleteAllNamespace(besides directory: URL) -> DeleteAllNamespace {
    let standardized = directory.standardizedFileURL
    let parent = standardized.deletingLastPathComponent()
    let folderName = standardized.lastPathComponent
    if folderName.isEmpty || folderName == "/" || folderName == "." || folderName == ".."
      || folderName == AppConstants.transcriptsDir
    {
      return DeleteAllNamespace(
        parent: parent,
        lockURL: parent.appendingPathComponent(AppConstants.transcriptsDeleteAllLockName),
        handoffPrefix: AppConstants.transcriptsHandoffPrefix,
        deletingPrefix: AppConstants.transcriptsDeletingPrefix)
    }
    let folderDigest = MeetingDocumentHash.sha256(folderName).prefix(16)
    let canonicalPath = parent.resolvingSymlinksInPath()
      .appendingPathComponent(folderName).path
    let lockDigest = MeetingDocumentHash.sha256(canonicalPath).prefix(16)
    return DeleteAllNamespace(
      parent: parent,
      lockURL: FileManager.default.temporaryDirectory.appendingPathComponent(
        ".transcripts-delete-all-\(lockDigest).lock"),
      handoffPrefix: ".transcripts-handoff-\(folderDigest)-",
      deletingPrefix: ".transcripts-deleting-\(folderDigest)-")
  }

  /// Lock file URL for `directory` (#4075 G1, #5044).
  package nonisolated static func sharedRootLockURL(besides directory: URL) -> URL {
    deleteAllNamespace(besides: directory).lockURL
  }

  /// Executes `body` under the shared transcript-root `flock` lock (#4075 G1, #5044).
  package nonisolated static func withSharedRootLock<T>(
    besides directory: URL,
    retryOnContention: Bool = false,
    shouldContinue: (@Sendable () -> Bool)? = nil,
    _ body: () throws -> T
  ) throws -> T {
    let lockURL = sharedRootLockURL(besides: directory)
    let result =
      retryOnContention
      ? acquireDeleteAllLockWithRetry(besides: directory, shouldContinue: shouldContinue)
      : acquireDeleteAllLock(besides: directory)
    guard case .acquired(let lock) = result else {
      throw CocoaError(
        .fileWriteUnknown,
        userInfo: [NSFilePathErrorKey: lockURL.path])
    }
    defer { close(lock) }
    return try body()
  }

  /// Create the directory at 0700, optionally drop a `.metadata_never_index`
  /// Spotlight marker, and re-enforce permissions on every call. Soft-fails on
  /// any filesystem operation — better to lose a privacy guarantee than crash.
  private nonisolated static func prepareDirectory(
    at directory: URL, dropSpotlightMarker: Bool = true
  ) {
    let fm = FileManager.default
    try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    try? fm.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: directory.path
    )
    // The pending child inherits Spotlight exclusion from its parent, so it
    // does not need its own marker — and adding one would leave a stray file
    // that `decodePending` would have to learn to ignore.
    guard dropSpotlightMarker else { return }
    let marker = directory.appendingPathComponent(Self.spotlightMarkerName)
    if !fm.fileExists(atPath: marker.path) {
      fm.createFile(atPath: marker.path, contents: Data(), attributes: nil)
    }
  }

  /// Walk existing files and force them to 0600. Migrates installs that
  /// pre-date this hardening so a user with months of old transcripts is
  /// not left with world-readable files until each is rewritten.
  ///
  /// Dispatched off the main actor so an install with thousands of
  /// transcripts (founder's machine has 6,300+) does not stutter the UI
  /// at app launch. Each setAttributes call is fast individually, but the
  /// loop adds up.
  private static func scheduleMigration(in directory: URL) {
    Task.detached(priority: .utility) {
      let fm = FileManager.default
      guard
        let entries = try? fm.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil)
      else { return }
      for entry in entries where entry.pathExtension == "json" {
        var info = stat()
        // Most launches have nothing to migrate. Avoid rewriting the metadata of
        // every saved dictation while History is also trying to read those files.
        guard lstat(entry.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          (info.st_mode & 0o7777) != 0o600
        else { continue }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: entry.path)
      }
    }
  }

  /// Load all transcripts, sorted by creation date (newest first).
  /// Heavy file IO is performed on a background thread to keep UI responsive.
  public func loadAll() async throws -> [Transcript] {
    let dir = directory
    guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
    return try await Task.detached(priority: .userInitiated) {
      try await Self.readPermanent(in: dir).rows
    }.value
  }

  /// A complete inventory can be reused file-by-file on the next read. The file identity
  /// and metadata come from disk; a local write never certifies other entries.
  public struct HistoryInventory: Sendable {
    fileprivate var files: [String: File] = [:]

    fileprivate struct File: Sendable {
      let version: Version
      let row: Transcript?
    }

    fileprivate struct Version: Equatable, Sendable {
      let device: dev_t
      let inode: ino_t
      let size: off_t
      let modified: TimeInterval
      let modifiedNanoseconds: Int
      let changed: TimeInterval
      let changedNanoseconds: Int

      init?(_ url: URL) {
        var state = stat()
        guard lstat(url.path, &state) == 0, (state.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = state.st_dev
        inode = state.st_ino
        size = state.st_size
        modified = TimeInterval(state.st_mtimespec.tv_sec)
        modifiedNanoseconds = state.st_mtimespec.tv_nsec
        changed = TimeInterval(state.st_ctimespec.tv_sec)
        changedNanoseconds = state.st_ctimespec.tv_nsec
      }
    }
  }

  /// History's read (#4001 H9): both namespaces, whether every row file could be read, and the
  /// folder tokens that certify the result. One detached unit, so the tokens are taken around
  /// exactly this read: `freshness` is non-nil only when both samples are known and equal and
  /// nothing retryable was skipped. A changed token means some write overlapped the read, so the
  /// read cannot vouch for the folder as it is now.
  ///
  /// #4075 G8: cancelling the caller cancels the read. History cancels a read a newer one
  /// replaces, and without forwarding the detached read went on decoding every row file.
  public func readHistory(
    now: Date = Date(), reusing inventory: HistoryInventory? = nil
  ) async throws -> TranscriptHistoryRead {
    try Task.checkCancellation()
    let dir = directory
    let pendingDir = pendingDirectory
    let retention = AppConstants.pendingTranscriptRetention
    #if DEBUG
      let willRead = permanentFileWillReadForTesting
    #else
      let willRead: (@Sendable () -> Void)? = nil
    #endif
    // Detached, not `Task {}`: this type is @MainActor and the read is a disk walk.
    let read = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      let before = Self.freshness(directory: dir, pendingDirectory: pendingDir)
      let permanentAbsent = Self.folderToken(dir) == .absent
      let permanent: (rows: [Transcript], complete: Bool, inventory: HistoryInventory?) =
        permanentAbsent
        ? ([], true, nil)
        : try await Self.readPermanent(
          in: dir, willRead: willRead, capturingInventory: true, reusing: inventory)
      try Task.checkCancellation()
      // Same admission as `loadPending`. An unreadable folder reads as empty there; here it also
      // withholds certification, and a confirmed-absent one is a real empty namespace.
      let pendingAbsent = Self.folderToken(pendingDir) == .absent
      let listing =
        pendingAbsent
        ? ([], false)
        : try Self.pendingListing(
          in: pendingDir, now: now, retention: retention,
          checkCancellation: { try Task.checkCancellation() })
      let pending = (listing?.candidates ?? []).compactMap(\.liveTranscript).sorted {
        $0.createdAt > $1.createdAt
      }
      let pendingComplete = pendingAbsent || (listing.map { !$0.readFailed } ?? false)
      let after = Self.freshness(directory: dir, pendingDirectory: pendingDir)
      try Task.checkCancellation()
      let certified = permanent.complete && pendingComplete && before != nil && before == after
      return TranscriptHistoryRead(
        permanent: permanent.rows, pending: pending, freshness: certified ? before : nil,
        isComplete: permanent.complete && pendingComplete && before == after,
        inventory: certified ? permanent.inventory : nil)
    }
    return try await withTaskCancellationHandler {
      let result = try await read.value
      try Task.checkCancellation()
      return result
    } onCancel: {
      read.cancel()
    }
  }

  /// The ids of every permanent row FILE, read from file names only (#3147 recording
  /// reconciliation). A file that is there counts even when it cannot be read or decoded, so a
  /// damaged row never makes its recording look orphaned. Nil when the folder is missing, which
  /// certifies nothing; throws when the folder cannot be listed. Off the main actor.
  public func permanentRowIDs() async throws -> Set<UUID>? {
    let dir = directory
    return try await Task.detached(priority: .utility) {
      guard FileManager.default.fileExists(atPath: dir.path) else { return nil }
      let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
      var ids = Set<UUID>()
      for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
        if let id = UUID(uuidString: String(name.dropLast(".json".count))) { ids.insert(id) }
      }
      return ids
    }.value
  }

  /// The saved date of each listed permanent row (#3147 retention: a recording's age is its
  /// dictation's `createdAt`, never a file date). A row with no file is in neither result (it was
  /// deleted); a file that is there but cannot be read or decoded is in `unreadable`, so the
  /// caller never treats it as old or new. Off the main actor.
  public func savedDates(of ids: Set<UUID>) async -> (dates: [UUID: Date], unreadable: Set<UUID>) {
    let dir = directory
    return await Task.detached(priority: .utility) {
      var dates: [UUID: Date] = [:]
      var unreadable = Set<UUID>()
      let decoder = JSONDecoder()
      for id in ids {
        let url = dir.appendingPathComponent("\(id.uuidString).json")
        guard FileManager.default.fileExists(atPath: url.path) else { continue }
        guard let data = try? Data(contentsOf: url),
          let row = try? decoder.decode(Transcript.self, from: data)
        else {
          unreadable.insert(id)
          continue
        }
        dates[id] = row.createdAt
      }
      return (dates, unreadable)
    }.value
  }

  /// The folder tokens as they are now, or nil when they cannot vouch for anything (#4001 H9).
  /// Off the main actor, like the reads it lets History skip.
  public func freshness() async -> TranscriptStoreFreshness? {
    let dir = directory
    let pendingDir = pendingDirectory
    return await Task.detached(priority: .userInitiated) {
      Self.freshness(directory: dir, pendingDirectory: pendingDir)
    }.value
  }

  /// Every row file in the permanent folder. `complete` is false when a file that is there could
  /// not be READ: that row is missing for a reason that may pass, so the result must not be
  /// reused as the whole History. A file that reads but does not decode is excluded for good, as
  /// before, and does not make the read incomplete.
  private nonisolated static func readPermanent(
    in dir: URL, willRead: (@Sendable () -> Void)? = nil, capturingInventory: Bool = false,
    reusing previous: HistoryInventory? = nil
  ) async throws -> (rows: [Transcript], complete: Bool, inventory: HistoryInventory?) {
    let files = try FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: nil)
    let decoder = JSONDecoder()
    var result: [Transcript] = []
    var complete = true
    var inventory = capturingInventory ? HistoryInventory() : nil
    for url in files where url.pathExtension == "json" {
      try Task.checkCancellation()
      let name = url.lastPathComponent
      let version = capturingInventory ? HistoryInventory.Version(url) : nil
      if let version, let kept = previous?.files[name], version == kept.version {
        inventory?.files[name] = kept
        if let row = kept.row { result.append(row) }
        continue
      }
      willRead?()
      let data: Data
      do {
        data = try Data(contentsOf: url)
      } catch {
        complete = false
        await AppLogger.shared.log(
          "Could not read transcript \(url.lastPathComponent): \(error)",
          level: .info, category: "TranscriptStore"
        )
        continue
      }
      let row: Transcript?
      do {
        let decoded = try decoder.decode(Transcript.self, from: data)
        row = decoded
        result.append(decoded)
      } catch {
        row = nil
        // Log errors but don't block — corrupt files are skipped
        await AppLogger.shared.log(
          "Skipping corrupt transcript \(url.lastPathComponent): \(error)",
          level: .info, category: "TranscriptStore"
        )
      }
      if let version, version == HistoryInventory.Version(url) {
        inventory?.files[name] = .init(version: version, row: row)
      }
    }
    try Task.checkCancellation()
    return (result.sorted { $0.createdAt > $1.createdAt }, complete, inventory)
  }

  /// Both folders' tokens, or nil when either is unknown or the permanent folder is missing (a
  /// missing permanent folder stays retryable, so it certifies nothing).
  private nonisolated static func freshness(
    directory: URL, pendingDirectory: URL
  ) -> TranscriptStoreFreshness? {
    guard let permanent = folderToken(directory),
      let pending = folderToken(pendingDirectory)
    else { return nil }
    return TranscriptStoreFreshness(
      permanent: permanent, pending: pending)
  }

  /// One folder's identity and generation identifier, `.absent` only on a confirmed ENOENT, and
  /// nil for anything else: a permission failure or an unsupported identifier is not knowledge.
  /// The generation identifier changes when a direct child is added, removed or renamed, which is
  /// every entry change this store makes (temporary create, rename or replace, removal). It does
  /// not change for an in-place edit of a child's bytes, which no writer here performs. A new URL
  /// each call, so no cached resource value is reused.
  private nonisolated static func folderToken(_ url: URL) -> TranscriptStoreFreshness.Folder? {
    var info = stat()
    if lstat(url.path, &info) != 0 {
      return errno == ENOENT ? .absent : nil
    }
    let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
    guard
      let values = try? fresh.resourceValues(forKeys: [
        .generationIdentifierKey, .fileResourceIdentifierKey,
      ]),
      let generation = values.generationIdentifier,
      let identity = values.fileResourceIdentifier,
      let generationData = try? NSKeyedArchiver.archivedData(
        withRootObject: generation, requiringSecureCoding: true),
      let identityData = try? NSKeyedArchiver.archivedData(
        withRootObject: identity, requiringSecureCoding: true)
    else { return nil }
    return .present(identity: identityData, generation: generationData)
  }

  /// Delete a transcript by ID, from BOTH namespaces (#2087).
  ///
  /// Deleting only the root copy would leave a held Escape Recovery row's file
  /// on disk, and the next launch would load it straight back — a recording the
  /// user explicitly deleted reappearing after a restart, with its countdown
  /// resumed. The id is unique across both namespaces (Keep moves a row from
  /// one to the other under the same id), so removing from each is the whole
  /// operation rather than a choice between them.
  ///
  /// **Not best-effort on the pending side, unlike the expiry sweep.** A swept
  /// row that survives deletion is still invisible, because expiry is decided
  /// at read time. A DELETED row is not: it is unexpired by definition, so a
  /// pending file left behind is loaded again at next launch and the recording
  /// the user deleted comes back with its countdown running. Both removals are
  /// attempted, then both paths are checked, and a file that is still there
  /// throws rather than reporting a delete that did not happen.
  ///
  /// `deleteAll` needs no equivalent — `pending/` is a child of the directory
  /// it removes wholesale.
  public func delete(id: UUID) throws {
    try operations().delete(id: id)
  }

  /// Delete all transcripts (#4001 H7). The folder is renamed away and an empty one put in its
  /// place, so the main actor never walks thousands of files; the renamed folder is removed on
  /// a background task. Steps, each a single rename with `RENAME_EXCL` (never a copy, never a
  /// replacement of something already there):
  /// 1. the folder becomes `.transcripts-handoff-<id>`. Failure throws with nothing changed;
  /// 2. a checked empty folder (0700, Spotlight marker) is made at the original path;
  /// 3. the handoff becomes `.transcripts-deleting-<id>`, which clears it for removal.
  /// If step 2 or 3 fails, an empty folder made in step 2 is taken away again (only while it
  /// holds nothing but the marker), the handoff is renamed back, and the first failure is thrown.
  /// When it cannot go back, it stays as a handoff folder, and the next start finishes the
  /// removal the user confirmed (#4075 G1).
  /// Returning certifies the empty folder, not that the old files are already gone.
  public func deleteAll() throws {
    historyChanges?.begin()
    defer { historyChanges?.finish(.all) }
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    let namespace = Self.deleteAllNamespace(besides: directory)
    let id = UUID().uuidString
    let handoff = namespace.parent.appendingPathComponent(
      namespace.handoffPrefix + id, isDirectory: true)
    let deleting = namespace.parent.appendingPathComponent(
      namespace.deletingPrefix + id, isDirectory: true)
    // Held from before the handoff exists until this returns, so start-up cleanup in a
    // cooperating app copy never finishes a handoff this Delete All is still using. Refuse
    // contention before changing folders; waiting for another process here would block the
    // main actor.
    guard let lock = Self.takeDeleteAllLock(besides: directory) else {
      throw CocoaError(
        .fileWriteUnknown,
        userInfo: [
          NSFilePathErrorKey: namespace.lockURL.path
        ])
    }
    defer { close(lock) }
    try renameExclusive(directory, to: handoff, step: .handoff)
    do {
      try prepareReplacement()
      #if DEBUG
        deleteAllReplacementReadyForTesting?()
      #endif
      try renameExclusive(handoff, to: deleting, step: .clearForRemoval)
    } catch {
      do {
        removeEmptyReplacement()
        try renameExclusive(handoff, to: directory, step: .restore)
      } catch let restoreError {
        let kept = handoff.lastPathComponent
        Task {
          await AppLogger.shared.log(
            "Delete All could not finish (\(error)) or put the folder back (\(restoreError)); "
              + "rows kept in \(kept)",
            level: .info, category: "TranscriptStore")
        }
      }
      throw error
    }
    let removal = Task.detached(priority: .utility) { await Self.removeRetired(deleting) }
    #if DEBUG
      deletionCleanupForTesting = removal
    #else
      _ = removal
    #endif
  }

  /// The Delete All steps a test can make fail (#4001 H7).
  enum DeleteAllStep: Sendable {
    case handoff, replacement, clearForRemoval, restore
  }

  #if DEBUG
    /// Makes these Delete All steps throw instead of running, so every failure path is reachable.
    var deleteAllFaultsForTesting: Set<DeleteAllStep> = []
    /// Runs on a durable write's worker right after its temporary file is opened, so a test can
    /// hold the write there while Delete All moves the folder.
    var durableWriteDidOpenForTesting: (@Sendable () -> Void)?
    /// Runs right after the empty folder is made, so a test can save a row into it.
    var deleteAllReplacementReadyForTesting: (() -> Void)?
    /// The background removal the last Delete All started, so a test can await it.
    private(set) var deletionCleanupForTesting: Task<Void, Never>?
    /// Runs on a History read's worker before each permanent row file (#4075 G8), so a test can
    /// pause a read mid-walk and cancel it there.
    var permanentFileWillReadForTesting: (@Sendable () -> Void)?
    /// The start-up cleanup a store made with `cleansLeftovers` scheduled.
    private(set) var leftoverCleanupForTesting: Task<Void, Never>?
    /// The off-main start-up staged timing removal reconciliation task (#5044).
    // periphery:ignore - test seam
    private(set) var timingReconciliationForTesting: Task<Void, Never>?
  #endif

  private func injectFault(_ step: DeleteAllStep) throws {
    #if DEBUG
      if deleteAllFaultsForTesting.contains(step) {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
      }
    #endif
  }

  /// One rename that fails rather than replace anything at `destination` or copy across
  /// volumes. The errno is captured before anything else can change it.
  private func renameExclusive(_ source: URL, to destination: URL, step: DeleteAllStep) throws {
    try injectFault(step)
    if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  /// The empty folder Delete All leaves, made with errors reported rather than ignored: unlike
  /// `prepareDirectory`, a failure here must stop the Delete All, because the rows are about to
  /// be cleared for removal.
  private func prepareReplacement() throws {
    try injectFault(.replacement)
    let fm = FileManager.default
    try fm.createDirectory(
      at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let marker = directory.appendingPathComponent(Self.spotlightMarkerName)
    guard fm.createFile(atPath: marker.path, contents: Data(), attributes: nil) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: marker.path])
    }
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_mode & 0o777 == 0o700
    else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: directory.path]) }
  }

  /// Takes away the folder `prepareReplacement` made, so a failed Delete All can put the rows
  /// back. Never recursive: only the marker is removed by name, and `rmdir` refuses a folder that
  /// holds anything else (a row saved in the meantime), which then keeps the handoff folder.
  private func removeEmptyReplacement() {
    let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    guard entries.allSatisfy({ $0 == Self.spotlightMarkerName }) else { return }
    unlink(directory.appendingPathComponent(Self.spotlightMarkerName).path)
    rmdir(directory.path)
  }

  /// Waits for the store's initial off-main staged timing reconciliation to complete (#5044).
  package func waitForTimingReconciliation() async -> Bool {
    await timingReconciliationTask.value
  }

  private nonisolated static func scheduleTimingReconciliation(
    in directory: URL, historyChanges: HistorySourceChanges?
  ) -> Task<Bool, Never> {
    Task.detached(priority: .utility) {
      for attempt in 0..<10 {
        if TranscriptTimingStore.reconcileStagedRemovals(
          in: directory, historyChanges: historyChanges)
        {
          return true
        }
        if attempt < 9 {
          try? await Task.sleep(for: .milliseconds(25))
        }
      }
      return false
    }
  }

  /// Removes a folder Delete All cleared for removal. A failure is logged; the next start tries
  /// again, because the folder keeps its deleting name.
  private nonisolated static func removeRetired(_ folder: URL) async {
    do {
      try FileManager.default.removeItem(at: folder)
    } catch {
      await AppLogger.shared.log(
        "Could not remove \(folder.lastPathComponent) after Delete All: \(error)",
        level: .info, category: "TranscriptStore")
    }
  }

  private enum DeleteAllLockResult {
    case acquired(Int32)
    case contended
    case unavailable(Int32)
  }

  /// Best-effort creation of the shared root lock file during store setup so an existing user
  /// install has the 0-byte lock file in place before storage pressure (#5044).
  private nonisolated static func prepareSharedRootLock(besides directory: URL) {
    let path = sharedRootLockURL(besides: directory).path
    let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if fd >= 0 { close(fd) }
  }

  /// Acquires the shared Delete All lock without waiting, distinguishing `flock` contention from
  /// `open`/creation failures (#4075 G1, #5044).
  private nonisolated static func acquireDeleteAllLock(besides directory: URL)
    -> DeleteAllLockResult
  {
    let path = sharedRootLockURL(besides: directory).path
    let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return .unavailable(errno) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let err = errno
      close(fd)
      return (err == EWOULDBLOCK || err == EAGAIN) ? .contended : .unavailable(err)
    }
    return .acquired(fd)
  }

  #if DEBUG
    private nonisolated static let deleteAllLockContentionHooks = DeleteAllLockContentionHooks()

    private final class DeleteAllLockContentionHooks: @unchecked Sendable {
      private let lock = NSLock()
      private var hooks: [String: @Sendable () -> Void] = [:]

      func set(_ hook: (@Sendable () -> Void)?, forPath path: String) {
        lock.lock()
        hooks[path] = hook
        lock.unlock()
      }

      func take(forPath path: String) -> (@Sendable () -> Void)? {
        lock.lock()
        let hook = hooks.removeValue(forKey: path)
        lock.unlock()
        return hook
      }
    }

    package nonisolated static func setDeleteAllLockContentionHookForTesting(
      besides directory: URL,
      _ hook: (@Sendable () -> Void)?
    ) {
      let key = sharedRootLockURL(besides: directory).standardizedFileURL.path
      deleteAllLockContentionHooks.set(hook, forPath: key)
    }
  #endif

  /// Retries brief `flock` contention off the main thread so concurrent timing writes do not
  /// spuriously fail single-row imported/meeting deletion (#5044).
  private nonisolated static func acquireDeleteAllLockWithRetry(
    besides directory: URL,
    shouldContinue: (@Sendable () -> Bool)? = nil
  ) -> DeleteAllLockResult {
    let maxAttempts = Thread.isMainThread ? 1 : 25
    guard shouldContinue?() != false else { return .contended }
    var result = acquireDeleteAllLock(besides: directory)
    var attempt = 1
    #if DEBUG
      if case .contended = result, attempt < maxAttempts {
        let key = sharedRootLockURL(besides: directory).standardizedFileURL.path
        deleteAllLockContentionHooks.take(forPath: key)?()
      }
    #endif
    while case .contended = result, attempt < maxAttempts {
      guard shouldContinue?() != false else { return .contended }
      usleep(10_000)
      guard shouldContinue?() != false else { return .contended }
      result = acquireDeleteAllLock(besides: directory)
      attempt += 1
    }
    return result
  }

  /// Takes the shared Delete All lock without waiting (#4075 G1).
  /// Cooperating app copies and independent opens in this process exclude each other.
  /// Returns nil on contention or any open/locking failure. The caller closes a successful
  /// descriptor. Older app copies that do not acquire this lock are not protected.
  private nonisolated static func takeDeleteAllLock(besides directory: URL) -> Int32? {
    guard case .acquired(let fd) = acquireDeleteAllLock(besides: directory) else { return nil }
    return fd
  }

  /// At start, finishes what an interrupted or failed Delete All left (#4001 H7, #4075 G1).
  /// Only a direct child of the parent that is a real folder (not a link) named exactly
  /// `.transcripts-deleting-<UUID>` or `.transcripts-handoff-<UUID>`. A deleting folder is
  /// removed. A handoff folder holds the rows of a Delete All the user confirmed that did not
  /// finish, so it is cleared for removal (renamed to its deleting name) and removed; leaving it
  /// kept text on disk that History no longer showed. When the shared Delete All lock is
  /// unavailable, the handoff is left for the next start.
  private nonisolated static func scheduleLeftoverCleanup(besides directory: URL) -> Task<
    Void, Never
  > {
    let namespace = deleteAllNamespace(besides: directory)
    return Task.detached(priority: .utility) {
      let names: [String]
      do {
        names = try FileManager.default.contentsOfDirectory(atPath: namespace.parent.path)
      } catch {
        await AppLogger.shared.log(
          "Could not look for folders left by Delete All: \(error)",
          level: .info, category: "TranscriptStore")
        return
      }
      for name in names {
        let url = namespace.parent.appendingPathComponent(name, isDirectory: true)
        if let id = reservedID(name, prefix: namespace.handoffPrefix),
          isRealFolder(url)
        {
          let deleting = namespace.parent.appendingPathComponent(
            namespace.deletingPrefix + id.uuidString, isDirectory: true)
          guard let cleared = await clearForRemoval(url, to: deleting, besides: directory) else {
            continue
          }
          await AppLogger.shared.log(
            "Finishing a Delete All that did not complete (\(name))",
            level: .info, category: "TranscriptStore")
          await removeRetired(cleared)
          continue
        }
        guard reservedID(name, prefix: namespace.deletingPrefix) != nil,
          isRealFolder(url)
        else { continue }
        await removeRetired(url)
      }
    }
  }

  /// Renames a leftover handoff while holding the shared Delete All lock, excluding
  /// cooperating app copies. Returns nil when lock acquisition or the rename fails;
  /// the handoff then waits for the next start.
  private nonisolated static func clearForRemoval(
    _ handoff: URL, to deleting: URL, besides directory: URL
  )
    async -> URL?
  {
    guard let lock = takeDeleteAllLock(besides: directory) else {
      await AppLogger.shared.log(
        "Left \(handoff.lastPathComponent) for the next start: Delete All lock unavailable",
        level: .info, category: "TranscriptStore")
      return nil
    }
    let code: Int32 =
      renamex_np(handoff.path, deleting.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    close(lock)
    guard code == 0 else {
      await AppLogger.shared.log(
        "Could not clear \(handoff.lastPathComponent) for removal: errno \(code)",
        level: .info, category: "TranscriptStore")
      return nil
    }
    return deleting
  }

  /// The UUID after `prefix` when `name` is exactly `prefix` plus a UUID, else nil.
  private nonisolated static func reservedID(_ name: String, prefix: String) -> UUID? {
    guard name.hasPrefix(prefix) else { return nil }
    return UUID(uuidString: String(name.dropFirst(prefix.count)))
  }

  /// A folder itself, not a link to one.
  private nonisolated static func isRealFolder(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
  }

  private nonisolated static let spotlightMarkerName = ".metadata_never_index"
}

/// What one sweep did (#2087).
///
/// The fields answer different questions. `deletedIDs` is
/// every file the sweep removed — expired AND invalid — and is what a caller
/// evicts from memory on. It deliberately excludes cleared pending shadows,
/// because their permanent twin is still the user's live record. `expired` is
/// only the rows a user genuinely let lapse,
/// and is what telemetry reports: a corrupt file is not a user letting a
/// recovery go, so it is a strict subset.
/// `unremovable` is the third: how many files this sweep decided must go and
/// could not remove. It is DISK truth, and it exists because the caller's only
/// other signal is its own in-memory list, which can outlive the file it
/// describes — so a caller that keeps retrying on memory alone retries forever.
///
/// A COUNT, deliberately not a set of ids. The caller needs to know whether work
/// remains, never which row it belongs to, and an identity-keyed version silently
/// dropped the cases that have no identity: a corrupt `garbage.json` whose name
/// is not a UUID cannot be named, so it reported nothing and was stranded — the
/// exact file the sweep exists to clear. Zero is the honest "this pass finished
/// its work", and is what lets the caller drop stale rows and stop.
/// `walkComplete` is the fourth, and it exists because `unremovable == 0` has
/// TWO causes: the sweep saw everything and cleared it, or the sweep could not
/// read the directory at all. Those are opposite facts and the second one masks
/// work rather than proving there is none. A caller that flattens them evicts
/// its own records and stops retrying precisely when it should not.
public struct PendingSweepResult: Sendable {
  public let deletedIDs: Set<UUID>
  public let expired: [ExpiredPendingRow]
  public let unremovable: Int
  /// False when the directory could not be enumerated. Nothing else about this
  /// result can be trusted as a statement about the directory's contents.
  public let walkComplete: Bool
  /// Rows still counting down ON DISK when this walk ran (#2186).
  ///
  /// DISK truth, deliberately, because the caller's own list is not a substitute
  /// and that is the defect this exists to close. `TranscriptCoordinator` arms
  /// its expiry pulse from `livePendingCount`, which reads `transcripts`, which
  /// only `load()` populates — and `load()` is reached only from the
  /// History view. So a row carried over from a PREVIOUS session was invisible
  /// to the countdown for the whole session: nothing deleted it at its moment,
  /// and it waited for a relaunch.
  ///
  /// Meaningless when `walkComplete` is false — a walk that could not enumerate
  /// the directory counted nothing, and reporting `0` there would read as "no
  /// rows are counting down" and stop the pulse. Callers must check
  /// `walkComplete` first; `init` defaults this to `0` only because a
  /// short-circuit result has genuinely seen nothing.
  public let remainingLive: Int

  /// Expired rows this walk deliberately KEPT because their spool is still on
  /// disk, or because the spool directory could not be listed (#2186).
  ///
  /// Reported so the caller can keep retrying. Without it the sweep looks
  /// finished — nothing deleted, nothing unremovable, walk complete — and the
  /// countdown stops, so the row waits for a relaunch instead of going on the
  /// pass after recovery clears its spool. That is the same stranded-retry the
  /// `unremovable` count already exists to prevent, arriving by a second route.
  public let retainedForSpool: Int

  /// When the SOONEST still-live row is due, from this same walk (#2186).
  ///
  /// Carried so a caller can wake exactly when something is due instead of
  /// re-walking the directory on every tick to find out. `remainingLive` alone
  /// would force that choice: keep the timer running and walk every minute for
  /// the life of the app, or stop it and miss the deadline. Nil when nothing is
  /// counting down.
  public let nextLiveDeadline: Date?

  /// Pending copies removed because the same transcript already survives in
  /// the permanent store. A count rather than ids because callers must never
  /// evict the shared transcript identity; this is cleanup evidence only.
  public let clearedShadows: Int

  public init(
    deletedIDs: Set<UUID>, expired: [ExpiredPendingRow], unremovable: Int = 0,
    walkComplete: Bool = true, remainingLive: Int = 0, retainedForSpool: Int = 0,
    nextLiveDeadline: Date? = nil, clearedShadows: Int = 0
  ) {
    self.deletedIDs = deletedIDs
    self.expired = expired
    self.unremovable = unremovable
    self.walkComplete = walkComplete
    self.remainingLive = remainingLive
    self.retainedForSpool = retainedForSpool
    self.nextLiveDeadline = nextLiveDeadline
    self.clearedShadows = clearedShadows
  }
}

/// What History read from the store (#4001 H9). `freshness` is the accepted folder state the
/// rows describe, or nil when this read cannot certify reuse.
public struct TranscriptHistoryRead: Sendable {
  public let permanent: [Transcript]
  public let pending: [Transcript]
  public let freshness: TranscriptStoreFreshness?
  public let isComplete: Bool
  public let inventory: TranscriptStore.HistoryInventory?
}

/// The permanent and pending folders' change tokens (#4001 H9). Equal tokens mean no entry was
/// added, removed or renamed in either folder between the two samples.
public struct TranscriptStoreFreshness: Sendable, Equatable {
  public enum Folder: Sendable, Equatable {
    case present(identity: Data, generation: Data)
    /// Confirmed missing, distinct from inaccessible or an unsupported identifier.
    case absent
  }
  let permanent: Folder
  let pending: Folder
}

/// A pending Escape Recovery row that aged out un-restored (#2087).
///
/// Returned by `TranscriptStore.deleteExpiredPending` because expiry telemetry
/// needs one event per row carrying its originating take id, and by the time a
/// row is expired `loadPending` has already stopped returning it — the sweep is
/// the last place that can still name it.
public struct ExpiredPendingRow: Sendable, Equatable {
  public let id: UUID
  /// Nil when the row predates take-id persistence or could not be decoded.
  public let takeID: String?
  /// When the offer began (#2087).
  ///
  /// Carried so the expiry event reports the row's REAL age. Deriving it from
  /// the retention constant instead would emit a fixed 24h for every row and
  /// call it a measurement — and it would be wrong exactly when it matters: a
  /// Mac left off for three days sweeps rows that are 72 hours old, and that
  /// gap between deadline and sweep is the thing worth seeing.
  public let stampedAt: Date

  public init(id: UUID, takeID: String?, stampedAt: Date) {
    self.id = id
    self.takeID = takeID
    self.stampedAt = stampedAt
  }
}
