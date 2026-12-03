import Darwin
import EnviousWisprCore
import Foundation

/// Durable companion storage for `TranscriptTimingSidecar` files under
/// `<AppSupport>/transcripts/.timings/<rowID>.json` (#5044).
public enum TranscriptTimingStore {
  public enum FileProof: Equatable, Sendable {
    case absent
    case present(
      device: UInt64, inode: UInt64, size: Int64,
      mtimeSec: Int, mtimeNsec: Int, ctimeSec: Int, ctimeNsec: Int)
    case unreadable(Int32)

    package var isUnreadable: Bool {
      if case .unreadable = self { return true }
      return false
    }

    package var isAbsent: Bool {
      if case .absent = self { return true }
      return false
    }
  }

  public enum LoadResult: Equatable, Sendable {
    case loaded(sidecar: TranscriptTimingSidecar?, proof: FileProof, readFailed: Bool)
    case changedDuringRead

    public var sidecar: TranscriptTimingSidecar? {
      switch self {
      case .loaded(let sidecar, _, _): return sidecar
      case .changedDuringRead: return nil
      }
    }
  }

  public enum SaveOutcome: Equatable, Sendable {
    case saved
    case skippedStale
  }

  package struct PendingTimingRecord: Codable, Sendable, Equatable {
    package let rowID: UUID
    package let expectedAttemptID: UUID?
    package let sidecar: TranscriptTimingSidecar?
    package let meetingID: UUID?

    package init(
      rowID: UUID, expectedAttemptID: UUID?, sidecar: TranscriptTimingSidecar?,
      meetingID: UUID? = nil
    ) {
      self.rowID = rowID
      self.expectedAttemptID = expectedAttemptID
      self.sidecar = sidecar
      self.meetingID = meetingID
    }
  }

  package struct DirectoryIdentity: Equatable, Sendable {
    package let device: UInt64
    package let inode: UInt64
  }

  package struct InFlightJournalLock: Sendable {
    package let fd: Int32
    package let rootIdentity: DirectoryIdentity
  }

  package static func directoryIdentity(of directory: URL) -> DirectoryIdentity? {
    var info = stat()
    guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
      return nil
    }
    return DirectoryIdentity(
      device: UInt64(bitPattern: Int64(info.st_dev)),
      inode: UInt64(info.st_ino))
  }

  package static func directoryIdentity(ofFD fd: Int32) -> DirectoryIdentity? {
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
      return nil
    }
    return DirectoryIdentity(
      device: UInt64(bitPattern: Int64(info.st_dev)),
      inode: UInt64(info.st_ino))
  }

  /// Value-typed off-main timing operations bound to a `transcripts/` folder.
  package struct Operations: Sendable {
    package let transcriptDirectory: URL
    package let historyChanges: HistorySourceChanges?

    package init(transcriptDirectory: URL, historyChanges: HistorySourceChanges? = nil) {
      self.transcriptDirectory = transcriptDirectory
      self.historyChanges = historyChanges
    }

    package func directoryIdentity() -> DirectoryIdentity? {
      TranscriptTimingStore.directoryIdentity(of: transcriptDirectory)
    }

    package func fileProof(for rowID: UUID) -> FileProof {
      TranscriptTimingStore.fileProof(for: rowID, in: transcriptDirectory)
    }

    package func loadValidated(
      for transcript: Transcript, afterReadHook: (() -> Void)? = nil
    ) -> LoadResult {
      TranscriptTimingStore.loadValidated(
        for: transcript, in: transcriptDirectory, afterReadHook: afterReadHook)
    }

    package func settle(
      _ sidecar: TranscriptTimingSidecar?, forRowID rowID: UUID,
      expectedAttemptID: UUID?, durable: Bool = true
    ) throws -> SaveOutcome {
      try TranscriptTimingStore.settle(
        sidecar, forRowID: rowID, expectedAttemptID: expectedAttemptID,
        in: transcriptDirectory, durable: durable)
    }

    package func savePendingTiming(
      _ record: PendingTimingRecord, expectedRootIdentity: DirectoryIdentity? = nil
    ) throws {
      try TranscriptTimingStore.savePendingTiming(
        record, in: transcriptDirectory, expectedRootIdentity: expectedRootIdentity)
    }

    package func acquireInFlightJournalLock(
      for rowID: UUID, expectedAttemptID: UUID?,
      expectedRootIdentity: DirectoryIdentity? = nil
    ) -> InFlightJournalLock? {
      TranscriptTimingStore.acquireInFlightJournalLock(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory,
        expectedRootIdentity: expectedRootIdentity)
    }

    package func releaseInFlightJournalLock(
      _ fd: Int32?, for rowID: UUID, expectedAttemptID: UUID?
    ) {
      TranscriptTimingStore.releaseInFlightJournalLock(
        fd, for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    }

    @discardableResult
    package func clearPendingTiming(
      for rowID: UUID, expectedAttemptID: UUID?, skipIfInFlight: Bool = false,
      onlyIfStale: Bool = false
    ) -> Bool {
      TranscriptTimingStore.clearPendingTiming(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory,
        skipIfInFlight: skipIfInFlight, onlyIfStale: onlyIfStale)
    }

    package func hasPendingTimingJournal(for rowID: UUID, expectedAttemptID: UUID?) -> Bool {
      TranscriptTimingStore.hasPendingTimingJournal(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    }

    package func loadPendingTimingRecords() -> [PendingTimingRecord] {
      TranscriptTimingStore.loadPendingTimingRecords(in: transcriptDirectory)
    }

    package func loadPendingTimingRecordsWithStatus() -> (
      records: [PendingTimingRecord], complete: Bool
    ) {
      TranscriptTimingStore.loadPendingTimingRecordsWithStatus(in: transcriptDirectory)
    }

    package func hasAnyRowTimingFile(for rowID: UUID) -> Bool {
      TranscriptTimingStore.hasAnyRowTimingFile(for: rowID, in: transcriptDirectory)
    }

    @discardableResult
    package func reconcileStagedRemovals(includeInPlaceRowScan: Bool = false) -> Bool {
      TranscriptTimingStore.reconcileStagedRemovals(
        in: transcriptDirectory, includeInPlaceRowScan: includeInPlaceRowScan,
        historyChanges: historyChanges)
    }
  }

  private static let spotlightMarkerName = ".metadata_never_index"
  private static let timingStagingDirName = ".staging"
  private static let pendingTimingPrefix = ".pending-timing-"
  private static let pendingTimingSuffix = ".timing"
  private static let inFlightLockPrefix = ".inflight-"
  private static let inFlightLockSuffix = ".lock"

  package static func timingsDirectory(in transcriptDirectory: URL) -> URL {
    transcriptDirectory.appendingPathComponent(AppConstants.transcriptTimingsDir, isDirectory: true)
  }

  package static func timingStagingRoot(in transcriptDirectory: URL) -> URL {
    timingsDirectory(in: transcriptDirectory)
      .appendingPathComponent(timingStagingDirName, isDirectory: true)
  }

  package static func timingStagingDirectory(for rowID: UUID, in transcriptDirectory: URL) -> URL {
    timingStagingRoot(in: transcriptDirectory)
      .appendingPathComponent(rowID.uuidString, isDirectory: true)
  }

  package static func rowDeletionStagingRoot(in transcriptDirectory: URL) -> URL {
    transcriptDirectory.appendingPathComponent(
      AppConstants.transcriptRowDeletionStagingDir, isDirectory: true)
  }

  package static func rowDeletionStagingDirectory(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> URL {
    rowDeletionStagingRoot(in: transcriptDirectory)
      .appendingPathComponent(rowID.uuidString, isDirectory: true)
  }

  /// Zero-allocation Darwin ACL/mode check via `accessx_np` so callers can detect `deny delete_child`,
  /// `deny delete`, or `deny read` before trapping staged files in non-deletable folders (#5044).
  package static func checkExtendedAccess(at url: URL, flags: Int32) -> Bool {
    let headerSize = MemoryLayout<accessx_descriptor>.size
    let cPath = Array(url.path.utf8) + [0]
    var desc = accessx_descriptor(
      ad_name_offset: UInt32(headerSize),
      ad_flags: flags,
      ad_pad: (0, 0))
    var buffer = [UInt8](repeating: 0, count: headerSize + cPath.count)
    withUnsafeBytes(of: &desc) { buffer.replaceSubrange(0..<headerSize, with: $0) }
    buffer.replaceSubrange(headerSize..<buffer.count, with: cPath)
    var result: Int32 = -1
    let rc = buffer.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return Int32(-1) }
      return accessx_np(
        base.assumingMemoryBound(to: accessx_descriptor.self), raw.count, &result, geteuid())
    }
    return rc == 0 && result == 0
  }

  package static func prepareRowDeletionStagingDir(
    for id: UUID, in transcriptDirectory: URL
  ) throws -> URL {
    let root = rowDeletionStagingRoot(in: transcriptDirectory)
    try prepareTimingsDirectory(at: root)
    guard checkExtendedAccess(at: root, flags: Int32(_RMFILE_OK | _WRITE_OK | _EXECUTE_OK)) else {
      removeDirectoryIfEmptyExcludingSpotlightMarker(root)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
    }
    let rowDir = rowDeletionStagingDirectory(for: id, in: transcriptDirectory)
    try prepareDirectoryOnly(at: rowDir)
    guard checkExtendedAccess(at: rowDir, flags: Int32(_RMFILE_OK | _WRITE_OK | _EXECUTE_OK)) else {
      removeDirectoryIfEmpty(rowDir)
      removeDirectoryIfEmptyExcludingSpotlightMarker(root)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
    }
    return rowDir
  }

  package static func stagedRowDeletionURL(
    for id: UUID, isPending: Bool, rollbackID: String, in rowDir: URL
  ) -> URL {
    let kind = isPending ? "pending-deleting" : "row-deleting"
    return rowDir.appendingPathComponent(".\(id.uuidString).\(kind)-\(rollbackID).tmp")
  }

  package static func stagedRowRestorationURL(
    for id: UUID, isPending: Bool, rollbackID: String, in rowDir: URL
  ) -> URL {
    let kind = isPending ? "pending-restoring" : "row-restoring"
    return rowDir.appendingPathComponent(".\(id.uuidString).\(kind)-\(rollbackID).tmp")
  }

  private static func inPlaceRowSlotURLs(
    for id: UUID, isPending: Bool, restoring: Bool, in parentDirectory: URL
  ) -> [URL] {
    let kind =
      isPending
      ? (restoring ? "pending-restoring" : "pending-deleting")
      : (restoring ? "row-restoring" : "row-deleting")
    return [
      parentDirectory.appendingPathComponent(".\(id.uuidString).\(kind).tmp"),
      parentDirectory.appendingPathComponent(".\(id.uuidString).\(kind)-1.tmp"),
      parentDirectory.appendingPathComponent(".\(id.uuidString).\(kind)-2.tmp"),
      parentDirectory.appendingPathComponent(".\(id.uuidString).\(kind)-3.tmp"),
    ]
  }

  private static func nextAvailableInPlaceRowSlotURL(
    for id: UUID, isPending: Bool, restoring: Bool, in parentDirectory: URL
  ) -> URL {
    let slots = inPlaceRowSlotURLs(
      for: id, isPending: isPending, restoring: restoring, in: parentDirectory)
    for candidate in slots {
      var info = stat()
      if lstat(candidate.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR) {
        return candidate
      }
    }
    return slots[0]
  }

  package static func stagedInPlaceRowDeletionURL(
    for id: UUID, isPending: Bool, in parentDirectory: URL
  ) -> URL {
    nextAvailableInPlaceRowSlotURL(
      for: id, isPending: isPending, restoring: false, in: parentDirectory)
  }

  package static func stagedInPlaceRowRestorationURL(
    for id: UUID, isPending: Bool, in parentDirectory: URL
  ) -> URL {
    nextAvailableInPlaceRowSlotURL(
      for: id, isPending: isPending, restoring: true, in: parentDirectory)
  }

  package static func cleanupRowDeletionStagingDir(
    for id: UUID, in transcriptDirectory: URL
  ) {
    removeDirectoryIfEmpty(rowDeletionStagingDirectory(for: id, in: transcriptDirectory))
    removeDirectoryIfEmptyExcludingSpotlightMarker(
      rowDeletionStagingRoot(in: transcriptDirectory))
  }

  /// Lists any staged row deletion or restoration files for `id` in O(1) via `.deleting-rows/<id>/`
  /// plus the fixed row-addressable fallback slots in `transcriptDirectory` and `pendingDirectory`
  /// (never listing full History folders). Throws on unreadable paths (#5044).
  package static func existingStagedRowDeletionURLs(
    for id: UUID, in transcriptDirectory: URL, pendingDirectory: URL
  ) throws -> [URL] {
    var urls: [URL] = []

    let rowDir = rowDeletionStagingDirectory(for: id, in: transcriptDirectory)
    var rowDirInfo = stat()
    if lstat(rowDir.path, &rowDirInfo) == 0 {
      if (rowDirInfo.st_mode & S_IFMT) == S_IFDIR {
        let names = try FileManager.default.contentsOfDirectory(atPath: rowDir.path)
        for name in names {
          guard let entry = parseStagedRowDeletionEntry(from: name), entry.rowID == id else {
            continue
          }
          urls.append(rowDir.appendingPathComponent(name))
        }
      }
    } else if errno != ENOENT && errno != ENOTDIR {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var candidates =
      inPlaceRowSlotURLs(for: id, isPending: false, restoring: false, in: transcriptDirectory)
      + inPlaceRowSlotURLs(for: id, isPending: false, restoring: true, in: transcriptDirectory)
    var pendingInfo = stat()
    if lstat(pendingDirectory.path, &pendingInfo) == 0 {
      if (pendingInfo.st_mode & S_IFMT) == S_IFDIR {
        candidates.append(
          contentsOf: inPlaceRowSlotURLs(
            for: id, isPending: true, restoring: false, in: pendingDirectory))
        candidates.append(
          contentsOf: inPlaceRowSlotURLs(
            for: id, isPending: true, restoring: true, in: pendingDirectory))
      }
    } else if errno != ENOENT && errno != ENOTDIR {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    for candidate in candidates {
      var info = stat()
      if lstat(candidate.path, &info) == 0 {
        urls.append(candidate)
      } else if errno != ENOENT && errno != ENOTDIR {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    }
    return urls
  }

  package static func timingRecoveryDirectory(in transcriptDirectory: URL) -> URL {
    transcriptDirectory.appendingPathComponent(
      AppConstants.transcriptTimingRecoveryDir, isDirectory: true)
  }

  package static func pendingTimingRowDirectory(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> URL {
    timingRecoveryDirectory(in: transcriptDirectory)
      .appendingPathComponent(rowID.uuidString, isDirectory: true)
  }

  package static func timingURL(for rowID: UUID, in transcriptDirectory: URL) -> URL {
    timingsDirectory(in: transcriptDirectory).appendingPathComponent("\(rowID.uuidString).json")
  }

  private static func attemptToken(for attemptID: UUID?) -> String {
    attemptID?.uuidString ?? "legacy"
  }

  private static func parseAttemptToken(_ token: String) -> (valid: Bool, attemptID: UUID?) {
    if token == "legacy" { return (true, nil) }
    guard let uuid = UUID(uuidString: token) else { return (false, nil) }
    return (true, uuid)
  }

  package static func pendingTimingURL(
    for rowID: UUID, expectedAttemptID: UUID? = nil, in transcriptDirectory: URL
  ) -> URL {
    pendingTimingRowDirectory(for: rowID, in: transcriptDirectory).appendingPathComponent(
      "\(pendingTimingPrefix)\(rowID.uuidString)-\(attemptToken(for: expectedAttemptID))\(pendingTimingSuffix)")
  }

  package static func inFlightLockURL(
    for rowID: UUID, expectedAttemptID: UUID? = nil, in transcriptDirectory: URL
  ) -> URL {
    pendingTimingRowDirectory(for: rowID, in: transcriptDirectory).appendingPathComponent(
      "\(inFlightLockPrefix)\(rowID.uuidString)-\(attemptToken(for: expectedAttemptID))\(inFlightLockSuffix)")
  }

  package static func hasAnyRowTimingFile(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> Bool {
    if hasTimingSidecarFiles(for: rowID, in: transcriptDirectory) {
      return true
    }
    let rowRecoveryDir = pendingTimingRowDirectory(for: rowID, in: transcriptDirectory)
    guard let pendingEntries = try? pendingTimingEntries(for: rowID, in: rowRecoveryDir) else {
      return true
    }
    if !pendingEntries.isEmpty {
      return true
    }
    guard let tmpEntries = try? temporaryPendingEntries(
      for: rowID, in: rowRecoveryDir, includeStagedDeletions: true)
    else {
      return true
    }
    if !tmpEntries.isEmpty {
      return true
    }
    guard let lockEntries = try? inFlightLockEntries(for: rowID, in: rowRecoveryDir) else {
      return true
    }
    return !lockEntries.isEmpty
  }

  private static func hasTimingSidecarFiles(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> Bool {
    let url = timingURL(for: rowID, in: transcriptDirectory)
    var info = stat()
    if lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) {
      return true
    }
    let rowStagingDir = timingStagingDirectory(for: rowID, in: transcriptDirectory)
    guard let entries = try? temporaryTimingEntries(
      for: rowID, in: rowStagingDir, includeStagedDeletions: true)
    else {
      return true
    }
    if !entries.isEmpty { return true }
    let timingsDir = timingsDirectory(in: transcriptDirectory)
    guard let fallbackEntries = try? existingInPlaceTimingDeletionURLs(for: rowID, in: timingsDir)
    else {
      return true
    }
    return !fallbackEntries.isEmpty
  }

  package struct StagedRowTimingRemoval {
    let originalURL: URL
    let stagedURL: URL?
    let pendingStaged: [(originalURL: URL, stagedURL: URL)]
    let preExistingStaged: [(originalURL: URL, stagedURL: URL)]

    package var hasAnyStagedFiles: Bool {
      stagedURL != nil || !pendingStaged.isEmpty || !preExistingStaged.isEmpty
    }
  }

  package static func removeRowTimingFiles(
    for rowID: UUID, in transcriptDirectory: URL
  ) throws {
    try removeTimingSidecarFiles(for: rowID, in: transcriptDirectory)
    let rowRecoveryDir = pendingTimingRowDirectory(for: rowID, in: transcriptDirectory)
    for name in try pendingTimingEntries(for: rowID, in: rowRecoveryDir) {
      try unlinkRemoving(at: rowRecoveryDir.appendingPathComponent(name))
    }
    for name in try temporaryPendingEntries(
      for: rowID, in: rowRecoveryDir, includeStagedDeletions: true)
    {
      try unlinkRemoving(at: rowRecoveryDir.appendingPathComponent(name))
    }
    for name in try inFlightLockEntries(for: rowID, in: rowRecoveryDir) {
      let lockURL = rowRecoveryDir.appendingPathComponent(name)
      if !isLockFileHeld(at: lockURL) {
        try? unlinkRemoving(at: lockURL)
      }
    }
    removeDirectoryIfEmpty(rowRecoveryDir)
  }

  private static func removePerRowSubdirIfEmpty(_ dir: URL) {
    guard UUID(uuidString: dir.lastPathComponent) != nil else { return }
    removeDirectoryIfEmpty(dir)
  }

  private static func removeTimingSidecarFiles(
    for rowID: UUID, in transcriptDirectory: URL
  ) throws {
    try unlinkRemoving(at: timingURL(for: rowID, in: transcriptDirectory))
    let timingsDir = timingsDirectory(in: transcriptDirectory)
    for url in try existingInPlaceTimingDeletionURLs(for: rowID, in: timingsDir) {
      try unlinkRemoving(at: url)
    }
    let rowStagingDir = timingStagingDirectory(for: rowID, in: transcriptDirectory)
    for name in try temporaryTimingEntries(
      for: rowID, in: rowStagingDir, includeStagedDeletions: true)
    {
      try unlinkRemoving(at: rowStagingDir.appendingPathComponent(name))
    }
    removeDirectoryIfEmpty(rowStagingDir)
  }

  private static func ensureRemovableBeforeStaging(at url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) != 0 {
      if errno == ENOENT || errno == ENOTDIR {
        return false
      }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let blockedFlags = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
    if (info.st_flags & blockedFlags) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
    }
    return true
  }

  private static func rotatedStagingURL(for original: URL, rowID: UUID, isPending: Bool) -> URL {
    let dir = original.deletingLastPathComponent()
    let name = original.lastPathComponent
    if isPending, let marker = name.range(of: ".deleting-") {
      return dir.appendingPathComponent(
        "\(name[..<marker.lowerBound]).deleting-\(UUID().uuidString).tmp")
    }
    return dir.appendingPathComponent(".\(rowID.uuidString).deleting-\(UUID().uuidString).tmp")
  }

  /// Cleans dead temporary staging files for `rowID` inside its per-row folder and atomically
  /// stages `.timings/<rowID>.json` and any durable pending-timing recovery files without scanning
  /// unrelated timing entries (#5044). Pre-existing `.deleting-*.tmp` recovery files are checked
  /// and rotated before deleting the transcript row, restored if row deletion fails, and unlinked
  /// only once `commitStagedRowTimingRemoval` runs.
  package static func stageRowTimingForRemoval(
    for rowID: UUID, in transcriptDirectory: URL
  ) throws -> StagedRowTimingRemoval {
    let timingsDir = timingsDirectory(in: transcriptDirectory)
    let rowStagingDir = timingStagingDirectory(for: rowID, in: transcriptDirectory)
    for name in try temporaryTimingEntries(for: rowID, in: rowStagingDir) {
      try unlinkRemoving(at: rowStagingDir.appendingPathComponent(name))
    }
    let rowRecoveryDir = pendingTimingRowDirectory(for: rowID, in: transcriptDirectory)
    for name in try temporaryPendingEntries(for: rowID, in: rowRecoveryDir) {
      try unlinkRemoving(at: rowRecoveryDir.appendingPathComponent(name))
    }
    try sweepUnlockedInFlightLocks(for: rowID, in: rowRecoveryDir)

    let perRowStaged = try stagedDeletionTimingEntries(for: rowID, in: rowStagingDir).map {
      (url: rowStagingDir.appendingPathComponent($0), isPending: false, isInPlace: false)
    }
    let inPlaceStaged = try existingInPlaceTimingDeletionURLs(for: rowID, in: timingsDir).map {
      (url: $0, isPending: false, isInPlace: true)
    }
    let existingTimingStaged = perRowStaged + inPlaceStaged
    let existingPendingStaged = try stagedDeletionPendingEntries(for: rowID, in: rowRecoveryDir).map {
      (url: rowRecoveryDir.appendingPathComponent($0), isPending: true, isInPlace: false)
    }
    var preExistingStaged: [(originalURL: URL, stagedURL: URL)] = []
    var claimedInPlaceURLs: Set<URL> = Set(inPlaceStaged.map(\.url))
    var stagedURL: URL?
    var pendingStaged: [(originalURL: URL, stagedURL: URL)] = []
    let targetURL = timingURL(for: rowID, in: transcriptDirectory)

    do {
      for item in existingTimingStaged + existingPendingStaged {
        guard try ensureRemovableBeforeStaging(at: item.url) else { continue }
        let rotated: URL
        if item.isInPlace {
          if let slot = nextAvailableInPlaceTimingDeletionURL(
            for: rowID, in: timingsDir, excluding: claimedInPlaceURLs)
          {
            rotated = slot
            claimedInPlaceURLs.insert(slot)
          } else {
            // All fixed in-place slots are already occupied: confirm permissions without renaming
            // to an unreachable UUID filename so any interrupted delete always finds and cleans them (#5044).
            guard
              checkExtendedAccess(at: item.url, flags: Int32(_DELETE_OK)),
              checkExtendedAccess(at: timingsDir, flags: Int32(_RMFILE_OK))
            else {
              throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            preExistingStaged.append((originalURL: item.url, stagedURL: item.url))
            continue
          }
        } else {
          rotated = rotatedStagingURL(for: item.url, rowID: rowID, isPending: item.isPending)
        }
        if Foundation.rename(item.url.path, rotated.path) != 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        preExistingStaged.append((originalURL: item.url, stagedURL: rotated))
      }

      if try ensureRemovableBeforeStaging(at: targetURL) {
        let candidate: URL
        do {
          try prepareStagingRowDirectory(for: rowID, in: transcriptDirectory)
          candidate = rowStagingDir.appendingPathComponent(
            ".\(rowID.uuidString).deleting-\(UUID().uuidString).tmp")
        } catch {
          // When mkdir fails (full disk or add_subdirectory denied), stage in-place inside
          // `.timings/` using a deterministic O(1) slot without scanning unrelated rows (#5044).
          if let slot = nextAvailableInPlaceTimingDeletionURL(
            for: rowID, in: timingsDir, excluding: claimedInPlaceURLs)
          {
            candidate = slot
            claimedInPlaceURLs.insert(slot)
          } else if let obsoleteIndex = preExistingStaged.firstIndex(where: { entry in
            entry.stagedURL.deletingLastPathComponent().standardizedFileURL.path
              == timingsDir.standardizedFileURL.path
          }) {
            let obsolete = preExistingStaged.remove(at: obsoleteIndex)
            try unlinkRemoving(at: obsolete.stagedURL)
            candidate = obsolete.stagedURL
          } else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))
          }
        }
        if Foundation.rename(targetURL.path, candidate.path) != 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        stagedURL = candidate
      }

      for name in try pendingTimingEntries(for: rowID, in: rowRecoveryDir) {
        let original = rowRecoveryDir.appendingPathComponent(name)
        guard try ensureRemovableBeforeStaging(at: original) else { continue }
        let stem = String(name.dropLast(pendingTimingSuffix.count))
        let staged = rowRecoveryDir.appendingPathComponent("\(stem).deleting-\(UUID().uuidString).tmp")
        if Foundation.rename(original.path, staged.path) != 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        pendingStaged.append((originalURL: original, stagedURL: staged))
      }
    } catch {
      for entry in pendingStaged {
        _ = Foundation.rename(entry.stagedURL.path, entry.originalURL.path)
      }
      if let stagedURL {
        _ = Foundation.rename(stagedURL.path, targetURL.path)
      }
      for entry in preExistingStaged {
        _ = Foundation.rename(entry.stagedURL.path, entry.originalURL.path)
      }
      removeDirectoryIfEmpty(rowStagingDir)
      throw error
    }
    removeDirectoryIfEmpty(rowRecoveryDir)
    removeDirectoryIfEmpty(timingRecoveryDirectory(in: transcriptDirectory))
    return StagedRowTimingRemoval(
      originalURL: targetURL, stagedURL: stagedURL, pendingStaged: pendingStaged,
      preExistingStaged: preExistingStaged)
  }

  package static func restoreStagedRowTiming(_ staged: StagedRowTimingRemoval) {
    if let stagedURL = staged.stagedURL {
      _ = Foundation.rename(stagedURL.path, staged.originalURL.path)
      removePerRowSubdirIfEmpty(stagedURL.deletingLastPathComponent())
    }
    for entry in staged.pendingStaged {
      _ = Foundation.rename(entry.stagedURL.path, entry.originalURL.path)
    }
    for entry in staged.preExistingStaged {
      if entry.stagedURL != entry.originalURL {
        _ = Foundation.rename(entry.stagedURL.path, entry.originalURL.path)
      }
      removePerRowSubdirIfEmpty(entry.stagedURL.deletingLastPathComponent())
    }
  }

  package static func commitStagedRowTimingRemoval(_ staged: StagedRowTimingRemoval) throws {
    // Unlink recovery journals BEFORE the staged live timing sidecar so a partial failure still
    // keeps `.timings/<rowID>.json` restorable (#5044).
    for entry in staged.pendingStaged {
      try unlinkRemoving(at: entry.stagedURL)
      removePerRowSubdirIfEmpty(entry.stagedURL.deletingLastPathComponent())
      let recoveryDir = entry.stagedURL.deletingLastPathComponent().deletingLastPathComponent()
      removeDirectoryIfEmpty(recoveryDir)
    }
    for entry in staged.preExistingStaged {
      try unlinkRemoving(at: entry.stagedURL)
      let dir = entry.stagedURL.deletingLastPathComponent()
      if UUID(uuidString: dir.lastPathComponent) != nil {
        removeDirectoryIfEmpty(dir)
        removeDirectoryIfEmpty(dir.deletingLastPathComponent())
      }
    }
    if let stagedURL = staged.stagedURL {
      try unlinkRemoving(at: stagedURL)
      removePerRowSubdirIfEmpty(stagedURL.deletingLastPathComponent())
    }
  }

  package static func savePendingTiming(
    _ record: PendingTimingRecord, in transcriptDirectory: URL,
    expectedRootIdentity: DirectoryIdentity? = nil
  ) throws {
    try TranscriptStore.withSharedRootLock(besides: transcriptDirectory) {
      if let expectedRootIdentity {
        guard directoryIdentity(of: transcriptDirectory) == expectedRootIdentity else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ESTALE))
        }
      }
      let fm = FileManager.default
      let recoveryDir = timingRecoveryDirectory(in: transcriptDirectory)
      let rowRecoveryDir = pendingTimingRowDirectory(for: record.rowID, in: transcriptDirectory)
      try preparePendingRowDirectory(for: record.rowID, in: transcriptDirectory)
      let targetURL = pendingTimingURL(
        for: record.rowID, expectedAttemptID: record.expectedAttemptID, in: transcriptDirectory)
      let tmpURL = rowRecoveryDir.appendingPathComponent(
        "\(pendingTimingPrefix)\(record.rowID.uuidString)-\(attemptToken(for: record.expectedAttemptID)).\(UUID().uuidString).tmp")
      let data = try JSONEncoder().encode(record)
      do {
        try writeAtomicPOSIXFile(data: data, to: tmpURL, durable: true)
        if fm.fileExists(atPath: targetURL.path) {
          _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
          try fm.moveItem(at: tmpURL, to: targetURL)
        }
        try TranscriptStore.syncFolder(rowRecoveryDir)
        try TranscriptStore.syncFolder(recoveryDir)
        try TranscriptStore.syncFolder(transcriptDirectory)
      } catch {
        try? fm.removeItem(at: tmpURL)
        throw error
      }
    }
  }

  package static func acquireInFlightJournalLock(
    for rowID: UUID, expectedAttemptID: UUID?, in transcriptDirectory: URL,
    expectedRootIdentity: DirectoryIdentity? = nil
  ) -> InFlightJournalLock? {
    (try? TranscriptStore.withSharedRootLock(besides: transcriptDirectory) {
      if let expectedRootIdentity {
        guard directoryIdentity(of: transcriptDirectory) == expectedRootIdentity else {
          return nil as InFlightJournalLock?
        }
      }
      try preparePendingRowDirectory(for: rowID, in: transcriptDirectory)
      let lockURL = inFlightLockURL(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
      let fd = Foundation.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      guard fd >= 0 else { return nil as InFlightJournalLock? }
      if flock(fd, LOCK_EX | LOCK_NB) == 0,
        let rootIdentity = directoryIdentity(of: transcriptDirectory)
      {
        return InFlightJournalLock(fd: fd, rootIdentity: rootIdentity)
      }
      _ = Foundation.close(fd)
      return nil
    }) ?? nil
  }

  package static func releaseInFlightJournalLock(
    _ fd: Int32?, for rowID: UUID, expectedAttemptID: UUID?, in transcriptDirectory: URL
  ) {
    guard let fd, fd >= 0 else { return }
    let lockURL = inFlightLockURL(
      for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    var fdInfo = stat()
    var pathInfo = stat()
    if fstat(fd, &fdInfo) == 0, lstat(lockURL.path, &pathInfo) == 0,
      fdInfo.st_dev == pathInfo.st_dev, fdInfo.st_ino == pathInfo.st_ino
    {
      try? unlinkRemoving(at: lockURL)
      removeDirectoryIfEmpty(pendingTimingRowDirectory(for: rowID, in: transcriptDirectory))
    }
    _ = Foundation.close(fd)
  }

  private static func isLockFileHeld(at url: URL) -> Bool {
    let fd = Foundation.open(url.path, O_RDONLY | O_CLOEXEC)
    if fd < 0 {
      return errno != ENOENT && errno != ENOTDIR
    }
    defer { _ = Foundation.close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return false
    }
    return errno == EWOULDBLOCK || errno == EAGAIN
  }

  package static func isPendingJournalInFlightLocked(
    for rowID: UUID, expectedAttemptID: UUID?, in transcriptDirectory: URL
  ) -> Bool {
    isLockFileHeld(
      at: inFlightLockURL(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory))
  }

  package static func hasPendingTimingJournal(
    for rowID: UUID, expectedAttemptID: UUID?, in transcriptDirectory: URL
  ) -> Bool {
    let url = pendingTimingURL(
      for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  @discardableResult
  package static func clearPendingTiming(
    for rowID: UUID, expectedAttemptID: UUID?, in transcriptDirectory: URL,
    skipIfInFlight: Bool = false, onlyIfStale: Bool = false
  ) -> Bool {
    if skipIfInFlight,
      isPendingJournalInFlightLocked(
        for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    {
      return false
    }
    let targetURL = pendingTimingURL(
      for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    let lockURL = inFlightLockURL(
      for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
    var info = stat()
    var lockInfo = stat()
    let targetMissing = lstat(targetURL.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    let lockMissing =
      lstat(lockURL.path, &lockInfo) != 0 && (errno == ENOENT || errno == ENOTDIR)
    if targetMissing && lockMissing {
      return true
    }
    do {
      return try TranscriptStore.withSharedRootLock(besides: transcriptDirectory) {
        if skipIfInFlight,
          isPendingJournalInFlightLocked(
            for: rowID, expectedAttemptID: expectedAttemptID, in: transcriptDirectory)
        {
          return false
        }
        var lockedInfo = stat()
        if onlyIfStale {
          let rowURL = transcriptDirectory.appendingPathComponent("\(rowID.uuidString).json")
          var rowInfo = stat()
          if lstat(rowURL.path, &rowInfo) == 0 {
            guard let liveRow = try? readPermanentRow(at: rowURL) else {
              return false
            }
            if liveRow.id == rowID, (liveRow.isImported || liveRow.isMeeting),
              liveRow.escapeRecoveredAt == nil
            {
              let liveAttemptID =
                liveRow.isMeeting ? liveRow.meetingTranscriptAttemptID : liveRow.importAttemptID
              if expectedAttemptID == liveAttemptID {
                if lstat(targetURL.path, &lockedInfo) == 0 {
                  guard let data = try? Data(contentsOf: targetURL),
                    let onDisk = try? JSONDecoder().decode(PendingTimingRecord.self, from: data)
                  else {
                    return false
                  }
                  if onDisk.sidecar == nil || onDisk.sidecar?.validated(for: liveRow) != nil {
                    return false
                  }
                } else if errno != ENOENT && errno != ENOTDIR {
                  return false
                }
              }
            }
          } else if errno != ENOENT && errno != ENOTDIR {
            return false
          }
        }
        var didChange = false
        if lstat(targetURL.path, &lockedInfo) == 0 {
          var matchesTarget = true
          if let data = try? Data(contentsOf: targetURL),
            let onDisk = try? JSONDecoder().decode(PendingTimingRecord.self, from: data)
          {
            matchesTarget = onDisk.rowID == rowID && onDisk.expectedAttemptID == expectedAttemptID
          }
          if matchesTarget {
            try unlinkRemoving(at: targetURL)
            didChange = true
          }
        } else if errno != ENOENT && errno != ENOTDIR {
          return false
        }
        var lockedLockInfo = stat()
        if lstat(lockURL.path, &lockedLockInfo) == 0 {
          if !isLockFileHeld(at: lockURL) {
            try unlinkRemoving(at: lockURL)
            didChange = true
          }
        } else if errno != ENOENT && errno != ENOTDIR {
          return false
        }
        let rowRecoveryDir = pendingTimingRowDirectory(for: rowID, in: transcriptDirectory)
        let recoveryDir = timingRecoveryDirectory(in: transcriptDirectory)
        removeDirectoryIfEmpty(rowRecoveryDir)
        removeDirectoryIfEmpty(recoveryDir)
        if didChange {
          try? TranscriptStore.syncFolder(recoveryDir)
        }
        return true
      }
    } catch {
      return false
    }
  }

  package static func loadPendingTimingRecords(in transcriptDirectory: URL) -> [PendingTimingRecord] {
    loadPendingTimingRecordsWithStatus(in: transcriptDirectory).records
  }

  /// Loads every readable `.timing-recovery` journal along with `complete == false` whenever any
  /// recovery folder or journal file could not be read so callers retry after transient I/O errors (#5044).
  package static func loadPendingTimingRecordsWithStatus(in transcriptDirectory: URL) -> (
    records: [PendingTimingRecord], complete: Bool
  ) {
    let recoveryDir = timingRecoveryDirectory(in: transcriptDirectory)
    var dirInfo = stat()
    if lstat(recoveryDir.path, &dirInfo) != 0 {
      let missing = errno == ENOENT || errno == ENOTDIR
      return ([], missing)
    }
    guard (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
      return ([], false)
    }
    let rowDirs: [String]
    do {
      rowDirs = try FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return ([], true)
    } catch {
      return ([], false)
    }
    let decoder = JSONDecoder()
    var records: [PendingTimingRecord] = []
    var complete = true
    for rowDirName in rowDirs where UUID(uuidString: rowDirName) != nil {
      let rowDirURL = recoveryDir.appendingPathComponent(rowDirName, isDirectory: true)
      var subInfo = stat()
      if lstat(rowDirURL.path, &subInfo) != 0 {
        if errno != ENOENT && errno != ENOTDIR { complete = false }
        continue
      }
      guard (subInfo.st_mode & S_IFMT) == S_IFDIR else {
        complete = false
        continue
      }
      let names: [String]
      do {
        names = try FileManager.default.contentsOfDirectory(atPath: rowDirURL.path)
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        continue
      } catch {
        complete = false
        continue
      }
      for name in names
      where name.hasPrefix(pendingTimingPrefix) && name.hasSuffix(pendingTimingSuffix)
      {
        let url = rowDirURL.appendingPathComponent(name)
        let data: Data
        do {
          data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
          continue
        } catch {
          complete = false
          continue
        }
        guard let record = try? decoder.decode(PendingTimingRecord.self, from: data) else {
          continue
        }
        records.append(record)
      }
    }
    return (records, complete)
  }

  private enum StagedScanState {
    case none
    case found
    case unreadable
  }

  private static func scanStagedRowSubdirectories(
    at rootDirectory: URL, matcher: (String) -> Bool
  ) -> StagedScanState {
    var info = stat()
    if lstat(rootDirectory.path, &info) != 0 {
      return (errno == ENOENT || errno == ENOTDIR) ? .none : .unreadable
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else { return .none }
    let subdirs: [String]
    do {
      subdirs = try FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .none
    } catch {
      return .unreadable
    }
    var state: StagedScanState = .none
    for subdir in subdirs where UUID(uuidString: subdir) != nil {
      let subURL = rootDirectory.appendingPathComponent(subdir, isDirectory: true)
      var subInfo = stat()
      if lstat(subURL.path, &subInfo) != 0 {
        if errno == ENOENT || errno == ENOTDIR { continue }
        return .unreadable
      }
      guard (subInfo.st_mode & S_IFMT) == S_IFDIR else { continue }
      do {
        let names = try FileManager.default.contentsOfDirectory(atPath: subURL.path)
        if names.contains(where: matcher) { state = .found }
      } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        continue
      } catch {
        return .unreadable
      }
    }
    return state
  }

  package static func isInPlaceStagedRowDeletionFileName(_ name: String) -> Bool {
    parseStagedRowDeletionEntry(from: name) != nil
  }

  /// Restores staged timing files if a force-quit interrupted row deletion before removing the
  /// transcript copies, and discards staged timing files whose rows are confirmed absent (#5044).
  /// Checks only row-addressable staging folders under `.timings/.staging/`, `.timing-recovery/`,
  /// and `.deleting-rows/`, skipping `transcriptDirectory`/`pending/` scans unless timing or
  /// row staging markers are present (or the catalog launch pass observed an in-place dot-file).
  /// Returns `true` when no staged files exist or all staged files were resolved under the shared
  /// lock, and `false` when lock contention, directory read errors, or failed restores require retry.
  @discardableResult
  package static func reconcileStagedRemovals(
    in transcriptDirectory: URL, includeInPlaceRowScan: Bool = false,
    historyChanges: HistorySourceChanges? = nil
  ) -> Bool {
    let stagingRoot = timingStagingRoot(in: transcriptDirectory)
    let timingsDir = timingsDirectory(in: transcriptDirectory)
    let recoveryDir = timingRecoveryDirectory(in: transcriptDirectory)
    let rowStagingRoot = rowDeletionStagingRoot(in: transcriptDirectory)
    let pendingDir = transcriptDirectory.appendingPathComponent("pending", isDirectory: true)

    func scanFlatDirectory(at dir: URL, matcher: (String) -> Bool) -> StagedScanState {
      var info = stat()
      if lstat(dir.path, &info) != 0 {
        return (errno == ENOENT || errno == ENOTDIR) ? .none : .unreadable
      }
      guard (info.st_mode & S_IFMT) == S_IFDIR else { return .none }
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
        return .unreadable
      }
      return names.contains(where: matcher) ? .found : .none
    }

    let timingState = scanStagedRowSubdirectories(at: stagingRoot) {
      parseStagedTimingRowID(from: $0) != nil
    }
    let flatTimingState = scanFlatDirectory(at: timingsDir) {
      parseStagedTimingRowID(from: $0) != nil
    }
    let pendingState = scanStagedRowSubdirectories(at: recoveryDir) {
      parseStagedPendingKey(from: $0) != nil
    }
    let rowState = scanStagedRowSubdirectories(at: rowStagingRoot) {
      parseStagedRowDeletionEntry(from: $0) != nil
    }
    let pendingTempState = scanStagedRowSubdirectories(at: recoveryDir) {
      $0.hasPrefix(pendingTimingPrefix) && $0.hasSuffix(".tmp") && parseStagedPendingKey(from: $0) == nil
    }
    let timingTempState = scanStagedRowSubdirectories(at: stagingRoot) {
      $0.hasPrefix(".") && $0.hasSuffix(".tmp") && parseStagedTimingRowID(from: $0) == nil
    }
    let inFlightLockState = scanStagedRowSubdirectories(at: recoveryDir) {
      $0.hasPrefix(inFlightLockPrefix) && $0.hasSuffix(inFlightLockSuffix)
    }
    if timingState == .unreadable || timingTempState == .unreadable || flatTimingState == .unreadable
      || pendingState == .unreadable || pendingTempState == .unreadable
      || inFlightLockState == .unreadable || rowState == .unreadable
    {
      return false
    }
    let shouldScanInPlaceRows =
      includeInPlaceRowScan
      || timingState == .found || flatTimingState == .found
      || pendingState == .found || rowState == .found
    let flatRowState: StagedScanState =
      shouldScanInPlaceRows
      ? scanFlatDirectory(at: transcriptDirectory) {
        guard let entry = parseStagedRowDeletionEntry(from: $0) else { return false }
        return !entry.isPending
      }
      : .none
    let flatPendingRowState: StagedScanState =
      shouldScanInPlaceRows
      ? scanFlatDirectory(at: pendingDir) {
        guard let entry = parseStagedRowDeletionEntry(from: $0) else { return false }
        return entry.isPending
      }
      : .none
    if flatRowState == .unreadable || flatPendingRowState == .unreadable {
      return false
    }
    guard timingState == .found || timingTempState == .found || flatTimingState == .found
      || pendingState == .found || pendingTempState == .found || inFlightLockState == .found
      || rowState == .found || flatRowState == .found || flatPendingRowState == .found
    else { return true }

    do {
      return try TranscriptStore.withSharedRootLock(besides: transcriptDirectory) {
        func rowExists(_ id: UUID) -> Bool {
          for candidate in [
            transcriptDirectory.appendingPathComponent("\(id.uuidString).json"),
            pendingDir.appendingPathComponent("\(id.uuidString).json"),
          ] {
            var info = stat()
            if lstat(candidate.path, &info) == 0 || errno != ENOENT { return true }
          }
          return hasRestoringStagedRow(for: id, in: transcriptDirectory)
        }

        let timingOK =
          timingState == .found
          ? reconcileStagedRowSubdirectories(
            rootDirectory: stagingRoot,
            parseKey: parseStagedTimingRowID(from:),
            rowID: { $0 },
            destinationURL: { timingURL(for: $0, in: transcriptDirectory) },
            rowExists: rowExists)
          : true
        let flatTimingOK =
          flatTimingState == .found
          ? reconcileStagedFolder(
            directory: timingsDir,
            parseKey: parseStagedTimingRowID(from:),
            rowID: { $0 },
            destinationURL: { timingURL(for: $0, in: transcriptDirectory) },
            rowExists: rowExists)
          : true
        let pendingOK =
          pendingState == .found
          ? reconcileStagedRowSubdirectories(
            rootDirectory: recoveryDir,
            parseKey: parseStagedPendingKey(from:),
            rowID: \.rowID,
            destinationURL: {
              pendingTimingURL(
                for: $0.rowID, expectedAttemptID: $0.expectedAttemptID, in: transcriptDirectory)
            },
            rowExists: rowExists)
          : true
        let rowOK =
          rowState == .found
          ? reconcileStagedRowDeletionDirectories(
            rowStagingRoot: rowStagingRoot,
            transcriptDirectory: transcriptDirectory,
            pendingDirectory: pendingDir,
            historyChanges: historyChanges,
            rowExists: rowExists)
          : true
        let flatRowOK =
          flatRowState == .found
          ? reconcileDirectStagedRowFiles(
            in: transcriptDirectory,
            isPending: false,
            transcriptDirectory: transcriptDirectory,
            pendingDirectory: pendingDir,
            historyChanges: historyChanges,
            rowExists: rowExists)
          : true
        let flatPendingRowOK =
          flatPendingRowState == .found
          ? reconcileDirectStagedRowFiles(
            in: pendingDir,
            isPending: true,
            transcriptDirectory: transcriptDirectory,
            pendingDirectory: pendingDir,
            historyChanges: historyChanges,
            rowExists: rowExists)
          : true
        let timingTempOK =
          timingTempState == .found
          ? sweepAbandonedWriteTemps(
            in: stagingRoot,
            matcher: { rowID, name in
              name.hasPrefix(".\(rowID.uuidString).") && name.hasSuffix(".tmp")
                && parseStagedTimingRowID(from: name) == nil
            })
          : true
        let pendingTempOK =
          pendingTempState == .found
          ? sweepAbandonedWriteTemps(
            in: recoveryDir,
            matcher: { rowID, name in
              name.hasPrefix("\(pendingTimingPrefix)\(rowID.uuidString)-") && name.hasSuffix(".tmp")
                && parseStagedPendingKey(from: name) == nil
            })
          : true
        let inFlightLockOK =
          inFlightLockState == .found
          ? sweepUnlockedInFlightLocks(in: recoveryDir)
          : true
        removeDirectoryIfEmpty(stagingRoot)
        removeDirectoryIfEmpty(recoveryDir)
        removeDirectoryIfEmptyExcludingSpotlightMarker(rowStagingRoot)
        return timingOK && timingTempOK && flatTimingOK && pendingOK && pendingTempOK
          && inFlightLockOK && rowOK && flatRowOK && flatPendingRowOK
      }
    } catch {
      return false
    }
  }

  private static func sweepUnlockedInFlightLocks(
    for rowID: UUID, in rowRecoveryDir: URL
  ) throws {
    for name in try inFlightLockEntries(for: rowID, in: rowRecoveryDir) {
      let lockURL = rowRecoveryDir.appendingPathComponent(name)
      if !isLockFileHeld(at: lockURL) {
        try unlinkRemoving(at: lockURL)
      }
    }
  }

  private static func sweepUnlockedInFlightLocks(in recoveryDir: URL) -> Bool {
    guard let subdirs = try? FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
    else { return false }
    var allSwept = true
    for subdir in subdirs {
      guard let rowID = UUID(uuidString: subdir) else { continue }
      let rowDir = recoveryDir.appendingPathComponent(subdir, isDirectory: true)
      var subInfo = stat()
      guard lstat(rowDir.path, &subInfo) == 0, (subInfo.st_mode & S_IFMT) == S_IFDIR else {
        continue
      }
      do {
        try sweepUnlockedInFlightLocks(for: rowID, in: rowDir)
      } catch {
        allSwept = false
      }
      removeDirectoryIfEmpty(rowDir)
    }
    return allSwept
  }

  private static func sweepAbandonedWriteTemps(
    in rootDirectory: URL,
    matcher: (UUID, String) -> Bool
  ) -> Bool {
    guard let subdirs = try? FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)
    else { return false }
    var allSwept = true
    for subdir in subdirs {
      guard let rowID = UUID(uuidString: subdir) else { continue }
      let rowDir = rootDirectory.appendingPathComponent(subdir, isDirectory: true)
      var subInfo = stat()
      guard lstat(rowDir.path, &subInfo) == 0, (subInfo.st_mode & S_IFMT) == S_IFDIR else {
        continue
      }
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: rowDir.path) else {
        allSwept = false
        continue
      }
      for name in names where matcher(rowID, name) {
        do {
          try unlinkRemoving(at: rowDir.appendingPathComponent(name))
        } catch {
          allSwept = false
        }
      }
      removeDirectoryIfEmpty(rowDir)
    }
    return allSwept
  }

  private struct StagedPendingKey: Hashable {
    let rowID: UUID
    let expectedAttemptID: UUID?
  }

  private struct StagedRowDeletionKey: Hashable {
    let rowID: UUID
    let isPending: Bool
  }

  private struct StagedRowDeletionEntry {
    let rowID: UUID
    let isPending: Bool
    let mustRestore: Bool
  }

  private static func hasRestoringStagedRow(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> Bool {
    let pendingDir = transcriptDirectory.appendingPathComponent(
      AppConstants.pendingTranscriptsDir, isDirectory: true)
    let rowDir = rowDeletionStagingDirectory(for: rowID, in: transcriptDirectory)
    var rowDirInfo = stat()
    if lstat(rowDir.path, &rowDirInfo) == 0 {
      if (rowDirInfo.st_mode & S_IFMT) == S_IFDIR {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: rowDir.path) else {
          return true
        }
        if names.contains(where: {
          guard let entry = parseStagedRowDeletionEntry(from: $0), entry.rowID == rowID else {
            return false
          }
          return entry.mustRestore
        }) {
          return true
        }
      }
    } else if errno != ENOENT && errno != ENOTDIR {
      return true
    }

    var candidates = inPlaceRowSlotURLs(
      for: rowID, isPending: false, restoring: true, in: transcriptDirectory)
    var pendingInfo = stat()
    if lstat(pendingDir.path, &pendingInfo) == 0 {
      if (pendingInfo.st_mode & S_IFMT) == S_IFDIR {
        candidates.append(
          contentsOf: inPlaceRowSlotURLs(
            for: rowID, isPending: true, restoring: true, in: pendingDir))
      }
    } else if errno != ENOENT && errno != ENOTDIR {
      return true
    }

    for candidate in candidates {
      var info = stat()
      if lstat(candidate.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) {
        return true
      }
    }
    return false
  }

  private static func hasSurvivingStagedTiming(
    for rowID: UUID, in transcriptDirectory: URL
  ) -> Bool {
    let timingsDir = timingsDirectory(in: transcriptDirectory)
    guard let inPlace = try? existingInPlaceTimingDeletionURLs(for: rowID, in: timingsDir) else {
      return true
    }
    if !inPlace.isEmpty {
      return true
    }
    let dirsToCheck: [(dir: URL, matcher: (String) -> Bool)] = [
      (
        timingStagingDirectory(for: rowID, in: transcriptDirectory),
        { parseStagedTimingRowID(from: $0) != nil }
      ),
      (
        pendingTimingRowDirectory(for: rowID, in: transcriptDirectory),
        { parseStagedPendingKey(from: $0) != nil }
      ),
    ]
    for check in dirsToCheck {
      var info = stat()
      if lstat(check.dir.path, &info) != 0 {
        if errno == ENOENT || errno == ENOTDIR { continue }
        return true
      }
      guard (info.st_mode & S_IFMT) == S_IFDIR else { continue }
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: check.dir.path) else {
        return true
      }
      if names.contains(where: check.matcher) {
        return true
      }
    }
    return false
  }

  private static func reconcileStagedRowDeletionDirectories(
    rowStagingRoot: URL,
    transcriptDirectory: URL,
    pendingDirectory: URL,
    historyChanges: HistorySourceChanges?,
    rowExists: (UUID) -> Bool
  ) -> Bool {
    guard let subdirs = try? FileManager.default.contentsOfDirectory(atPath: rowStagingRoot.path)
    else { return false }
    var allResolved = true
    for subdir in subdirs {
      guard let subdirID = UUID(uuidString: subdir) else { continue }
      let rowDir = rowStagingRoot.appendingPathComponent(subdir, isDirectory: true)
      var subInfo = stat()
      guard lstat(rowDir.path, &subInfo) == 0, (subInfo.st_mode & S_IFMT) == S_IFDIR else {
        continue
      }
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: rowDir.path) else {
        allResolved = false
        continue
      }
      var grouped: [StagedRowDeletionKey: [(url: URL, mtimeSec: Int, mtimeNsec: Int)]] = [:]
      for name in names {
        guard let entry = parseStagedRowDeletionEntry(from: name), entry.rowID == subdirID else {
          continue
        }
        let key = StagedRowDeletionKey(rowID: entry.rowID, isPending: entry.isPending)
        let url = rowDir.appendingPathComponent(name)
        var info = stat()
        let sec: Int
        let nsec: Int
        if lstat(url.path, &info) == 0 {
          sec = info.st_mtimespec.tv_sec
          nsec = info.st_mtimespec.tv_nsec
        } else {
          sec = 0
          nsec = 0
        }
        grouped[key, default: []].append((url, sec, nsec))
      }
      let keepRow = rowExists(subdirID) || hasSurvivingStagedTiming(for: subdirID, in: transcriptDirectory)
      for (key, entries) in grouped {
        let sorted = entries.sorted {
          if $0.mtimeSec != $1.mtimeSec { return $0.mtimeSec > $1.mtimeSec }
          return $0.mtimeNsec > $1.mtimeNsec
        }
        let target =
          key.isPending
          ? pendingDirectory.appendingPathComponent("\(key.rowID.uuidString).json")
          : transcriptDirectory.appendingPathComponent("\(key.rowID.uuidString).json")
        var targetInfo = stat()
        let targetPresent = lstat(target.path, &targetInfo) == 0
        let targetMissing = !targetPresent && errno == ENOENT
        if !keepRow || targetPresent {
          for entry in sorted {
            do {
              try unlinkRemoving(at: entry.url)
            } catch {
              allResolved = false
            }
          }
        } else if targetMissing, let newest = sorted.first {
          if key.isPending {
            try? FileManager.default.createDirectory(
              at: pendingDirectory, withIntermediateDirectories: true,
              attributes: [.posixPermissions: 0o700])
          }
          historyChanges?.begin()
          let renamed = Foundation.rename(newest.url.path, target.path) == 0
          historyChanges?.finish(.transcript(key.rowID))
          if renamed {
            for entry in sorted.dropFirst() {
              do {
                try unlinkRemoving(at: entry.url)
              } catch {
                allResolved = false
              }
            }
          } else {
            allResolved = false
          }
        } else {
          allResolved = false
        }
      }
      removeDirectoryIfEmpty(rowDir)
    }
    return allResolved
  }

  private static func reconcileDirectStagedRowFiles(
    in sourceDirectory: URL,
    isPending: Bool,
    transcriptDirectory: URL,
    pendingDirectory: URL,
    historyChanges: HistorySourceChanges?,
    rowExists: (UUID) -> Bool
  ) -> Bool {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: sourceDirectory.path)
    else { return false }
    var grouped: [UUID: [(url: URL, mtimeSec: Int, mtimeNsec: Int)]] = [:]
    for name in names {
      guard let entry = parseStagedRowDeletionEntry(from: name), entry.isPending == isPending else {
        continue
      }
      let url = sourceDirectory.appendingPathComponent(name)
      var info = stat()
      let sec: Int
      let nsec: Int
      if lstat(url.path, &info) == 0 {
        sec = info.st_mtimespec.tv_sec
        nsec = info.st_mtimespec.tv_nsec
      } else {
        sec = 0
        nsec = 0
      }
      grouped[entry.rowID, default: []].append((url, sec, nsec))
    }
    var allResolved = true
    for (rowID, entries) in grouped {
      let keepRow = rowExists(rowID) || hasSurvivingStagedTiming(for: rowID, in: transcriptDirectory)
      let sorted = entries.sorted {
        if $0.mtimeSec != $1.mtimeSec { return $0.mtimeSec > $1.mtimeSec }
        return $0.mtimeNsec > $1.mtimeNsec
      }
      let target =
        isPending
        ? pendingDirectory.appendingPathComponent("\(rowID.uuidString).json")
        : transcriptDirectory.appendingPathComponent("\(rowID.uuidString).json")
      var targetInfo = stat()
      let targetPresent = lstat(target.path, &targetInfo) == 0
      let targetMissing = !targetPresent && errno == ENOENT
      if !keepRow || targetPresent {
        for entry in sorted {
          do {
            try unlinkRemoving(at: entry.url)
          } catch {
            allResolved = false
          }
        }
      } else if targetMissing, let newest = sorted.first {
        historyChanges?.begin()
        let renamed = Foundation.rename(newest.url.path, target.path) == 0
        historyChanges?.finish(.transcript(rowID))
        if renamed {
          for entry in sorted.dropFirst() {
            do {
              try unlinkRemoving(at: entry.url)
            } catch {
              allResolved = false
            }
          }
        } else {
          allResolved = false
        }
      } else {
        allResolved = false
      }
    }
    return allResolved
  }

  private static func reconcileStagedRowSubdirectories<Key: Hashable>(
    rootDirectory: URL,
    parseKey: (String) -> Key?,
    rowID: (Key) -> UUID,
    destinationURL: (Key) -> URL,
    rowExists: (UUID) -> Bool
  ) -> Bool {
    guard let subdirs = try? FileManager.default.contentsOfDirectory(atPath: rootDirectory.path) else {
      return false
    }
    var allResolved = true
    for subdir in subdirs where UUID(uuidString: subdir) != nil {
      let rowDir = rootDirectory.appendingPathComponent(subdir, isDirectory: true)
      var subInfo = stat()
      guard lstat(rowDir.path, &subInfo) == 0, (subInfo.st_mode & S_IFMT) == S_IFDIR else {
        continue
      }
      if !reconcileStagedFolder(
        directory: rowDir,
        parseKey: parseKey,
        rowID: rowID,
        destinationURL: destinationURL,
        rowExists: rowExists)
      {
        allResolved = false
      }
      removeDirectoryIfEmpty(rowDir)
    }
    return allResolved
  }

  private static func reconcileStagedFolder<Key: Hashable>(
    directory: URL,
    parseKey: (String) -> Key?,
    rowID: (Key) -> UUID,
    destinationURL: (Key) -> URL,
    rowExists: (UUID) -> Bool
  ) -> Bool {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
      return false
    }
    var grouped: [Key: [(url: URL, mtimeSec: Int, mtimeNsec: Int)]] = [:]
    for name in names {
      guard let key = parseKey(name) else { continue }
      let url = directory.appendingPathComponent(name)
      var info = stat()
      let sec: Int
      let nsec: Int
      if lstat(url.path, &info) == 0 {
        sec = info.st_mtimespec.tv_sec
        nsec = info.st_mtimespec.tv_nsec
      } else {
        sec = 0
        nsec = 0
      }
      grouped[key, default: []].append((url, sec, nsec))
    }
    var allResolved = true
    for (key, entries) in grouped {
      let sorted = entries.sorted {
        if $0.mtimeSec != $1.mtimeSec { return $0.mtimeSec > $1.mtimeSec }
        return $0.mtimeNsec > $1.mtimeNsec
      }
      let target = destinationURL(key)
      var targetInfo = stat()
      let targetPresent = lstat(target.path, &targetInfo) == 0
      let targetMissing = !targetPresent && errno == ENOENT
      if !rowExists(rowID(key)) || targetPresent {
        for entry in sorted {
          do {
            try unlinkRemoving(at: entry.url)
          } catch {
            allResolved = false
          }
        }
      } else if targetMissing, let newest = sorted.first,
        Foundation.rename(newest.url.path, target.path) == 0
      {
        for entry in sorted.dropFirst() {
          do {
            try unlinkRemoving(at: entry.url)
          } catch {
            allResolved = false
          }
        }
      } else {
        // If the transcript exists and `target` could not be restored (`rename` failed or `lstat`
        // was unreadable), preserve staged files and report incomplete recovery so callers retry (#5044).
        allResolved = false
      }
    }
    return allResolved
  }

  private static func parseStagedRowDeletionEntry(from name: String) -> StagedRowDeletionEntry? {
    guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return nil }
    let bodyStart = name.index(after: name.startIndex)
    let bodyEnd = name.index(name.endIndex, offsetBy: -4)
    guard bodyStart < bodyEnd else { return nil }
    let body = name[bodyStart..<bodyEnd]
    guard body.count >= 37 else { return nil }
    let uuidEnd = body.index(body.startIndex, offsetBy: 36)
    guard body[uuidEnd] == ".",
      let rowID = UUID(uuidString: String(body[..<uuidEnd]))
    else { return nil }
    let rest = body[body.index(after: uuidEnd)...]

    func isValidSuffix(_ suffix: Substring) -> Bool {
      suffix.isEmpty || suffix == "-1" || suffix == "-2" || suffix == "-3"
        || (suffix.hasPrefix("-") && UUID(uuidString: String(suffix.dropFirst())) != nil)
    }

    if rest.hasPrefix("row-deleting"), isValidSuffix(rest.dropFirst("row-deleting".count)) {
      return StagedRowDeletionEntry(rowID: rowID, isPending: false, mustRestore: false)
    }
    if rest.hasPrefix("pending-deleting"), isValidSuffix(rest.dropFirst("pending-deleting".count)) {
      return StagedRowDeletionEntry(rowID: rowID, isPending: true, mustRestore: false)
    }
    if rest.hasPrefix("row-restoring"), isValidSuffix(rest.dropFirst("row-restoring".count)) {
      return StagedRowDeletionEntry(rowID: rowID, isPending: false, mustRestore: true)
    }
    if rest.hasPrefix("pending-restoring"), isValidSuffix(rest.dropFirst("pending-restoring".count)) {
      return StagedRowDeletionEntry(rowID: rowID, isPending: true, mustRestore: true)
    }
    return nil
  }

  private static func inPlaceTimingDeletionURLs(
    for rowID: UUID, in timingsDir: URL
  ) -> [URL] {
    [
      timingsDir.appendingPathComponent(".\(rowID.uuidString).deleting.tmp"),
      timingsDir.appendingPathComponent(".\(rowID.uuidString).deleting-1.tmp"),
      timingsDir.appendingPathComponent(".\(rowID.uuidString).deleting-2.tmp"),
      timingsDir.appendingPathComponent(".\(rowID.uuidString).deleting-3.tmp"),
    ]
  }

  private static func existingInPlaceTimingDeletionURLs(
    for rowID: UUID, in timingsDir: URL
  ) throws -> [URL] {
    var found: [URL] = []
    for url in inPlaceTimingDeletionURLs(for: rowID, in: timingsDir) {
      var info = stat()
      if lstat(url.path, &info) == 0 {
        found.append(url)
      } else if errno != ENOENT && errno != ENOTDIR {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    }
    return found
  }

  private static func nextAvailableInPlaceTimingDeletionURL(
    for rowID: UUID, in timingsDir: URL, excluding excluded: Set<URL> = []
  ) -> URL? {
    for candidate in inPlaceTimingDeletionURLs(for: rowID, in: timingsDir)
    where !excluded.contains(candidate) {
      var info = stat()
      if lstat(candidate.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR) {
        return candidate
      }
    }
    return nil
  }

  private static func parseStagedTimingRowID(from name: String) -> UUID? {
    guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return nil }
    let inner = name[name.index(after: name.startIndex)..<name.index(name.endIndex, offsetBy: -4)]
    if let marker = inner.range(of: ".deleting-") {
      let uuidPart = inner[..<marker.lowerBound]
      let suffix = inner[marker.upperBound...]
      guard suffix == "1" || suffix == "2" || suffix == "3"
        || UUID(uuidString: String(suffix)) != nil
      else {
        return nil
      }
      return UUID(uuidString: String(uuidPart))
    }
    if inner.hasSuffix(".deleting") {
      let uuidPart = inner.dropLast(".deleting".count)
      return UUID(uuidString: String(uuidPart))
    }
    return nil
  }

  private static func parseStagedPendingKey(from name: String) -> StagedPendingKey? {
    guard name.hasPrefix(pendingTimingPrefix), name.hasSuffix(".tmp"),
      let marker = name.range(of: ".deleting-")
    else { return nil }
    let afterPrefix = name.index(name.startIndex, offsetBy: pendingTimingPrefix.count)
    guard afterPrefix < marker.lowerBound else { return nil }
    let body = String(name[afterPrefix..<marker.lowerBound])
    let suffixUUID = name[marker.upperBound..<name.index(name.endIndex, offsetBy: -4)]
    guard UUID(uuidString: String(suffixUUID)) != nil, body.count > 37 else { return nil }
    let rowUUIDEnd = body.index(body.startIndex, offsetBy: 36)
    guard body[rowUUIDEnd] == "-",
      let rowID = UUID(uuidString: String(body[..<rowUUIDEnd]))
    else { return nil }
    let token = String(body[body.index(after: rowUUIDEnd)...])
    let parsedAttempt = parseAttemptToken(token)
    guard parsedAttempt.valid else { return nil }
    return StagedPendingKey(rowID: rowID, expectedAttemptID: parsedAttempt.attemptID)
  }

  private static func writeAtomicPOSIXFile(data: Data, to url: URL, durable: Bool) throws {
    let fd = Foundation.open(url.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
    guard fd >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    var closed = false
    defer {
      if !closed { _ = Foundation.close(fd) }
    }
    try data.withUnsafeBytes { rawBuffer in
      guard let base = rawBuffer.baseAddress else { return }
      var written = 0
      while written < rawBuffer.count {
        let n = Foundation.write(fd, base.advanced(by: written), rawBuffer.count - written)
        if n < 0 {
          if errno == EINTR { continue }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if n == 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        written += n
      }
    }
    if durable, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    closed = true
    if Foundation.close(fd) != 0 {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  private static func temporaryTimingEntries(
    for rowID: UUID, in timingsDir: URL, includeStagedDeletions: Bool = false
  ) throws -> [String] {
    let entries = try matchingEntries(
      in: timingsDir,
      prefix: ".\(rowID.uuidString).",
      suffix: ".tmp")
    if includeStagedDeletions { return entries }
    return entries.filter { parseStagedTimingRowID(from: $0) == nil }
  }

  private static func stagedDeletionTimingEntries(
    for rowID: UUID, in timingsDir: URL
  ) throws -> [String] {
    try matchingEntries(
      in: timingsDir,
      prefix: ".\(rowID.uuidString).",
      suffix: ".tmp"
    ).filter { parseStagedTimingRowID(from: $0) == rowID }
  }

  private static func pendingTimingEntries(
    for rowID: UUID, in recoveryDir: URL
  ) throws -> [String] {
    try matchingEntries(
      in: recoveryDir,
      prefix: "\(pendingTimingPrefix)\(rowID.uuidString)-",
      suffix: pendingTimingSuffix)
  }

  private static func temporaryPendingEntries(
    for rowID: UUID, in recoveryDir: URL, includeStagedDeletions: Bool = false
  ) throws -> [String] {
    let entries = try matchingEntries(
      in: recoveryDir,
      prefix: "\(pendingTimingPrefix)\(rowID.uuidString)-",
      suffix: ".tmp")
    if includeStagedDeletions { return entries }
    return entries.filter { parseStagedPendingKey(from: $0) == nil }
  }

  private static func stagedDeletionPendingEntries(
    for rowID: UUID, in recoveryDir: URL
  ) throws -> [String] {
    try matchingEntries(
      in: recoveryDir,
      prefix: "\(pendingTimingPrefix)\(rowID.uuidString)-",
      suffix: ".tmp"
    ).filter { parseStagedPendingKey(from: $0)?.rowID == rowID }
  }

  private static func inFlightLockEntries(
    for rowID: UUID, in recoveryDir: URL
  ) throws -> [String] {
    try matchingEntries(
      in: recoveryDir,
      prefix: "\(inFlightLockPrefix)\(rowID.uuidString)-",
      suffix: inFlightLockSuffix)
  }

  private static func matchingEntries(
    in directory: URL, prefix: String, suffix: String
  ) throws -> [String] {
    var dirInfo = stat()
    if lstat(directory.path, &dirInfo) != 0 {
      if errno == ENOENT || errno == ENOTDIR { return [] }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
      return []
    }
    do {
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return []
    }
  }

  private static func posixErrno(from error: any Error) -> Int32? {
    var queue: [NSError] = [error as NSError]
    var visited = 0
    while !queue.isEmpty && visited < 16 {
      let current = queue.removeFirst()
      visited += 1
      if current.domain == NSPOSIXErrorDomain {
        return Int32(current.code)
      }
      if current.domain == NSCocoaErrorDomain {
        switch current.code {
        case NSFileReadNoPermissionError: return EACCES
        case NSFileReadCorruptFileError: return nil
        default: break
        }
      }
      if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
        queue.append(underlying)
      }
      for sub in current.underlyingErrors {
        queue.append(sub as NSError)
      }
    }
    return nil
  }

  /// Captures an atomic `lstat` proof of `.timings/<rowID>.json` for pre-publish race detection.
  package static func fileProof(for rowID: UUID, in transcriptDirectory: URL) -> FileProof {
    let url = timingURL(for: rowID, in: transcriptDirectory)
    var info = stat()
    if lstat(url.path, &info) == 0 {
      let fileType = info.st_mode & S_IFMT
      if fileType == S_IFDIR {
        return .unreadable(EISDIR)
      }
      if fileType != S_IFREG {
        return .unreadable(EFTYPE)
      }
      if !checkExtendedAccess(at: url, flags: R_OK) {
        return .unreadable(errno != 0 ? errno : EACCES)
      }
      return .present(
        device: UInt64(bitPattern: Int64(info.st_dev)),
        inode: UInt64(info.st_ino),
        size: Int64(info.st_size),
        mtimeSec: info.st_mtimespec.tv_sec,
        mtimeNsec: info.st_mtimespec.tv_nsec,
        ctimeSec: info.st_ctimespec.tv_sec,
        ctimeNsec: info.st_ctimespec.tv_nsec)
    }
    return errno == ENOENT ? .absent : .unreadable(errno)
  }

  /// Loads and validates `.timings/<rowID>.json` against `transcript`, retrying on concurrent
  /// file changes so torn or replaced files never pair unread bytes with a newer proof.
  package static func loadValidated(
    for transcript: Transcript, in transcriptDirectory: URL, afterReadHook: (() -> Void)? = nil
  ) -> LoadResult {
    guard (transcript.isImported || transcript.isMeeting), transcript.escapeRecoveredAt == nil
    else {
      let proof = fileProof(for: transcript.id, in: transcriptDirectory)
      return .loaded(sidecar: nil, proof: proof, readFailed: proof.isUnreadable)
    }
    let url = timingURL(for: transcript.id, in: transcriptDirectory)
    for _ in 0..<3 {
      let before = fileProof(for: transcript.id, in: transcriptDirectory)
      guard case .present = before else {
        return .loaded(sidecar: nil, proof: before, readFailed: before.isUnreadable)
      }
      let data: Data?
      let readFailed: Bool
      do {
        data = try Data(contentsOf: url)
        readFailed = false
      } catch {
        data = nil
        readFailed = true
      }
      afterReadHook?()
      let after = fileProof(for: transcript.id, in: transcriptDirectory)
      guard after == before else {
        continue
      }
      if readFailed {
        // Keep the unchanged `.present` proof separate from read failure so turn-bounded
        // exports continue revalidating an unchanged path cleanly (#5044).
        return .loaded(sidecar: nil, proof: after, readFailed: true)
      }
      guard let data,
        let decoded = try? JSONDecoder().decode(TranscriptTimingSidecar.self, from: data),
        let validated = decoded.validated(for: transcript)
      else {
        return .loaded(sidecar: nil, proof: after, readFailed: false)
      }
      return .loaded(sidecar: validated, proof: after, readFailed: false)
    }
    return .changedDuringRead
  }

  /// Writes or clears `.timings/<rowID>.json` inside the shared transcript-root `flock` lock
  /// after re-verifying live permanent row ownership and attempt identity.
  package static func settle(
    _ sidecar: TranscriptTimingSidecar?, forRowID rowID: UUID, expectedAttemptID: UUID?,
    in transcriptDirectory: URL, durable: Bool = true
  ) throws -> SaveOutcome {
    if sidecar == nil, !hasTimingSidecarFiles(for: rowID, in: transcriptDirectory) {
      return .saved
    }
    return try TranscriptStore.withSharedRootLock(besides: transcriptDirectory) {
      let rowURL = transcriptDirectory.appendingPathComponent("\(rowID.uuidString).json")
      guard let row = try readPermanentRow(at: rowURL),
        row.id == rowID,
        (row.isImported || row.isMeeting),
        row.escapeRecoveredAt == nil
      else {
        return .skippedStale
      }

      let liveAttemptID =
        row.isMeeting ? row.meetingTranscriptAttemptID : row.importAttemptID
      if expectedAttemptID != nil || liveAttemptID != nil {
        guard expectedAttemptID == liveAttemptID else {
          return .skippedStale
        }
      }

      let timingsDir = timingsDirectory(in: transcriptDirectory)
      let targetURL = timingURL(for: rowID, in: transcriptDirectory)
      let fm = FileManager.default

      guard let sidecar else {
        let hadAny = hasTimingSidecarFiles(for: rowID, in: transcriptDirectory)
        try removeTimingSidecarFiles(for: rowID, in: transcriptDirectory)
        if hadAny && durable {
          try? TranscriptStore.syncFolder(timingsDir)
          try TranscriptStore.syncFolder(transcriptDirectory)
        }
        return .saved
      }

      guard let validated = sidecar.validated(for: row) else {
        return .skippedStale
      }

      try prepareTimingsDirectory(at: timingsDir)
      let rowStagingDir = timingStagingDirectory(for: rowID, in: transcriptDirectory)
      try prepareStagingRowDirectory(for: rowID, in: transcriptDirectory)
      let data = try JSONEncoder().encode(validated)
      let tmpURL = rowStagingDir.appendingPathComponent(".\(rowID.uuidString).\(UUID().uuidString).tmp")
      do {
        let fd = Foundation.open(tmpURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard fd >= 0 else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try fh.write(contentsOf: data)
        if durable, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try fh.close()
        if fm.fileExists(atPath: targetURL.path) {
          _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
        } else {
          try fm.moveItem(at: tmpURL, to: targetURL)
        }
        removeDirectoryIfEmpty(rowStagingDir)
        if durable {
          try TranscriptStore.syncFolder(timingsDir)
          try TranscriptStore.syncFolder(transcriptDirectory)
        }
      } catch {
        try? fm.removeItem(at: tmpURL)
        removeDirectoryIfEmpty(rowStagingDir)
        throw error
      }
      return .saved
    }
  }

  private static func readPermanentRow(at rowURL: URL) throws -> Transcript? {
    var info = stat()
    guard lstat(rowURL.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let data = try Data(contentsOf: rowURL)
    return try JSONDecoder().decode(Transcript.self, from: data)
  }

  private static func prepareDirectoryOnly(at directory: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: directory.path])
    }
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
  }

  private static func prepareTimingsDirectory(at directory: URL) throws {
    try prepareDirectoryOnly(at: directory)
    let fm = FileManager.default
    let marker = directory.appendingPathComponent(spotlightMarkerName)
    if !fm.fileExists(atPath: marker.path) {
      _ = fm.createFile(atPath: marker.path, contents: Data(), attributes: nil)
    }
  }

  private static func prepareStagingRowDirectory(
    for rowID: UUID, in transcriptDirectory: URL
  ) throws {
    try prepareTimingsDirectory(at: timingsDirectory(in: transcriptDirectory))
    try prepareDirectoryOnly(at: timingStagingRoot(in: transcriptDirectory))
    try prepareDirectoryOnly(at: timingStagingDirectory(for: rowID, in: transcriptDirectory))
  }

  private static func preparePendingRowDirectory(
    for rowID: UUID, in transcriptDirectory: URL
  ) throws {
    try prepareTimingsDirectory(at: timingRecoveryDirectory(in: transcriptDirectory))
    try prepareDirectoryOnly(at: pendingTimingRowDirectory(for: rowID, in: transcriptDirectory))
  }

  private static func removeDirectoryIfEmpty(_ directory: URL) {
    _ = Darwin.rmdir(directory.path)
  }

  private static func removeDirectoryIfEmptyExcludingSpotlightMarker(_ directory: URL) {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
      return
    }
    let nonMarker = entries.filter { $0 != spotlightMarkerName }
    guard nonMarker.isEmpty else { return }
    if entries.contains(spotlightMarkerName) {
      try? FileManager.default.removeItem(
        at: directory.appendingPathComponent(spotlightMarkerName))
    }
    removeDirectoryIfEmpty(directory)
  }

  private static func unlinkRemoving(at url: URL) throws {
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return
    } catch {
      var info = stat()
      if lstat(url.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR) {
        throw error
      }
      return
    }
    var info = stat()
    if lstat(url.path, &info) == 0 {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }
    if errno != ENOENT && errno != ENOTDIR {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  /// Returns `true` when `error` (or any underlying error in its chain) represents an out-of-space
  /// or quota exhaustion failure (`ENOSPC`, `EDQUOT`, `CocoaError.fileWriteOutOfSpace`, or typed
  /// storage sync errors wrapping those codes) (#5044).
  public static func isOutOfSpaceError(_ error: any Error) -> Bool {
    func isTypedDiskFull(_ candidate: any Error) -> Bool {
      switch candidate {
      case MeetingStore.StoreError.syncFailed(let code):
        return code == ENOSPC || code == EDQUOT
      case MeetingStore.CompactionError.fileStepFailed(_, _, let code),
        MeetingStore.CompactionError.removalIncomplete(_, _, let code),
        MeetingStore.CompactionError.retirementSyncFailed(_, let code):
        return code == ENOSPC || code == EDQUOT
      case RecoverySpoolStoreError.attemptMarkerWriteFailed(let code),
        RecoverySpoolStoreError.readinessRetryMarkerWriteFailed(let code),
        RecoverySpoolStoreError.escapeMarkerWriteFailed(let code),
        RecoverySpoolStoreError.discardMarkerWriteFailed(let code):
        return code == ENOSPC || code == EDQUOT
      default:
        return false
      }
    }
    if isTypedDiskFull(error) { return true }
    var queue: [NSError] = [error as NSError]
    var visited = 0
    while !queue.isEmpty && visited < 16 {
      let current = queue.removeFirst()
      visited += 1
      if isTypedDiskFull(current) { return true }
      if current.domain == NSPOSIXErrorDomain
        && (current.code == Int(ENOSPC) || current.code == Int(EDQUOT))
      {
        return true
      }
      if current.domain == NSCocoaErrorDomain && current.code == NSFileWriteOutOfSpaceError {
        return true
      }
      if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
        queue.append(underlying)
      }
      for sub in current.underlyingErrors {
        queue.append(sub as NSError)
      }
    }
    return false
  }
}
