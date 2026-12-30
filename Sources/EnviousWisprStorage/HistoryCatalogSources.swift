import Darwin
import EnviousWisprCore
import Foundation

/// Identity and change metadata are checked before and after a source read. Missing optional
/// inputs are recorded explicitly, so a newly created notes or context file invalidates old text.
extension HistoryCatalog.SourceVersion {
  package static func read(_ url: URL) throws -> Self {
    try read(path: url.path)
  }

  /// #4656: re-reading a stored proof by its saved name. `URL(fileURLWithPath:)` without a
  /// directory hint stats the path itself to decide whether it is a folder, so building a URL per
  /// proof doubled every check (Instruments, M5 fixture: 502 ms of a 1,468 ms launch pass).
  /// Producers still pass a URL; the name they store is that URL's `path`, read back here as is.
  static func read(path: String) throws -> Self {
    var info = stat()
    if lstat(path, &info) != 0 {
      guard errno == ENOENT else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      return Self(name: path, fingerprint: Data())
    }
    guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
    let words = [
      Int64(info.st_dev), Int64(info.st_ino), info.st_size,
      Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
      Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec),
    ].map(\.littleEndian)
    return Self(name: path, fingerprint: words.withUnsafeBytes { Data($0) })
  }

  package func stillMatches() throws -> Bool {
    try Self.read(path: name) == self
  }
}

extension HistoryCatalog.Summary {
  package func sourcesStillMatch() throws -> Bool {
    try sources.allSatisfy { try $0.stillMatches() }
  }
}

/// Reads the saved sources with the stores' existing decoders. In particular this never calls
/// the meeting document reader that repairs files, or constructs a store that migrates files.
package struct HistoryCatalogSources: Sendable {
  package struct Saved: Sendable {
    package let transcript: Transcript?
    package let meeting: MeetingRecord?
    package let documents: MeetingStore.LoadedDocuments?
    package let context: MeetingContext?
    package let versions: [HistoryCatalog.SourceVersion]
  }

  let transcriptDirectory: URL
  private let readTranscript: @Sendable (UUID) throws -> Transcript?
  private let meetings: MeetingStore

  enum SourceError: Error { case changedDuringRead, unreadable }

  package init(
    transcriptDirectory: URL, readTranscript: @escaping @Sendable (UUID) throws -> Transcript?,
    meetings: MeetingStore
  ) {
    self.transcriptDirectory = transcriptDirectory
    self.readTranscript = readTranscript
    self.meetings = meetings
  }

  /// The two source roots (#4598). Their shared parent also holds the catalog database, models
  /// and recordings, so watching it turned unrelated app writes into History re-checks. A
  /// replaced or late-created root is reported by the watcher itself (`RootChanged`).
  package var watchedDirectories: [URL] {
    [transcriptDirectory, meetings.root]
  }

  /// The narrowest re-check a file-system notice for `path` proves. Nil for a path no History
  /// source can depend on (a hidden temporary file whose rename reports the final path too);
  /// `.all` when the path is under a root but names no single source.
  package func scope(forPath path: String) -> HistorySourceChanges.Scope? {
    let url = URL(fileURLWithPath: path)
    if url.lastPathComponent.hasPrefix(".") { return nil }
    let transcripts = transcriptDirectory.standardizedFileURL.path
    let timings = transcriptDirectory
      .appendingPathComponent(AppConstants.transcriptTimingsDir, isDirectory: true)
      .standardizedFileURL.path
    let timingRecovery = transcriptDirectory
      .appendingPathComponent(AppConstants.transcriptTimingRecoveryDir, isDirectory: true)
      .standardizedFileURL.path
    let rowDeletionStaging = transcriptDirectory
      .appendingPathComponent(AppConstants.transcriptRowDeletionStagingDir, isDirectory: true)
      .standardizedFileURL.path
    let meetingRoot = meetings.root.standardizedFileURL.path
    let standard = url.standardizedFileURL.path
    if standard == timings || standard.hasPrefix(timings + "/")
      || standard == timingRecovery || standard.hasPrefix(timingRecovery + "/")
      || standard == rowDeletionStaging || standard.hasPrefix(rowDeletionStaging + "/")
    {
      return nil
    }
    if standard.hasPrefix(meetingRoot + "/") {
      let first = standard.dropFirst(meetingRoot.count + 1).split(separator: "/").first.map(String.init)
      return first.flatMap(UUID.init(uuidString:)).map { .meeting($0) } ?? .all
    }
    if standard.hasPrefix(transcripts + "/") {
      let parent = url.deletingLastPathComponent().standardizedFileURL.path
      let pending = pendingDirectory.standardizedFileURL.path
      if (parent == transcripts || parent == pending), Self.isTranscript(url),
        let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
      {
        return .transcript(id)
      }
      return .all
    }
    return .all
  }

  private var pendingDirectory: URL {
    transcriptDirectory.appendingPathComponent(AppConstants.pendingTranscriptsDir, isDirectory: true)
  }

  func isMeetingPath(_ path: String) -> Bool {
    path.hasPrefix(meetings.root.path + "/")
  }

  func path(for scope: HistorySourceChanges.Scope) -> URL? {
    switch scope {
    case .transcript(let id): transcriptDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    case .meeting(let id): meetings.recordURL(for: id)
    case .all: nil
    }
  }

  func paths(requireMeetings: Bool) throws -> [URL] {
    // #4689: one spelling per file. Enumeration returns the resolved folder under a symlinked
    // parent; scoped refreshes name it from the configured folder. Decide once per scan: when the
    // configured spelling matches what enumeration returns (the app's own root does), the
    // enumerated URLs are kept with no per-file work; any other spelling (a symlink, a `..` part)
    // rebuilds them.
    let scanned = try scanTranscriptFiles(in: transcriptDirectory, allowMissing: false)
    let sameSpelling = scanned.first.map { $0.deletingLastPathComponent().path == transcriptDirectory.path } ?? true
    let transcripts = sameSpelling ? scanned : scanned.map {
      transcriptDirectory.appendingPathComponent($0.lastPathComponent, isDirectory: false)
    }
    return try transcripts
      + scanTranscriptFiles(in: pendingDirectory, allowMissing: true).map {
        transcriptDirectory.appendingPathComponent($0.lastPathComponent, isDirectory: false)
      }
      + files(in: meetings.root, allowMissing: !requireMeetings).compactMap { folder in
        UUID(uuidString: folder.lastPathComponent).map { meetings.recordURL(for: $0) }
      }
  }

  private func scanTranscriptFiles(in directory: URL, allowMissing: Bool) throws -> [URL] {
    let entries: [URL]
    do {
      entries = try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [], options: [])
    } catch let error as CocoaError
      where allowMissing && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile)
    {
      return []
    }
    let hasInPlaceDeletionDotfile = entries.contains {
      TranscriptTimingStore.isInPlaceStagedRowDeletionFileName($0.lastPathComponent)
    }
    if hasInPlaceDeletionDotfile {
      _ = TranscriptTimingStore.reconcileStagedRemovals(
        in: transcriptDirectory, includeInPlaceRowScan: true)
      do {
        return try FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
        ).filter(Self.isTranscript)
      } catch let error as CocoaError
        where allowMissing && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile)
      {
        return []
      }
    }
    return entries.filter(Self.isTranscript)
  }

  func isConfirmedAbsent(_ url: URL) throws -> Bool {
    let version = try HistoryCatalog.SourceVersion.read(url)
    guard version.fingerprint.isEmpty else { return false }
    if url.lastPathComponent == MeetingStore.recordFileName { return true }
    let pending = try HistoryCatalog.SourceVersion.read(pendingDirectory.appendingPathComponent(url.lastPathComponent))
    return pending.fingerprint.isEmpty
  }

  private static func isTranscript(_ url: URL) -> Bool {
    url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
  }

  private func files(in directory: URL, allowMissing: Bool) throws -> [URL] {
    do {
      return try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [], options: [.skipsHiddenFiles])
    } catch let error as CocoaError where allowMissing && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) {
      return []
    }
  }

  func snapshot(of url: URL, at now: Date) throws -> (saved: Saved?, versions: [HistoryCatalog.SourceVersion], dependentMeeting: UUID?) {
    if url.lastPathComponent == MeetingStore.recordFileName {
      guard let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) else { throw SourceError.unreadable }
      let result = try meeting(id)
      return (result.0, result.1, nil)
    }
    guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
      throw SourceError.unreadable
    }
    let canonical = transcriptDirectory.appendingPathComponent(url.lastPathComponent)
    let pending = pendingDirectory.appendingPathComponent(url.lastPathComponent)
    var proofs = try [canonical, pending].map(HistoryCatalog.SourceVersion.read)
    let row: Transcript?
    if proofs[0].fingerprint.isEmpty == false {
      guard let saved = try readTranscript(id), saved.id == id else {
        throw SourceError.changedDuringRead
      }
      row = saved
    } else if proofs[1].fingerprint.isEmpty == false {
      row = try TranscriptStore.historyPendingRow(at: pending, now: now)
    } else {
      throw SourceError.changedDuringRead
    }
    if let row, let meetingID = row.meetingID {
      let record = try HistoryCatalog.SourceVersion.read(meetings.recordURL(for: meetingID))
      proofs.append(record)
      if record.fingerprint.isEmpty == false {
        let result = try verified(nil, versions: proofs)
        return (result.0, result.1, meetingID)
      }
    }
    let saved = row.map {
      Saved(transcript: $0, meeting: nil, documents: nil, context: nil, versions: proofs)
    }
    let result = try verified(saved, versions: proofs)
    return (result.0, result.1, nil)
  }

  private func verified(
    _ saved: Saved?, versions: [HistoryCatalog.SourceVersion]
  ) throws -> (Saved?, [HistoryCatalog.SourceVersion]) {
    guard try versions.allSatisfy({ try $0.stillMatches() }) else {
      throw SourceError.changedDuringRead
    }
    return (saved, versions)
  }

  private func meeting(
    _ id: UUID
  ) throws -> (Saved?, [HistoryCatalog.SourceVersion]) {
    let recordVersion = try HistoryCatalog.SourceVersion.read(meetings.recordURL(for: id))
    guard recordVersion.fingerprint.isEmpty == false else {
      throw SourceError.changedDuringRead
    }
    let record = try meetings.load(id: id)
    guard record.id == id, record.isWritableByThisBuild else {
      throw SourceError.unreadable
    }
    guard record.deletionRequested == false else {
      return try verified(nil, versions: [recordVersion])
    }
    let rowURL = transcriptDirectory.appendingPathComponent("\(record.transcriptID.uuidString).json")
    let inputs = [
      rowURL, meetings.transcriptReplacementURL(for: id), meetings.documentsURL(for: id), meetings.notesURL(for: id),
      meetings.notesDocumentURL(for: id), meetings.summaryURL(for: id), meetings.contextURL(for: id),
      meetings.summaryTemplatesURL(for: id),
    ]
    let proofs = [recordVersion] + (try inputs.map(HistoryCatalog.SourceVersion.read))
    // The receipt can still settle or roll back while the meeting reads ready. Wait
    // for the owner to resolve it before pairing a persisted card with this generation.
    guard proofs[2].fingerprint.isEmpty else { throw SourceError.changedDuringRead }
    let candidate = record.committedTranscriptGeneration == nil ? nil : try readTranscript(record.transcriptID)
    let row = candidate.flatMap { transcript in
      transcript.id == record.transcriptID && transcript.meetingID == id
        && transcript.meetingTranscriptGeneration == record.committedTranscriptGeneration ? transcript : nil
    }
    let documents = try meetings.historyDocuments(meeting: id)
    let context: MeetingContext?
    switch meetings.loadContext(meeting: id) {
    case .loaded(let value): context = value
    case .absent: context = nil
    case .unreadable: throw MeetingStore.ContextError.existingUnreadable
    }
    return try verified(
      Saved(transcript: row, meeting: record, documents: documents, context: context, versions: proofs),
      versions: proofs)
  }
}
