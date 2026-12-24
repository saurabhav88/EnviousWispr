import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

@Suite("Meeting notes in an Obsidian vault (#5652)", .tags(.productOutcome))
struct ObsidianDestinationTests {

  // MARK: - Writing

  @Test("a new note is one file in the folder, and its version is the file's hash")
  func create() async throws {
    let vault = try Vault()
    let attempt = vault.attempt(folder: "Clients", id: Vault.fixedID)

    let written = try #require(await vault.destination.create(vault.note(), attempt: attempt).note)

    #expect(written.noteID == "Clients/Pricing review.md")
    #expect(written.title == "Pricing review")
    #expect(vault.text("Clients/Pricing review.md") == vault.expectedText("Body", id: attempt.id))
    #expect(vault.files("Clients") == ["Pricing review.md"])
    #expect(written.version == Vault.bodyHash)
    #expect(
      await vault.destination.version(of: vault.receipt(attempt, written))
        == .version(Vault.bodyHash))
  }

  @Test("with the real note text, our own note is written, found and read as unchanged")
  func realText() async throws {
    let vault = try Vault()
    let destination = ObsidianDestination()
    let note = MeetingNote(
      title: "Pricing: #1 [draft]", date: Date(timeIntervalSince1970: 1_798_000_000),
      people: MeetingNote.People(heading: "People", names: ["Dana Li"], wereInTheCall: true),
      blocks: [.task(depth: 0, done: false, .plain("Send the quote"))])
    let attempt = vault.attempt(folder: "Clients")

    let written = try #require(await destination.create(note, attempt: attempt).note)

    #expect(written.noteID.hasPrefix("Clients/2026-12-2"))
    #expect(written.noteID.hasSuffix(" Pricing 1 draft.md"))
    #expect(vault.text(written.noteID)?.contains("- [ ] Send the quote") == true)
    #expect(await destination.find(attempt) == .found(written))
    #expect(
      await destination.version(of: vault.receipt(attempt, written)) == .version(written.version))
  }

  @Test("the user's own file with the planned name stays, and ours gets a number")
  func nameTaken() async throws {
    let vault = try Vault()
    try vault.write("Clients/Pricing review.md", "mine")

    let written = try #require(
      await vault.destination.create(vault.note(), attempt: vault.attempt(folder: "Clients")).note)

    #expect(written.noteID == "Clients/Pricing review 2.md")
    #expect(vault.text("Clients/Pricing review.md") == "mine")
    #expect(vault.files("Clients") == ["Pricing review 2.md", "Pricing review.md"])
  }

  @Test("nothing is written and nothing is made when the vault or folder is not there")
  func missingPlace() async throws {
    let vault = try Vault()
    let gone = vault.base.appending(path: "Gone")
    let plain = vault.base.appending(path: "Plain")
    try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

    for root in [gone, plain] {
      let attempt = vault.attempt(vault: root, folder: "")
      #expect(
        await vault.destination.create(vault.note(), attempt: attempt)
          == .nothingWritten(.vaultMissing))
      #expect(await vault.destination.find(attempt) == .unknown(.vaultMissing))
    }
    #expect(!FileManager.default.fileExists(atPath: gone.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: plain.path).isEmpty)

    #expect(
      await vault.destination.create(vault.note(), attempt: vault.attempt(folder: "Nowhere"))
        == .nothingWritten(.folderMissing))
    #expect(!FileManager.default.fileExists(atPath: vault.root.appending(path: "Nowhere").path))
  }

  @Test("an update keeps the file name and the marker")
  func update() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")

    let updated = try #require(
      await vault.destination.update(
        vault.receipt(attempt, written), with: vault.note(title: "New title", body: "New"),
        keepOldCopy: false
      ).note)

    #expect(updated.noteID == written.noteID)
    #expect(updated.version != written.version)
    #expect(
      vault.text(written.noteID) == vault.expectedText("New", id: attempt.id, title: "New title"))
    #expect(vault.files("Clients") == ["Pricing review.md"])
    #expect(vault.trashed.texts.isEmpty)
  }

  @Test("replacing changes made in Obsidian puts the old text in the Trash before the write")
  func keepOldCopy() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let edited = vault.expectedText("Edited by hand", id: attempt.id)
    try vault.write(written.noteID, edited)
    vault.trashed.watch(vault.root.appending(path: written.noteID))

    let result = await vault.destination.update(
      vault.receipt(attempt, written), with: vault.note(body: "New"), keepOldCopy: true)

    #expect(result.note != nil)
    #expect(vault.trashed.texts == [edited])
    #expect(vault.trashed.watchedTexts == [edited])
    #expect(vault.files("Clients") == ["Pricing review.md"])
  }

  @Test("text typed after the versions were compared goes to the Trash before the write")
  func typedBeforeTheWrite() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    try vault.write(written.noteID, vault.expectedText("Typed just now", id: attempt.id))

    let answer = await vault.destination.update(
      vault.receipt(attempt, written), with: vault.note(body: "New"), keepOldCopy: false)
    #expect(answer.note?.noteID == written.noteID)
    #expect(vault.trashed.texts == [vault.expectedText("Typed just now", id: attempt.id)])
    #expect(vault.text(written.noteID) == vault.expectedText("New", id: attempt.id))
  }

  @Test(
    "an edit that is saved while the update waits for its turn goes to the Trash",
    arguments: [false, true])
  func savedWhileTheUpdateWaits(trashRefuses: Bool) async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let edited = vault.expectedText("Saved at the last moment", id: attempt.id)
    if trashRefuses { vault.trashed.refuse() }
    let editor = LastMomentEditor(vault.root.appending(path: written.noteID)) {
      try? vault.write(written.noteID, edited)
    }
    NSFileCoordinator.addFilePresenter(editor)
    defer { NSFileCoordinator.removeFilePresenter(editor) }

    let answer = await vault.destination.update(
      vault.receipt(attempt, written), with: vault.note(body: "New"), keepOldCopy: false)

    #expect(vault.files("Clients") == ["Pricing review.md"])
    if trashRefuses {
      #expect(answer == .nothingWritten(.writeFailed))
      #expect(vault.text(written.noteID) == edited)
    } else {
      #expect(answer.note?.noteID == written.noteID)
      #expect(vault.trashed.texts == [edited])
      #expect(vault.text(written.noteID) == vault.expectedText("New", id: attempt.id))
    }
  }

  @Test("on a disk without the swap the last text is kept before the replace")
  func keepAndReplace() throws {
    let vault = try Vault()
    let file = vault.root.appending(path: "Clients/.new.tmp")
    let target = vault.root.appending(path: "Clients/Note.md")
    try vault.write("Clients/.new.tmp", "New")
    try vault.write("Clients/Note.md", "Old")

    #expect(throws: CocoaError.self) {
      try ObsidianDestination.keepAndReplace(target, with: file) { _ in
        throw CocoaError(.fileWriteUnknown)
      }
    }
    #expect(vault.text("Clients/Note.md") == "Old")

    var kept: [Data] = []
    try ObsidianDestination.keepAndReplace(target, with: file) { kept.append($0) }
    #expect(kept == [Data("Old".utf8)])
    #expect(vault.text("Clients/Note.md") == "New")
    #expect(vault.files("Clients") == ["Note.md"])
  }

  @Test("a disk that does not answer ends the wait, and a later search sees the late note")
  func diskWithoutAnswer() async throws {
    let vault = try Vault()
    let disk = DispatchSemaphore(value: 0)
    let format = vault.format
    let slow = ObsidianDestination(
      format: ObsidianNoteFormat(
        text: { note, id, zone in
          disk.wait()
          return format.text(note, id, zone)
        }, fileName: format.fileName, marker: format.marker),
      timeLimit: 0.05)
    let attempt = vault.attempt(folder: "Clients")

    #expect(await slow.create(vault.note(), attempt: attempt) == .noAnswer)
    // The first write still runs, so nobody may say that the note is absent, or the vault.
    #expect(await slow.find(attempt) == .unknown(.unclear))
    let receipt = NoteReceipt(
      markerID: attempt.id, noteID: "Clients/Pricing review.md", place: attempt.place,
      title: "Pricing review", parts: attempt.parts, sourceHash: "", theirVersion: "",
      sentAt: attempt.at)
    #expect(await slow.version(of: receipt) == .unknown(.serverUnavailable))
    #expect(await slow.opening(receipt) == .failed(.unclear))
    #expect(await slow.places(near: attempt.place) == .failure(.serverUnavailable))
    #expect(
      await slow.makePlace(named: "New", beside: attempt.place) == .failure(.serverUnavailable))
    #expect(await slow.create(vault.note(), attempt: attempt) == .noAnswer)
    disk.signal()
    disk.signal()
    var found = await slow.find(attempt)
    for _ in 0..<100 where found == .unknown(.unclear) { found = await slow.find(attempt) }
    #expect(found.noteID == "Clients/Pricing review.md")
    // The second write did not start in time, so it was left out.
    #expect(vault.files("Clients") == ["Pricing review.md"])
  }

  @Test("on a disk without the one-step move a free name is taken first, a used one never")
  func takeNameAndMove() throws {
    let vault = try Vault()
    let file = vault.root.appending(path: "Clients/.new.tmp")
    let target = vault.root.appending(path: "Clients/Note.md")
    try vault.write("Clients/.new.tmp", "First")
    #expect(try ObsidianDestination.takeNameAndMove(file, to: target))
    #expect(vault.files("Clients") == ["Note.md"])

    try vault.write("Clients/.new.tmp", "Second")
    #expect(try !ObsidianDestination.takeNameAndMove(file, to: target))
    #expect(vault.text("Clients/Note.md") == "First")
    #expect(vault.files("Clients") == [".new.tmp", "Note.md"])
  }

  @Test("a folder that cannot be written keeps the old note whole and no temporary file")
  func readOnlyFolder() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let before = vault.text(written.noteID)
    let folder = vault.root.appending(path: "Clients").path
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    }

    for keepOldCopy in [false, true] {
      #expect(
        await vault.destination.update(
          vault.receipt(attempt, written), with: vault.note(body: "New"), keepOldCopy: keepOldCopy
        ) == .nothingWritten(.noteLocked))
    }
    #expect(
      await vault.destination.create(vault.note(), attempt: vault.attempt(folder: "Clients"))
        == .nothingWritten(.placeReadOnly))
    #expect(vault.text(written.noteID) == before)
    #expect(vault.files("Clients") == ["Pricing review.md"])
  }

  @Test("when the replace itself fails, the old note stays whole and no temporary file")
  func replaceFails() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let url = vault.root.appending(path: written.noteID)
    let before = try Data(contentsOf: url)
    // The folder stays writable, so the temporary file is written and only the rename fails.
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
    defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path) }

    for keepOldCopy in [false, true] {
      #expect(
        await vault.destination.update(
          vault.receipt(attempt, written), with: vault.note(body: "New"), keepOldCopy: keepOldCopy
        ) == .nothingWritten(.noteLocked))
      #expect(try Data(contentsOf: url) == before)
      #expect(vault.files("Clients") == ["Pricing review.md"])
    }
  }

  @Test("when the Trash refuses, nothing is replaced or removed and no copy is left")
  func trashFails() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let receipt = vault.receipt(attempt, written)
    let url = vault.root.appending(path: written.noteID)
    let before = try Data(contentsOf: url)
    vault.trashed.refuse()

    #expect(
      await vault.destination.update(receipt, with: vault.note(body: "New"), keepOldCopy: true)
        == .nothingWritten(.writeFailed))
    #expect(try Data(contentsOf: url) == before)
    #expect(vault.files("Clients") == ["Pricing review.md"])

    #expect(await vault.destination.remove(receipt) == .notRemoved(.writeFailed))
    #expect(try Data(contentsOf: url) == before)
    #expect(vault.files("Clients") == ["Pricing review.md"])
  }

  @Test("an edit made outside changes the version")
  func outsideEdit() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients", id: Vault.fixedID)
    try vault.write(written.noteID, vault.expectedText("Edited", id: attempt.id))

    let version = await vault.destination.version(of: vault.receipt(attempt, written))

    #expect(version == .version(Vault.editedHash))
  }

  @Test("remove sends the note to the Trash, and then it is missing")
  func remove() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let receipt = vault.receipt(attempt, written)

    #expect(await vault.destination.remove(receipt) == .removed)

    #expect(vault.trashed.texts.count == 1)
    #expect(vault.files("Clients").isEmpty)
    #expect(await vault.destination.remove(receipt) == .missing)
    #expect(await vault.destination.version(of: receipt) == .missing)
    #expect(await vault.destination.opening(receipt) == .missing)
    #expect(
      await vault.destination.update(receipt, with: vault.note(), keepOldCopy: false)
        == .nothingWritten(.noteMissing))
  }

  // MARK: - Finding

  @Test("a create whose answer was lost is found, and an unsent one is absent")
  func findAfterLostAnswer() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")

    #expect(await vault.destination.find(attempt) == .found(written))
    #expect(await vault.destination.find(vault.attempt(folder: "Clients")) == .absent)
  }

  @Test("a note that was renamed and moved in the vault is still ours")
  func renamedAndMoved() async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    try vault.move(written.noteID, to: "Archive/2026/Old call.md")

    let found = await vault.destination.find(attempt)

    #expect(
      found
        == .found(
          WrittenNote(
            noteID: "Archive/2026/Old call.md", title: "Old call", version: written.version)))
    #expect(
      await vault.destination.version(of: vault.receipt(attempt, written))
        == .version(written.version))
  }

  @Test(
    "the user's file at our old path is left alone, and update and remove act on the moved note",
    arguments: [nil, "99999999-8888-7777-6666-555555555555"])
  func userFileAtOldPath(otherID: String?) async throws {
    let vault = try Vault()
    let (attempt, written) = try await vault.sent(folder: "Clients")
    let receipt = vault.receipt(attempt, written)
    let moved = "Archive/Old call.md"
    try vault.move(written.noteID, to: moved)
    let mine = otherID.map { "---\nid: \($0)\n---\nmine\n" } ?? "mine\n"
    try vault.write(written.noteID, mine)

    let updated = try #require(
      await vault.destination.update(receipt, with: vault.note(body: "New"), keepOldCopy: false)
        .note)

    #expect(updated.noteID == moved)
    #expect(updated.title == "Old call")
    #expect(vault.text(moved) == vault.expectedText("New", id: attempt.id))
    #expect(vault.data(written.noteID) == Data(mine.utf8))

    #expect(await vault.destination.remove(receipt) == .removed)

    #expect(vault.trashed.texts == [vault.expectedText("New", id: attempt.id)])
    #expect(vault.files("Archive").isEmpty)
    #expect(vault.data(written.noteID) == Data(mine.utf8))
  }

  @Test("of two notes with the same name only the one with our id is found")
  func otherID() async throws {
    let vault = try Vault()
    try vault.write("Clients/Pricing review.md", vault.expectedText("Other", id: UUID()))
    let (attempt, written) = try await vault.sent(folder: "Clients")

    #expect(written.noteID == "Clients/Pricing review 2.md")
    #expect(await vault.destination.find(attempt) == .found(written))
  }

  @Test("an id in the body or in a hidden folder does not match")
  func idOutsideFrontMatter() async throws {
    let vault = try Vault()
    let attempt = vault.attempt(folder: "Clients")
    try vault.write("Clients/Pricing review.md", "# Notes\n\nid: \(attempt.id.uuidString)\n")
    try vault.write(
      "Clients/Other.md", "---\ndate: x\n---\nid: \(attempt.id.uuidString)\n---\n")
    try vault.write(".trash/Old.md", vault.expectedText("Body", id: attempt.id))

    #expect(await vault.destination.find(attempt) == .absent)
  }

  @Test("an id after a very long list of people is still found")
  func longFrontMatter() async throws {
    let vault = try Vault()
    let attempt = vault.attempt(folder: "Clients")
    let people = String(repeating: "  - Somebody With A Name\n", count: 400)
    try vault.write(
      "Clients/Long.md", "---\npeople:\n\(people)id: \(attempt.id.uuidString)\n---\n")

    #expect(await vault.destination.find(attempt).noteID == "Clients/Long.md")
  }

  @Test("a note saved with a byte order mark and Windows line ends is still ours")
  func byteOrderMarkAndWindowsLineEnds() async throws {
    let vault = try Vault()
    let attempt = vault.attempt(folder: "Clients")
    let text = vault.expectedText("Body", id: attempt.id)
      .replacingOccurrences(of: "\n", with: "\r\n")
    try vault.write("Clients/Pricing review.md", "\u{FEFF}" + text)

    #expect(await vault.destination.find(attempt).noteID == "Clients/Pricing review.md")
  }

  @Test("two copies give no answer, whatever their names are")
  func twoCopies() async throws {
    let vault = try Vault()
    let attempt = vault.attempt(folder: "Clients")
    for name in ["Clients/Pricing review.md", "Clients/Two.md"] {
      try vault.write(name, vault.expectedText("Body", id: attempt.id))
    }

    #expect(await vault.destination.find(attempt) == .unknown(.unclear))
  }

  @Test("a folder or note that cannot be read means the note is not proven absent")
  func unreadableFolderOrNote() async throws {
    let vault = try Vault()
    let folder = vault.root.appending(path: "Archive").path
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    }

    #expect(
      await vault.destination.find(vault.attempt(folder: "Clients"))
        == .unknown(.permissionRefused))

    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    try vault.write("Archive/Locked.md", "text")
    let note = vault.root.appending(path: "Archive/Locked.md").path
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: note)

    #expect(
      await vault.destination.find(vault.attempt(folder: "Clients"))
        == .unknown(.permissionRefused))
  }

  @Test("a note that fails to read for another reason is not called a permission problem")
  func otherReadFailure() async throws {
    let vault = try Vault()
    // A link to itself cannot be opened, whatever the permissions are.
    let loop = vault.root.appending(path: "Archive/Loop.md").path
    try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: loop)

    #expect(
      await vault.destination.find(vault.attempt(folder: "Clients")) == .unknown(.unclear))
  }

  @Test("a vault that cannot be listed is an unreadable vault")
  func unlistableVault() async throws {
    let vault = try Vault()
    let root = vault.root.path
    // It can still be entered, so it still looks like a vault.
    try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: root)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root)
    }

    #expect(
      await vault.destination.find(vault.attempt(folder: "Clients"))
        == .unknown(.vaultMissing))
  }

  @Test("a vault that was moved is found by its bookmark")
  func movedVault() async throws {
    let vault = try Vault()
    let bookmark = try vault.root.bookmarkData()
    let (attempt, written) = try await vault.sent(folder: "Clients", bookmark: bookmark)
    let moved = vault.base.appending(path: "Moved vault")
    try FileManager.default.moveItem(at: vault.root, to: moved)

    #expect(await vault.destination.find(attempt) == .found(written))
    #expect(
      await vault.destination.version(of: vault.receipt(attempt, written))
        == .version(written.version))
  }

  @Test(
    "when the bookmark does not lead to a vault, the stored path is used", arguments: [false, true])
  func deadBookmark(leadsToPlainFolder: Bool) async throws {
    let vault = try Vault()
    let plain = vault.base.appending(path: "Plain")
    try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
    let bookmark = leadsToPlainFolder ? try plain.bookmarkData() : Data("not a bookmark".utf8)

    let (attempt, written) = try await vault.sent(folder: "Clients", bookmark: bookmark)

    #expect(vault.files("Clients") == ["Pricing review.md"])
    #expect(await vault.destination.find(attempt) == .found(written))
    #expect(try FileManager.default.contentsOfDirectory(atPath: plain.path).isEmpty)
  }

  @Test(
    "a stored folder that leads out of the vault gets no note",
    arguments: ["../Outside", "Clients/../../Outside", "/Outside", "Clients//Deep"])
  func folderOutsideVault(folder: String) async throws {
    let vault = try Vault()
    let outside = vault.base.appending(path: "Outside")
    for url in [
      outside, vault.root.appending(path: "Outside"), vault.root.appending(path: "Clients/Deep"),
    ] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    #expect(
      await vault.destination.create(vault.note(), attempt: vault.attempt(folder: folder))
        == .nothingWritten(.folderMissing))

    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    #expect(vault.files("Outside").isEmpty)
    #expect(vault.files("Clients/Deep").isEmpty)
  }

  @Test("a bookmark that leads into the Trash is not followed", arguments: [".Trash", ".Trashes"])
  func trashedVault(trashName: String) async throws {
    let vault = try Vault()
    let bookmark = try vault.root.bookmarkData()
    let (attempt, written) = try await vault.sent(folder: "Clients", bookmark: bookmark)
    // A folder of that name in the test's own temporary folder, not the real Trash.
    let trash = vault.base.appending(path: trashName)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: vault.root, to: trash.appending(path: "My vault"))
    var stale = false
    let led = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
    #expect(led.pathComponents.contains(trashName))

    #expect(await vault.destination.find(attempt) == .unknown(.vaultMissing))
    #expect(
      await vault.destination.version(of: vault.receipt(attempt, written))
        == .unknown(.vaultMissing))
    #expect(
      await vault.destination.create(vault.note(), attempt: attempt)
        == .nothingWritten(.vaultMissing))
  }

  // MARK: - Opening and places

  @Test("the open address survives spaces, #, % and an emoji in the path")
  func openAddress() async throws {
    let vault = try Vault()
    let folder = "Clients/A #1 50% 🚀"
    try FileManager.default.createDirectory(
      at: vault.root.appending(path: folder), withIntermediateDirectories: true)
    let (attempt, written) = try await vault.sent(folder: folder)

    let opening = await vault.destination.opening(vault.receipt(attempt, written))

    guard case .open(let address, let file?) = opening else {
      Issue.record("not an address: \(opening)")
      return
    }
    #expect(address.scheme == "obsidian")
    #expect(address.host() == "open")
    #expect(address.fragment() == nil)
    let query = try #require(address.query(percentEncoded: true))
    #expect(query.hasPrefix("path=%2F"))
    #expect(!query.contains(" ") && !query.contains("/") && !query.contains("#"))
    #expect(query.contains("%20%231%2050%25%20%F0%9F%9A%80%2F"))
    let decoded = try #require(String(query.dropFirst(5)).removingPercentEncoding)
    #expect(decoded == file.path(percentEncoded: false))
    #expect(decoded.hasSuffix("/\(folder)/Pricing review.md"))
  }

  @Test("the places are the vault and its visible folders, three levels deep")
  func places() async throws {
    let vault = try Vault()
    for folder in ["Archive/b/c/d", ".trash/x", "Clients/.hidden"] {
      try FileManager.default.createDirectory(
        at: vault.root.appending(path: folder), withIntermediateDirectories: true)
    }
    try vault.write("Note.md", "a file, not a place")

    let places = try await vault.destination.places(near: vault.place("Clients")).get()

    #expect(places.map(\.displayName) == ["", "Archive", "Archive/b", "Archive/b/c", "Clients"])
  }

  @Test("a new folder goes beside the given one, and an existing one is used")
  func makePlace() async throws {
    let vault = try Vault()

    let made = try await vault.destination.makePlace(
      named: "Acme", beside: vault.place("Clients")
    ).get()
    let inside = try await vault.destination.makePlace(
      named: "Globex", beside: vault.place("Clients/Meetings")
    ).get()
    let same = try await vault.destination.makePlace(
      named: "clients", beside: vault.place("Archive")
    ).get()

    #expect(made.displayName == "Acme")
    #expect(inside.displayName == "Clients/Globex")
    #expect(same.displayName == "Clients")
    #expect(vault.files("") == [".obsidian", "Acme", "Archive", "Clients"])
  }

  @Test("a new folder name cannot leave its parent or be hidden")
  func makePlaceCleansTheName() async throws {
    let vault = try Vault()

    let made = try await vault.destination.makePlace(
      named: " ..Acme/Q1:Sales ", beside: vault.place("Clients")
    ).get()
    let dots = await vault.destination.makePlace(named: "...", beside: vault.place("Clients"))

    #expect(made.displayName == "Acme-Q1-Sales")
    #expect(dots == .failure(.writeFailed))
    #expect(vault.files("") == [".obsidian", "Acme-Q1-Sales", "Archive", "Clients"])
  }

  // MARK: - Obsidian's vault list

  @Test("the open vault is first, then the newest, and only folders that are vaults")
  func vaultOrder() async throws {
    let vault = try Vault()
    var roots: [String] = []
    for name in ["old", "new", "open"] {
      let root = vault.base.appending(path: name)
      try FileManager.default.createDirectory(
        at: root.appending(path: ".obsidian"), withIntermediateDirectories: true)
      roots.append(root.path)
    }
    let list = vault.base.appending(path: "obsidian.json")
    let entries: [String: Any] = [
      "a": ["path": roots[0], "ts": 1_000],
      "b": ["path": roots[1], "ts": 3_000],
      "c": ["path": roots[2], "ts": 2_000, "open": true],
      "d": ["path": vault.base.appending(path: "gone").path, "ts": 9_000],
    ]
    try JSONSerialization.data(withJSONObject: ["vaults": entries]).write(to: list)

    let found = await ObsidianVaults(listFile: list).listed().vaults

    #expect(found.map(\.name) == ["open", "new", "old"])
  }

  @Test("a missing or damaged vault list gives no vaults")
  func damagedList() async throws {
    let vault = try Vault()
    let list = vault.base.appending(path: "obsidian.json")
    #expect(await ObsidianVaults(listFile: list).listed().vaults.isEmpty)

    try Data("{\"vaults\":".utf8).write(to: list)
    #expect(await ObsidianVaults(listFile: list).listed().vaults.isEmpty)
  }
}

/// Another app that saves the note when it hears that somebody wants to write it.
private final class LastMomentEditor: NSObject, NSFilePresenter, @unchecked Sendable {
  let presentedItemURL: URL?
  let presentedItemOperationQueue = OperationQueue()
  private let save: @Sendable () -> Void

  init(_ url: URL, save: @escaping @Sendable () -> Void) {
    presentedItemURL = url
    self.save = save
  }

  func relinquishPresentedItem(
    toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
  ) {
    save()
    writer(nil)
  }
}

// MARK: - The temporary vault

/// What the Trash step got. Nothing goes to the real Trash.
private final class Trash: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  private var watched: URL?
  private var seen: [String] = []
  private var refusing = false

  var texts: [String] { lock.withLock { items } }
  /// The watched note as it was when each item arrived.
  var watchedTexts: [String] { lock.withLock { seen } }

  func watch(_ url: URL) { lock.withLock { watched = url } }
  /// Every later item fails to reach the Trash.
  func refuse() { lock.withLock { refusing = true } }

  func take(_ url: URL) throws {
    if lock.withLock({ refusing }) { throw CocoaError(.fileWriteUnknown) }
    let text = try String(contentsOf: url, encoding: .utf8)
    try lock.withLock {
      if let watched { seen.append(try String(contentsOf: watched, encoding: .utf8)) }
      items.append(text)
    }
    try FileManager.default.removeItem(at: url)
  }
}

/// One vault per test, in its own temporary folder, with `Clients` and `Archive`.
private struct Vault {
  let base: URL
  let root: URL
  let trashed = Trash()
  let format: ObsidianNoteFormat
  let destination: ObsidianDestination

  init() throws {
    base = TestTemporaryDirectory.url.appendingPathComponent("vault-\(UUID().uuidString)")
    root = base.appendingPathComponent("My vault")
    for folder in [".obsidian", "Clients", "Archive"] {
      try FileManager.default.createDirectory(
        at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    format = ObsidianNoteFormat(
      text: { note, id, _ in
        guard case .paragraph(.plain(let body)) = note.blocks.first else { return "" }
        return "---\nid: \(id.uuidString)\n---\n# \(note.title)\n\(body)\n"
      },
      fileName: { note, _ in note.title },
      marker: { text in
        text.split(separator: "\n").first { $0.hasPrefix("id: ") }
          .flatMap { UUID(uuidString: String($0.dropFirst(4))) }
      })
    destination = ObsidianDestination(
      format: format, trash: { [trashed] in try trashed.take($0) })
  }

  func note(title: String = "Pricing review", body: String = "Body") -> MeetingNote {
    MeetingNote(
      title: title, date: Date(timeIntervalSince1970: 0), people: nil,
      blocks: [.paragraph(.plain(body))])
  }

  func expectedText(_ body: String, id: UUID, title: String = "Pricing review") -> String {
    "---\nid: \(id.uuidString)\n---\n# \(title)\n\(body)\n"
  }

  func place(_ folder: String, vault: URL? = nil, bookmark: Data? = nil) -> NotePlace {
    .obsidian(vaultPath: (vault ?? root).path, bookmark: bookmark, folder: folder)
  }

  /// The id of the file texts whose hashes are written out below.
  static let fixedID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
  /// `shasum -a 256` of `expectedText("Body", id: fixedID)`.
  static let bodyHash = "4bc7acc1058f5bd9a8cca6c2945ac84273ff9b0d20c454c3abe18b497beef71c"
  /// The same for "Edited".
  static let editedHash = "2137c8e348032b355a49ef39263074c7cfc6fa490dc8cc91f5351ac7731f71a6"

  func attempt(
    vault: URL? = nil, folder: String, bookmark: Data? = nil, id: UUID = UUID()
  ) -> PendingNote {
    PendingNote(
      id: id, phase: .writing, action: .create, byClick: true,
      place: place(folder, vault: vault, bookmark: bookmark), parts: NoteParts(),
      title: "Pricing review", sourceHash: "source", at: Date(timeIntervalSince1970: 0))
  }

  func sent(
    folder: String, bookmark: Data? = nil, id: UUID = UUID()
  ) async throws -> (PendingNote, WrittenNote) {
    let attempt = attempt(folder: folder, bookmark: bookmark, id: id)
    let written = try #require(await destination.create(note(), attempt: attempt).note)
    return (attempt, written)
  }

  func receipt(_ attempt: PendingNote, _ written: WrittenNote) -> NoteReceipt {
    NoteReceipt(
      markerID: attempt.id, noteID: written.noteID, place: attempt.place, title: written.title,
      parts: attempt.parts, sourceHash: attempt.sourceHash, theirVersion: written.version,
      sentAt: attempt.at)
  }

  func text(_ path: String) -> String? {
    try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
  }

  func data(_ path: String) -> Data? {
    try? Data(contentsOf: root.appendingPathComponent(path))
  }

  /// Everything in a folder of the vault, hidden files too.
  func files(_ folder: String) -> [String] {
    let path = root.appendingPathComponent(folder).path
    return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
  }

  func write(_ path: String, _ text: String) throws {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func move(_ path: String, to newPath: String) throws {
    let target = root.appendingPathComponent(newPath)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: root.appendingPathComponent(path), to: target)
  }
}

extension NoteWrite {
  fileprivate var note: WrittenNote? {
    if case .written(let note) = self { note } else { nil }
  }
}

extension NoteLookup {
  fileprivate var noteID: String? {
    if case .found(let note) = self { note.noteID } else { nil }
  }
}
