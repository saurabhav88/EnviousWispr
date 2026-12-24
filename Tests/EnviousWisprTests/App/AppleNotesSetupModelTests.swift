import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

/// #5652: when these fail, Apple Notes is set up with another folder than the window shows, or a
/// folder is made that nobody asked for.
@MainActor
@Suite("Apple Notes setup window (#5652)", .tags(.productOutcome))
struct AppleNotesSetupModelTests {
  private let directory = TestTemporaryDirectory.url
    .appending(path: "AppleNotesSetupModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var store: NoteAppsStore { NoteAppsStore(directory: directory) }
  private let notes = FakeNotes()

  private static func account(_ name: String, _ folders: [String]) -> AppleNotesAccount {
    AppleNotesAccount(
      id: name, name: name,
      folders: folders.map {
        AppleNotesFolder(
          id: "\(name)/\($0)", name: $0,
          isRecentlyDeleted: $0 == "Recently Deleted" ? .yes : .no)
      })
  }

  private func place(_ id: String, _ name: String, _ account: String = "iCloud") -> NotePlace {
    .appleNotes(accountID: account, folderID: id, name: name, account: account)
  }

  /// A window that has asked Notes once.
  private func opened(
    _ noteApps: NoteAppsModel, _ answer: AppleNotesAnswer<[AppleNotesAccount]>
  ) async -> AppleNotesSetupModel {
    notes.list = answer
    let setup = AppleNotesSetupModel(noteApps: noteApps, events: notes)
    await setup.load()
    return setup
  }

  /// Apple Notes is on with this folder.
  private func turnedOn(_ meetings: NotePlace) -> NoteAppsModel {
    let noteApps = NoteAppsModel(store: store)
    #expect(
      noteApps.save { $0[.appleNotes] = .init(isOn: true, parts: NoteParts(), meetings: meetings) })
    return noteApps
  }

  @Test("the default account's Meetings folder is found without case and used as it is")
  func hasMeetings() async {
    let noteApps = NoteAppsModel(store: store)
    let setup = await opened(
      noteApps, .answered([Self.account("iCloud", ["Notes", "meetings", "Recently Deleted"])]))
    #expect(setup.folder?.name == "meetings")
    #expect(setup.folder.map(AppleNotesSetupCopy.accountLine) == "iCloud account")
    #expect(setup.isInICloud)
    #expect(
      setup.choices(in: Self.account("iCloud", ["Notes", "meetings", "Recently Deleted"]))
        .map(\.name) == ["Notes", "meetings"])
    #expect(await setup.save())
    #expect(noteApps.setup[.appleNotes]?.meetings == place("iCloud/meetings", "meetings"))
    #expect(noteApps.setup.appsOn == [.appleNotes])
    #expect(notes.made.isEmpty)
  }

  @Test(
    "without a Meetings folder one is made at Turn on, once, and its id is saved",
    arguments: [["Notes"], []])
  func newFolder(folders: [String]) async throws {
    let noteApps = NoteAppsModel(store: store)
    #expect(noteApps.setup.appsOn.isEmpty)
    let setup = await opened(noteApps, .answered([Self.account("On My Mac", folders)]))
    #expect(setup.folder?.name == "Meetings")
    #expect(
      setup.folder.map(AppleNotesSetupCopy.accountLine) == "On My Mac account, new folder")
    #expect(setup.isInICloud == false)
    #expect(notes.made.isEmpty)

    // The setup file cannot be written: a newer build wrote it after our first read.
    let file = directory.appending(path: "note-apps.json")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"formatVersion": 99}"#.utf8).write(to: file)
    #expect(await setup.save() == false)
    #expect(setup.problem == NoteAppsCopy.saveFailed)
    #expect(notes.made == ["On My Mac/Meetings"])
    try FileManager.default.removeItem(at: file)

    #expect(await setup.save())
    #expect(notes.made == ["On My Mac/Meetings"])
    #expect(
      noteApps.setup[.appleNotes]?.meetings
        == place("On My Mac/Meetings", "Meetings", "On My Mac"))
  }

  @Test("with two accounts the second one can be chosen, and the folder is made there")
  func secondAccount() async throws {
    let noteApps = NoteAppsModel(store: store)
    let work = Self.account("Work", ["Notes"])
    let setup = await opened(noteApps, .answered([Self.account("iCloud", ["Meetings"]), work]))
    #expect(setup.folder?.account == "iCloud")
    let choices = setup.choices(in: work)
    #expect(choices.map(AppleNotesSetupCopy.menuName) == ["Notes", "Meetings, new folder"])
    setup.select(try #require(choices.last))
    #expect(setup.isInICloud == false)
    #expect(await setup.save())
    #expect(notes.made == ["Work/Meetings"])
    #expect(noteApps.setup[.appleNotes]?.meetings == place("Work/Meetings", "Meetings", "Work"))
  }

  @Test("after a refusal nothing can be turned on until Try again finds the folders")
  func refusedThenAllowed() async {
    let noteApps = NoteAppsModel(store: store)
    let setup = await opened(noteApps, .refused(code: -1743))
    #expect(setup.answer == .refused)
    #expect(await setup.save() == false)
    #expect(noteApps.setup.appsOn.isEmpty)

    notes.list = .answered([Self.account("iCloud", ["Meetings"])])
    await setup.load()
    #expect(setup.folder?.place == place("iCloud/Meetings", "Meetings"))
    #expect(setup.canSave)
  }

  nonisolated static let silences: [AppleNotesAnswer<[AppleNotesAccount]>] = [
    .noAnswer, .refused(code: -600), .answered([]),
  ]

  @Test(
    "no answer, another error and an empty list all say that Notes did not answer",
    arguments: Self.silences)
  func noAnswer(answer: AppleNotesAnswer<[AppleNotesAccount]>) async {
    let setup = await opened(NoteAppsModel(store: store), answer)
    #expect(setup.answer == .noAnswer)
    #expect(setup.canSave == false)
  }

  @Test("an answer that comes after the window was closed changes nothing")
  func closedWhileAsking() async {
    let noteApps = NoteAppsModel(store: store)
    notes.list = .answered([Self.account("iCloud", ["Meetings"])])
    let setup = AppleNotesSetupModel(noteApps: noteApps, events: notes)
    notes.whileAsked = { setup.close() }
    await setup.load()
    #expect(setup.answer == .looking)
    #expect(setup.folder == nil)
  }

  @Test("a folder that is made after the window was closed is not saved")
  func closedWhileMaking() async {
    let noteApps = NoteAppsModel(store: store)
    let setup = await opened(noteApps, .answered([Self.account("iCloud", [])]))
    notes.whileAsked = { setup.close() }
    #expect(await setup.save() == false)
    #expect(noteApps.setup.appsOn.isEmpty)
  }

  @Test("a folder that cannot be made saves nothing and says why")
  func cannotMakeFolder() async {
    let noteApps = NoteAppsModel(store: store)
    let setup = await opened(noteApps, .answered([Self.account("iCloud", ["Notes"])]))
    notes.makesFolders = false
    var waited = false
    notes.whileAsked = { waited = setup.isWorking && setup.canSave == false }
    #expect(await setup.save() == false)
    #expect(waited)
    #expect(setup.problem == "We could not make this folder.")
    #expect(noteApps.setup.appsOn.isEmpty)
    #expect(setup.canSave)
  }

  @Test("Change knows the saved folder also by its new name")
  func renamedFolder() async {
    let noteApps = turnedOn(place("iCloud/Calls", "Old name"))
    let setup = await opened(noteApps, .answered([Self.account("iCloud", ["Meetings", "Calls"])]))
    #expect(setup.isChange)
    #expect(setup.folder?.name == "Calls")
    #expect(setup.folderIsGone == false)
    #expect(await setup.save())
    #expect(noteApps.setup[.appleNotes]?.meetings == place("iCloud/Calls", "Calls"))
  }

  @Test("a saved folder that is gone stays shown until the user picks another one")
  func goneFolder() async throws {
    let noteApps = turnedOn(place("iCloud/Calls", "Calls"))
    let account = Self.account("iCloud", ["Meetings"])
    let setup = await opened(noteApps, .answered([account]))
    #expect(setup.folder?.name == "Calls")
    #expect(setup.folderIsGone)
    #expect(await setup.save() == false)
    setup.select(try #require(setup.choices(in: account).first))
    #expect(setup.folderIsGone == false)
    #expect(await setup.save())
    #expect(noteApps.setup[.appleNotes]?.meetings == place("iCloud/Meetings", "Meetings"))
    #expect(notes.made.isEmpty)
  }

  @Test(
    "while Notes cannot be used, the ticks can be changed and the app turned off",
    arguments: [.refused(code: -1743), .noAnswer] as [AppleNotesAnswer<[AppleNotesAccount]>])
  func changeWithoutNotes(answer: AppleNotesAnswer<[AppleNotesAccount]>) async {
    let saved = place("iCloud/Calls", "Calls")
    let noteApps = turnedOn(saved)
    let setup = await opened(noteApps, answer)
    setup.parts.transcript = true
    #expect(await setup.save())
    #expect(noteApps.setup[.appleNotes]?.parts.transcript == true)
    #expect(noteApps.setup[.appleNotes]?.meetings == saved)
    #expect(setup.turnOff())
    #expect(noteApps.setup.appsOn.isEmpty)
    #expect(noteApps.setup[.appleNotes]?.meetings == saved)
    #expect(notes.made.isEmpty)
  }

  @Test("the sample shows tasks as plain bullets")
  func sample() throws {
    let setup = AppleNotesSetupModel(noteApps: NoteAppsModel(store: store), events: notes)
    let blocks = try #require(setup.sample?.blocks)
    let bullets = blocks.filter { if case .bullet = $0 { true } else { false } }
    #expect(bullets.count == 3)
    #expect(blocks.contains { if case .task = $0 { true } else { false } } == false)
  }
}

/// Notes without the real app. A folder's id is its account and its name.
@MainActor
private final class FakeNotes: AppleNotesEvents {
  var list: AppleNotesAnswer<[AppleNotesAccount]> = .noAnswer
  var makesFolders = true
  /// Runs while a request waits for its answer.
  var whileAsked: () -> Void = {}
  private(set) var made: [String] = []

  func accounts() async -> AppleNotesAnswer<[AppleNotesAccount]> {
    whileAsked()
    return list
  }

  func makeFolder(named name: String, accountID: String) async -> AppleNotesAnswer<String> {
    guard makesFolders else { return .refused(code: -10000) }
    made.append("\(accountID)/\(name)")
    return .answered("\(accountID)/\(name)")
  }

  func createNote(folderID: String, body: String) async -> AppleNotesAnswer<String> { .noAnswer }
  func state(noteID: String) async -> AppleNotesAnswer<AppleNotesState> { .noAnswer }
  func embeddedItems(noteID: String) async -> AppleNotesAnswer<Int> { .noAnswer }
  func setBody(noteID: String, body: String) async -> AppleNotesAnswer<Void> { .noAnswer }
  func delete(noteID: String) async -> AppleNotesAnswer<Void> { .noAnswer }
  func show(noteID: String) async -> AppleNotesAnswer<Void> { .noAnswer }
  func notes(
    inFolder folderID: String, endingWith line: String
  ) async -> AppleNotesAnswer<[String]> { .noAnswer }
}
