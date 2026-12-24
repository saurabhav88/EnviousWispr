import EnviousWisprCore
import Foundation

/// One notes app (#5652). Nothing outside an adapter knows a vault, a page id or an Apple event.
///
/// Every answer keeps three things apart, because the sender does something else for each:
/// it worked, nothing was written, or we do not know. An adapter says "nothing was written"
/// only when it is sure.
public protocol NoteDestination: Sendable {
  var app: NoteApp { get }

  /// Looks for the note that `attempt` made, by its marker and never by its title.
  func find(_ attempt: PendingNote) async -> NoteLookup

  /// Makes one new note. `attempt.id` is its marker.
  func create(_ note: MeetingNote, attempt: PendingNote) async -> NoteWrite

  /// The note's present text as a hash, to compare with `NoteReceipt.theirVersion`.
  func version(of receipt: NoteReceipt) async -> NoteVersion

  /// Puts new text into the same note. `keepOldCopy`: the user chose to replace changes that
  /// were made in the other app, so keep the old text where that app can.
  func update(_ receipt: NoteReceipt, with note: MeetingNote, keepOldCopy: Bool) async -> NoteWrite

  /// Moves the note to that app's trash.
  func remove(_ receipt: NoteReceipt) async -> NoteRemoval

  /// The app has no trash for this note, so the user cannot get it back after `remove`.
  func removesForGood(_ receipt: NoteReceipt) async -> Bool

  /// How to show the note. The app shell opens it.
  func opening(_ receipt: NoteReceipt) async -> NoteOpening

  /// Every folder or page that can hold notes, for Change… and for a client's suggestion.
  func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure>

  /// Makes a folder or page named `name` beside `place`, or returns the one that is there.
  func makePlace(named name: String, beside place: NotePlace) async -> Result<
    NotePlace, NoteSendFailure
  >
}

extension NoteDestination {
  public func removesForGood(_ receipt: NoteReceipt) async -> Bool { false }
}

/// A note as the other app has it after our write.
public struct WrittenNote: Sendable, Equatable {
  public let noteID: String
  public let title: String
  public let version: String

  public init(noteID: String, title: String, version: String) {
    self.noteID = noteID
    self.title = title
    self.version = version
  }
}

public enum NoteLookup: Sendable, Equatable {
  case found(WrittenNote)
  /// Proven: the note is not there, and the earlier write cannot make it any more.
  case absent
  /// We cannot tell. `reason` is `.unclear` unless something in the way has its own name.
  case unknown(NoteSendFailure)
}

public enum NoteWrite: Sendable, Equatable {
  case written(WrittenNote)
  case nothingWritten(NoteSendFailure)
  case noAnswer
}

public enum NoteVersion: Sendable, Equatable {
  case version(String)
  case missing
  case unknown(NoteSendFailure)
}

public enum NoteRemoval: Sendable, Equatable {
  case removed
  /// It was already gone.
  case missing
  case notRemoved(NoteSendFailure)
  case noAnswer
}

public enum NoteOpening: Sendable, Equatable {
  /// Open `url`; when no app takes it, show `file` in Finder.
  case open(URL, orShow: URL?)
  /// The other app is already showing it.
  case shown
  case missing
  case failed(NoteSendFailure)
}
