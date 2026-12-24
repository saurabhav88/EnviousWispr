import EnviousWisprCore
import EnviousWisprNoteApps
import Foundation

/// The Apple Notes setup window's choices (#5652). Nothing is saved, and no folder is made,
/// until Turn on or Save.
@MainActor
@Observable
final class AppleNotesSetupModel: Identifiable {
  /// What Notes has told this window.
  enum Answer: Equatable {
    case looking
    case found([AppleNotesAccount])
    /// macOS does not let us use Notes.
    case refused
    case noAnswer
  }

  /// A folder of Notes that can be chosen.
  struct Folder: Hashable {
    let accountID: String
    /// The account's name.
    let account: String?
    /// Nil: the folder is not there yet.
    let id: String?
    let name: String

    var place: NotePlace {
      .appleNotes(accountID: accountID, folderID: id ?? "", name: name, account: account)
    }

    init(accountID: String, account: String?, id: String?, name: String) {
      self.accountID = accountID
      self.account = account
      self.id = id
      self.name = name
    }

    /// Nil for a place in another app.
    init?(_ place: NotePlace) {
      guard case .appleNotes(let accountID, let folderID, let name, let account) = place else {
        return nil
      }
      self.init(accountID: accountID, account: account, id: folderID, name: name)
    }
  }

  /// The app is on already, so the window changes it instead of turning it on.
  let isChange: Bool
  private(set) var answer = Answer.looking
  /// The chosen folder. When the app is on, the saved one from the start.
  private(set) var folder: Folder?
  /// Notes does not have the saved folder any more, and no other one is chosen yet.
  private(set) var folderIsGone = false
  var parts: NoteParts
  /// Turn on is making the folder.
  private(set) var isWorking = false
  /// Why the last Turn on, Save or Turn off changed nothing.
  private(set) var problem: String?

  @ObservationIgnored private let noteApps: NoteAppsModel
  @ObservationIgnored private let events: any AppleNotesEvents
  @ObservationIgnored private let saved: NotePlace?
  @ObservationIgnored private let meetingsName = NoteAppSetupModel.meetingsFolderName
  @ObservationIgnored private var isAsking = false
  @ObservationIgnored private var isStopped = false

  /// The Apple event error code for a permission that was not given.
  private static let notPermitted = -1743

  /// `events` may make macOS ask whether we may use Notes.
  init(noteApps: NoteAppsModel, events: any AppleNotesEvents) {
    self.noteApps = noteApps
    self.events = events
    let existing = noteApps.setup[.appleNotes]
    isChange = existing?.isOn == true
    parts = existing?.parts ?? NoteParts()
    saved = existing?.meetings
    folder = existing?.isOn == true ? existing.flatMap { Folder($0.meetings) } : nil
  }

  // MARK: - Asking Notes

  /// Asks Notes for its folders: when the window opens, and at Try again.
  func load() async {
    guard !isAsking, !isStopped else { return }
    isAsking = true
    defer { isAsking = false }
    answer = .looking
    let result = await events.accounts()
    guard !isStopped else { return }
    switch result {
    case .answered(let accounts) where !accounts.isEmpty:
      answer = .found(accounts)
      chooseStart(in: accounts)
    case .refused(code: Self.notPermitted):
      answer = .refused
    case .answered, .refused, .noAnswer:
      answer = .noAnswer
    }
  }

  /// An answer that comes after this changes nothing.
  func stop() { isStopped = true }

  private func chooseStart(in accounts: [AppleNotesAccount]) {
    let all = accounts.flatMap(choices)
    if let saved, let same = all.first(where: { $0.id != nil && $0.place.isSamePlace(as: saved) }) {
      // The folder can have a new name since.
      folder = same
    } else if isChange {
      folderIsGone = true
    } else {
      // The first account is the default one of Notes.
      folder = accounts.first.flatMap { choices(in: $0).first(where: isMeetings) }
    }
  }

  // MARK: - The choice

  /// What the Change menu offers for one account: its folders, and Meetings when it has none.
  func choices(in account: AppleNotesAccount) -> [Folder] {
    let folders = account.folders.filter { $0.isRecentlyDeleted != .yes }.map {
      Folder(accountID: account.id, account: account.name, id: $0.id, name: $0.name)
    }
    if folders.contains(where: isMeetings) { return folders }
    return folders
      + [Folder(accountID: account.id, account: account.name, id: nil, name: meetingsName)]
  }

  private func isMeetings(_ folder: Folder) -> Bool {
    folder.name.caseInsensitiveCompare(meetingsName) == .orderedSame
  }

  func select(_ choice: Folder) {
    folder = choice
    folderIsGone = false
    problem = nil
  }

  /// Notes in iCloud go to the user's other devices, so the window says it.
  var isInICloud: Bool { folder?.account == "iCloud" }

  /// The sample note for the chosen parts. Notes gets no tick boxes, so tasks are plain bullets.
  var sample: MeetingNote? {
    NoteAppSetupModel.sample(parts: parts).map { note in
      MeetingNote(
        title: note.title, date: note.date, people: note.people,
        blocks: note.blocks.map { block in
          guard case .task(let depth, _, let text) = block else { return block }
          return .bullet(depth: depth, text)
        })
    }
  }

  // MARK: - Saving

  /// When the app is on, the ticks can be saved without an answer of Notes.
  var canSave: Bool { !isWorking && folder != nil && !folderIsGone && !parts.isEmpty }

  /// Makes the folder first when it is new. False: nothing is saved, and the window stays open.
  func save() async -> Bool {
    guard canSave, !isStopped, let folder else { return false }
    isWorking = true
    defer { isWorking = false }
    problem = nil
    let parts = parts
    var place = folder.place
    if folder.id == nil {
      switch await AppleNotesDestination(events: events).makePlace(
        named: folder.name, beside: place)
      {
      case .success(let made):
        guard !isStopped else { return false }
        place = made
        choose(made: made)
      case .failure(let reason):
        problem = MeetingSendCopy.placeWords(reason, Self.about(place: ""), making: true)
        return false
      }
    }
    return keep { $0[.appleNotes] = .init(isOn: true, parts: parts, meetings: place) }
  }

  /// Sent notes and client rules stay.
  func turnOff() -> Bool {
    guard !isWorking else { return false }
    return keep { $0[.appleNotes]?.isOn = false }
  }

  private func keep(_ change: (inout NoteAppsSetup) -> Void) -> Bool {
    let ok = noteApps.save(change)
    problem = ok ? nil : NoteAppsCopy.saveFailed
    return ok
  }

  /// The new folder is in the list now, so a second Turn on does not make it again.
  private func choose(made place: NotePlace) {
    guard let made = Folder(place), let id = made.id else { return }
    folder = made
    guard case .found(let accounts) = answer else { return }
    answer = .found(
      accounts.map { account in
        guard account.id == made.accountID, !account.folders.contains(where: { $0.id == id })
        else { return account }
        return AppleNotesAccount(
          id: account.id, name: account.name,
          folders: account.folders + [AppleNotesFolder(id: id, name: made.name)])
      })
  }

  /// For the words that `MeetingSendCopy` has for a folder.
  static func about(place: String) -> MeetingNoteSender.Line.About {
    .init(app: .appleNotes, place: place, action: nil, canChoosePlace: false)
  }
}
