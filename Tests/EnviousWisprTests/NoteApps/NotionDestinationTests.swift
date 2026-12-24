import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When these fail, the user gets a note two times, a note that is not whole, a lost change, or
/// the wrong reason why nothing was sent.
@Suite("Meeting notes in Notion (#5652)", .tags(.productOutcome))
struct NotionDestinationTests {
  private static let parent = FakeNotion.id(1)
  private static let title = "Pricing review: Q3 [draft]"
  private static let body = """
    December 23, 2026

    People: Dana Lee, Sam Ortiz

    ## Decisions

    - Start with the team plan

    EnviousMeet 3F2A91C4
    """
  /// SHA-256 of `body`, worked out outside the app.
  private static let bodyHash = "e3b8e6f36ff5b7cf4ab956f0d8b249a60d37e2efc82a98327540af2a185e3274"
  private static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  private static let place = NotePlace.notion(pageID: parent, name: "Clients")

  private let attempt = PendingNote(
    id: UUID(uuidString: "3F2A91C4-0000-4000-8000-000000000001")!, phase: .writing, action: .create,
    byClick: true, place: place, parts: NoteParts(), title: title, sourceHash: "source",
    at: NotionRig.now)

  private func note(title: String = title, decision: String = "Start with the team plan")
    -> MeetingNote
  {
    MeetingNote(
      title: title, date: NotionRig.now,
      people: MeetingNote.People(
        heading: "People", names: ["Dana Lee", "Sam Ortiz"], wereInTheCall: true),
      blocks: [
        .heading(level: 2, .markdown("Decisions")), .bullet(depth: 0, .markdown(decision)),
      ])
  }

  private func receipt(_ written: WrittenNote) -> NoteReceipt {
    NoteReceipt(
      markerID: attempt.id, noteID: written.noteID, place: Self.place, title: written.title,
      parts: NoteParts(), sourceHash: "source", theirVersion: written.version,
      sentAt: NotionRig.now)
  }

  /// Signed in, with the page "Clients" to send to.
  private func rig() async throws -> NotionRig {
    let rig = try await NotionRig()
    rig.notion.add(1, "Clients")
    return rig
  }

  private func sent(_ rig: NotionRig) async throws -> NoteReceipt {
    receipt(try #require(await rig.destination.create(note(), attempt: attempt).writtenNote))
  }

  // MARK: - Create

  @Test(
    "a new note is one page with its title, text and marker, and the version is its text's hash")
  func create() async throws {
    let rig = try await rig()
    let written = try #require(
      await rig.destination.create(note(), attempt: attempt).writtenNote)

    let page = try #require(rig.notion.page(written.noteID))
    // The same escapes as in an update.
    #expect(page.title == #"Pricing review: Q3 \[draft\]"#)
    #expect(page.text == Self.body)
    #expect(page.parent == Self.parent)
    #expect(written.title == Self.title)
    #expect(written.version == Self.bodyHash)
    #expect(rig.notion.toolCalls == ["notion-create-pages", "notion-fetch"])

    #expect(await rig.destination.version(of: receipt(written)) == .version(Self.bodyHash))
    #expect(await rig.destination.find(attempt) == .found(written))
  }

  @Test("after a lost answer, the search finds the note, or proves that it is not there")
  func lostAnswer() async throws {
    let there = try await rig()
    there.notion.fail("notion-create-pages", .lost(.networkConnectionLost, didWork: true))
    #expect(await there.destination.create(note(), attempt: attempt) == .noAnswer)
    #expect(
      await there.destination.find(attempt)
        == .found(
          WrittenNote(noteID: FakeNotion.id(1_001), title: Self.title, version: Self.bodyHash)))

    let notThere = try await rig()
    notThere.notion.fail("notion-create-pages", .lost(.timedOut))
    #expect(await notThere.destination.create(note(), attempt: attempt) == .noAnswer)
    #expect(await notThere.destination.find(attempt) == .absent)
    #expect(notThere.notion.toolCalls == ["notion-create-pages", "notion-fetch"])
  }

  @Test("a page that we cannot read back whole is never called saved")
  func notWhole() async throws {
    let cut = try await rig()
    cut.notion.change { $0.cutReplies = true }
    #expect(await cut.destination.create(note(), attempt: attempt) == .noAnswer)

    let unread = try await rig()
    unread.notion.fail("notion-fetch", .status(500))
    #expect(await unread.destination.create(note(), attempt: attempt) == .noAnswer)

    let later = try await rig()
    later.notion.fail(
      "notion-create-pages",
      .body(#"{"id":4,"result":{"structuredContent":{"async_task":{"id":"1"}}}}"#))
    #expect(await later.destination.create(note(), attempt: attempt) == .noAnswer)
  }

  @Test(
    "a refused note keeps its reason",
    arguments: [
      (FakeNotion.Fault.lost(.notConnectedToInternet), NoteWrite.nothingWritten(.offline)),
      (.status(429, retryAfter: "60"), .nothingWritten(.serverUnavailable)),
      (.status(503), .noAnswer),
      (.status(403), .nothingWritten(.blockedByAdmin)),
      (.status(413), .nothingWritten(.tooLarge)),
      (.toolError(#"{"code":"restricted_resource"}"#), .nothingWritten(.placeReadOnly)),
      (.toolError(FakeNotion.notFound), .nothingWritten(.folderMissing)),
      (.toolError("something new"), .noAnswer),
    ])
  func refused(fault: FakeNotion.Fault, expected: NoteWrite) async throws {
    let rig = try await rig()
    rig.notion.fail("notion-create-pages", fault)
    #expect(await rig.destination.create(note(), attempt: attempt) == expected)
    #expect(rig.notion.children(of: Self.parent).isEmpty)
  }

  @Test("no sign-in, or a tool that is gone, is said before anything is sent")
  func cannotStart() async throws {
    let signedOut = try await rig()
    _ = try await signedOut.session.signOut()
    #expect(
      await signedOut.destination.create(note(), attempt: attempt)
        == .nothingWritten(.signInNeeded))
    #expect(await signedOut.destination.find(attempt) == .unknown(.signInNeeded))

    let old = try await rig()
    old.notion.change { $0.tools.removeAll { $0 == "notion-create-pages" } }
    #expect(
      await old.destination.create(note(), attempt: attempt) == .nothingWritten(.appChanged))
    #expect(signedOut.notion.toolCalls + old.notion.toolCalls == [])
  }

  // MARK: - Find

  @Test("a list that Notion cut proves nothing, and neither does a cut page with our title")
  func cutList() async throws {
    let rig = try await rig()
    rig.notion.edit(Self.parent) { $0.isCut = true }
    #expect(await rig.destination.find(attempt) == .unknown(.unclear))

    rig.notion.edit(Self.parent) { $0.isCut = false }
    rig.notion.add(2, Self.title, "a long page", under: Self.parent)
    rig.notion.edit(FakeNotion.id(2)) { $0.isCut = true }
    #expect(await rig.destination.find(attempt) == .unknown(.unclear))

    rig.notion.add(3, Self.title, Self.body, under: Self.parent)
    #expect(
      await rig.destination.find(attempt)
        == .found(WrittenNote(noteID: FakeNotion.id(3), title: Self.title, version: Self.bodyHash)))
  }

  @Test("a page with our title is ours only when it ends with our marker")
  func titleTaken() async throws {
    let rig = try await rig()
    rig.notion.add(2, Self.title, "My own page", under: Self.parent)
    rig.notion.add(3, Self.title, "Another meeting\n\nEnviousMeet 11111111", under: Self.parent)
    #expect(await rig.destination.find(attempt) == .absent)

    // Notion may write the title with its own escapes.
    rig.notion.add(4, #"Pricing review: Q3 \[draft\]"#, Self.body, under: Self.parent)
    #expect(
      await rig.destination.find(attempt)
        == .found(WrittenNote(noteID: FakeNotion.id(4), title: Self.title, version: Self.bodyHash)))
  }

  @Test("a note is found again when its title has the letters of an entity")
  func literalEntity() async throws {
    let rig = try await rig()
    var attempt = attempt
    attempt.title = "A &amp; B"
    let written = try #require(
      await rig.destination.create(note(), attempt: attempt).writtenNote)
    #expect(rig.notion.children(of: Self.parent).map(\.title) == [#"A \&amp; B"#])
    #expect(await rig.destination.find(attempt) == .found(written))
  }

  @Test("a marker that is not at the end, or is there two times, gives no answer")
  func unclearMarker() async throws {
    let edited = try await rig()
    edited.notion.add(2, Self.title, Self.body + "\n\nmy own line", under: Self.parent)
    #expect(await edited.destination.find(attempt) == .unknown(.unclear))

    let copied = try await rig()
    copied.notion.add(2, Self.title, Self.body, under: Self.parent)
    copied.notion.add(3, Self.title, Self.body, under: Self.parent)
    #expect(await copied.destination.find(attempt) == .unknown(.unclear))
  }

  @Test("a page to send to that is gone or in the trash is not an empty list")
  func missingParent() async throws {
    let rig = try await rig()
    rig.notion.edit(Self.parent) { $0.isInTrash = true }
    #expect(await rig.destination.find(attempt) == .unknown(.folderMissing))
    #expect(
      await rig.destination.create(note(), attempt: attempt) == .nothingWritten(.folderMissing))

    rig.notion.change { $0.pages = [] }
    #expect(await rig.destination.find(attempt) == .unknown(.folderMissing))
  }

  @Test("trouble while searching keeps its own reason")
  func findTrouble() async throws {
    let rig = try await rig()
    rig.notion.fail("notion-fetch", .lost(.notConnectedToInternet), .status(502))
    #expect(await rig.destination.find(attempt) == .unknown(.offline))
    #expect(await rig.destination.find(attempt) == .unknown(.serverUnavailable))
  }

  // MARK: - Version

  @Test("a change that the user made in Notion changes the version")
  func outsideEdit() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)

    rig.notion.edit(receipt.noteID) { $0.text += "\n\nmy own line" }
    let edited = await rig.destination.version(of: receipt)
    #expect(edited != .version(Self.bodyHash))
    #expect(edited != .missing)

    rig.notion.edit(receipt.noteID) { $0.text = "" }
    #expect(await rig.destination.version(of: receipt) == .version(Self.emptyHash))

    rig.notion.fail("notion-fetch", .lost(.notConnectedToInternet))
    #expect(await rig.destination.version(of: receipt) == .unknown(.offline))
    rig.notion.change { $0.cutReplies = true }
    #expect(await rig.destination.version(of: receipt) == .unknown(.unclear))
  }

  @Test("a page in the trash, or gone, is missing, and an update does not make a second one")
  func missingNote() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    func expectMissing() async {
      #expect(await rig.destination.version(of: receipt) == .missing)
      #expect(
        await rig.destination.update(receipt, with: note(), keepOldCopy: false)
          == .nothingWritten(.noteMissing))
    }

    rig.notion.edit(receipt.noteID) { $0.isInTrash = true }
    await expectMissing()
    rig.notion.change { $0.pages.removeLast() }
    await expectMissing()
    #expect(await rig.destination.remove(receipt) == .missing)
    #expect(rig.notion.children(of: Self.parent).isEmpty)
  }

  // MARK: - Update and remove

  @Test("an update puts the new text and title into the same page")
  func update() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    let new = note(title: "Pricing *final*", decision: "Wait")

    let written = try #require(
      await rig.destination.update(receipt, with: new, keepOldCopy: true).writtenNote)

    #expect(written.noteID == receipt.noteID)
    #expect(written.title == "Pricing *final*")
    let page = try #require(rig.notion.page(receipt.noteID))
    // Notion reads this title as Markdown.
    #expect(page.title == #"Pricing \*final\*"#)
    #expect(page.text.contains("- Wait"))
    #expect(page.text.hasSuffix("\n\nEnviousMeet 3F2A91C4"))
    #expect(await rig.destination.version(of: self.receipt(written)) == .version(written.version))
    #expect(rig.notion.children(of: Self.parent).count == 1)
  }

  @Test("a title that did not change is not sent, so the user's own title stays")
  func ownTitle() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.edit(receipt.noteID) { $0.title = "My title" }
    let written = await rig.destination.update(
      receipt, with: note(decision: "Wait"), keepOldCopy: false)
    #expect(written.writtenNote != nil)
    #expect(rig.notion.page(receipt.noteID)?.title == "My title")
  }

  @Test("an update that fails says so, and a title that Notion refused is sent again next time")
  func failedUpdate() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.fail(
      "notion-update-page", .lost(.notConnectedToInternet), .lost(.networkConnectionLost))
    for expected in [NoteWrite.nothingWritten(.offline), .noAnswer] {
      #expect(
        await rig.destination.update(receipt, with: note(), keepOldCopy: false) == expected)
    }

    #expect(rig.notion.page(receipt.noteID)?.text == Self.body)

    let new = note(title: "Pricing", decision: "Wait")
    rig.notion.fail("notion-update-page", .works, .toolError("something new"))
    let written = try #require(
      await rig.destination.update(receipt, with: new, keepOldCopy: false).writtenNote)
    #expect(written.title == Self.title)
    #expect(rig.notion.page(receipt.noteID)?.text.contains("- Wait") == true)
    _ = await rig.destination.update(self.receipt(written), with: new, keepOldCopy: false)
    #expect(rig.notion.page(receipt.noteID)?.title == "Pricing")
  }

  @Test("a change that Notion took but does not show whole is never called done")
  func unprovenChange() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    let new = note(decision: "Wait")
    rig.notion.fail("notion-fetch", .status(500))
    #expect(await rig.destination.update(receipt, with: new, keepOldCopy: false) == .noAnswer)
    #expect(rig.notion.page(receipt.noteID)?.text.contains("- Wait") == true)

    rig.notion.edit(receipt.noteID) { $0.isCut = true }
    #expect(await rig.destination.update(receipt, with: new, keepOldCopy: false) == .noAnswer)

    // The first reply names our page, so it shows that the second one is read too.
    for (listed, expected) in [
      (receipt.noteID, NoteRemoval.removed), (FakeNotion.id(2), .noAnswer),
    ] {
      let request = rig.notion.calls.filter { $0.name != "notifications/initialized" }.count + 1
      rig.notion.fail(
        "notion-delete-pages",
        .body(
          #"{"id":\#(request),"result":{"structuredContent":{"results":[{"id":"\#(listed)"}]}}}"#))
      #expect(await rig.destination.remove(receipt) == expected)
    }
  }

  @Test("a note that holds the user's own pages is not replaced")
  func notePlusPages() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.add(5, "My page", "mine", under: receipt.noteID)
    #expect(
      await rig.destination.update(receipt, with: note(decision: "Wait"), keepOldCopy: true)
        == .nothingWritten(.writeFailed))
    #expect(rig.notion.page(receipt.noteID)?.text == Self.body)
    #expect(rig.notion.page(FakeNotion.id(5))?.isInTrash == false)
  }

  @Test("remove moves the one page to Notion's trash")
  func remove() async throws {
    let rig = try await rig()
    rig.notion.add(2, "My page", "mine", under: Self.parent)
    let receipt = try await sent(rig)

    #expect(await rig.destination.remove(receipt) == .removed)
    #expect(rig.notion.page(receipt.noteID)?.isInTrash == true)
    #expect(rig.notion.page(FakeNotion.id(2))?.isInTrash == false)
    #expect(await rig.destination.version(of: receipt) == .missing)

    rig.notion.fail("notion-delete-pages", .status(403), .lost(.timedOut))
    #expect(await rig.destination.remove(receipt) == .notRemoved(.blockedByAdmin))
    #expect(await rig.destination.remove(receipt) == .noAnswer)
  }

  @Test("open leads to the page and asks Notion nothing")
  func opening() async throws {
    let rig = try await rig()
    let receipt = receipt(WrittenNote(noteID: FakeNotion.id(10), title: "", version: ""))
    #expect(
      await rig.destination.opening(receipt)
        == .open(
          URL(string: "https://app.notion.com/p/4403be21b3888138a09600000000000a")!, orShow: nil))
    #expect(rig.notion.calls.isEmpty)
  }

  // MARK: - Places

  @Test("the places are the chosen page and the pages under it, three levels deep, without notes")
  func places() async throws {
    let rig = try await rig()
    #expect(await rig.destination.places(near: Self.place) == .success([Self.place]))

    rig.notion.add(2, #"Acme \[US\] &amp; Co"#, under: Self.parent)
    rig.notion.add(3, "Beta", under: Self.parent)
    rig.notion.add(4, "Old", under: FakeNotion.id(3))
    rig.notion.add(5, "Gamma", under: FakeNotion.id(4))
    rig.notion.add(6, "Too deep", under: FakeNotion.id(5))
    // Notes, one of them with the name of its client and one with the user's own last line.
    rig.notion.add(7, "Beta", Self.body, under: FakeNotion.id(3))
    rig.notion.add(8, Self.title, Self.body + "\n\nmy own line", under: Self.parent)
    rig.notion.edit(Self.parent) { $0.text = #"Text such as \<page url="x">"# }
    #expect(
      await rig.destination.places(near: Self.place)
        == .success([
          Self.place, .notion(pageID: FakeNotion.id(2), name: "Acme [US] & Co"),
          .notion(pageID: FakeNotion.id(3), name: "Beta"),
          .notion(pageID: FakeNotion.id(4), name: "Old"),
          .notion(pageID: FakeNotion.id(5), name: "Gamma"),
        ]))

    rig.notion.edit(Self.parent) { $0.isInTrash = true }
    #expect(await rig.destination.places(near: Self.place) == .failure(.folderMissing))
  }

  @Test("what we could not read under the chosen page is left out, and Notion is not asked on")
  func placesCutShort() async throws {
    let away = try await rig()
    away.notion.add(2, "Acme", under: Self.parent)
    away.notion.add(3, "Beta", under: Self.parent)
    away.notion.add(4, "Old", under: FakeNotion.id(2))
    away.notion.fail("notion-fetch", .works, .works, .status(503))
    #expect(
      await away.destination.places(near: Self.place)
        == .success([
          Self.place, .notion(pageID: FakeNotion.id(2), name: "Acme"),
        ]))
    #expect(away.notion.toolCalls.count == 3)

    let many = try await rig()
    for number in 2...41 { many.notion.add(number, "Client \(number)", under: Self.parent) }
    many.notion.add(50, "Old", under: FakeNotion.id(2))
    #expect(try await many.destination.places(near: Self.place).get().count == 42)
    #expect(many.notion.toolCalls.count == 42)

    for number in 100..<250 { many.notion.add(number, "Client \(number)", under: Self.parent) }
    #expect(try await many.destination.places(near: Self.place).get().count == 151)
    #expect(many.notion.toolCalls.count == 42 + 151)
  }

  @Test("many notes are never shown, do not hide the pages under them, and are read only once")
  func placesBesideNotes() async throws {
    let rig = try await rig()
    for number in 100..<140 { rig.notion.add(number, "Acme", Self.body, under: Self.parent) }
    rig.notion.add(2, "Acme", under: Self.parent)
    rig.notion.add(3, "Old", under: FakeNotion.id(2))
    rig.notion.add(4, "Gamma", under: FakeNotion.id(3))
    for calls in [44, 48] {
      #expect(
        await rig.destination.places(near: Self.place)
          == .success([
            Self.place, .notion(pageID: FakeNotion.id(2), name: "Acme"),
            .notion(pageID: FakeNotion.id(3), name: "Old"),
            .notion(pageID: FakeNotion.id(4), name: "Gamma"),
          ]))
      #expect(rig.notion.toolCalls.count == calls)
    }
  }

  @Test("a client's page is made under the chosen page once")
  func makePlace() async throws {
    let rig = try await rig()
    let made = await rig.destination.makePlace(named: " Acme [US] ", beside: Self.place)
    #expect(made == .success(.notion(pageID: FakeNotion.id(1_001), name: "Acme [US]")))
    #expect(await rig.destination.makePlace(named: "ACME [us]", beside: Self.place) == made)
    #expect(rig.notion.children(of: Self.parent).map(\.title) == [#"Acme \[US\]"#])

    rig.notion.change { $0.cutReplies = true }
    #expect(
      await rig.destination.makePlace(named: "Beta", beside: Self.place) == .failure(.unclear))
    #expect(rig.notion.children(of: Self.parent).count == 1)
  }

  @Test("a note with the client's name is not taken for the client's page")
  func makePlaceBesideNote() async throws {
    let rig = try await rig()
    rig.notion.add(2, "Acme", Self.body, under: Self.parent)
    rig.notion.fail("notion-fetch", .works, .status(503))
    #expect(
      await rig.destination.makePlace(named: "Acme", beside: Self.place)
        == .failure(.serverUnavailable))
    #expect(rig.notion.children(of: Self.parent).count == 1)

    let made = await rig.destination.makePlace(named: "Acme", beside: Self.place)
    #expect(made == .success(.notion(pageID: FakeNotion.id(1_002), name: "Acme")))
    #expect(await rig.destination.makePlace(named: "Acme", beside: Self.place) == made)
  }
}

extension NoteWrite {
  fileprivate var writtenNote: WrittenNote? {
    if case .written(let note) = self { note } else { nil }
  }
}
