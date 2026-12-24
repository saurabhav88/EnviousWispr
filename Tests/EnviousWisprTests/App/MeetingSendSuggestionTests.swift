import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

/// #5652: when these fail, a note goes to the wrong folder, or a client is saved that the user
/// did not choose.
@MainActor
@Suite("Send pop-up suggestion (#5652)", .tags(.productOutcome))
struct MeetingSendSuggestionTests {
  nonisolated static let before = Date(timeIntervalSince1970: 1_000)
  nonisolated static let now = Date(timeIntervalSince1970: 2_000)

  nonisolated static func folder(_ name: String) -> NotePlace {
    .obsidian(vaultPath: "/v", bookmark: nil, folder: name)
  }

  nonisolated static func page(_ name: String, in workspace: String? = nil) -> NotePlace {
    .notion(pageID: "id of \(name)", name: name, workspaceID: workspace)
  }

  nonisolated static func notes(_ id: String, _ name: String) -> NotePlace {
    .appleNotes(accountID: "a", folderID: id, name: name, account: "iCloud")
  }

  nonisolated static let notesFolder = notes("f", "Meetings")

  nonisolated static func rule(
    _ place: NotePlace, since: Date? = nil, name: String = "Acme"
  ) -> ClientMatch.Suggestion {
    .client(
      .existing(.init(name: name, domains: ["acme.com"], place: place, automaticSince: since)))
  }

  nonisolated static let newClient = ClientMatch.Suggestion.client(
    .new(name: "Acme", domain: "acme.com"))

  // MARK: - The sentence

  nonisolated static let sentences: [(ClientMatch.Suggestion, [String], String)] = [
    (newClient, [], "Acme, from your calendar."),
    (newClient, ["Dana Lee"], "Acme. Dana Lee, from your calendar."),
    (
      rule(folder("Acme"), name: "Acme Ltd"), ["Dana Lee", "Sam Ortiz"],
      "Acme Ltd. Dana Lee and Sam Ortiz, from your calendar."
    ),
    (
      newClient, ["Dana Lee", "Sam Ortiz", "Ana", "Bo"],
      "Acme. Dana Lee, Sam Ortiz and 2 more, from your calendar."
    ),
    (
      newClient, ["Dana Lee", "Sam Ortiz", "Ana", "Bo", "Cy"],
      "Acme. Dana Lee, Sam Ortiz and 3 more, from your calendar."
    ),
    (.interview, ["Dana Lee"], "The title has the word Interview."),
    (.meetings, ["Dana Lee"], "We do not know the client of this meeting"),
  ]

  @Test("the grey line says who the meeting was with and how we know", arguments: sentences)
  func sentence(_ who: ClientMatch.Suggestion, _ people: [String], _ words: String) {
    #expect(MeetingSendSuggestion(who: who, people: people).sentence == words)
  }

  @Test("three people are all named")
  func threePeople() {
    let words = MeetingSendSuggestion(who: Self.newClient, people: ["Dana", "Sam", "Ana"]).sentence
    #expect(["Dana", "Sam", "Ana"].allSatisfy(words.contains))
    #expect(!words.contains("more"))
  }

  // MARK: - App and folder

  struct Start: CustomTestStringConvertible {
    let name: String
    let who: ClientMatch.Suggestion
    var meetings = folder("Work/Meetings")
    let list: MeetingSendPopover.FolderList
    /// The shown place. Nil: none yet, so Send waits.
    let shown: NotePlace?
    /// The new page or Notes folder that is shown in its place.
    var newName: String?
    /// The folder that Send must make first.
    var makes: String?
    var testDescription: String { name }
  }

  nonisolated static let there: [NotePlace] = ["", "Work", "Work/Meetings", "Clients"].map(folder)
  nonisolated static let oneAcme = MeetingSendPopover.FolderList.found(
    there + [folder("Clients/acme")])
  nonisolated static let twoAcmes = MeetingSendPopover.FolderList.found(
    there + [folder("Clients/Acme"), folder("Old/Acme")])
  nonisolated static let otherApp = rule(page("Acme"))

  nonisolated static let starts: [Start] = [
    Start(
      name: "rule of this app, no list yet", who: rule(folder("Big/Acme")), list: .loading,
      shown: folder("Big/Acme")),
    Start(
      name: "rule of this app, a folder of the client's name elsewhere",
      who: rule(folder("Big/Acme")), list: .found(there + [folder("Big/Acme"), folder("Acme")]),
      shown: folder("Big/Acme")),
    Start(
      name: "rule of this app, its folder is gone", who: rule(folder("Big/Acme")),
      list: .found(there), shown: folder("Big/Acme"), makes: "Acme"),
    Start(name: "rule of another app, no list yet", who: otherApp, list: .loading, shown: nil),
    Start(
      name: "rule of another app, one folder", who: otherApp, list: oneAcme,
      shown: folder("Clients/acme")),
    Start(
      name: "rule of another app, two folders", who: otherApp, list: twoAcmes,
      shown: folder("Work/Acme"), makes: "Acme"),
    Start(
      name: "rule of another app, no folder", who: otherApp, list: .found(there),
      shown: folder("Work/Acme"), makes: "Acme"),
    Start(
      name: "a client name with a slash is one folder, not two",
      who: rule(page("x"), name: "A/B: C"), list: .found(there), shown: folder("Work/A-B- C"),
      makes: "A-B- C"),
    Start(
      name: "rule with a page in another Notion workspace", who: rule(page("Acme", in: "old")),
      meetings: page("Meetings", in: "new"),
      list: .found([page("Meetings", in: "new"), page("acme", in: "new")]),
      shown: page("acme", in: "new")),
    Start(name: "new client, no list yet", who: newClient, list: .loading, shown: nil),
    Start(
      name: "new client, one folder", who: newClient, list: oneAcme,
      shown: folder("Clients/acme")),
    Start(
      name: "new client, two folders", who: newClient, list: twoAcmes,
      shown: folder("Work/Acme"), makes: "Acme"),
    Start(
      name: "new client, no folder", who: newClient, list: .found(there),
      shown: folder("Work/Acme"), makes: "Acme"),
    Start(
      name: "new client, Meetings at the top of the vault", who: newClient,
      meetings: folder("Meetings"), list: .found([folder("")]), shown: folder("Acme"),
      makes: "Acme"),
    Start(
      name: "new client, the list cannot be read", who: newClient, list: .failed,
      shown: folder("Work/Acme")),
    Start(
      name: "new client, a page of that name", who: newClient, meetings: page("Meetings"),
      list: .found([page("Meetings"), page("Acme")]), shown: page("Acme")),
    Start(
      name: "new client, no page of that name", who: newClient, meetings: page("Meetings"),
      list: .found([page("Meetings")]), shown: page("Meetings"), newName: "Acme", makes: "Acme"),
    Start(
      name: "new client, the pages cannot be read", who: newClient, meetings: page("Meetings"),
      list: .failed, shown: page("Meetings"), newName: "Acme"),
    Start(
      name: "interview, no Notes folder", who: .interview, meetings: notesFolder,
      list: .found([notesFolder]), shown: notesFolder, newName: "Interviews",
      makes: "Interviews"),
    Start(
      name: "rule of Apple Notes, its folder has a new name", who: rule(notes("c", "Old")),
      meetings: notesFolder, list: .found([notesFolder, notes("c", "New")]),
      shown: notes("c", "New")),
    Start(
      name: "unknown, Meetings has a new name", who: .meetings, meetings: notesFolder,
      list: .found([notes("f", "Calls")]), shown: notes("f", "Calls")),
    Start(name: "interview, no list yet", who: .interview, list: .loading, shown: nil),
    Start(
      name: "interview, one folder", who: .interview,
      list: .found(there + [folder("HR/Interviews")]), shown: folder("HR/Interviews")),
    Start(
      name: "interview, no folder", who: .interview, list: .found(there),
      shown: folder("Work/Interviews"), makes: "Interviews"),
    Start(
      name: "unknown, no list yet", who: .meetings, list: .loading,
      shown: folder("Work/Meetings")),
    Start(
      name: "unknown", who: .meetings, list: oneAcme, shown: folder("Work/Meetings")),
  ]

  @Test("each meeting starts with its own folder, and never with a wrong one", arguments: starts)
  func startPlace(_ row: Start) {
    let start = MeetingSendSuggestion(who: row.who).start(meetings: row.meetings, list: row.list)
    let place = start?.place
    #expect(place == row.shown)
    #expect(start?.newName == row.newName)
    #expect(
      MeetingSendPopover.canSend(place: place, list: row.list, working: false)
        == (row.list != .loading))
    guard let place, case .found(let places) = row.list else { return }
    #expect(
      MeetingSendPopover.folderToMake(
        named: start?.newName, place: place,
        isNew: MeetingSendPopover.isNew(place, among: places))
        == row.makes)
  }

  @Test("the app of the client's rule comes first, when the pop-up offers it")
  func firstApp() {
    let suggestion = MeetingSendSuggestion(who: Self.otherApp)
    #expect(suggestion.firstApp(of: [.obsidian, .notion]) == .notion)
    #expect(suggestion.firstApp(of: [.obsidian, .appleNotes]) == .obsidian)
    #expect(
      MeetingSendSuggestion(who: Self.newClient).firstApp(of: [.obsidian, .notion]) == .obsidian)
    #expect(suggestion.firstApp(of: []) == nil)
  }

  // MARK: - The box

  nonisolated static let automatic = rule(folder("Clients/Acme"), since: before)

  nonisolated static let boxes: [(ClientMatch.Suggestion, NotePlace?, Bool, Bool)] = [
    (newClient, folder("Work/Acme"), false, true),
    (newClient, nil, false, true),
    (rule(folder("Clients/Acme")), folder("Clients/Acme"), false, true),
    (automatic, folder("clients/acme"), false, false),
    (automatic, folder("Calls"), false, true),
    (automatic, folder("Clients/Acme"), true, true),
    (automatic, page("Acme"), false, true),
    (rule(notes("c", "Old"), since: before), notes("c", "New"), false, false),
    (.interview, folder("Interviews"), false, false),
    (.meetings, folder("Meetings"), false, false),
  ]

  @Test("the box is there only when it can change something", arguments: boxes)
  func box(_ who: ClientMatch.Suggestion, _ place: NotePlace?, _ isNaming: Bool, _ isShown: Bool) {
    #expect(
      MeetingSendSuggestion(who: who).asksForFuture(place: place, isNaming: isNaming) == isShown)
  }

  // MARK: - What Send saves

  enum Saved { case none, off, on }

  struct Send: CustomTestStringConvertible {
    /// The client before, with the folder Clients/Acme.
    let client: Saved
    var ticked = false
    var everyoneElse = [false, true]
    var to = "Calls"
    /// The clients on disk after Send: folder, then since when it goes by itself.
    let after: [String]
    var testDescription: String {
      "\(client), ticked \(ticked), everyone else \(everyoneElse), to \(to)"
    }
  }

  nonisolated static let sends: [Send] = [
    Send(client: .none, ticked: true, after: ["Calls, now"]),
    Send(client: .none, everyoneElse: [false], after: ["Calls, off"]),
    Send(client: .none, everyoneElse: [true], after: []),
    Send(client: .off, ticked: true, to: "Clients/Acme", after: ["Clients/Acme, now"]),
    Send(client: .off, ticked: true, after: ["Calls, now"]),
    Send(client: .off, to: "Clients/Acme", after: ["Clients/Acme, off"]),
    Send(client: .off, after: ["Calls, off"]),
    Send(client: .on, ticked: true, to: "Clients/Acme", after: ["Clients/Acme, before"]),
    Send(client: .on, ticked: true, after: ["Calls, before"]),
    Send(client: .on, to: "Clients/Acme", after: ["Clients/Acme, before"]),
    Send(client: .on, after: ["Clients/Acme, before"]),
  ]

  /// A saved setup, and Send in the pop-up as the view calls it.
  @MainActor
  final class Desk {
    let directory = TestTemporaryDirectory.url
      .appending(path: "SendSuggestion-\(UUID().uuidString)", directoryHint: .isDirectory)
    let noteApps: NoteAppsModel
    let asked = MeetingSendMenuTests.Asked()
    var suggestion = MeetingSendSuggestion(who: newClient)

    init(client: Saved = .none, everyoneElse: Bool = false) {
      noteApps = NoteAppsModel(store: NoteAppsStore(directory: directory), now: { now })
      let rule = NoteAppsSetup.ClientRule(
        name: "Acme", domains: ["acme.com"], place: folder("Clients/Acme"),
        automaticSince: client == .on ? before : nil)
      let isSaved = noteApps.save {
        $0[.obsidian] = .init(isOn: true, parts: NoteParts(), meetings: folder("Meetings"))
        if client != .none { $0.clients = [rule] }
        if everyoneElse { $0.everyoneElse = .init(app: .obsidian, automaticSince: before) }
      }
      #expect(isSaved)
      if client != .none { suggestion.who = .client(.existing(rule)) }
    }

    func send(
      ticked: Bool, to folder: String = "Calls", making: String? = nil,
      mode: MeetingSendPopUp.Mode = .send([.obsidian])
    ) async -> MeetingSendPopover.Refusal? {
      await MeetingSendPopover.confirm(
        MeetingSendPopUp(meetingID: UUID(), mode: mode), app: .obsidian,
        place: MeetingSendSuggestionTests.folder(folder), parts: NoteParts(), making: making,
        sender: asked,
        saveClient: { [self] in
          suggestion.saveClient(goesByItself: ticked, place: $0, in: noteApps)
        })
    }

    /// Read from disk again, as after a new start of the app.
    var clients: [String] {
      NoteAppsModel(store: NoteAppsStore(directory: directory)).setup.clients.map {
        #expect($0.name == "Acme" && $0.domains == ["acme.com"])
        let since =
          switch $0.automaticSince {
          case nil: "off"
          case before: "before"
          case now: "now"
          case let other?: "\(other)"
          }
        return "\($0.place.displayName), \(since)"
      }
    }
  }

  @Test(
    "Send saves what the user chose about the client, and the note goes there", arguments: sends)
  func saves(_ row: Send) async {
    for everyoneElse in row.everyoneElse {
      let desk = Desk(client: row.client, everyoneElse: everyoneElse)
      #expect(await desk.send(ticked: row.ticked, to: row.to) == nil)
      #expect(desk.clients == row.after)
      #expect(desk.asked.log == ["send obsidian to \(row.to), transcript false"])
      #expect((desk.noteApps.setup.everyoneElse != nil) == everyoneElse)
    }
  }

  @Test("a new folder is made first, and the client gets the folder that was made")
  func newFolder() async {
    let desk = Desk()
    #expect(await desk.send(ticked: true, to: "Acme", making: "Acme") == nil)
    #expect(desk.clients == ["Made/Acme, now"])
    #expect(
      desk.asked.log == ["make Acme beside Acme", "send obsidian to Made/Acme, transcript false"])
  }

  @Test("a folder that cannot be made saves no client and sends nothing")
  func noFolder() async {
    let desk = Desk()
    desk.asked.refuse = .placeReadOnly
    #expect(await desk.send(ticked: true, making: "Acme") == .place(.placeReadOnly))
    #expect(desk.clients.isEmpty)
    #expect(desk.asked.log == ["make Acme beside Calls"])
  }

  @Test("a client that cannot be saved sends nothing, and the user can send again")
  func notSaved() async throws {
    let desk = Desk()
    let file = desk.directory.appending(path: NoteAppsStore.fileName)
    let saved = try Data(contentsOf: file)
    // A newer build wrote the file after our first read.
    try Data(#"{"formatVersion": 99}"#.utf8).write(to: file)
    #expect(await desk.send(ticked: true) == .clientNotSaved)
    #expect(desk.asked.log.isEmpty)

    try saved.write(to: file)
    #expect(await desk.send(ticked: true) == nil)
    #expect(desk.clients == ["Calls, now"])
    #expect(desk.asked.log == ["send obsidian to Calls, transcript false"])
  }

  @Test("an interview, an unknown client and a new place for a sent note save no client")
  func noClient() async {
    for who in [ClientMatch.Suggestion.interview, .meetings] {
      let desk = Desk()
      desk.suggestion.who = who
      #expect(await desk.send(ticked: true) == nil)
      #expect(desk.clients.isEmpty)
      #expect(desk.asked.log.count == 1)
    }
    let desk = Desk()
    #expect(await desk.send(ticked: true, mode: .choosePlace(.obsidian)) == nil)
    #expect(desk.clients.isEmpty)
    #expect(desk.asked.log == ["move to Calls"])
  }

  @Test("a switch that was turned on while the pop-up was open keeps its folder")
  func setupChanged() async throws {
    let desk = Desk(client: .off)
    let id = try #require(desk.noteApps.setup.clients.first).id
    #expect(desk.noteApps.setAutomatic(true, client: id))
    #expect(await desk.send(ticked: false) == nil)
    #expect(desk.clients == ["Clients/Acme, now"])
  }
}
