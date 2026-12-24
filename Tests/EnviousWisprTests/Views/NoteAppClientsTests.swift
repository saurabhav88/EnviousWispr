import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprStorage

/// #5652: when these fail, the Clients list says a note goes somewhere it does not, a switch can
/// be turned where it must not, or a client is removed without the user's yes.
@MainActor
@Suite("Clients of the Note Apps tab (#5652)", .tags(.productOutcome))
struct NoteAppClientsTests {
  private let directory = TestTemporaryDirectory.url
    .appending(path: "NoteAppClientsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var store: NoteAppsStore { NoteAppsStore(directory: directory) }

  private func place(_ folder: String) -> NotePlace {
    .obsidian(vaultPath: "/Users/x/Work", bookmark: nil, folder: folder)
  }

  private func setup(obsidianOn: Bool = true, notionOn: Bool = false) -> NoteAppsSetup {
    var setup = NoteAppsSetup()
    setup[.obsidian] = .init(isOn: obsidianOn, parts: NoteParts(), meetings: place("Meetings"))
    if notionOn {
      setup[.notion] = .init(
        isOn: true, parts: NoteParts(), meetings: .notion(pageID: "p", name: "Notes"))
    }
    return setup
  }

  private func acme(automatic: Bool) -> NoteAppsSetup.ClientRule {
    .init(
      name: "Acme", domains: ["acme.com"], place: place("Clients/Acme"),
      automaticSince: automatic ? Date(timeIntervalSince1970: 1) : nil)
  }

  @Test("a client's row says the app and folder and names its controls", arguments: [true, false])
  func client(automatic: Bool) {
    let row = NoteAppClientRowState.client(
      acme(automatic: automatic), setup: setup(), state: .ready)
    #expect(row.name == "Acme")
    #expect(row.line == "Obsidian, Clients/Acme")
    #expect(row.isOn == automatic)
    #expect(row.switchEnabled && row.editEnabled)
    #expect(row.switchName == "Send Acme notes automatically")
    #expect(row.editName == "Edit Acme")
  }

  @Test("a client whose app is off says so, and only Edit works")
  func clientAppOff() {
    let row = NoteAppClientRowState.client(
      acme(automatic: true), setup: setup(obsidianOn: false), state: .ready)
    #expect(row.line == "Obsidian is off, so these notes are not sent.")
    #expect(row.switchEnabled == false)
    #expect(row.editEnabled)
  }

  @Test("a read only file disables every control")
  func readOnly() {
    let client = NoteAppClientRowState.client(
      acme(automatic: false), setup: setup(), state: .readOnly)
    let others = NoteAppClientRowState.everyoneElse(setup: setup(), state: .readOnly)
    #expect(client.switchEnabled == false && client.editEnabled == false)
    #expect(others.switchEnabled == false && others.editEnabled == false)
  }

  @Test(
    "everyone else says where notes go, off and on, with one and with two apps on",
    arguments: [false, true])
  func everyoneElse(twoApps: Bool) {
    var value = setup(notionOn: twoApps)
    let off = NoteAppClientRowState.everyoneElse(setup: value, state: .ready)
    #expect(off.name == "Everyone else")
    #expect(off.line == "Goes to the Meetings folder when you click Send.")
    #expect(off.isOn == false)
    #expect(off.switchEnabled && off.editEnabled)
    #expect(off.switchName == "Send all other notes automatically")
    #expect(off.editName == "Edit everyone else")

    value.everyoneElse = .init(app: .obsidian, automaticSince: Date())
    let on = NoteAppClientRowState.everyoneElse(setup: value, state: .ready)
    #expect(on.name == "Everyone else")
    #expect(on.line == "Goes to Meetings in Obsidian by itself.")
    #expect(on.isOn)
    #expect(on.switchEnabled && on.editEnabled)
    #expect(on.switchName == "Send all other notes automatically")
    #expect(on.editName == "Edit everyone else")
  }

  @Test("with two apps on, everyone else names the app that was chosen")
  func everyoneElseOtherApp() {
    var value = setup(notionOn: true)
    value.everyoneElse = .init(app: .notion, automaticSince: Date())
    let row = NoteAppClientRowState.everyoneElse(setup: value, state: .ready)
    #expect(row.line == "Goes to Notes in Notion by itself.")
    #expect(row.isOn)
  }

  @Test("with no app on, everyone else is greyed", arguments: [false, true])
  func noApp(wasOn: Bool) {
    var value = setup(obsidianOn: false)
    if wasOn { value.everyoneElse = .init(app: .obsidian, automaticSince: Date()) }
    let row = NoteAppClientRowState.everyoneElse(setup: value, state: .ready)
    #expect(row.name == "Everyone else")
    #expect(
      row.line
        == (wasOn
          ? "Obsidian is off, so these notes are not sent."
          : "Goes to the Meetings folder when you click Send."))
    #expect(row.isOn == wasOn)
    #expect(row.switchEnabled == false && row.editEnabled == false)
    #expect(row.switchName == "Send all other notes automatically")
    #expect(row.editName == "Edit everyone else")
  }

  @Test("one app is turned on at once; two apps ask which one")
  func switchChoice() {
    #expect(NoteAppEveryoneElseSwitch.turningOn(appsOn: []) == .nothing)
    #expect(NoteAppEveryoneElseSwitch.turningOn(appsOn: setup().appsOn) == .turnOn(.obsidian))
    #expect(
      NoteAppEveryoneElseSwitch.turningOn(appsOn: setup(notionOn: true).appsOn)
        == .ask([.obsidian, .notion]))
  }

  @Test("turning on makes the vault's Meetings folder first; when that fails, it stays off")
  func turnOnMakesTheFolder() async throws {
    let noteApps = try model(setup(notionOn: true))
    let asked = MeetingSendMenuTests.Asked()
    asked.refuse = .vaultMissing
    let why = await NoteAppEveryoneElseSwitch.turnOn(.obsidian, in: noteApps, sender: asked)
    #expect(why == "We cannot find your vault.")
    #expect(noteApps.setup.everyoneElse == nil)

    asked.refuse = nil
    #expect(
      await NoteAppEveryoneElseSwitch.turnOn(.obsidian, in: noteApps, sender: asked) == nil)
    #expect(noteApps.setup.everyoneElse?.app == .obsidian)
    #expect(noteApps.setup[.obsidian]?.meetings == place("Meetings"))
    #expect(
      asked.log == ["make Meetings beside Meetings", "make Meetings beside Meetings"])

    // Setup made this page.
    #expect(await NoteAppEveryoneElseSwitch.turnOn(.notion, in: noteApps, sender: asked) == nil)
    #expect(asked.log.count == 2)
  }

  @Test("clients are listed by name")
  func sorted() {
    let names = NoteAppClientsSection.sorted(
      ["b", "Acme", "C"].map { .init(name: $0, domains: [], place: place($0)) }
    ).map(\.name)
    #expect(names == ["Acme", "b", "C"])
  }

  private func model(_ setup: NoteAppsSetup) throws -> NoteAppsModel {
    try store.save(setup)
    return NoteAppsModel(store: store)
  }

  @Test("the app choice shows only with two apps on, and changes the folder")
  func appChoice() throws {
    var one = setup()
    one.clients = [acme(automatic: false)]
    let single = NoteAppClientEditModel(
      subject: .client(one.clients[0].id), noteApps: try model(one))
    #expect(single.apps.isEmpty)
    #expect(single.place == place("Clients/Acme"))

    var two = setup(notionOn: true)
    two.clients = one.clients
    let both = NoteAppClientEditModel(
      subject: .client(two.clients[0].id), noteApps: try model(two))
    #expect(both.apps == [.obsidian, .notion])
    both.select(.notion)
    #expect(both.place == .notion(pageID: "p", name: "Notes"))
    both.select(.obsidian)
    #expect(both.place == place("Clients/Acme"))
  }

  @Test("a client or everyone else can leave an app that is off, and can go back to it")
  func appChoiceOwnAppOff() throws {
    var value = setup(obsidianOn: false, notionOn: true)
    value.clients = [acme(automatic: false)]
    value.everyoneElse = .init(app: .obsidian, automaticSince: Date(timeIntervalSince1970: 1))
    let noteApps = try model(value)
    for subject in [NoteAppClientEditModel.Subject.client(value.clients[0].id), .everyoneElse] {
      let edit = NoteAppClientEditModel(subject: subject, noteApps: noteApps)
      #expect(edit.app == .obsidian)
      #expect(edit.apps == [.obsidian, .notion])
      edit.select(.notion)
      #expect(edit.apps == [.obsidian, .notion])
      #expect(edit.place == .notion(pageID: "p", name: "Notes"))
      #expect(edit.save(place: .notion(pageID: "p", name: "Notes")))
    }
    #expect(noteApps.setup.clients[0].place.app == .notion)
    #expect(noteApps.setup.everyoneElse?.app == .notion)

    // With no other app on there is nothing to choose.
    var alone = setup(obsidianOn: false)
    alone.clients = value.clients
    let edit = NoteAppClientEditModel(
      subject: .client(alone.clients[0].id), noteApps: try model(alone))
    #expect(edit.apps.isEmpty)
  }

  @Test("Save is off for an empty name, and Remove changes nothing before the yes")
  func editClient() throws {
    var value = setup()
    value.clients = [acme(automatic: true)]
    let noteApps = try model(value)
    let edit = NoteAppClientEditModel(subject: .client(value.clients[0].id), noteApps: noteApps)
    #expect(edit.domains == ["acme.com"])
    edit.name = "  "
    #expect(edit.canSave == false)
    #expect(edit.save(place: place("Other")) == false)
    edit.name = " Acme  Inc"
    #expect(edit.canSave)

    edit.isConfirmingRemove = true
    #expect(noteApps.setup == value)
    #expect(edit.save(place: place("Other")))
    #expect(noteApps.setup.clients.first?.name == "Acme Inc")
    #expect(noteApps.setup.clients.first?.automaticSince == Date(timeIntervalSince1970: 1))
    #expect(edit.remove())
    #expect(noteApps.setup.clients.isEmpty)
    #expect(store.load() == .loaded(noteApps.setup))
  }

  @Test("everyone else saves the Meetings folder of its app")
  func editEveryoneElse() throws {
    let noteApps = try model(setup())
    let edit = NoteAppClientEditModel(subject: .everyoneElse, noteApps: noteApps)
    #expect(edit.place == place("Meetings"))
    #expect(edit.canSave)
    #expect(edit.save(place: place("Calls")))
    #expect(noteApps.setup[.obsidian]?.meetings == place("Calls"))
    #expect(noteApps.setup.everyoneElse == nil)
  }

  @Test("after removing a client, its meetings go by themselves only when everyone else's do")
  func afterRemoving() throws {
    var value = setup()
    value.clients = [acme(automatic: true)]
    let id = value.clients[0].id
    #expect(
      NoteAppClientEditModel(subject: .client(id), noteApps: try model(value)).placeAfterRemoving
        == nil)
    value.everyoneElse = .init(app: .obsidian, automaticSince: Date(timeIntervalSince1970: 1))
    #expect(
      NoteAppClientEditModel(subject: .client(id), noteApps: try model(value)).placeAfterRemoving
        == place("Meetings"))
    value[.obsidian]?.isOn = false
    #expect(
      NoteAppClientEditModel(subject: .client(id), noteApps: try model(value)).placeAfterRemoving
        == nil)
  }

  @Test("the question before removing names the client and the app")
  func removeWords() {
    #expect(NoteAppClientEditCopy.removeTitle("Acme") == "Remove Acme?")
    #expect(
      NoteAppClientEditCopy.removeMessage("Acme", .obsidian, next: nil)
        == "Notes that you already sent stay in Obsidian. Future Acme meetings wait for your click."
    )
    #expect(
      NoteAppClientEditCopy.removeMessage("Acme", .obsidian, next: place("Meetings"))
        == "Notes that you already sent stay in Obsidian. Future Acme meetings go to Meetings in Obsidian by themselves."
    )
  }
}
