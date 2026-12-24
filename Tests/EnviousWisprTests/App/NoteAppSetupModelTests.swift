import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprServices
@testable import EnviousWisprStorage

/// #5652: when these fail, the user turns Obsidian on for the wrong folder or with nothing to
/// send, loses client folders after a change, or sees a sample that is not what gets sent.
@MainActor
@Suite("Obsidian setup sheet (#5652)", .tags(.productOutcome))
struct NoteAppSetupModelTests {
  private let directory = TestTemporaryDirectory.url
    .appending(path: "NoteAppSetupModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  private var store: NoteAppsStore { NoteAppsStore(directory: directory.appending(path: "setup")) }

  private final class Picker {
    var next: URL?
  }

  private func folder(_ name: String, isVault: Bool = true) throws -> URL {
    let url = directory.appending(path: name, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: isVault ? url.appending(path: ".obsidian") : url, withIntermediateDirectories: true)
    return url
  }

  /// Obsidian's list, in the order given: the first is the one used last.
  private func list(_ vaults: [URL]) throws -> ObsidianVaults {
    var entries: [String: Any] = [:]
    for (index, vault) in vaults.enumerated() {
      entries["v\(index)"] = [
        "path": vault.path(percentEncoded: false), "ts": Double(1_000 - index),
      ]
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appending(path: "obsidian.json")
    try JSONSerialization.data(withJSONObject: ["vaults": entries]).write(to: file)
    return ObsidianVaults(listFile: file)
  }

  private func model(
    _ noteApps: NoteAppsModel, _ vaults: ObsidianVaults, picker: Picker = Picker()
  ) async -> NoteAppSetupModel {
    await .open(noteApps: noteApps, list: vaults, chooseFolder: { picker.next })
  }

  private func place(_ setup: NoteAppsSetup) throws -> (path: String, folder: String) {
    guard case .obsidian(let path, _, let folder)? = setup[.obsidian]?.meetings else {
      throw TestFailure.noPlace
    }
    return (URL(filePath: path).lastPathComponent, folder)
  }

  private enum TestFailure: Error { case noPlace }

  @Test("the calendar row follows the permission and shows the saved setting")
  func calendarRow() {
    #expect(
      NoteAppSetupModel.calendarRow(.granted, usesCalendar: true) == .toggle(isOn: true))
    #expect(
      NoteAppSetupModel.calendarRow(.granted, usesCalendar: false) == .toggle(isOn: false))
    #expect(NoteAppSetupModel.calendarRow(.notAsked, usesCalendar: true) == .allow)
    #expect(NoteAppSetupModel.calendarRow(.denied, usesCalendar: true) == .openSettings)
  }

  @Test("Allow turns the setting on only after macOS said yes", arguments: [true, false])
  func allow(answer: Bool) async throws {
    let defaults = try #require(TestDefaults.suite("ew.tests.5652.calendar.\(UUID().uuidString)"))
    let settings = SettingsManager(defaults: defaults)
    #expect(settings.meetingUseCalendarForNames == false)
    let permissions = PermissionsService(
      calendarReader: { answer ? .granted : .denied },
      calendarRequester: { answer },
      emitTelemetry: { _, _, _ in },
      initialSnapshot: .init(calendarStatus: .notAsked),
      selfHeal: nil,
      flagStore: TestDefaults.permissionFlags())
    await NoteAppSetupModel.setCalendar(true, settings: settings, permissions: permissions)
    #expect(settings.meetingUseCalendarForNames == answer)
    await NoteAppSetupModel.setCalendar(false, settings: settings, permissions: permissions)
    #expect(settings.meetingUseCalendarForNames == false)
  }

  @Test("one vault is found, shown, and turned on with a Meetings folder")
  func oneVault() async throws {
    let work = try folder("Work")
    let noteApps = NoteAppsModel(store: store)
    let setup = await model(noteApps, try list([work]))
    #expect(setup.vault?.name == "Work")
    #expect(setup.vaultWasFound)
    #expect(!setup.hasOtherVaults)
    #expect(!setup.isChange)
    #expect(setup.parts == NoteParts(summary: true, ownNotes: true, transcript: false))
    #expect(setup.save())
    #expect(noteApps.setup.appsOn == [.obsidian])
    let saved = try place(noteApps.setup)
    #expect(saved.path == "Work")
    #expect(saved.folder == "Meetings")
    #expect(store.load() == .loaded(noteApps.setup))
  }

  @Test("with several vaults the first is chosen and the others are offered")
  func severalVaults() async throws {
    let work = try folder("Work")
    let home = try folder("Home")
    let setup = await model(NoteAppsModel(store: store), try list([work, home]))
    #expect(setup.vault?.name == "Work")
    #expect(setup.hasOtherVaults)
    #expect(setup.menuVaults.map(\.name) == ["Work", "Home"])
    setup.select(setup.menuVaults[1])
    #expect(setup.vault?.name == "Home")
    #expect(setup.vaultWasFound)
  }

  @Test("with no vault nothing can be turned on until a vault folder is picked")
  func noVault() async throws {
    let picker = Picker()
    let noteApps = NoteAppsModel(store: store)
    let setup = await model(noteApps, try list([]), picker: picker)
    #expect(setup.vault == nil)
    #expect(!setup.canSave)
    #expect(!setup.save())
    #expect(noteApps.setup.appsOn.isEmpty)

    // A folder without Obsidian's settings is not taken, and we never make a vault.
    picker.next = try folder("Plain", isVault: false)
    await setup.chooseAnotherFolder()
    #expect(setup.vault == nil)
    #expect(setup.rejectedFolder == "Plain")
    #expect(
      !FileManager.default.fileExists(
        atPath: picker.next!.appending(path: ".obsidian").path(percentEncoded: false)))

    picker.next = try folder("Picked")
    await setup.chooseAnotherFolder()
    #expect(setup.vault?.name == "Picked")
    #expect(setup.rejectedFolder == nil)
    #expect(!setup.vaultWasFound)
    #expect(setup.menuVaults.map(\.name) == ["Picked"])
    #expect(setup.canSave)
  }

  @Test("with no box ticked Turn on is disabled")
  func nothingTicked() async throws {
    let setup = await model(NoteAppsModel(store: store), try list([try folder("Work")]))
    setup.parts = NoteParts(summary: false, ownNotes: false, transcript: false)
    #expect(!setup.canSave)
    #expect(!setup.save())
    setup.parts.transcript = true
    #expect(setup.canSave)
  }

  @Test("a save that fails says so and changes nothing")
  func saveFailure() async throws {
    let noteApps = NoteAppsModel(store: store)
    #expect(noteApps.setup.appsOn.isEmpty)
    let setup = await model(noteApps, try list([try folder("Work")]))
    // A newer build wrote the file after our first read.
    let folder = directory.appending(path: "setup")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(#"{"formatVersion": 99}"#.utf8).write(to: folder.appending(path: "note-apps.json"))
    #expect(!setup.save())
    #expect(setup.saveFailed)
    #expect(noteApps.setup.appsOn.isEmpty)
  }

  /// A setup that is on, with a folder of its own and one client.
  private func existing(vault folder: URL, noteApps: NoteAppsModel) throws {
    let vault = try #require(ObsidianVault(at: folder))
    #expect(
      noteApps.save {
        $0[.obsidian] = .init(
          isOn: true, parts: NoteParts(summary: true, ownNotes: false, transcript: true),
          meetings: .folder("Notes/Calls", in: vault))
        $0.clients = [
          .init(name: "Acme", domains: ["acme.example"], place: .folder("Acme", in: vault))
        ]
      })
  }

  @Test("Change shows the saved values and keeps the folders when the vault stays")
  func changeKeepsValues() async throws {
    let work = try folder("Work")
    let other = try folder("Other")
    let noteApps = NoteAppsModel(store: store)
    try existing(vault: work, noteApps: noteApps)
    let before = noteApps.setup

    // Obsidian now lists another vault first; the saved one stays chosen.
    let setup = await model(noteApps, try list([other, work]))
    #expect(setup.isChange)
    #expect(setup.vault?.name == "Work")
    #expect(setup.parts == before[.obsidian]?.parts)
    setup.parts.ownNotes = true
    #expect(setup.save())
    #expect(noteApps.setup[.obsidian]?.meetings == before[.obsidian]?.meetings)
    #expect(noteApps.setup.clients == before.clients)
    #expect(noteApps.setup[.obsidian]?.parts.ownNotes == true)
  }

  @Test("a saved vault that is gone stays shown and is called gone until another one is picked")
  func missingVault() async throws {
    let work = try folder("Work")
    let other = try folder("Other")
    let noteApps = NoteAppsModel(store: store)
    try existing(vault: work, noteApps: noteApps)
    #expect(await !model(noteApps, try list([other, work])).vaultIsMissing)
    try FileManager.default.removeItem(at: work)

    let setup = await model(noteApps, try list([other]))
    #expect(setup.vault?.name == "Work")
    #expect(setup.vaultIsMissing)
    setup.select(setup.foundVaults[0])
    #expect(!setup.vaultIsMissing)
  }

  @Test("a vault whose disk does not answer hides no other vault and is never called gone")
  func diskWithoutAnswer() async throws {
    let slow = try folder("Slow")
    let work = try folder("Work")
    let disk = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { disk.signal() } }
    _ = try list([slow, work])
    let vaults = ObsidianVaults(
      listFile: directory.appending(path: "obsidian.json"), timeLimit: 0.2
    ) { folder in
      if folder.lastPathComponent == "Slow" { disk.wait() }
      return ObsidianVault(at: folder)
    }
    let picker = Picker()
    let noteApps = NoteAppsModel(store: store)

    let first = await model(noteApps, vaults, picker: picker)
    #expect(first.foundVaults.map(\.name) == ["Work"])
    #expect(first.vault?.name == "Work")
    picker.next = slow
    await first.chooseAnotherFolder()
    #expect(first.vault?.name == "Work")
    #expect(first.saveFailed)
    #expect(first.rejectedFolder == nil)

    try existing(vault: slow, noteApps: noteApps)
    let saved = await model(noteApps, vaults)
    #expect(saved.vault?.name == "Slow")
    #expect(!saved.vaultIsMissing)
    let before = noteApps.setup
    #expect(saved.save())
    #expect(noteApps.setup == before)
  }

  @Test("a vault that answers after the Mac asked the user joins the open sheet")
  func answerAfterTheMacAsked() async throws {
    let cloud = try folder("Cloud")
    let work = try folder("Work")
    let allowed = DispatchSemaphore(value: 0)
    defer { allowed.signal() }
    func vaults(_ folders: [URL]) throws -> ObsidianVaults {
      _ = try list(folders)
      return ObsidianVaults(
        listFile: directory.appending(path: "obsidian.json"), timeLimit: 0.2
      ) { folder in
        if folder.lastPathComponent == "Cloud" { allowed.wait() }
        return ObsidianVault(at: folder)
      }
    }
    let noteApps = NoteAppsModel(store: store)

    let only = await model(noteApps, try vaults([cloud]))
    #expect(only.vault == nil)
    #expect(!only.canSave)
    allowed.signal()
    await MeetingCoordinatorTests.eventually("the vault is shown") { only.vault != nil }
    #expect(only.vault?.name == "Cloud")
    #expect(only.vaultWasFound)
    #expect(only.canSave)

    let both = await model(noteApps, try vaults([cloud, work]))
    #expect(both.vault?.name == "Work")
    allowed.signal()
    await MeetingCoordinatorTests.eventually("the vault is offered") { both.hasOtherVaults }
    #expect(both.vault?.name == "Work")
    #expect(both.menuVaults.map(\.name) == ["Work", "Cloud"])
  }

  @Test("another vault takes the Meetings folder and the client folders with it")
  func changeVault() async throws {
    let work = try folder("Work")
    let other = try folder("Other")
    let noteApps = NoteAppsModel(store: store)
    try existing(vault: work, noteApps: noteApps)

    let setup = await model(noteApps, try list([work, other]))
    setup.select(setup.menuVaults[1])
    #expect(setup.save())
    let saved = try place(noteApps.setup)
    #expect(saved.path == "Other")
    #expect(saved.folder == "Notes/Calls")
    guard case .obsidian(let path, _, let folder) = noteApps.setup.clients[0].place else {
      Issue.record("the client left Obsidian")
      return
    }
    #expect(URL(filePath: path).lastPathComponent == "Other")
    #expect(folder == "Acme")
  }

  @Test("Turn off keeps the client rules and the folders, and turning on again uses them")
  func turnOff() async throws {
    let work = try folder("Work")
    let noteApps = NoteAppsModel(store: store)
    try existing(vault: work, noteApps: noteApps)
    let before = noteApps.setup

    let vaults = try list([work])
    #expect(await model(noteApps, vaults).turnOff())
    #expect(noteApps.setup.appsOn.isEmpty)
    #expect(noteApps.setup.clients == before.clients)
    #expect(noteApps.setup[.obsidian]?.meetings == before[.obsidian]?.meetings)

    let again = await model(noteApps, vaults)
    #expect(!again.isChange)
    #expect(again.save())
    #expect(noteApps.setup == before)
  }

  private func text(_ note: MeetingNote?) -> String {
    (note?.blocks ?? []).map { block in
      switch block {
      case .heading(_, let text), .paragraph(let text), .bullet(_, let text),
        .numbered(_, _, let text), .task(_, _, let text):
        switch text {
        case .markdown(let value), .plain(let value): value
        }
      }
    }.joined(separator: "\n")
  }

  @Test("the sample note follows each box")
  func sampleFollowsTheBoxes() async throws {
    let setup = await model(NoteAppsModel(store: store), try list([]))
    let base = text(setup.sample)
    #expect(base.contains("Decisions") && base.contains("Action items"))
    #expect(base.contains("Ask Sam about the renewal date."))
    #expect(!base.contains("We can start with 40 seats."))
    let tasks = (setup.sample?.blocks ?? []).filter { if case .task = $0 { true } else { false } }
    #expect(tasks.count == 2)

    setup.parts.summary = false
    #expect(!text(setup.sample).contains("Decisions"))
    #expect(text(setup.sample).contains("Ask Sam about the renewal date."))
    setup.parts.ownNotes = false
    #expect(setup.sample == nil)
    setup.parts.transcript = true
    #expect(text(setup.sample).contains("We can start with 40 seats."))
    #expect(!text(setup.sample).contains("Ask Sam about the renewal date."))
  }
}
