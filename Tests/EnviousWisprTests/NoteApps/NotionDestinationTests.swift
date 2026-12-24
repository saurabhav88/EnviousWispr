import EnviousWisprCore
import Foundation
import Testing
import os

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
  private static let place = page(1, "Clients")

  /// A page in the workspace of `NotionRig`'s sign-in.
  private static func page(_ number: Int, _ name: String) -> NotePlace {
    .notion(pageID: FakeNotion.id(number), name: name, workspaceID: "w")
  }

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

  @Test("a reply that does not look like a page means that Notion changed")
  func notAPage() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.change { $0.fetchText = "Something else" }
    #expect(await rig.destination.find(attempt) == .unknown(.appChanged))
    #expect(await rig.destination.version(of: receipt) == .unknown(.appChanged))
  }

  @Test("a list of child pages that cannot be read to its end proves nothing and adds no page")
  func unreadableList() async throws {
    let rig = try await rig()
    let broken = #"<page url="https://app.notion.com/p/4403be21b3888138a096000000000002">"#
    rig.notion.edit(Self.parent) { $0.text = broken }
    #expect(await rig.destination.find(attempt) == .unknown(.unclear))
    #expect(
      await rig.destination.makePlace(named: "Acme", beside: Self.place) == .failure(.unclear))
    #expect(rig.notion.toolCalls == ["notion-fetch", "notion-fetch"])
    #expect(await rig.destination.places(near: Self.place) == .failure(.unclear))

    // The same on a page under the chosen one, which would hide all that is under it.
    rig.notion.edit(Self.parent) { $0.text = "" }
    rig.notion.add(2, "Acme", broken, under: Self.parent)
    #expect(await rig.destination.places(near: Self.place) == .failure(.unclear))

    // On the last level that we show, nothing under the page is looked for.
    rig.notion.edit(FakeNotion.id(2)) { $0.text = "" }
    rig.notion.add(3, "Old", under: FakeNotion.id(2))
    rig.notion.add(4, "Gamma", broken, under: FakeNotion.id(3))
    #expect(
      await rig.destination.places(near: Self.place)
        == .success([
          Self.place, Self.page(2, "Acme"),
          Self.page(3, "Old"),
          Self.page(4, "Gamma"),
        ]))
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

  @Test(
    "when both titles changed, the user's own stays unless they chose to replace the note",
    arguments: ["My title", "Pricing review / Q3 [draft]", "✅ Pricing review: Q3 [draft]"])
  func bothTitlesChanged(own: String) async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.edit(receipt.noteID) { $0.title = own }
    let new = note(title: "Pricing", decision: "Wait")

    let kept = await rig.destination.update(receipt, with: new, keepOldCopy: false)
    #expect(kept.writtenNote != nil)
    #expect(rig.notion.page(receipt.noteID)?.title == own)
    #expect(rig.notion.page(receipt.noteID)?.text.contains("- Wait") == true)

    let replaced = await rig.destination.update(receipt, with: new, keepOldCopy: true)
    #expect(replaced.writtenNote != nil)
    #expect(rig.notion.page(receipt.noteID)?.title == "Pricing")
  }

  @Test("a new title goes through when Notion shows the old one, with or without its escapes")
  func newTitle() async throws {
    for shown in [Self.title, #"Pricing review: Q3 \[draft\]"#] {
      let rig = try await rig()
      let receipt = try await sent(rig)
      rig.notion.edit(receipt.noteID) { $0.title = shown }
      let written = await rig.destination.update(
        receipt, with: note(title: "Pricing"), keepOldCopy: false)
      #expect(written.writtenNote != nil)
      #expect(rig.notion.page(receipt.noteID)?.title == "Pricing")
    }
  }

  @Test("an update that fails says so and writes nothing more")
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

    // The title goes first. When it fails, the text is not sent.
    let calls = rig.notion.toolCalls.count
    rig.notion.fail("notion-update-page", .toolError("something new"))
    #expect(
      await rig.destination.update(
        receipt, with: note(title: "Pricing", decision: "Wait"), keepOldCopy: false) == .noAnswer)
    #expect(rig.notion.toolCalls.dropFirst(calls) == ["notion-fetch", "notion-update-page"])
    #expect(rig.notion.page(receipt.noteID)?.text == Self.body)
  }

  @Test("when the title worked and the text failed, the next update sends both again")
  func failedText() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    let new = note(title: "Pricing", decision: "Wait")
    rig.notion.fail("notion-update-page", .works, .lost(.notConnectedToInternet))
    #expect(
      await rig.destination.update(receipt, with: new, keepOldCopy: false)
        == .nothingWritten(.offline))
    #expect(rig.notion.page(receipt.noteID)?.title == "Pricing")
    #expect(rig.notion.page(receipt.noteID)?.text == Self.body)
    // The new title changes no version, so it is no conflict.
    #expect(await rig.destination.version(of: receipt) == .version(Self.bodyHash))

    let sentBefore = rig.notion.arguments.count
    let written = try #require(
      await rig.destination.update(receipt, with: new, keepOldCopy: false).writtenNote)
    #expect(written.title == "Pricing")
    let again = rig.notion.arguments.dropFirst(sentBefore)
    #expect(again.filter { $0.contains("update_properties") }.count == 1)
    #expect(again.filter { $0.contains("replace_content") }.count == 1)
    #expect(rig.notion.page(receipt.noteID)?.text.contains("- Wait") == true)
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

  @Test("a note that holds the user's own page or table is not replaced", arguments: [false, true])
  func notePlusPages(isDatabase: Bool) async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    rig.notion.add(5, "My page", "mine", under: receipt.noteID)
    rig.notion.edit(FakeNotion.id(5)) { $0.isDatabase = isDatabase }
    #expect(
      await rig.destination.update(receipt, with: note(decision: "Wait"), keepOldCopy: true)
        == .nothingWritten(.holdsPages))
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

  @Test(
    "signed in to another workspace, a note there is never called removed, and nothing is asked")
  func otherWorkspace() async throws {
    let rig = try await rig()
    let receipt = try await sent(rig)
    let asked = rig.notion.calls.count
    try await rig.session.signIn(
      clientID: "client-1",
      tokenReply: Data(
        NotionRig.tokens(2).replacing(#""workspace_id":"w""#, with: #""workspace_id":"v""#).utf8))

    let destination = rig.destination
    #expect(await destination.version(of: receipt) == .unknown(.otherWorkspace))
    #expect(await destination.remove(receipt) == .notRemoved(.otherWorkspace))
    #expect(
      await destination.update(receipt, with: note(), keepOldCopy: false)
        == .nothingWritten(.otherWorkspace))
    #expect(
      await destination.create(note(), attempt: attempt) == .nothingWritten(.otherWorkspace))
    #expect(await destination.find(attempt) == .unknown(.otherWorkspace))
    #expect(await destination.places(near: Self.place) == .failure(.otherWorkspace))
    #expect(
      await destination.makePlace(named: "Acme", beside: Self.place) == .failure(.otherWorkspace))
    #expect(rig.notion.calls.count == asked)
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
          Self.place, Self.page(2, "Acme [US] & Co"),
          Self.page(3, "Beta"),
          Self.page(4, "Old"),
          Self.page(5, "Gamma"),
        ]))

    rig.notion.edit(Self.parent) { $0.isInTrash = true }
    #expect(await rig.destination.places(near: Self.place) == .failure(.folderMissing))
  }

  @Test(
    "a page that cannot be read fails the look, never a shorter list",
    arguments: [
      (FakeNotion.Fault.status(403), NoteSendFailure.blockedByAdmin),
      (.toolError(#"{"code":"unauthorized"}"#), .signInNeeded),
      (.lost(.notConnectedToInternet), .offline),
      (.status(429, retryAfter: "60"), .serverUnavailable),
      (.toolError(#"{"error":{"code":"rate_limited"}}"#), .serverUnavailable),
      (.status(503), .serverUnavailable),
    ])
  func placesUnreadable(fault: FakeNotion.Fault, reason: NoteSendFailure) async throws {
    let rig = try await rig()
    rig.notion.add(2, "Acme", under: Self.parent)
    rig.notion.add(3, "Beta", under: Self.parent)
    rig.notion.fail("notion-fetch", .works, .works, fault)
    #expect(await rig.destination.places(near: Self.place) == .failure(reason))
    #expect(rig.notion.toolCalls.count == 3)
  }

  @Test("our own limit of time or of reads ends the look with what was read")
  func placesCutShort() async throws {
    let reached = AsyncGate()
    let end = AsyncGate()
    let fetches = OSAllocatedUnfairLock(initialState: 0)
    let slow = try await NotionRig(
      FakeNotion { name in
        guard name == "notion-fetch" else { return }
        let count = fetches.withLock { count in
          count += 1
          return count
        }
        guard count == 3 else { return }
        await reached.open()
        await end.wait()
      }, limit: { NotionTimeLimit(signal: { await reached.wait() }) })
    slow.notion.add(1, "Clients")
    slow.notion.add(2, "Acme", under: Self.parent)
    slow.notion.add(3, "Beta", under: Self.parent)
    #expect(
      await slow.destination.places(near: Self.place)
        == .success([Self.place, Self.page(2, "Acme")]))
    await end.open()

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
            Self.place, Self.page(2, "Acme"),
            Self.page(3, "Old"),
            Self.page(4, "Gamma"),
          ]))
      #expect(rig.notion.toolCalls.count == calls)
    }
  }

  @Test("a client's page is made under the chosen page once")
  func makePlace() async throws {
    let rig = try await rig()
    let made = await rig.destination.makePlace(named: " Acme [US] ", beside: Self.place)
    #expect(made == .success(Self.page(1_001, "Acme [US]")))
    #expect(await rig.destination.makePlace(named: "ACME [us]", beside: Self.place) == made)
    #expect(rig.notion.children(of: Self.parent).map(\.title) == [#"Acme \[US\]"#])

    rig.notion.change { $0.cutReplies = true }
    #expect(
      await rig.destination.makePlace(named: "Beta", beside: Self.place) == .failure(.unclear))
    #expect(rig.notion.children(of: Self.parent).count == 1)
  }

  @Test("a client's page whose title Notion stored with visible backslashes is still found")
  func makePlaceEscapedTitle() async throws {
    let rig = try await rig()
    // Notion's Markdown for the stored title `Acme \[US\]`.
    rig.notion.add(2, #"Acme \\\[US\\\]"#, under: Self.parent)
    #expect(
      await rig.destination.makePlace(named: "acme [US]", beside: Self.place)
        == .success(Self.page(2, #"Acme \[US\]"#)))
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
    #expect(made == .success(Self.page(1_002, "Acme")))
    #expect(await rig.destination.makePlace(named: "Acme", beside: Self.place) == made)
  }
}

extension NoteWrite {
  fileprivate var writtenNote: WrittenNote? {
    if case .written(let note) = self { note } else { nil }
  }
}
