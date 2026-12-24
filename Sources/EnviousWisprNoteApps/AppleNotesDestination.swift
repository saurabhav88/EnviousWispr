import EnviousWisprCore
import Foundation

/// What Apple Notes answered to one request. `noAnswer` means the request may still take effect.
public enum AppleNotesAnswer<Value: Sendable>: Sendable {
  case answered(Value)
  /// The Apple event error code. Nothing was changed.
  case refused(code: Int)
  case noAnswer
}

/// Whether something is in Recently Deleted. Notes gives no sign of it but a folder's name, so
/// there are times when we cannot tell.
public enum AppleNotesInRecentlyDeleted: Sendable, Equatable {
  case yes
  case no
  case cannotTell
}

public struct AppleNotesAccount: Sendable, Equatable {
  public let id: String
  /// Tells apart folders of the same name in two accounts. Never logged.
  public let name: String
  public let folders: [AppleNotesFolder]

  public init(id: String, name: String, folders: [AppleNotesFolder]) {
    self.id = id
    self.name = name
    self.folders = folders
  }
}

public struct AppleNotesFolder: Sendable, Equatable {
  public let id: String
  public let name: String
  public let isRecentlyDeleted: AppleNotesInRecentlyDeleted

  public init(id: String, name: String, isRecentlyDeleted: AppleNotesInRecentlyDeleted = .no) {
    self.id = id
    self.name = name
    self.isRecentlyDeleted = isRecentlyDeleted
  }
}

/// One note as Notes has it now.
public struct AppleNotesState: Sendable, Equatable {
  /// Notes' own HTML, never the text that we sent. Empty for a locked note.
  public let body: String
  public let modified: Date
  /// A deleted note still answers by its id, so this is how we know that it is gone.
  public let isInRecentlyDeleted: AppleNotesInRecentlyDeleted
  public let isLocked: Bool

  public init(
    body: String, modified: Date, isInRecentlyDeleted: AppleNotesInRecentlyDeleted, isLocked: Bool
  ) {
    self.body = body
    self.modified = modified
    self.isInRecentlyDeleted = isInRecentlyDeleted
    self.isLocked = isLocked
  }
}

/// The requests to Apple Notes. The live sender is in `EnviousWisprDesktopEffects`, so a unit
/// test cannot reach the user's notes. The first account is the default one.
public protocol AppleNotesEvents: Sendable {
  func accounts() async -> AppleNotesAnswer<[AppleNotesAccount]>
  func makeFolder(named name: String, accountID: String) async -> AppleNotesAnswer<String>
  func createNote(folderID: String, body: String) async -> AppleNotesAnswer<String>
  func state(noteID: String) async -> AppleNotesAnswer<AppleNotesState>
  /// How many pictures, files, scans and tables the note has, or more: Notes can count one twice.
  func embeddedItems(noteID: String) async -> AppleNotesAnswer<Int>
  func setBody(noteID: String, body: String) async -> AppleNotesAnswer<Void>
  func delete(noteID: String) async -> AppleNotesAnswer<Void>
  func show(noteID: String) async -> AppleNotesAnswer<Void>
  /// The notes in the folder whose visible text ends with `line`.
  func notes(inFolder folderID: String, endingWith line: String) async -> AppleNotesAnswer<[String]>
}

/// Meeting notes in Apple Notes (#5652). `noteID` is the note's id in Notes.
///
/// Notes can finish a request after our time limit, so a search never proves that a note is not
/// there.
public struct AppleNotesDestination: NoteDestination {
  public var app: NoteApp { .appleNotes }

  private let events: any AppleNotesEvents
  private let locale: Locale
  private let timeZone: TimeZone

  public init(events: any AppleNotesEvents) {
    self.init(events: events, locale: .current, timeZone: .current)
  }

  init(events: any AppleNotesEvents, locale: Locale, timeZone: TimeZone) {
    self.events = events
    self.locale = locale
    self.timeZone = timeZone
  }

  // The codes that Apple events and Notes answer with.
  private static let notPermitted = -1743
  private static let noSuchObject = -1728
  /// Notes' refusal to change a note that is in Recently Deleted.
  private static let cannotChange = -10000

  public func find(_ attempt: PendingNote) async -> NoteLookup {
    guard case .appleNotes(_, let folderID, _, _) = attempt.place else {
      return .unknown(.folderMissing)
    }
    let ids: [String]
    switch await events.notes(inFolder: folderID, endingWith: NoteMarker.line(attempt.id)) {
    case .answered(let found): ids = found
    case .refused(let code):
      return .unknown(Self.failure(code, missing: .folderMissing, other: .unclear))
    case .noAnswer: return .unknown(.unclear)
    }
    // None proves nothing, and of two we cannot tell which is ours.
    guard ids.count == 1, let id = ids.first else { return .unknown(.unclear) }
    switch await events.state(noteID: id) {
    case .answered(let state):
      guard state.isInRecentlyDeleted == .no else { return .unknown(.unclear) }
      return .found(WrittenNote(noteID: id, title: attempt.title, version: Self.version(state)))
    case .refused(let code):
      return .unknown(Self.failure(code, missing: .unclear, other: .unclear))
    case .noAnswer: return .unknown(.unclear)
    }
  }

  public func create(_ note: MeetingNote, attempt: PendingNote) async -> NoteWrite {
    guard case .appleNotes(_, let folderID, _, _) = attempt.place else {
      return .nothingWritten(.folderMissing)
    }
    switch await events.createNote(folderID: folderID, body: html(note, attempt.id)) {
    case .answered(let id): return await readBack(id, title: note.title)
    case .refused(let code):
      return .nothingWritten(Self.failure(code, missing: .folderMissing, other: .writeFailed))
    case .noAnswer: return .noAnswer
    }
  }

  public func version(of receipt: NoteReceipt) async -> NoteVersion {
    switch await locate(receipt.noteID) {
    case .there(let state): .version(Self.version(state))
    case .missing: .missing
    case .unknown(let reason): .unknown(reason)
    }
  }

  /// Notes keeps no old copy, so `keepOldCopy` changes nothing.
  public func update(
    _ receipt: NoteReceipt, with note: MeetingNote, keepOldCopy: Bool
  ) async -> NoteWrite {
    let old: String
    switch await locate(receipt.noteID) {
    case .there(let state): old = state.body
    case .missing: return .nothingWritten(.noteMissing)
    case .unknown(let reason): return .nothingWritten(reason)
    }
    // New text deletes the user's pictures and files, and Notes cannot bring them back. Our text
    // has none. A table is text that the user typed, and the user chose to replace that.
    switch await events.embeddedItems(noteID: receipt.noteID) {
    case .answered(let count):
      let tables = old.components(separatedBy: "<table").count - 1
      if count > tables || old.contains("<img") { return .nothingWritten(.holdsFiles) }
    case .refused(let code):
      return .nothingWritten(Self.failure(code, missing: .noteMissing, other: .unclear))
    case .noAnswer: return .nothingWritten(.unclear)
    }
    let body = html(note, receipt.markerID)
    switch await events.setBody(noteID: receipt.noteID, body: body) {
    case .answered: return await readBack(receipt.noteID, title: note.title)
    case .refused(Self.cannotChange): return .nothingWritten(.noteMissing)
    case .refused(let code):
      return .nothingWritten(Self.failure(code, missing: .noteMissing, other: .writeFailed))
    case .noAnswer: return .noAnswer
    }
  }

  public func remove(_ receipt: NoteReceipt) async -> NoteRemoval {
    // Deleting a note that is in Recently Deleted would erase it for good, so we delete only a
    // note that we know is not there.
    switch await locate(receipt.noteID) {
    case .there(let state):
      guard state.isInRecentlyDeleted == .no else { return .notRemoved(.appChanged) }
    case .missing: return .missing
    case .unknown(let reason): return .notRemoved(reason)
    }
    switch await events.delete(noteID: receipt.noteID) {
    case .answered: return .removed
    case .refused(Self.noSuchObject): return .missing
    case .refused(let code):
      return .notRemoved(Self.failure(code, missing: .noteMissing, other: .writeFailed))
    case .noAnswer: return .noAnswer
    }
  }

  /// An account that shows no Recently Deleted folder has none, as far as Notes tells us.
  public func removesForGood(_ receipt: NoteReceipt) async -> Bool {
    guard case .appleNotes(let accountID, _, _, _) = receipt.place,
      case .success(let all) = await accounts(),
      let account = all.first(where: { $0.id == accountID })
    else { return false }
    return account.folders.allSatisfy { $0.isRecentlyDeleted == .no }
  }

  public func opening(_ receipt: NoteReceipt) async -> NoteOpening {
    switch await locate(receipt.noteID) {
    // A locked note can be shown; Notes asks for its password.
    case .there, .unknown(.noteLocked): break
    case .missing: return .missing
    case .unknown(let reason): return .failed(reason)
    }
    switch await events.show(noteID: receipt.noteID) {
    case .answered: return .shown
    case .refused(Self.noSuchObject): return .missing
    case .refused(let code):
      return .failed(Self.failure(code, missing: .noteMissing, other: .unclear))
    case .noAnswer: return .failed(.unclear)
    }
  }

  public func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    await accounts().map { accounts in
      accounts.flatMap { account in
        account.folders.filter { $0.isRecentlyDeleted != .yes }.map {
          NotePlace.appleNotes(
            accountID: account.id, folderID: $0.id, name: $0.name, account: account.name)
        }
      }
    }
  }

  public func makePlace(
    named name: String, beside place: NotePlace
  ) async -> Result<NotePlace, NoteSendFailure> {
    let clean = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !clean.isEmpty else { return .failure(.writeFailed) }
    guard case .appleNotes(let accountID, _, _, _) = place else { return .failure(.folderMissing) }
    let account: AppleNotesAccount
    switch await accounts() {
    case .success(let all):
      guard let match = all.first(where: { $0.id == accountID }) else {
        return .failure(.folderMissing)
      }
      account = match
    case .failure(let reason): return .failure(reason)
    }
    let there = account.folders.first {
      $0.isRecentlyDeleted != .yes && $0.name.caseInsensitiveCompare(clean) == .orderedSame
    }
    if let there {
      return .success(
        .appleNotes(
          accountID: accountID, folderID: there.id, name: there.name, account: account.name))
    }
    switch await events.makeFolder(named: clean, accountID: accountID) {
    case .answered(let id):
      return .success(
        .appleNotes(accountID: accountID, folderID: id, name: clean, account: account.name))
    case .refused(let code):
      return .failure(Self.failure(code, missing: .folderMissing, other: .writeFailed))
    case .noAnswer: return .failure(.unclear)
    }
  }

  // MARK: - Small things

  private enum Location {
    case there(AppleNotesState)
    case missing
    case unknown(NoteSendFailure)
  }

  /// A note that was moved to another folder is still there. So is one where we cannot tell
  /// whether it is in Recently Deleted: a caller that would erase it has to check.
  private func locate(_ noteID: String) async -> Location {
    switch await events.state(noteID: noteID) {
    case .answered(let state):
      if state.isInRecentlyDeleted == .yes { return .missing }
      return state.isLocked ? .unknown(.noteLocked) : .there(state)
    case .refused(Self.noSuchObject): return .missing
    case .refused(let code):
      return .unknown(Self.failure(code, missing: .noteMissing, other: .unclear))
    case .noAnswer: return .unknown(.unclear)
    }
  }

  /// The note is written. If it cannot be read now, a later search finds it.
  private func readBack(_ id: String, title: String) async -> NoteWrite {
    guard case .answered(let state) = await events.state(noteID: id) else { return .noAnswer }
    return .written(WrittenNote(noteID: id, title: title, version: Self.version(state)))
  }

  private func accounts() async -> Result<[AppleNotesAccount], NoteSendFailure> {
    switch await events.accounts() {
    case .answered(let accounts): .success(accounts)
    case .refused(let code):
      .failure(Self.failure(code, missing: .folderMissing, other: .unclear))
    case .noAnswer: .failure(.unclear)
    }
  }

  private func html(_ note: MeetingNote, _ marker: UUID) -> String {
    AppleNotesText.html(of: note, marker: marker, locale: locale, timeZone: timeZone)
  }

  private static func failure(
    _ code: Int, missing: NoteSendFailure, other: NoteSendFailure
  ) -> NoteSendFailure {
    switch code {
    case notPermitted: .permissionRefused
    case noSuchObject: missing
    default: other
    }
  }

  private static func version(_ state: AppleNotesState) -> String {
    MeetingDocumentHash.sha256("\(state.modified.timeIntervalSinceReferenceDate)\n\(state.body)")
  }
}
