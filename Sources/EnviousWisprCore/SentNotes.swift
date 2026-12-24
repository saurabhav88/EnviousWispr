import Foundation

/// An app that meeting notes can be sent to (#5652).
public enum NoteApp: String, Codable, Sendable, CaseIterable, Hashable {
  case obsidian, notion, appleNotes
}

/// What a note contains, chosen per app at setup (#5652).
public struct NoteParts: Codable, Sendable, Equatable, Hashable {
  /// The AI summary, with its decisions and tasks.
  public var summary: Bool
  public var ownNotes: Bool
  public var transcript: Bool

  public init(summary: Bool = true, ownNotes: Bool = true, transcript: Bool = false) {
    self.summary = summary
    self.ownNotes = ownNotes
    self.transcript = transcript
  }

  public var isEmpty: Bool { !summary && !ownNotes && !transcript }
}

/// Where a note goes in the other app. One case per app, so a place always names its app.
public enum NotePlace: Codable, Sendable, Equatable, Hashable {
  /// `folder` is relative to the vault, with `/` between its parts. Empty means the vault itself.
  /// `bookmark` finds a vault that moved.
  case obsidian(vaultPath: String, bookmark: Data?, folder: String)
  /// The page that gets the note as a child page. `workspaceID` is nil when Notion did not say it.
  case notion(pageID: String, name: String, workspaceID: String? = nil)
  /// `account` is the account's name, for a folder whose name another account has too.
  case appleNotes(accountID: String, folderID: String, name: String, account: String?)

  public var app: NoteApp {
    switch self {
    case .obsidian: .obsidian
    case .notion: .notion
    case .appleNotes: .appleNotes
    }
  }

  /// What the user reads: "Clients/Acme", or the page or folder name. Empty for a vault's root.
  public var displayName: String {
    switch self {
    case .obsidian(_, _, let folder): folder
    case .notion(_, let name, _), .appleNotes(_, _, let name, _): name
    }
  }

  /// What the user reads in a list. A folder name that two accounts have says which account.
  public func displayName(among places: [NotePlace]) -> String {
    guard case .appleNotes(let accountID, _, let name, let account?) = self else {
      return displayName
    }
    let isShared = places.contains {
      guard case .appleNotes(let other, _, let otherName, _) = $0 else { return false }
      return other != accountID && otherName.caseInsensitiveCompare(name) == .orderedSame
    }
    return isShared ? "\(name) (\(account))" : name
  }

  /// The same page or folder, also when it has a new name since. A vault's folder is its path.
  public func isSamePlace(as other: NotePlace) -> Bool {
    switch (self, other) {
    case (.notion(let one, _, _), .notion(let two, _, _)): one == two
    case (.appleNotes(_, let one, _, _), .appleNotes(_, let two, _, _)): one == two
    default: self == other
    }
  }

  public var workspaceID: String? {
    if case .notion(_, _, let id) = self { id } else { nil }
  }

  /// Both are pages in Notion, and one sign-in cannot reach the two.
  public func isInOtherWorkspace(than other: NotePlace) -> Bool {
    guard let mine = workspaceID, let theirs = other.workspaceID else { return false }
    return mine != theirs
  }
}

/// Why a note was not sent, updated or removed. Closed, so it can be saved, shown and counted
/// without any text from the other app (#5652).
public enum NoteSendFailure: String, Codable, Sendable, Equatable, CaseIterable, Error {
  // Goes away by itself: the sender tries again.
  case offline, serverUnavailable
  // Needs the user.
  case vaultMissing, folderMissing, permissionRefused, signInNeeded, signInUnreadable
  case blockedByAdmin, placeReadOnly, noteLocked, tooLarge, appChanged
  case typingNotSaved, writeFailed, recordNotSaved
  /// The page or the note is in another Notion workspace than the sign-in.
  case otherWorkspace
  /// The note has the user's own pages in it, and replacing its text would delete them.
  case holdsPages
  /// The user put a picture or a file into the note, and replacing its text would delete it.
  case holdsFiles
  /// The note that we sent is not in the other app any more.
  case noteMissing
  /// No answer came, and we could not find the note. It may be there.
  case unclear

  /// The sender may try again without the user.
  public var retriesByItself: Bool { self == .offline || self == .serverUnavailable }
}

/// One meeting's record of what was sent where: `sent-notes.json` in the meeting's folder
/// (#5652). A build that adds an app raises the version, so an older build never drops its note.
public struct SentNotes: Codable, Sendable, Equatable {
  public static let currentFormatVersion = 1

  public var formatVersion: Int
  /// Key: `NoteApp.rawValue`.
  private var notes: [String: SentNote]

  public init() {
    formatVersion = Self.currentFormatVersion
    notes = [:]
  }

  public subscript(app: NoteApp) -> SentNote? {
    get { notes[app.rawValue] }
    set { notes[app.rawValue] = newValue }
  }

  public var isEmpty: Bool { notes.isEmpty }
}

/// What we know about one meeting's note in one app.
public struct SentNote: Codable, Sendable, Equatable {
  /// The outside write that we want or have started.
  public var pending: PendingNote?
  /// The note that existed in the other app at `sentAt`. Not proof that it exists now.
  public var receipt: NoteReceipt?
  /// Undo, Remove or Cancel: never send this meeting to this app by itself again.
  public var stoppedAt: Date?
  /// The last failure that still stands. Success clears it.
  public var problem: NoteProblem?
  /// Keep it: the meeting's `sourceHash` whose changes the user does not want to send.
  public var keptHash: String?

  public init(
    pending: PendingNote? = nil, receipt: NoteReceipt? = nil, stoppedAt: Date? = nil,
    problem: NoteProblem? = nil, keptHash: String? = nil
  ) {
    self.pending = pending
    self.receipt = receipt
    self.stoppedAt = stoppedAt
    self.problem = problem
    self.keptHash = keptHash
  }
}

public struct NoteProblem: Codable, Sendable, Equatable {
  public let reason: NoteSendFailure
  public let at: Date

  public init(reason: NoteSendFailure, at: Date) {
    self.reason = reason
    self.at = at
  }
}

/// One attempt to change the other app. It is on disk as `writing` before anything is written
/// outside, so a crash or a lost answer is followed by a search and never by a second note.
public struct PendingNote: Codable, Sendable, Equatable {
  public enum Phase: String, Codable, Sendable {
    /// The user asked for it, or an automatic note did not go. Nothing is written outside.
    case wanted
    /// The outside write may have happened.
    case writing
  }

  public enum Action: String, Codable, Sendable { case create, update, remove }

  /// Also the marker in the note itself (`NoteMarker`).
  public let id: UUID
  public var phase: Phase
  public let action: Action
  public let byClick: Bool
  /// The client whose rule asked for the note. Nil for a click and for Everyone else.
  public let client: UUID?
  public let place: NotePlace
  public var parts: NoteParts
  /// The note's planned title, so a search after a crash looks for the same note.
  public var title: String
  public var sourceHash: String
  /// The version of the new note as we write it, where that is known before the write. A note
  /// that is found later with another version was changed there since.
  public var plannedVersion: String?
  public let at: Date

  public init(
    id: UUID = UUID(), phase: Phase, action: Action, byClick: Bool, client: UUID? = nil,
    place: NotePlace, parts: NoteParts, title: String, sourceHash: String, at: Date
  ) {
    self.id = id
    self.phase = phase
    self.action = action
    self.byClick = byClick
    self.client = client
    self.place = place
    self.parts = parts
    self.title = title
    self.sourceHash = sourceHash
    self.at = at
  }
}

public struct NoteReceipt: Codable, Sendable, Equatable {
  /// The attempt that created the note, so its marker is still known after an update.
  public let markerID: UUID
  /// How the other app names the note: a path in the vault, a page id, a Notes id.
  public var noteID: String
  public var place: NotePlace
  public var title: String
  public var parts: NoteParts
  public var sourceHash: String
  /// The note's text as the other app returned it after our write, as a hash. A different value
  /// later means that somebody changed the note there.
  public var theirVersion: String
  public var sentAt: Date

  public init(
    markerID: UUID, noteID: String, place: NotePlace, title: String, parts: NoteParts,
    sourceHash: String, theirVersion: String, sentAt: Date
  ) {
    self.markerID = markerID
    self.noteID = noteID
    self.place = place
    self.title = title
    self.parts = parts
    self.sourceHash = sourceHash
    self.theirVersion = theirVersion
    self.sentAt = sentAt
  }
}

/// How we find our own note again in another app.
public enum NoteMarker {
  /// The visible form, the last line of a note in Notion and Apple Notes.
  public static func line(_ id: UUID) -> String { "EnviousMeet \(id.uuidString.prefix(8))" }
}
