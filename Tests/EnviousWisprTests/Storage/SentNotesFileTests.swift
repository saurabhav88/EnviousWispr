import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprStorage

/// #5652: when these fail, the saved record of sent notes changes its file shape, loses another
/// app's note, overwrites a file it cannot read, or recreates a deleted meeting.
@Suite("Sent notes file (#5652)", .tags(.driftGuard))
struct SentNotesFileTests {

  private func makeStore() -> MeetingStore {
    MeetingStore(
      root: TestTemporaryDirectory.url
        .appendingPathComponent("SentNotesFileTests-\(UUID().uuidString)", isDirectory: true))
  }

  private func makeMeeting(_ store: MeetingStore) throws -> MeetingRecord {
    let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try store.create(record)
    return record
  }

  private let pendingID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
  private let markerID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
  private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: seconds)
  }

  /// Written by hand: the oracle for the key names on disk.
  private let fullJSON = """
    {"formatVersion": 1, "notes": {"obsidian": {
      "pending": {"id": "11111111-2222-3333-4444-555555555555", "phase": "writing",
        "action": "update", "byClick": true,
        "place": {"obsidian": {"vaultPath": "/v", "bookmark": "AQID", "folder": "Clients/Acme"}},
        "parts": {"summary": true, "ownNotes": false, "transcript": true},
        "title": "Planned", "sourceHash": "h1", "at": 100.5},
      "receipt": {"markerID": "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", "noteID": "a/b.md",
        "place": {"notion": {"pageID": "p1", "name": "Acme"}},
        "title": "Sent", "parts": {"summary": false, "ownNotes": true, "transcript": false},
        "sourceHash": "h2", "theirVersion": "v1", "sentAt": 200},
      "stoppedAt": 300,
      "problem": {"reason": "noteMissing", "at": 400}
    }}}
    """

  private var fullNote: SentNote {
    SentNote(
      pending: PendingNote(
        id: pendingID, phase: .writing, action: .update, byClick: true,
        place: .obsidian(vaultPath: "/v", bookmark: Data([1, 2, 3]), folder: "Clients/Acme"),
        parts: NoteParts(summary: true, ownNotes: false, transcript: true), title: "Planned",
        sourceHash: "h1", at: date(100.5)),
      receipt: NoteReceipt(
        markerID: markerID, noteID: "a/b.md", place: .notion(pageID: "p1", name: "Acme"),
        title: "Sent", parts: NoteParts(summary: false, ownNotes: true, transcript: false),
        sourceHash: "h2", theirVersion: "v1", sentAt: date(200)),
      stoppedAt: date(300), problem: NoteProblem(reason: .noteMissing, at: date(400)))
  }

  private var otherNote: SentNote {
    SentNote(stoppedAt: date(500))
  }

  private func object(_ data: Data) throws -> NSDictionary {
    try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
  }

  private func bytes(_ store: MeetingStore, _ id: UUID) throws -> Data {
    try Data(contentsOf: store.sentNotesURL(for: id))
  }

  @Test("a hand-written record reads into every field, and saving writes the same keys")
  func roundTrip() throws {
    let store = makeStore()
    let record = try makeMeeting(store)
    try Data(fullJSON.utf8).write(to: store.sentNotesURL(for: record.id))
    guard case .loaded(let loaded) = store.loadSentNotes(meeting: record.id) else {
      Issue.record("record did not load")
      return
    }
    #expect(loaded.formatVersion == 1)
    #expect(loaded[.obsidian] == fullNote)

    try FileManager.default.removeItem(at: store.sentNotesURL(for: record.id))
    try store.saveSentNote(fullNote, for: .obsidian, meeting: record.id)
    #expect(try object(bytes(store, record.id)) == object(Data(fullJSON.utf8)))
  }

  @Test("saving one app keeps the other; clearing the last leaves an empty record")
  func perAppEntries() throws {
    let store = makeStore()
    let record = try makeMeeting(store)
    try store.saveSentNote(fullNote, for: .obsidian, meeting: record.id)
    try store.saveSentNote(otherNote, for: .notion, meeting: record.id)
    guard case .loaded(let both) = store.loadSentNotes(meeting: record.id) else {
      Issue.record("record did not load")
      return
    }
    #expect(both[.obsidian] == fullNote)
    #expect(both[.notion] == otherNote)

    try store.saveSentNote(nil, for: .obsidian, meeting: record.id)
    guard case .loaded(let one) = store.loadSentNotes(meeting: record.id) else {
      Issue.record("record did not load")
      return
    }
    #expect(one[.obsidian] == nil)
    #expect(one[.notion] == otherNote)

    try store.saveSentNote(nil, for: .notion, meeting: record.id)
    #expect(store.loadSentNotes(meeting: record.id) == .loaded(SentNotes()))
    #expect(FileManager.default.fileExists(atPath: store.sentNotesURL(for: record.id).path))
  }

  @Test("no file reads as absent and nothing is written")
  func absentWritesNothing() throws {
    let store = makeStore()
    let record = try makeMeeting(store)
    #expect(store.loadSentNotes(meeting: record.id) == .absent)
    #expect(!FileManager.default.fileExists(atPath: store.sentNotesURL(for: record.id).path))
  }

  @Test("a damaged or newer record is reported and never overwritten")
  func refusesExistingFile() throws {
    let store = makeStore()
    let damaged = try makeMeeting(store)
    let damagedBytes = Data("{not json".utf8)
    try damagedBytes.write(to: store.sentNotesURL(for: damaged.id))
    #expect(store.loadSentNotes(meeting: damaged.id) == .unreadable)
    #expect(throws: MeetingStore.SentNotesError.existingUnreadable) {
      try store.saveSentNote(otherNote, for: .notion, meeting: damaged.id)
    }
    #expect(try bytes(store, damaged.id) == damagedBytes)

    let newer = try makeMeeting(store)
    let newerBytes = Data(#"{"formatVersion": 2, "notes": [], "more": true}"#.utf8)
    try newerBytes.write(to: store.sentNotesURL(for: newer.id))
    #expect(store.loadSentNotes(meeting: newer.id) == .newerFormat)
    #expect(throws: MeetingStore.SentNotesError.existingNewerFormat) {
      try store.saveSentNote(otherNote, for: .notion, meeting: newer.id)
    }
    #expect(try bytes(store, newer.id) == newerBytes)
  }

  @Test("a deleted, damaged, deleting or newer meeting refuses the save")
  func refusesMeeting() throws {
    let store = makeStore()

    let deleted = try makeMeeting(store)
    try store.deleteFolder(meeting: deleted.id)
    #expect(throws: MeetingStore.SentNotesError.meetingMissing) {
      try store.saveSentNote(otherNote, for: .notion, meeting: deleted.id)
    }
    #expect(!FileManager.default.fileExists(atPath: store.folder(for: deleted.id).path))

    let unreadable = try makeMeeting(store)
    try store.saveSentNote(otherNote, for: .notion, meeting: unreadable.id)
    let before = try bytes(store, unreadable.id)
    try Data("not json".utf8).write(to: store.recordURL(for: unreadable.id))
    #expect(throws: MeetingStore.SentNotesError.meetingMissing) {
      try store.saveSentNote(fullNote, for: .obsidian, meeting: unreadable.id)
    }
    #expect(try bytes(store, unreadable.id) == before)

    var deleting = try makeMeeting(store)
    try store.saveSentNote(otherNote, for: .notion, meeting: deleting.id)
    let deletingBefore = try bytes(store, deleting.id)
    deleting.deletionRequested = true
    try store.save(deleting)
    #expect(throws: MeetingStore.SentNotesError.meetingDeleting) {
      try store.saveSentNote(nil, for: .notion, meeting: deleting.id)
    }
    #expect(try bytes(store, deleting.id) == deletingBefore)

    let future = try makeMeeting(store)
    try store.saveSentNote(otherNote, for: .notion, meeting: future.id)
    let futureBefore = try bytes(store, future.id)
    let header = """
      {"formatVersion": \(MeetingRecord.currentFormatVersion + 1), "id": "\(future.id.uuidString)", "createdAt": "2027-01-01T10:00:00Z"}
      """
    try Data(header.utf8).write(to: store.recordURL(for: future.id))
    #expect(throws: MeetingStore.SentNotesError.newerFormat) {
      try store.saveSentNote(nil, for: .notion, meeting: future.id)
    }
    #expect(try bytes(store, future.id) == futureBefore)
  }

  @Test("sent-notes.json is private (0600), also after a replace")
  func permissions() throws {
    let store = makeStore()
    let record = try makeMeeting(store)
    for note in [otherNote, fullNote] {
      try store.saveSentNote(note, for: .notion, meeting: record.id)
      let mode =
        try FileManager.default.attributesOfItem(
          atPath: store.sentNotesURL(for: record.id).path)[.posixPermissions] as? Int
      #expect(mode == 0o600)
    }
  }
}
