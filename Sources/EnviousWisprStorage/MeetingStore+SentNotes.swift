import EnviousWisprCore
import Foundation

/// One meeting's record of what was sent to which notes app, `sent-notes.json` (#5652), beside
/// `meeting.json`. Kept on this Mac only. Delete audio and retention keep it (it holds no audio);
/// Delete meeting removes it with the folder.
///
/// Every save is checked against the meeting at the moment it lands, on the caller's serial
/// meeting file operation, so a save queued before a deletion never recreates the folder.
extension MeetingStore {
  public static let sentNotesFileName = "sent-notes.json"

  public func sentNotesURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.sentNotesFileName)
  }

  public enum SentNotesError: Error, Equatable {
    /// The meeting's folder or `meeting.json` is gone or unreadable.
    case meetingMissing
    /// The meeting is marked for deletion.
    case meetingDeleting
    /// A newer build wrote the meeting's `meeting.json`.
    case newerFormat
    /// The existing `sent-notes.json` could not be read; it is kept as it is.
    case existingUnreadable
    /// A newer build wrote the existing `sent-notes.json`; it is kept as it is.
    case existingNewerFormat
  }

  /// What a read of `sent-notes.json` found.
  public enum SentNotesLoad: Sendable, Equatable {
    case loaded(SentNotes)
    /// No file: nothing was ever sent.
    case absent
    /// Something is at the path but could not be read or decoded.
    case unreadable
    /// A newer build wrote it: read only.
    case newerFormat
  }

  /// Reads the exact `sent-notes.json` path once. Never creates, repairs or writes anything.
  public func loadSentNotes(meeting id: UUID) -> SentNotesLoad {
    let url = sentNotesURL(for: id)
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      var info = stat()
      return lstat(url.path, &info) != 0 && errno == ENOENT ? .absent : .unreadable
    }
    // The version first: a newer file may not decode as this build's shape.
    struct Header: Decodable { let formatVersion: Int }
    guard let header = try? Self.decoder.decode(Header.self, from: data) else { return .unreadable }
    guard header.formatVersion <= SentNotes.currentFormatVersion else { return .newerFormat }
    guard let notes = try? Self.decoder.decode(SentNotes.self, from: data) else {
      return .unreadable
    }
    return .loaded(notes)
  }

  /// Sets or (with nil) clears one app's entry, keeping the others, and replaces the file
  /// atomically at 0600 (`atomicWrite`, with its documented outcomes on failure). Clearing the
  /// last entry writes an empty record. Refuses, before anything is written: a meeting whose
  /// folder or `meeting.json` is gone or unreadable, one a newer build wrote, one marked for
  /// deletion, and an existing `sent-notes.json` that is unreadable or newer.
  public func saveSentNote(_ note: SentNote?, for app: NoteApp, meeting id: UUID) throws {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseSentNotesWrite(id)
    var notes: SentNotes
    switch loadSentNotes(meeting: id) {
    case .absent: notes = SentNotes()
    case .loaded(let existing): notes = existing
    case .unreadable: throw SentNotesError.existingUnreadable
    case .newerFormat: throw SentNotesError.existingNewerFormat
    }
    notes[app] = note
    try Self.atomicWrite(try Self.encoder.encode(notes), to: sentNotesURL(for: id))
  }

  private func refuseSentNotesWrite(_ id: UUID) throws {
    // Checked first so a missing folder is never recreated by the write.
    guard FileManager.default.fileExists(atPath: recordURL(for: id).path) else {
      throw SentNotesError.meetingMissing
    }
    if let header = try? header(id: id), header.formatVersion > MeetingRecord.currentFormatVersion {
      throw SentNotesError.newerFormat
    }
    let record: MeetingRecord
    do {
      record = try load(id: id)
    } catch {
      throw SentNotesError.meetingMissing
    }
    guard !record.deletionRequested else { throw SentNotesError.meetingDeleting }
  }
}
