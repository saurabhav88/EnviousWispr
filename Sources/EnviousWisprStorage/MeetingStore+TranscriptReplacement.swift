import EnviousWisprCore
import Foundation

/// A meeting's transcript-commit receipt (#3973 C2, `MeetingTranscriptReplacement`). It sits at
/// the folder root beside `meeting.json`, so Delete audio (segment files and `work/`) keeps it
/// and Delete meeting removes it with the folder.
extension MeetingStore {
  public static let transcriptReplacementFileName = "transcript-replacement.json"
  public static let transcriptReplacementTimingFileName = "transcript-replacement-timing.json"
  public static let transcriptReplacementPreviousTimingFileName =
    "transcript-replacement-previous-timing.json"
  public static let transcriptReplacementTimingPrefix = "transcript-replacement-timing-"

  public enum ReplacementLoad: Sendable {
    case none
    case receipt(MeetingTranscriptReplacement)
    /// Present but not decodable, or another receipt format: kept, never trusted.
    case unusable
  }

  public func transcriptReplacementURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.transcriptReplacementFileName)
  }

  public func transcriptReplacementTimingURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.transcriptReplacementTimingFileName)
  }

  public func transcriptReplacementPreviousTimingURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.transcriptReplacementPreviousTimingFileName)
  }

  public func transcriptReplacementTimingURL(for id: UUID, generation: UUID) -> URL {
    folder(for: id).appendingPathComponent(
      "\(Self.transcriptReplacementTimingPrefix)\(generation.uuidString).json")
  }

  /// Writes the receipt durably (write, `F_FULLFSYNC`, replace, directory sync). Refuses a
  /// meeting whose `meeting.json` is gone, so a late write never recreates a deleted meeting,
  /// and one a newer build wrote.
  public func saveTranscriptReplacement(_ receipt: MeetingTranscriptReplacement) throws {
    let id = receipt.meetingID
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    guard FileManager.default.fileExists(atPath: recordURL(for: id).path) else {
      throw StoreError.meetingMissing
    }
    if let header = try? header(id: id), header.formatVersion > MeetingRecord.currentFormatVersion {
      throw StoreError.newerFormat
    }
    try Self.atomicWrite(try Self.encoder.encode(receipt), to: transcriptReplacementURL(for: id))
  }

  public func loadTranscriptReplacement(meeting id: UUID) -> ReplacementLoad {
    let data: Data
    do {
      data = try Data(contentsOf: transcriptReplacementURL(for: id))
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .none
    } catch {
      return .unusable
    }
    guard
      let receipt = try? Self.decoder.decode(MeetingTranscriptReplacement.self, from: data),
      receipt.formatVersion == MeetingTranscriptReplacement.currentFormatVersion,
      receipt.meetingID == id
    else { return .unusable }
    return .receipt(receipt)
  }

  /// Removes the receipt once its commit is settled. Absent already is success.
  public func clearTranscriptReplacement(meeting id: UUID) throws {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    do {
      try FileManager.default.removeItem(at: transcriptReplacementURL(for: id))
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      breakIfNeeded: do {}
    }
    _ = try? clearTranscriptReplacementTiming(meeting: id)
    _ = try? clearArchivedTranscriptReplacementTimings(meeting: id)
  }

  /// Writes optional timing companion metadata next to `transcript-replacement.json` (#5044).
  public func saveTranscriptReplacementTiming(_ timing: MeetingTranscriptReplacementTiming) throws {
    let id = timing.meetingID
    guard FileManager.default.fileExists(atPath: recordURL(for: id).path) else {
      throw StoreError.meetingMissing
    }
    if let header = try? header(id: id), header.formatVersion > MeetingRecord.currentFormatVersion {
      throw StoreError.newerFormat
    }
    try Self.atomicWrite(
      try Self.encoder.encode(timing), to: transcriptReplacementTimingURL(for: id))
  }

  /// Writes previous-generation timing companion metadata into its own file so candidate timing
  /// can be unlinked with zero blocks under ENOSPC (#5044).
  public func saveTranscriptReplacementPreviousTiming(_ timing: MeetingTranscriptReplacementTiming)
    throws
  {
    let id = timing.meetingID
    guard FileManager.default.fileExists(atPath: recordURL(for: id).path) else {
      throw StoreError.meetingMissing
    }
    if let header = try? header(id: id), header.formatVersion > MeetingRecord.currentFormatVersion {
      throw StoreError.newerFormat
    }
    try Self.atomicWrite(
      try Self.encoder.encode(timing), to: transcriptReplacementPreviousTimingURL(for: id))
  }

  public enum ReplacementTimingLoad: Sendable {
    case none
    case timing(MeetingTranscriptReplacementTiming)
    /// Present on disk but could not be read (transient I/O or permission error); retain for retry.
    case unreadable
    /// Present and readable, but corrupt or unrecognized format.
    case invalid
  }

  public enum ReplacementTimingSidecarLoad: Sendable {
    case none
    case sidecar(TranscriptTimingSidecar)
    case unreadable
    case invalid
  }

  private func loadTimingFile(at url: URL, meeting id: UUID) -> ReplacementTimingLoad {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .none
    } catch {
      return .unreadable
    }
    guard
      let timing = try? Self.decoder.decode(MeetingTranscriptReplacementTiming.self, from: data),
      timing.formatVersion == MeetingTranscriptReplacementTiming.currentFormatVersion,
      timing.meetingID == id
    else { return .invalid }
    return .timing(timing)
  }

  /// Distinguishes absent companion timing files from transient read failures (#5044).
  public func loadTranscriptReplacementTimingStatus(meeting id: UUID) -> ReplacementTimingLoad {
    loadTimingFile(at: transcriptReplacementTimingURL(for: id), meeting: id)
  }

  /// Loads optional timing companion metadata across generation-keyed, candidate, and previous
  /// files for a specific committed generation (#5044).
  public func loadTranscriptReplacementTimingStatus(
    meeting id: UUID, forGeneration generation: UUID
  ) -> ReplacementTimingSidecarLoad {
    let urls = [
      transcriptReplacementTimingURL(for: id, generation: generation),
      transcriptReplacementTimingURL(for: id),
      transcriptReplacementPreviousTimingURL(for: id),
    ]
    var sawUnreadable = false
    var sawInvalid = false
    for url in urls {
      switch loadTimingFile(at: url, meeting: id) {
      case .timing(let timing):
        if let sidecar = timing.timing(forGeneration: generation) {
          return .sidecar(sidecar)
        }
      case .unreadable:
        sawUnreadable = true
      case .invalid:
        sawInvalid = true
      case .none:
        break
      }
    }
    if sawUnreadable { return .unreadable }
    if sawInvalid { return .invalid }
    return .none
  }

  /// Loads optional timing companion metadata if present and valid for `id` (#5044).
  public func loadTranscriptReplacementTiming(meeting id: UUID)
    -> MeetingTranscriptReplacementTiming?
  {
    guard case .timing(let timing) = loadTranscriptReplacementTimingStatus(meeting: id) else {
      return nil
    }
    return timing
  }

  /// Removes optional timing companion metadata. Returns `true` when a file was deleted (#5044).
  @discardableResult
  public func clearTranscriptReplacementTiming(meeting id: UUID) throws -> Bool {
    do {
      try FileManager.default.removeItem(at: transcriptReplacementTimingURL(for: id))
      return true
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return false
    }
  }

  /// Removes previous-generation timing companion metadata. Returns `true` when deleted (#5044).
  @discardableResult
  public func clearTranscriptReplacementPreviousTiming(meeting id: UUID) throws -> Bool {
    do {
      try FileManager.default.removeItem(at: transcriptReplacementPreviousTimingURL(for: id))
      return true
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      return false
    }
  }

  /// Removes archived previous-generation and generation-keyed companion timing files (#5044).
  @discardableResult
  public func clearArchivedTranscriptReplacementTimings(meeting id: UUID) throws -> Bool {
    var removedAny = try clearTranscriptReplacementPreviousTiming(meeting: id)
    let meetingFolder = folder(for: id)
    let contents =
      (try? FileManager.default.contentsOfDirectory(
        at: meetingFolder, includingPropertiesForKeys: nil)) ?? []
    for fileURL in contents {
      let name = fileURL.lastPathComponent
      guard name.hasPrefix(Self.transcriptReplacementTimingPrefix), name.hasSuffix(".json") else {
        continue
      }
      do {
        try FileManager.default.removeItem(at: fileURL)
        removedAny = true
      } catch let error as CocoaError where error.code == .fileNoSuchFile {
        continue
      }
    }
    return removedAny
  }

  /// Zero-block POSIX rename preserving the primary companion file under its generation-keyed
  /// slot before a newer attempt writes `transcript-replacement-timing.json` (#5044).
  @discardableResult
  public func preserveTranscriptReplacementTiming(meeting id: UUID, forGeneration generation: UUID)
    throws -> Bool
  {
    let generationURL = transcriptReplacementTimingURL(for: id, generation: generation)
    if FileManager.default.fileExists(atPath: generationURL.path) {
      return true
    }
    let primaryURL = transcriptReplacementTimingURL(for: id)
    guard FileManager.default.fileExists(atPath: primaryURL.path) else { return false }
    try FileManager.default.moveItem(at: primaryURL, to: generationURL)
    return true
  }

  /// Zero-block POSIX rename preserving an existing (possibly unreadable) companion file into
  /// the previous-timing slot before overwriting candidate timing (#5044).
  @discardableResult
  public func preserveTranscriptReplacementTimingAsPrevious(meeting id: UUID) throws -> Bool {
    let primaryURL = transcriptReplacementTimingURL(for: id)
    let previousURL = transcriptReplacementPreviousTimingURL(for: id)
    guard !FileManager.default.fileExists(atPath: previousURL.path),
      FileManager.default.fileExists(atPath: primaryURL.path)
    else { return false }
    try FileManager.default.moveItem(at: primaryURL, to: previousURL)
    return true
  }
}
