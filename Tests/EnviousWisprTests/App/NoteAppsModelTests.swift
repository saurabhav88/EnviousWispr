import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

/// #5652: when these fail, a notes app looks set up although it was not saved, or a setup that
/// this build cannot read is replaced.
@MainActor
@Suite("Notes apps setup in the app (#5652)", .tags(.productOutcome))
struct NoteAppsModelTests {
  private let directory = TestTemporaryDirectory.url
    .appending(path: "NoteAppsModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var file: URL { directory.appending(path: "note-apps.json") }
  private var store: NoteAppsStore { NoteAppsStore(directory: directory) }

  private func turnOn(_ setup: inout NoteAppsSetup) {
    setup[.obsidian] = .init(
      isOn: true, parts: NoteParts(),
      meetings: .obsidian(vaultPath: "/v", bookmark: nil, folder: "Meetings"))
  }

  @Test("the file is read at the first use, and a change is on disk before the app has it")
  func loadsLateAndSavesFirst() throws {
    let model = NoteAppsModel(store: store)
    // Written after the model was made: only a late read sees it.
    var saved = NoteAppsSetup()
    turnOn(&saved)
    try store.save(saved)
    #expect(model.setup.appsOn == [.obsidian])

    var changes = 0
    model.onChange = { changes += 1 }
    #expect(model.save { $0[.obsidian]?.isOn = false })
    #expect(model.setup.appsOn.isEmpty)
    #expect(store.load() == .loaded(model.setup))
    #expect(model.save { _ in })
    #expect(changes == 1)
  }

  @Test("a change that cannot be saved is not shown as made")
  func failedSave() throws {
    let model = NoteAppsModel(store: store)
    #expect(model.setup.appsOn.isEmpty)
    var changes = 0
    model.onChange = { changes += 1 }
    // A newer build wrote the file after our first read.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"formatVersion": 99}"#.utf8).write(to: file)
    #expect(model.save { turnOn(&$0) } == false)
    #expect(model.setup.appsOn.isEmpty)
    #expect(changes == 0)
  }

  private final class Clock {
    var date = Date(timeIntervalSince1970: 1_000)
  }

  private func place(_ folder: String) -> NotePlace {
    .obsidian(vaultPath: "/v", bookmark: nil, folder: folder)
  }

  private func reloaded() -> NoteAppsSetup { NoteAppsModel(store: store).setup }

  @Test("a client is added once per domain, and each change is there after a reload")
  func addClient() throws {
    let model = NoteAppsModel(store: store)
    #expect(model.addClient(name: "Acme", domains: ["Acme.com"], place: place("Clients/Acme")))
    #expect(model.addClient(name: "Beta", domains: ["beta.io"], place: place("Clients/Beta")))
    #expect(reloaded().clients.map(\.name) == ["Acme", "Beta"])
    #expect(reloaded().clients.first?.domains == ["acme.com"])

    let id = try #require(model.setup.clients.first?.id)
    #expect(
      model.addClient(
        name: "Acme Inc", domains: ["acme.com", "acme.de"], place: place("Clients/Inc")))
    let clients = reloaded().clients
    #expect(clients.count == 2)
    #expect(clients.first?.id == id)
    #expect(clients.first?.name == "Acme Inc")
    #expect(clients.first?.domains == ["acme.com", "acme.de"])
    #expect(clients.first?.place == place("Clients/Inc"))
  }

  @Test("off and on again gives a new date; a saved edit keeps the date and the domains")
  func automaticDates() throws {
    let clock = Clock()
    let model = NoteAppsModel(store: store, now: { clock.date })
    #expect(model.addClient(name: "Acme", domains: ["acme.com"], place: place("Clients/Acme")))
    var client = try #require(model.setup.clients.first)
    #expect(client.automaticSince == nil)
    #expect(model.setAutomatic(true, client: client.id))
    #expect(reloaded().clients.first?.automaticSince == Date(timeIntervalSince1970: 1_000))

    client.name = "Acme Inc"
    client.place = place("Other")
    client.domains = []
    #expect(model.saveClient(client))
    let edited = try #require(reloaded().clients.first)
    #expect(edited.name == "Acme Inc")
    #expect(edited.place == place("Other"))
    #expect(edited.domains == ["acme.com"])
    #expect(edited.automaticSince == Date(timeIntervalSince1970: 1_000))

    #expect(model.setAutomatic(false, client: client.id))
    #expect(reloaded().clients.first?.automaticSince == nil)
    clock.date = Date(timeIntervalSince1970: 2_000)
    #expect(model.setAutomatic(true, client: client.id))
    #expect(reloaded().clients.first?.automaticSince == Date(timeIntervalSince1970: 2_000))

    #expect(model.removeClient(client.id))
    #expect(reloaded().clients.isEmpty)
    #expect(model.removeClient(client.id) == false)
    #expect(model.saveClient(client) == false)
  }

  @Test(
    "a client that moves to another app starts again there, so its older notes do not go twice",
    arguments: [false, true])
  func anotherApp(fromPopUp: Bool) throws {
    let clock = Clock()
    let model = NoteAppsModel(store: store, now: { clock.date })
    #expect(
      model.addClient(
        name: "Acme", domains: ["acme.com"], place: place("Acme"), goesByItself: true))
    var client = try #require(model.setup.clients.first)
    clock.date = Date(timeIntervalSince1970: 2_000)
    client.place = .notion(pageID: "p", name: "Acme")
    let isSaved =
      fromPopUp
      ? model.addClient(
        name: "Acme", domains: ["acme.com"], place: client.place, goesByItself: true)
      : model.saveClient(client)
    #expect(isSaved)
    let moved = try #require(reloaded().clients.first)
    #expect(moved.place == client.place)
    #expect(moved.automaticSince == clock.date)
  }

  @Test("everyone else is turned on, moved with its folder, and turned off, on disk")
  func everyoneElse() throws {
    let clock = Clock()
    let model = NoteAppsModel(store: store, now: { clock.date })
    #expect(model.save { turnOn(&$0) })
    #expect(model.turnOnEveryoneElse(app: .obsidian))
    #expect(
      reloaded().everyoneElse
        == .init(app: .obsidian, automaticSince: Date(timeIntervalSince1970: 1_000)))
    clock.date = Date(timeIntervalSince1970: 2_000)
    #expect(model.saveEveryoneElse(app: .obsidian, meetings: place("Calls")))
    #expect(reloaded()[.obsidian]?.meetings == place("Calls"))
    #expect(reloaded().everyoneElse?.automaticSince == Date(timeIntervalSince1970: 1_000))
    #expect(model.turnOffEveryoneElse())
    #expect(reloaded().everyoneElse == nil)
  }

  @Test("closing the line above the Meetings list is on disk")
  func closeFailureLine() {
    let model = NoteAppsModel(store: store, now: { Date(timeIntervalSince1970: 1_000) })
    #expect(model.closeFailureLine())
    #expect(reloaded().failureLineClosedAt == Date(timeIntervalSince1970: 1_000))
  }

  @Test("a client change that cannot be saved changes nothing")
  func failedClientSave() throws {
    let model = NoteAppsModel(store: store)
    #expect(model.addClient(name: "Acme", domains: ["acme.com"], place: place("Clients/Acme")))
    let before = model.setup
    let id = try #require(before.clients.first?.id)
    try Data(#"{"formatVersion": 99}"#.utf8).write(to: file)
    #expect(model.addClient(name: "B", domains: ["b.io"], place: place("B")) == false)
    #expect(model.setAutomatic(true, client: id) == false)
    #expect(model.removeClient(id) == false)
    #expect(model.turnOnEveryoneElse(app: .obsidian) == false)
    #expect(model.setup == before)
  }

  @Test("another vault takes the folders of the old one; other apps keep their places")
  func anotherVault() throws {
    let folder = directory.appending(path: "New vault", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: folder.appending(path: ".obsidian"), withIntermediateDirectories: true)
    let vault = try #require(ObsidianVault(at: folder))
    let page = NotePlace.notion(pageID: "p", name: "Notes")
    var setup = NoteAppsSetup()
    turnOn(&setup)
    // The same vault before and after it moved.
    setup.clients = [
      .init(
        name: "Acme", domains: [],
        place: .obsidian(vaultPath: "/moved", bookmark: nil, folder: "Clients/Acme")),
      .init(name: "Northwind", domains: [], place: page),
    ]
    setup.useVault(vault)

    let places = [setup[.obsidian]?.meetings, setup.clients[0].place]
    for (place, name) in zip(places, ["Meetings", "Clients/Acme"]) {
      guard case .obsidian(let path, let bookmark?, let folder) = place else {
        Issue.record("no bookmark for \(name)")
        continue
      }
      var isStale = false
      let found = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
      #expect(found.lastPathComponent == "New vault")
      #expect(path.hasSuffix("/New vault"))
      #expect(folder == name)
    }
    #expect(setup.clients[1].place == page)
  }

  @Test("a damaged setup asks for it again; one from a newer build is left alone")
  func unusableFiles() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("{not json".utf8).write(to: file)
    let damaged = NoteAppsModel(store: store)
    #expect(damaged.state == .needsSetupAgain)
    #expect(damaged.save { turnOn(&$0) })
    #expect(damaged.state == .ready)

    let bytes = Data(#"{"formatVersion": 99}"#.utf8)
    try bytes.write(to: file)
    let newer = NoteAppsModel(store: store)
    #expect(newer.state == .readOnly)
    #expect(newer.save { turnOn(&$0) } == false)
    #expect(try Data(contentsOf: file) == bytes)
  }
}
