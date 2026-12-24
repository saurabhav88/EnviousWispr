import EnviousWisprCore
import EnviousWisprNoteApps
import Foundation

/// Who the send pop-up says the meeting was with, the folder it starts with, and what Send saves
/// for the client (#5652). It only starts the choice: the note goes when the user clicks Send.
struct MeetingSendSuggestion: Equatable {
  var who = ClientMatch.Suggestion.meetings
  /// The people of the invitation, for the sentence about a client.
  var people: [String] = []

  /// The one client that we know by its mail domain.
  struct Client: Equatable {
    var name: String
    var domains: [String]
    var rule: NoteAppsSetup.ClientRule?
  }

  var client: Client? {
    switch who {
    case .client(.existing(let rule)):
      Client(name: rule.name, domains: rule.domains, rule: rule)
    case .client(.new(let name, let domain)): Client(name: name, domains: [domain])
    case .interview, .meetings: nil
    }
  }

  // MARK: - The sentence

  /// The grey line under the title.
  var sentence: String {
    switch who {
    case .interview: return MeetingSendCopy.popUpInterview
    case .meetings: return MeetingSendCopy.popUpUnknownClient
    case .client: break
    }
    let name = client?.name ?? ""
    switch people.count {
    case 0: return MeetingSendCopy.popUpClient(name)
    case 1...3:
      return MeetingSendCopy.popUpClient(name, people: people.formatted(.list(type: .and)))
    default:
      return MeetingSendCopy.popUpClient(
        name, first: people[0], second: people[1], more: people.count - 2)
    }
  }

  // MARK: - App and folder

  /// The app of the client's rule when it is one of `apps`, else the first one.
  func firstApp(of apps: [NoteApp]) -> NoteApp? {
    if let app = client?.rule?.place.app, apps.contains(app) { return app }
    return apps.first
  }

  /// The place that is shown until the user picks one. Nil: the folder list must come first.
  /// `meetings`: the plain Meetings place of the shown app.
  func startPlace(meetings: NotePlace, list: MeetingSendPopover.FolderList) -> NotePlace? {
    if let place = client?.rule?.place, place.app == meetings.app { return place }
    let name: String
    switch who {
    case .meetings: return meetings
    case .interview: name = MeetingSendCopy.interviewsFolder
    case .client: name = client?.name ?? ""
    }
    switch list {
    case .loading: return nil
    case .failed: return Self.newPlace(named: name, beside: meetings)
    case .found(let places):
      switch ClientMatch.folder(forClient: name, in: places) {
      case .existing(let place): return place
      case .new(let name): return Self.newPlace(named: name, beside: meetings)
      }
    }
  }

  /// A vault folder has the name that `ObsidianDestination.makePlace` will give it. A page or a
  /// Notes folder that is not there has no id to name it by, so Meetings stays.
  private static func newPlace(named name: String, beside meetings: NotePlace) -> NotePlace {
    switch meetings {
    case .obsidian(let vaultPath, let bookmark, let folder):
      let clean = name.replacingOccurrences(of: "/", with: "-")
        .replacingOccurrences(of: ":", with: "-")
      let parts = folder.split(separator: "/").dropLast().map(String.init) + [clean]
      return .obsidian(
        vaultPath: vaultPath, bookmark: bookmark, folder: parts.joined(separator: "/"))
    case .notion, .appleNotes:
      return meetings
    }
  }

  // MARK: - The box

  /// Whether the pop-up asks to send this client's future meetings to the shown place. `isNaming`:
  /// the note goes to a folder that the user is naming, not to `place`.
  func asksForFuture(place: NotePlace?, isNaming: Bool) -> Bool {
    guard let client else { return false }
    guard let rule = client.rule, rule.automaticSince != nil, let place, !isNaming else {
      return true
    }
    return !Self.isSame(place, rule.place)
  }

  /// The bookmark of one vault can differ between two places, and its folders ignore case.
  private static func isSame(_ one: NotePlace, _ other: NotePlace) -> Bool {
    switch (one, other) {
    case (.obsidian(_, _, let folder), .obsidian(_, _, let otherFolder)):
      folder.caseInsensitiveCompare(otherFolder) == .orderedSame
    case (.obsidian, _), (.notion, _), (.appleNotes, _): one == other
    }
  }

  // MARK: - What Send saves

  /// Saves the client before its note goes to `place`. False: it could not be saved.
  /// `goesByItself`: the box is ticked.
  @MainActor
  func saveClient(goesByItself: Bool, place: NotePlace, in noteApps: NoteAppsModel) -> Bool {
    guard let client else { return true }
    // Read again: the setup can have changed while the folder was made.
    let find = {
      noteApps.setup.clients.first { !Set($0.domains).isDisjoint(with: client.domains) }
    }
    let rule = find()
    if !goesByItself {
      // Only this note goes elsewhere.
      if rule?.automaticSince != nil { return true }
      // A client with its switch off would stop the notes that go to Meetings by themselves.
      if rule == nil, noteApps.setup.everyoneElse != nil { return true }
    }
    guard
      noteApps.addClient(
        name: rule?.name ?? client.name, domains: rule?.domains ?? client.domains, place: place)
    else { return false }
    guard goesByItself, let saved = find(), saved.automaticSince == nil else { return true }
    return noteApps.setAutomatic(true, client: saved.id)
  }
}

extension MeetingSendSuggestion {
  @MainActor
  init(for meetingID: UUID, from rules: MeetingSendRules?) {
    self.init()
    guard let rules else { return }
    who = rules.suggestion(for: meetingID)
    people = rules.people(for: meetingID)
  }
}
