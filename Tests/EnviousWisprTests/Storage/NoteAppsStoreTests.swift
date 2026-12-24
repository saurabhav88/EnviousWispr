import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprStorage

/// #5652: when these fail, the user loses their notes apps setup or client folders, or the dev
/// and release builds change each other's setup.
@Suite("Notes apps setup file (#5652)", .tags(.productOutcome))
struct NoteAppsStoreTests {

  private func makeDirectory() -> URL {
    TestTemporaryDirectory.url
      .appendingPathComponent("NoteAppsStoreTests-\(UUID().uuidString)", isDirectory: true)
  }

  private func file(_ directory: URL) -> URL {
    directory.appendingPathComponent("note-apps.json")
  }

  private func setup(client: String = "Acme") -> NoteAppsSetup {
    var setup = NoteAppsSetup()
    setup[.notion] = .init(
      isOn: true, parts: NoteParts(), meetings: .notion(pageID: "p1", name: "Meetings"))
    setup.clients = [
      .init(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, name: client,
        domains: ["acme.example"], place: .notion(pageID: "p2", name: client),
        automaticSince: Date(timeIntervalSinceReferenceDate: 815_000_000.5))
    ]
    setup.everyoneElse = .init(
      app: .notion, automaticSince: Date(timeIntervalSinceReferenceDate: 815_000_001))
    return setup
  }

  private func mode(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
  }

  private func damagedCopies(_ directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix("note-apps.damaged-") }
  }

  @Test("nothing set up reads as absent and creates nothing")
  func absent() {
    let directory = makeDirectory()
    #expect(NoteAppsStore(directory: directory).load() == .absent)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("a saved setup loads again, in a 0700 folder and a 0600 file")
  func roundTripAndModes() throws {
    let directory = makeDirectory()
    let store = NoteAppsStore(directory: directory)
    try store.save(setup())
    #expect(store.load() == .loaded(setup()))
    #expect(try mode(directory) == 0o700)
    #expect(try mode(file(directory)) == 0o600)
  }

  @Test("a damaged setup is moved aside with its bytes kept, then a new one can be saved")
  func damagedMovedAside() throws {
    let directory = makeDirectory()
    let store = NoteAppsStore(directory: directory)
    try store.save(setup())
    let bytes = Data("{not json".utf8)
    try bytes.write(to: file(directory))

    #expect(store.load() == .damaged)
    #expect(!FileManager.default.fileExists(atPath: file(directory).path))
    let copies = try damagedCopies(directory)
    #expect(copies.count == 1)
    #expect(try copies.map { try Data(contentsOf: $0) } == [bytes])

    try store.save(setup())
    #expect(store.load() == .loaded(setup()))
    #expect(try damagedCopies(directory).count == 1)
  }

  @Test("saving over a damaged setup keeps its bytes, and a second damage keeps both")
  func saveKeepsDamaged() throws {
    let directory = makeDirectory()
    let store = NoteAppsStore(directory: directory)
    try store.save(setup())
    let first = Data("first".utf8)
    let second = Data(#"{"formatVersion": 1}"#.utf8)
    for bytes in [first, second] {
      try bytes.write(to: file(directory))
      try store.save(setup())
    }
    let kept = try damagedCopies(directory).map { try Data(contentsOf: $0) }
    #expect(Set(kept) == [first, second])
    #expect(store.load() == .loaded(setup()))
  }

  @Test("a newer setup is reported and never overwritten")
  func newerKept() throws {
    let directory = makeDirectory()
    let store = NoteAppsStore(directory: directory)
    try store.save(setup())
    let bytes = Data(#"{"formatVersion": 2, "apps": [], "more": true}"#.utf8)
    try bytes.write(to: file(directory))
    #expect(store.load() == .newerFormat)
    #expect(throws: NoteAppsStore.SaveError.newerFormat) {
      try store.save(setup())
    }
    #expect(try Data(contentsOf: file(directory)) == bytes)
    #expect(try damagedCopies(directory).isEmpty)
  }

  @Test("something unreadable at the path is left in place and not replaced")
  func unreadableKept() throws {
    let directory = makeDirectory()
    let store = NoteAppsStore(directory: directory)
    try FileManager.default.createDirectory(
      at: file(directory), withIntermediateDirectories: true)
    #expect(store.load() == .damaged)
    #expect(throws: NoteAppsStore.SaveError.existingUnreadable) {
      try store.save(setup())
    }
    var isDirectory: ObjCBool = false
    #expect(
      FileManager.default.fileExists(atPath: file(directory).path, isDirectory: &isDirectory))
    #expect(isDirectory.boolValue)
  }

  @Test("two bundle ids do not share a file")
  func bundleIDsAreSeparate() throws {
    let data = makeDirectory()
    let release = NoteAppsStore.directory(in: data, bundleID: "com.example.app")
    let dev = NoteAppsStore.directory(in: data, bundleID: "com.example.app.dev")
    #expect(release.path == data.path + "/NoteApps/com.example.app")
    #expect(dev.path == data.path + "/NoteApps/com.example.app.dev")
    try NoteAppsStore(directory: release).save(setup(client: "Release"))
    #expect(NoteAppsStore(directory: dev).load() == .absent)
    try NoteAppsStore(directory: dev).save(setup(client: "Dev"))
    #expect(NoteAppsStore(directory: release).load() == .loaded(setup(client: "Release")))
  }
}
