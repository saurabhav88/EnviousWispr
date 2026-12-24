import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprNoteApps

@Suite("Meeting notes in Apple Notes (#5652)", .tags(.productOutcome))
struct AppleNotesDestinationTests {
  private let notes = FakeNotes()
  private var destination: AppleNotesDestination { AppleNotesDestination(events: notes) }
  private let attempt = PendingNote(
    phase: .writing, action: .create, byClick: true,
    place: .appleNotes(accountID: "a", folderID: "meetings", name: "Meetings", account: "iCloud"),
    parts: NoteParts(), title: "Pricing", sourceHash: "h",
    at: Date(timeIntervalSince1970: 0))

  private func note(_ text: String = "Body") -> MeetingNote {
    MeetingNote(
      title: "Pricing", date: Date(timeIntervalSince1970: 0), people: nil,
      blocks: [.paragraph(.plain(text))])
  }

  private func sent() async throws -> (WrittenNote, NoteReceipt) {
    guard case .written(let written) = await destination.create(note(), attempt: attempt) else {
      throw NoteSendFailure.writeFailed
    }
    let receipt = NoteReceipt(
      markerID: attempt.id, noteID: written.noteID, place: attempt.place, title: written.title,
      parts: attempt.parts, sourceHash: "h", theirVersion: written.version,
      sentAt: Date(timeIntervalSince1970: 0))
    return (written, receipt)
  }

  @Test("a new note has the version that Notes returns, and an outside edit changes it")
  func createAndOutsideEdit() async throws {
    let (written, receipt) = try await sent()

    #expect(written.noteID == "note 1")
    #expect(written.title == "Pricing")
    #expect(await destination.version(of: receipt) == .version(written.version))
    notes.edit("note 1") { $0.body += "typed in Notes" }
    let edited = await destination.version(of: receipt)
    #expect(edited != .version(written.version))
  }

  @Test("a lost answer is found by the marker, and a search never proves absence")
  func lostAnswer() async throws {
    notes.loseAnswers(true)
    #expect(await destination.create(note(), attempt: attempt) == .noAnswer)
    notes.loseAnswers(false)

    guard case .found(let found) = await destination.find(attempt) else {
      Issue.record("not found")
      return
    }
    #expect(found.noteID == "note 1")
    notes.edit("note 1") { $0.folderID = "elsewhere" }
    #expect(await destination.find(attempt) == .unknown(.unclear))
  }

  @Test("a change or a removal whose answer is lost is unanswered")
  func lostAnswerOnUpdateAndRemove() async throws {
    let (_, receipt) = try await sent()
    notes.loseAnswers(true)

    #expect(
      await destination.update(receipt, with: note("New"), keepOldCopy: false) == .noAnswer)
    #expect(await destination.remove(receipt) == .noAnswer)
  }

  @Test("a search does not take one of two notes with the same marker")
  func twoWithTheMarker() async throws {
    _ = try await sent()
    _ = try await sent()

    #expect(notes.count == 2)
    #expect(await destination.find(attempt) == .unknown(.unclear))
  }

  @Test("a search does not take a note that is in Recently Deleted")
  func foundOnlyDeleted() async throws {
    _ = try await sent()
    notes.edit("note 1") { $0.deleted = true }

    #expect(await destination.find(attempt) == .unknown(.unclear))
  }

  @Test("a change of the date alone gives a new version")
  func dateOnlyChange() async throws {
    let (written, receipt) = try await sent()
    notes.edit("note 1") { $0.modified = Date(timeIntervalSince1970: 60) }

    let later = await destination.version(of: receipt)

    guard case .version(let version) = later else {
      Issue.record("\(later)")
      return
    }
    #expect(version != written.version)
  }

  @Test("an update keeps the id, also for a note that was moved")
  func updateMoved() async throws {
    let (written, receipt) = try await sent()
    notes.edit("note 1") { $0.folderID = "elsewhere" }

    let result = await destination.update(receipt, with: note("New"), keepOldCopy: false)

    guard case .written(let updated) = result else {
      Issue.record("\(result)")
      return
    }
    #expect(updated.noteID == written.noteID)
    #expect(updated.version != written.version)
    #expect(notes.note("note 1")?.body.contains("New") == true)
    #expect(notes.note("note 1")?.folderID == "elsewhere")
    #expect(notes.count == 1)
  }

  @Test(
    "a note in Recently Deleted is never written to, erased or made again",
    arguments: [AppleNotesInRecentlyDeleted.yes, .cannotTell])
  func recentlyDeleted(answer: AppleNotesInRecentlyDeleted) async throws {
    let (written, receipt) = try await sent()
    notes.edit("note 1") {
      $0.deleted = true
      $0.binAnswer = answer
    }
    let known = answer == .yes

    #expect(await destination.find(attempt) == .unknown(.unclear))
    #expect(
      await destination.version(of: receipt) == (known ? .missing : .version(written.version)))
    #expect(await destination.opening(receipt) == (known ? .missing : .shown))
    // When we cannot tell, Notes itself refuses the write.
    #expect(
      await destination.update(receipt, with: note("New"), keepOldCopy: false)
        == .nothingWritten(.noteMissing))
    #expect(
      await destination.remove(receipt) == (known ? .missing : .notRemoved(.appChanged)))
    #expect(notes.note("note 1")?.body.contains("New") == false)
    #expect(notes.count == 1)

    // The fake does erase on a second delete, so the count above can fail.
    _ = await notes.delete(noteID: "note 1")
    #expect(notes.count == 0)
  }

  @Test("remove deletes the note once, and then it is missing")
  func remove() async throws {
    let (_, receipt) = try await sent()

    #expect(await destination.remove(receipt) == .removed)
    #expect(await destination.remove(receipt) == .missing)
  }

  @Test("a note that Notes no longer has is missing")
  func erased() async throws {
    let (_, receipt) = try await sent()
    notes.erase("note 1")

    #expect(await destination.version(of: receipt) == .missing)
    #expect(
      await destination.update(receipt, with: note("New"), keepOldCopy: false)
        == .nothingWritten(.noteMissing))
    #expect(await destination.remove(receipt) == .missing)
    #expect(await destination.opening(receipt) == .missing)
    #expect(notes.count == 0)
  }

  @Test("a new note that cannot be read back is unanswered, and is made once")
  func readBackFails() async {
    notes.failReads(true)

    #expect(await destination.create(note(), attempt: attempt) == .noAnswer)
    #expect(notes.count == 1)
  }

  @Test(
    "a note with the user's picture or file in it is not changed",
    arguments: [(1, ""), (0, "<img src=\"data:\">"), (2, "<table><tr><td>a</td></tr></table>")])
  func holdsFiles(items: Int, html: String) async throws {
    let (_, receipt) = try await sent()
    notes.edit("note 1") {
      $0.embeddedItems = items
      $0.body += html
    }
    let before = notes.note("note 1")?.body

    #expect(
      await destination.update(receipt, with: note("New"), keepOldCopy: true)
        == .nothingWritten(.holdsFiles))
    #expect(notes.note("note 1")?.body == before)
  }

  @Test("a table that the user typed is replaced, as the user's other text is")
  func tableIsText() async throws {
    let (_, receipt) = try await sent()
    notes.edit("note 1") {
      $0.embeddedItems = 1
      $0.body += "<table><tr><td>a</td></tr></table>"
    }

    guard case .written = await destination.update(receipt, with: note("New"), keepOldCopy: true)
    else {
      Issue.record("not written")
      return
    }
    #expect(notes.note("note 1")?.body.contains("<table") == false)
  }

  @Test("a locked note is not changed or removed, and can still be shown")
  func locked() async throws {
    let (_, receipt) = try await sent()
    notes.edit("note 1") { $0.locked = true }
    let before = notes.note("note 1")?.body

    #expect(await destination.version(of: receipt) == .unknown(.noteLocked))
    #expect(
      await destination.update(receipt, with: note("New"), keepOldCopy: false)
        == .nothingWritten(.noteLocked))
    #expect(await destination.remove(receipt) == .notRemoved(.noteLocked))
    #expect(await destination.opening(receipt) == .shown)
    #expect(notes.note("note 1")?.body == before)
    #expect(notes.note("note 1")?.deleted == false)
  }

  @Test("a refused permission is named, and nothing is written")
  func permissionRefused() async throws {
    let (_, receipt) = try await sent()
    notes.refuseAll(-1743)

    #expect(
      await destination.create(note(), attempt: attempt) == .nothingWritten(.permissionRefused))
    #expect(await destination.find(attempt) == .unknown(.permissionRefused))
    #expect(await destination.version(of: receipt) == .unknown(.permissionRefused))
    #expect(await destination.remove(receipt) == .notRemoved(.permissionRefused))
    #expect(notes.count == 1)
  }

  @Test("only a folder name that two accounts have says which account, and only in a list")
  func sameNameInTwoAccounts() async {
    notes.setAccounts([
      AppleNotesAccount(
        id: "a", name: "iCloud",
        folders: [
          AppleNotesFolder(id: "a1", name: "Meetings"),
          AppleNotesFolder(id: "a2", name: "Ideas", isRecentlyDeleted: .cannotTell),
        ]),
      AppleNotesAccount(
        id: "b", name: "Work", folders: [AppleNotesFolder(id: "b1", name: "Meetings")]),
    ])
    let beside = NotePlace.appleNotes(
      accountID: "b", folderID: "b1", name: "Meetings", account: "Work")
    let places = [
      NotePlace.appleNotes(accountID: "a", folderID: "a1", name: "Meetings", account: "iCloud"),
      .appleNotes(accountID: "a", folderID: "a2", name: "Ideas", account: "iCloud"),
      beside,
    ]

    #expect(await destination.places(near: beside) == .success(places))
    #expect(
      places.map { $0.displayName(among: places) }
        == ["Meetings (iCloud)", "Ideas", "Meetings (Work)"])
    #expect(beside.displayName == "Meetings")
    #expect(await destination.makePlace(named: "Meetings", beside: beside) == .success(beside))
  }

  @Test("a folder with the same name is used again, and Recently Deleted is not offered")
  func places() async throws {
    let meetings = NotePlace.appleNotes(
      accountID: "a", folderID: "meetings", name: "Meetings", account: "iCloud")

    #expect(await destination.places(near: meetings) == .success([meetings]))
    #expect(
      await destination.makePlace(named: "meetings", beside: meetings) == .success(meetings))
    #expect(
      await destination.makePlace(named: "Acme", beside: meetings)
        == .success(
          .appleNotes(accountID: "a", folderID: "made Acme", name: "Acme", account: "iCloud")))
  }

  @Test("a folder with a new name or account name is the same place, another folder is not")
  func samePlace() {
    func place(_ folder: String, _ name: String, _ account: String?) -> NotePlace {
      .appleNotes(accountID: "a", folderID: folder, name: name, account: account)
    }
    let saved = place("a1", "Meetings", nil)
    #expect(saved.isSamePlace(as: place("a1", "Calls", "iCloud")))
    #expect(!saved.isSamePlace(as: place("a2", "Meetings", nil)))
    #expect(!saved.isSamePlace(as: .notion(pageID: "a1", name: "Meetings")))
  }

  @Test("a note cannot come back only in an account without Recently Deleted")
  func removesForGood() async throws {
    let (_, receipt) = try await sent()
    func answer(_ last: AppleNotesFolder?) async -> Bool {
      notes.setAccounts([
        AppleNotesAccount(
          id: "a", name: "On My Mac",
          folders: [AppleNotesFolder(id: "meetings", name: "Meetings")] + (last.map { [$0] } ?? []))
      ])
      return await destination.removesForGood(receipt)
    }
    #expect(await answer(nil))
    #expect(
      await answer(.init(id: "bin", name: "Recently Deleted", isRecentlyDeleted: .yes)) == false)
    #expect(await answer(.init(id: "x", name: "X", isRecentlyDeleted: .cannotTell)) == false)
    notes.refuseAll(-1743)
    #expect(await destination.removesForGood(receipt) == false)
  }
}

private final class FakeNotes: AppleNotesEvents {
  struct Note {
    var folderID: String
    var body: String
    var modified = Date(timeIntervalSince1970: 0)
    var deleted = false
    var binAnswer = AppleNotesInRecentlyDeleted.yes
    var locked = false
    var embeddedItems = 0
  }

  private struct State {
    var notes: [String: Note] = [:]
    var lost = false
    var readsFail = false
    var refusal: Int?
    var accounts = [
      AppleNotesAccount(
        id: "a", name: "iCloud",
        folders: [
          AppleNotesFolder(id: "meetings", name: "Meetings"),
          AppleNotesFolder(id: "bin", name: "Recently Deleted", isRecentlyDeleted: .yes),
        ])
    ]
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  var count: Int { state.withLock { $0.notes.count } }
  func note(_ id: String) -> Note? { state.withLock { $0.notes[id] } }
  func edit(_ id: String, _ change: @Sendable (inout Note) -> Void) {
    state.withLock {
      if var note = $0.notes[id] {
        change(&note)
        $0.notes[id] = note
      }
    }
  }
  func loseAnswers(_ lost: Bool) { state.withLock { $0.lost = lost } }
  func erase(_ id: String) { state.withLock { $0.notes[id] = nil } }
  func failReads(_ fail: Bool) { state.withLock { $0.readsFail = fail } }
  func refuseAll(_ code: Int) { state.withLock { $0.refusal = code } }
  func setAccounts(_ accounts: [AppleNotesAccount]) { state.withLock { $0.accounts = accounts } }

  private func answer<Value: Sendable>(_ value: Value) -> AppleNotesAnswer<Value> {
    if let code = state.withLock({ $0.refusal }) { return .refused(code: code) }
    return .answered(value)
  }

  /// A write whose answer is lost has still taken effect.
  private func answerToWrite() -> AppleNotesAnswer<Void> {
    state.withLock { $0.lost } ? .noAnswer : answer(())
  }

  func accounts() async -> AppleNotesAnswer<[AppleNotesAccount]> {
    answer(state.withLock { $0.accounts })
  }

  func makeFolder(named name: String, accountID: String) async -> AppleNotesAnswer<String> {
    answer("made \(name)")
  }

  func createNote(folderID: String, body: String) async -> AppleNotesAnswer<String> {
    if let code = state.withLock({ $0.refusal }) { return .refused(code: code) }
    return state.withLock {
      let id = "note \($0.notes.count + 1)"
      $0.notes[id] = Note(folderID: folderID, body: body)
      return $0.lost ? .noAnswer : .answered(id)
    }
  }

  func state(noteID: String) async -> AppleNotesAnswer<AppleNotesState> {
    if self.state.withLock({ $0.readsFail }) { return .noAnswer }
    guard let note = note(noteID) else { return .refused(code: -1728) }
    return answer(
      AppleNotesState(
        body: note.locked ? "" : note.body, modified: note.modified,
        isInRecentlyDeleted: note.deleted ? note.binAnswer : .no, isLocked: note.locked))
  }

  func embeddedItems(noteID: String) async -> AppleNotesAnswer<Int> {
    answer(note(noteID)?.embeddedItems ?? 0)
  }

  func setBody(noteID: String, body: String) async -> AppleNotesAnswer<Void> {
    if note(noteID)?.deleted == true { return .refused(code: -10000) }
    edit(noteID) { $0.body = body }
    return answerToWrite()
  }

  func delete(noteID: String) async -> AppleNotesAnswer<Void> {
    if let code = state.withLock({ $0.refusal }) { return .refused(code: code) }
    // Deleting a note that is in Recently Deleted erases it for good.
    if note(noteID)?.deleted == true {
      erase(noteID)
    } else {
      edit(noteID) { $0.deleted = true }
    }
    return answerToWrite()
  }

  func show(noteID: String) async -> AppleNotesAnswer<Void> { answer(()) }

  func notes(
    inFolder folderID: String, endingWith line: String
  ) async -> AppleNotesAnswer<[String]> {
    answer(
      state.withLock {
        $0.notes.filter {
          $0.value.folderID == folderID && $0.value.body.hasSuffix("\(line)</div>")
        }.keys.sorted()
      })
  }
}
