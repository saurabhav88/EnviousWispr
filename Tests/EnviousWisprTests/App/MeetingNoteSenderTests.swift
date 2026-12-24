import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

#if DEBUG
  /// #5652: when these fail, a crash, a lost answer or a second click makes a second note, text
  /// typed in the other app is lost, or the page says something that is not true.
  @MainActor
  @Suite(
    "Sending a meeting's note (#5652)", .tags(.productOutcome), .timeLimit(.minutes(1)))
  struct MeetingNoteSenderTests {

    // MARK: - State by event

    enum State: String { case none, owed, wanted, writing, unclear, sent, changed, stopped }
    enum Event: String {
      case send, undo, cancel, update, sendAgain, closeUnclear, look, appOff, relaunch, delete
    }
    struct Row: CustomTestStringConvertible {
      let state: State
      let event: Event
      /// Notes in the other app afterwards.
      let notes: Int
      /// Our file afterwards.
      let record: String
      let line: String?
      var testDescription: String { "\(state.rawValue) + \(event.rawValue)" }
      init(_ state: State, _ event: Event, notes: Int, record: String, line: String?) {
        self.state = state
        self.event = event
        self.notes = notes
        self.record = record
        self.line = line
      }
    }

    nonisolated static let table: [Row] = [
      Row(.none, .send, notes: 1, record: "sent", line: "saved"),
      Row(.none, .undo, notes: 0, record: "none", line: nil),
      Row(.none, .cancel, notes: 0, record: "none", line: nil),
      Row(.none, .update, notes: 0, record: "none", line: nil),
      Row(.none, .look, notes: 0, record: "none", line: nil),
      Row(.none, .relaunch, notes: 0, record: "none", line: nil),
      Row(.owed, .send, notes: 1, record: "sent", line: "saved"),
      Row(.owed, .cancel, notes: 0, record: "stopped", line: nil),
      Row(.owed, .look, notes: 1, record: "sent", line: "saved"),
      Row(.owed, .appOff, notes: 0, record: "none", line: nil),
      Row(.wanted, .send, notes: 1, record: "sent", line: "saved"),
      Row(.wanted, .cancel, notes: 0, record: "stopped", line: nil),
      Row(.wanted, .look, notes: 1, record: "sent", line: "saved"),
      Row(.wanted, .appOff, notes: 0, record: "none", line: nil),
      Row(.wanted, .relaunch, notes: 1, record: "sent", line: "saved"),
      Row(.wanted, .delete, notes: 0, record: "gone", line: nil),
      Row(.writing, .send, notes: 0, record: "writing", line: "sending"),
      Row(.writing, .cancel, notes: 0, record: "writing", line: "sending"),
      Row(.writing, .look, notes: 1, record: "sent", line: "saved"),
      Row(.writing, .appOff, notes: 0, record: "none", line: nil),
      Row(.writing, .relaunch, notes: 1, record: "sent", line: "saved"),
      Row(.unclear, .look, notes: 0, record: "writing unclear", line: "unclear"),
      Row(.unclear, .relaunch, notes: 0, record: "writing unclear", line: "unclear"),
      Row(.unclear, .sendAgain, notes: 0, record: "writing unclear", line: "secondCopy"),
      Row(.unclear, .closeUnclear, notes: 0, record: "stopped", line: nil),
      Row(.unclear, .cancel, notes: 0, record: "writing unclear", line: "unclear"),
      Row(.sent, .send, notes: 1, record: "sent", line: nil),
      Row(.sent, .undo, notes: 0, record: "stopped", line: nil),
      Row(.sent, .cancel, notes: 1, record: "sent", line: nil),
      Row(.sent, .update, notes: 1, record: "sent", line: nil),
      Row(.sent, .look, notes: 1, record: "sent", line: nil),
      Row(.sent, .appOff, notes: 1, record: "sent", line: nil),
      Row(.sent, .delete, notes: 1, record: "gone", line: nil),
      Row(.changed, .look, notes: 1, record: "sent", line: "changed"),
      Row(.changed, .update, notes: 1, record: "sent", line: "saved"),
      Row(.changed, .undo, notes: 0, record: "stopped", line: nil),
      Row(.changed, .appOff, notes: 1, record: "sent", line: nil),
      Row(.stopped, .look, notes: 0, record: "stopped", line: nil),
      Row(.stopped, .send, notes: 1, record: "sent", line: "saved"),
    ]

    @Test("each state and event end as the plan says", arguments: table)
    func stateByEvent(_ row: Row) async throws {
      let rig = try Rig()
      try rig.put(row.state)
      let sender = rig.sender
      switch row.event {
      case .send: rig.send()
      case .undo: sender.undo(rig.meeting, .obsidian)
      case .cancel: sender.cancel(rig.meeting, .obsidian)
      case .update: sender.update(rig.meeting, .obsidian)
      case .sendAgain: sender.sendAgain(rig.meeting, .obsidian)
      case .closeUnclear: sender.closeUnclear(rig.meeting, .obsidian)
      case .look: sender.contentReady(rig.meeting)
      case .appOff:
        rig.setup[.obsidian]?.isOn = false
        sender.look(rig.meeting)
      case .relaunch: await sender.launch([rig.meeting])
      case .delete: try await rig.deleteMeeting()
      }
      #expect(await rig.line() == row.line)
      #expect(rig.record == row.record)
      #expect(rig.app.notes.count == row.notes)
    }

    // MARK: - Never a second note

    @Test("the record says writing, with the note's marker, before anything is written outside")
    func recordFirst() async throws {
      let rig = try Rig()
      var seen: PendingNote?
      rig.app.beforeWrite = { seen = rig.onDisk?.pending }
      rig.send()
      #expect(await rig.line() == "saved")
      #expect(seen?.phase == .writing)
      #expect(seen?.id == rig.app.notes.first?.marker)
      #expect(rig.onDisk?.receipt?.markerID == seen?.id)
      #expect(rig.emitted.map(\.outcome) == [.done])
    }

    @Test(
      "after a forced stop the next launch ends with one note",
      arguments: [FakeNotesApp.Answer.stopsBefore, .stopsAfter])
    func forcedStop(_ stop: FakeNotesApp.Answer) async throws {
      let rig = try Rig()
      rig.app.answers = [stop]
      rig.send()
      await MeetingCoordinatorTests.eventually("write started") { rig.app.calls == ["create"] }
      #expect(rig.record == "writing")

      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
      #expect(rig.record == "sent")
    }

    @Test(
      "an app that cannot prove absence gets no second note before the user accepts one",
      arguments: [FakeNotesApp.Answer.stopsBefore, .stopsAfter])
    func forcedStopUnproven(_ stop: FakeNotesApp.Answer) async throws {
      let rig = try Rig()
      rig.app.answers = [stop]
      rig.send()
      await MeetingCoordinatorTests.eventually("write started") { rig.app.calls == ["create"] }
      let made = rig.app.notes.count
      rig.app.findAnswer = .unknown(.unclear)

      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "unclear")
      #expect(rig.sender.menuState(rig.meeting, .obsidian) == .cannotSendNow)
      rig.send()
      rig.sender.look(rig.meeting)
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "secondCopy")
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == "unclear")
      #expect(rig.app.notes.count == made)
      #expect(rig.app.calls == ["create"])

      let first = rig.onDisk?.pending?.id
      rig.sender.sendAgain(rig.meeting, .obsidian)
      rig.sender.confirmSendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == made + 1)
      #expect(rig.app.notes.last?.marker != first)
    }

    @Test("a lost answer is followed by a search: found is saved, absent is written once more")
    func lostAnswers() async throws {
      let made = try Rig()
      made.app.answers = [.madeNoAnswer]
      made.send()
      #expect(await made.line() == "saved")
      #expect(made.app.notes.count == 1)
      #expect(made.app.calls == ["create"])

      let lost = try Rig()
      lost.app.answers = [.lostNoAnswer]
      lost.send()
      #expect(await lost.line() == "saved")
      #expect(lost.app.notes.count == 1)

      let twice = try Rig()
      twice.app.answers = [.lostNoAnswer, .lostNoAnswer]
      twice.send()
      #expect(await twice.line() == "failed")
      #expect(twice.app.notes.isEmpty)
      #expect(twice.record == "wanted writeFailed")
      #expect(twice.emitted.map(\.reason) == [.writeFailed])
    }

    @Test(
      "a lost answer that proves nothing is unclear; only Send again asks about a second copy",
      arguments: [NoteSendFailure.unclear, .offline])
    func lostAnswerUnproven(_ reason: NoteSendFailure) async throws {
      let rig = try Rig()
      rig.app.answers = [.madeNoAnswer, .madeNoAnswer]
      rig.app.findAnswer = .unknown(reason)
      rig.send()
      #expect(await rig.line() == "unclear")
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "secondCopy")
      rig.sender.confirmSendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "unclear")
      #expect(rig.app.calls == ["create", "create"])
    }

    /// Where the first write may have put the note, and what we find when the user then picks
    /// another place.
    struct OtherPlace: CustomTestStringConvertible {
      let firstIsGone: Bool
      let noteIn: NotePlace?
      let calls: [String]
      let record: String
      /// The place of the note, or of the question.
      let place: NotePlace
      var testDescription: String {
        "first gone=\(firstIsGone) note in \(noteIn?.displayName ?? "none")"
      }
    }

    nonisolated static let otherPlaces: [OtherPlace] = [
      OtherPlace(
        firstIsGone: true, noteIn: nil, calls: [], record: "writing vaultMissing",
        place: Rig.elsewhere),
      // The same vault, moved.
      OtherPlace(
        firstIsGone: true, noteIn: Rig.elsewhere, calls: [], record: "sent", place: Rig.elsewhere),
      OtherPlace(
        firstIsGone: false, noteIn: Rig.place, calls: [], record: "sent", place: Rig.place),
      OtherPlace(
        firstIsGone: false, noteIn: nil, calls: ["create"], record: "sent", place: Rig.elsewhere),
    ]

    @Test(
      "another place gets a note only when the first one is proven to have none",
      arguments: otherPlaces, [false, true])
    func anotherPlaceWhileUnproven(_ row: OtherPlace, createsFolder: Bool) async throws {
      let rig = try Rig()
      try rig.put(.writing)
      rig.app.unreachable = [Rig.place]
      rig.sender.look(rig.meeting)
      #expect(await rig.line() == "vaultGone")

      if row.firstIsGone == false { rig.app.unreachable = [] }
      if let place = row.noteIn {
        _ = rig.app.add(try #require(rig.onDisk?.pending?.id), title: "Pricing", in: place)
      }
      if createsFolder {
        rig.app.newFolder = Rig.elsewhere
        rig.sender.createMissingFolder(rig.meeting, .obsidian)
      } else {
        rig.sender.chooseAnotherPlace(rig.meeting, Rig.elsewhere)
      }
      _ = await rig.line()
      #expect(rig.record == row.record)
      #expect(rig.app.calls == row.calls)
      let line = rig.sender.lines(for: rig.meeting).first
      #expect(line?.about.place == row.place.displayName)
    }

    @Test(
      "the question about a second copy keeps the new place until a yes, a no or proof",
      arguments: [false, true])
    func secondCopyElsewhere(firstComesBack: Bool) async throws {
      let rig = try Rig()
      try rig.put(.writing)
      let first = rig.onDisk?.pending?.id
      rig.app.unreachable = [Rig.place]
      rig.sender.chooseAnotherPlace(rig.meeting, Rig.elsewhere)
      rig.sender.look(rig.meeting)
      #expect(await rig.line() == "secondCopy")
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == "vaultGone")
      #expect(rig.app.calls.isEmpty)
      #expect(rig.onDisk?.pending?.place == Rig.place)

      rig.sender.chooseAnotherPlace(rig.meeting, Rig.elsewhere)
      if firstComesBack {
        #expect(await rig.line() == "secondCopy")
        rig.app.unreachable = []
        rig.trigger?()
      } else {
        rig.sender.confirmSendAgain(rig.meeting, .obsidian)
      }
      #expect(await rig.line() == "saved")
      #expect(rig.app.calls == ["create"])
      #expect(rig.onDisk?.receipt?.place == Rig.elsewhere)
      // A second copy is a note of its own.
      #expect((rig.onDisk?.receipt?.markerID == first) == firstComesBack)
    }

    @Test("a second click finds the first one's result and writes nothing")
    func doubleClicks() async throws {
      let rig = try Rig()
      rig.send()
      rig.send()
      #expect(await rig.line() == "saved")
      rig.source?.summary = "New text"
      rig.sender.update(rig.meeting, .obsidian)
      rig.sender.update(rig.meeting, .obsidian)
      await rig.sender.waitUntilIdle()
      rig.sender.undo(rig.meeting, .obsidian)
      rig.sender.undo(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.calls == ["create", "update", "remove"])
      #expect(rig.emitted.map(\.action) == [.create, .update, .remove])
      #expect(rig.emitted.allSatisfy { $0.by == .click && $0.outcome == .done && $0.knownClient })
    }

    @Test("one app gets one note at a time, also from two meetings")
    func oneAtATime() async throws {
      let rig = try Rig()
      let other = try rig.addMeeting()
      let gate = MeetingCoordinatorTests.Gate()
      rig.app.beforeWrite = { await gate.wait() }
      rig.send()
      rig.send(other)
      await MeetingCoordinatorTests.eventually("first write", drainFiles: false) { gate.parked }
      #expect(rig.sender.hasWorkInFlight)
      #expect(rig.app.calls == ["create"])
      gate.open()
      await rig.sender.waitUntilIdle()
      #expect(rig.app.notes.count == 2)
      #expect(rig.sender.hasWorkInFlight == false)
    }

    @Test("deleting a meeting waits for a write that runs and records nothing after it")
    func deleteDuringSend() async throws {
      let rig = try Rig()
      let gate = MeetingCoordinatorTests.Gate()
      rig.app.beforeWrite = { await gate.wait() }
      rig.send()
      await MeetingCoordinatorTests.eventually("write runs") { gate.parked }
      rig.exists = false
      var ended = false
      let deletion = Task {
        await rig.sender.cancelAndWait(rig.meeting)
        ended = true
      }
      await MeetingCoordinatorTests.eventually("record forgotten") {
        rig.sender.lines(for: rig.meeting).isEmpty
      }
      #expect(ended == false)
      gate.open()
      await deletion.value
      #expect(rig.record == "writing")
      #expect(rig.sender.hasWorkInFlight == false)
      #expect(rig.emitted.isEmpty)
    }

    @Test("the end of an attempt never replaces the record of another one")
    func otherAttemptOnDisk() async throws {
      let rig = try Rig()
      let gate = MeetingCoordinatorTests.Gate()
      rig.app.beforeWrite = { await gate.wait() }
      rig.send()
      await MeetingCoordinatorTests.eventually("write runs") { gate.parked }
      let other = SentNote(pending: rig.request(.writing))
      try rig.store.saveSentNote(other, for: .obsidian, meeting: rig.meeting)
      gate.open()
      await rig.sender.waitUntilIdle()
      #expect(rig.onDisk == other)
      #expect(rig.emitted.isEmpty)
    }

    // MARK: - When our own file cannot be saved

    @Test("no record, no note: nothing is written outside")
    func recordNotSavedBefore() async throws {
      let rig = try Rig()
      try rig.lockFolder(true)
      defer { try? rig.lockFolder(false) }
      rig.send()
      #expect(await rig.line() == "failed")
      #expect(rig.app.calls.isEmpty)
      #expect(rig.emitted.map(\.reason) == [.recordNotSaved])

      try rig.lockFolder(false)
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
    }

    @Test("a note that may be there stays unproven when our record cannot be saved")
    func unclearRecordNotSaved() async throws {
      let rig = try Rig()
      try rig.put(.unclear)
      _ = rig.app.add(try #require(rig.onDisk?.pending?.id), title: "Pricing", in: Rig.place)
      try rig.lockFolder(true)
      defer { try? rig.lockFolder(false) }
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "secondCopy")

      try rig.lockFolder(false)
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "unclear")
      #expect(rig.app.notes.count == 1)
      #expect(rig.app.calls.isEmpty)
      #expect(rig.record == "writing unclear")
    }

    @Test("a receipt that cannot be saved is saved at the next look, or found after a relaunch")
    func recordNotSavedAfter() async throws {
      for relaunches in [false, true] {
        let rig = try Rig()
        rig.app.beforeWrite = { try? rig.lockFolder(true) }
        rig.send()
        #expect(await rig.line() == "saved")
        #expect(rig.record == "writing")
        #expect(rig.emitted.isEmpty)

        try rig.lockFolder(false)
        if relaunches {
          rig.sender = rig.makeSender()
          await rig.sender.launch([rig.meeting])
        } else {
          rig.trigger?()
        }
        #expect(await rig.line() == "saved")
        #expect(rig.record == "sent")
        #expect(rig.app.calls == ["create"])
        #expect(rig.emitted.map(\.outcome) == [.done])
      }
    }

    @Test("a record from a newer build is never changed, and nothing is sent")
    func newerRecord() async throws {
      let rig = try Rig()
      let url = rig.store.sentNotesURL(for: rig.meeting)
      let bytes = Data(#"{"formatVersion": 99}"#.utf8)
      try bytes.write(to: url)
      rig.owed = rig.request(.wanted, byClick: false)
      rig.send()
      rig.sender.look(rig.meeting)
      #expect(await rig.line() == nil)
      #expect(rig.sender.menuState(rig.meeting, .obsidian) == .readOnly)
      #expect(rig.app.calls.isEmpty)
      #expect(try Data(contentsOf: url) == bytes)
    }

    // MARK: - Text typed in the other app

    @Test("Update asks when the note was changed there; Keep it changes nothing, Replace it writes")
    func updateConflict() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.editNote()
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "conflict")
      rig.sender.keepTheirs(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.calls.isEmpty)
      #expect(rig.emitted.map(\.outcome) == [.conflict])
      rig.sender = rig.makeSender()
      #expect(await rig.line() == nil)

      rig.source?.summary = "Even newer"
      #expect(await rig.line() == "changed")
      rig.sender.update(rig.meeting, .obsidian)
      rig.sender.replaceTheirs(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.action == .update)
      #expect(rig.app.calls == ["update, old copy kept"])
    }

    @Test("a note that was changed there before we knew that it was written is not replaced")
    func changedBeforeTheReceipt() async throws {
      let rig = try Rig()
      rig.app.answers = [.stopsAfter]
      rig.send()
      await MeetingCoordinatorTests.eventually("the note is made") { rig.app.notes.count == 1 }
      rig.app.editNote()

      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "saved")
      rig.source?.summary = "New text"
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "conflict")
      #expect(rig.app.calls == ["create"])
    }

    @Test("Update is not offered when the parts chosen now have no text")
    func nothingToUpdateWith() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      #expect(await rig.line() == "changed")
      rig.setup[.obsidian]?.parts = NoteParts(summary: false, ownNotes: true, transcript: false)
      #expect(await rig.line() == nil)
      #expect(rig.sender.menuState(rig.meeting, .obsidian) == .sent(canUpdate: false))
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.calls.isEmpty)
    }

    @Test("Undo asks when the note was changed there; Keep it changes nothing, Remove removes")
    func undoConflict() async throws {
      let rig = try Rig()
      try rig.put(.sent)
      rig.app.editNote()
      rig.sender.undo(rig.meeting, .obsidian)
      #expect(await rig.line() == "askRemove")
      rig.sender.keepNote(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.notes.count == 1)

      rig.sender.undo(rig.meeting, .obsidian)
      rig.sender.confirmRemove(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.notes.isEmpty)
      #expect(rig.record == "stopped")
    }

    @Test("the question before removing says when the note cannot come back; Remove removes")
    func removeForGood() async throws {
      let rig = try Rig()
      try rig.put(.sent)
      rig.app.editNote()
      rig.app.hasNoTrash = true
      rig.sender.undo(rig.meeting, .obsidian)
      #expect(await rig.line() == "askRemove")
      guard case .askRemove(let about)? = rig.sender.lines(for: rig.meeting).first else {
        Issue.record("no question")
        return
      }
      #expect(about.removesForGood)
      rig.sender.confirmRemove(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.notes.isEmpty)
    }

    /// An update or a removal whose answer never came.
    struct Unanswered: CustomTestStringConvertible {
      let event: Event
      /// The other app did it all the same.
      let happened: Bool
      /// Somebody typed in the note meanwhile.
      let edited: Bool
      let calls: [String]
      let line: String?
      let record: String
      var testDescription: String { "\(event.rawValue) happened=\(happened) edited=\(edited)" }
    }

    nonisolated static let unanswered: [Unanswered] = [
      Unanswered(
        event: .update, happened: false, edited: false, calls: ["update", "update"],
        line: "saved", record: "sent"),
      Unanswered(
        event: .update, happened: false, edited: true, calls: ["update"], line: "conflict",
        record: "sent"),
      Unanswered(
        event: .update, happened: true, edited: false, calls: ["update"], line: "saved",
        record: "sent"),
      Unanswered(
        event: .undo, happened: false, edited: false, calls: ["remove", "remove"], line: nil,
        record: "stopped"),
      Unanswered(
        event: .undo, happened: false, edited: true, calls: ["remove"], line: "askRemove",
        record: "sent"),
      Unanswered(
        event: .undo, happened: true, edited: false, calls: ["remove"], line: nil,
        record: "stopped"),
    ]

    @Test(
      "an update or a removal without an answer is repeated only on the note as we left it",
      arguments: unanswered, [false, true])
    func changeWithoutAnswer(_ row: Unanswered, stops: Bool) async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.answers = [
        stops
          ? (row.happened ? .stopsAfter : .stopsBefore)
          : (row.happened ? .madeNoAnswer : .lostNoAnswer)
      ]
      if row.edited { rig.app.beforeWrite = { rig.app.editNote() } }
      if row.event == .update {
        rig.sender.update(rig.meeting, .obsidian)
      } else {
        rig.sender.undo(rig.meeting, .obsidian)
      }
      if stops {
        await MeetingCoordinatorTests.eventually("write started") { rig.app.calls.count == 1 }
        #expect(rig.record == "writing")
        rig.sender = rig.makeSender()
        await rig.sender.launch([rig.meeting])
      }
      #expect(await rig.line() == row.line)
      #expect(rig.app.calls == row.calls)
      #expect(rig.record == row.record)
      #expect(rig.app.notes.count == (row.record == "stopped" ? 0 : 1))
      #expect(rig.app.notes.contains { $0.version.hasSuffix("edited") } == row.edited)
    }

    @Test(
      "in a real vault our own update is known after a quit, and text typed after it is not lost",
      arguments: [false, true])
    func updateCutShortInAVault(typedAfter: Bool) async throws {
      let rig = try Rig()
      let vault = try rig.makeVault(folder: "Clients")
      let obsidian = ObsidianDestination(format: .obsidian, trash: Rig.trash)
      rig.sender = rig.makeSender(obsidian)
      let place = NotePlace.obsidian(vaultPath: vault.path, bookmark: nil, folder: "Clients")
      rig.sender.send(rig.meeting, app: .obsidian, place: place, parts: NoteParts())
      #expect(await rig.line() == "saved")
      let receipt = try #require(rig.onDisk?.receipt)
      let file = vault.appending(path: receipt.noteID)

      // The update is in the vault, and our record still says that it is being written.
      rig.source?.summary = "New text"
      let source = try #require(rig.source)
      let note = try #require(
        MeetingNoteBuilder.note(from: source, parts: NoteParts(), headings: .interface))
      _ = await obsidian.update(receipt, with: note, keepOldCopy: false)
      let request = rig.request(.writing, .update, in: place)
      try rig.store.saveSentNote(
        SentNote(pending: request, receipt: receipt), for: .obsidian, meeting: rig.meeting)
      var text = try String(contentsOf: file, encoding: .utf8)
      #expect(text.contains("New text"))
      if typedAfter {
        text += "Typed in Obsidian"
        try text.write(to: file, atomically: true, encoding: .utf8)
      }

      rig.sender = rig.makeSender(obsidian)
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == (typedAfter ? "conflict" : "saved"))
      #expect(rig.record == "sent")
      #expect(try String(contentsOf: file, encoding: .utf8) == text)
      if typedAfter == false {
        #expect(rig.sender.menuState(rig.meeting, .obsidian) == .sent(canUpdate: false))
        rig.sender.undo(rig.meeting, .obsidian)
        #expect(await rig.line() == nil)
      }
    }

    @Test("Replace it is a yes for one write: when its answer is lost we ask again")
    func replaceWithoutAnswer() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.editNote()
      rig.app.answers = [.lostNoAnswer]
      rig.sender.update(rig.meeting, .obsidian)
      rig.sender.replaceTheirs(rig.meeting, .obsidian)
      #expect(await rig.line() == "conflict")
      #expect(rig.app.calls == ["update, old copy kept"])
    }

    @Test("an update that twice gets no answer is unclear, and Send again finishes it")
    func updateTwiceWithoutAnswer() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.answers = [.lostNoAnswer, .lostNoAnswer]
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "unclear")
      #expect(rig.record == "writing unclear")
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.calls == ["update", "update", "update"])
      #expect(rig.app.notes.count == 1)
    }

    @Test(
      "an update or a removal that can still happen has no Cancel, and its end is found later",
      arguments: [Event.update, .undo],
      [
        (NoteSendFailure.serverUnavailable, "unclear"), (.signInNeeded, "signIn"),
        (.vaultMissing, "vaultGone"),
      ])
    func startedChangeCannotBeCanceled(
      _ event: Event, _ problem: (reason: NoteSendFailure, line: String)
    ) async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.answers = [.madeNoAnswer]
      rig.app.beforeWrite = { rig.app.versionAnswer = .unknown(problem.reason) }
      if event == .update {
        rig.sender.update(rig.meeting, .obsidian)
      } else {
        rig.sender.undo(rig.meeting, .obsidian)
      }
      #expect(await rig.line() == problem.line)
      #expect(rig.record == "writing \(problem.reason.rawValue)")
      #expect(!rig.buttons.contains(.cancel))
      #expect(rig.buttons.filter { $0 == .closeUnclear }.count == 1)
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == problem.line)

      rig.app.versionAnswer = nil
      rig.trigger?()
      #expect(await rig.line() == (event == .update ? "saved" : nil))
      #expect(rig.record == (event == .update ? "sent" : "stopped"))
      #expect(rig.app.calls == [event == .update ? "update" : "remove"])
    }

    @Test("a started update can be closed when its vault never comes back")
    func closeStartedUpdate() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.answers = [.lostNoAnswer]
      rig.app.beforeWrite = { rig.app.versionAnswer = .unknown(.vaultMissing) }
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "vaultGone")
      rig.sender.closeUnclear(rig.meeting, .obsidian)
      #expect(await rig.line() == "changed")
      rig.trigger?()
      await rig.sender.waitUntilIdle()
      #expect(rig.app.calls == ["update"])
    }

    @Test("an app that cannot show changes always asks before an update or a removal")
    func editsUnseen() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.versionAnswer = .unknown(.unclear)
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "cannotSeeChanges")
      rig.sender.undo(rig.meeting, .obsidian)
      #expect(await rig.line() == "cannotSeeChanges")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.action == .remove)
      #expect(rig.app.calls.isEmpty)
    }

    @Test("after Undo a rule does not send the meeting again")
    func undoIsFinal() async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "saved")
      #expect(rig.emitted.map(\.by) == [.automatic])
      rig.sender.undo(rig.meeting, .obsidian)
      rig.sender.contentReady(rig.meeting)
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == nil)
      #expect(rig.app.notes.isEmpty)
    }

    // MARK: - By itself

    @Test("a meeting that became ready while the app was closed goes at launch, and only once")
    func readyWhileClosed() async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.automatic = [rig.meeting]
      for _ in 0..<2 {
        rig.sender = rig.makeSender()
        await rig.sender.launch([rig.meeting])
        await rig.sender.waitUntilIdle()
        #expect(rig.record == "sent")
      }
      #expect(rig.app.calls == ["create"])
    }

    @Test("with a rule on, a change around us looks at its meetings also when no note waits")
    func triggerWithoutWaitingNote() async throws {
      let rig = try Rig()
      await rig.sender.launch([rig.meeting])
      #expect(rig.trigger == nil, "no rule: nothing to watch for")
      rig.automatic = []
      rig.sender.lookAtWaiting()
      let trigger = try #require(rig.trigger)
      try rig.put(.owed)
      rig.automatic = [rig.meeting]
      trigger()
      await rig.sender.waitUntilIdle()
      #expect(rig.record == "sent")
    }

    @Test(
      "typed text is saved before an automatic note; a failed save sends nothing and says so",
      arguments: [true, false])
    func automaticSavesTyping(_ saves: Bool) async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.isTypingSaved = false
      rig.typingSaves = saves
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == (saves ? "saved" : "typingNotSaved"))
      #expect(rig.record == (saves ? "sent" : "wanted typingNotSaved"))
      #expect(rig.app.calls == (saves ? ["create"] : []))
      #expect(rig.emitted.map(\.reason) == [saves ? nil : .typingNotSaved])
      guard !saves else { return }
      rig.typingSaves = true
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.calls == ["create"])
    }

    @Test("typed text that cannot be saved is no failure of a note that no rule asks for any more")
    func typingNotSavedAndNotOwed() async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.isTypingSaved = false
      rig.typingSaves = false
      rig.whileSavingTyping = { [unowned rig] in rig.owed = nil }
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == nil)
      #expect(rig.record == "none")
      #expect(rig.app.calls.isEmpty)
      #expect(rig.emitted.isEmpty)
    }

    /// By hand from the plan's table of reasons.
    nonisolated static let waits: [(SendDecision.Reason, MeetingNoteSender.Line.Reason?)] = [
      (.summaryExcerpts, nil), (.summaryOutOfDate, .summaryOutOfDate), (.calendarOff, .calendarOff),
      (.declined, .declined), (.twoEvents, .twoEvents), (.moreThanOneCompany, .severalCompanies),
      (.notConfirmed, .notConfirmed),
    ]

    @Test(
      "a note that a rule holds back says why, and names the client and the folder",
      arguments: waits, ["Acme", nil])
    func heldBack(
      _ why: (SendDecision.Reason, MeetingNoteSender.Line.Reason?), client: String?
    ) async throws {
      let rig = try Rig()
      rig.waiting = .init(reason: why.0, app: .obsidian, place: Rig.place, client: client)
      rig.sender.contentReady(rig.meeting)
      _ = await rig.line()
      let about = MeetingNoteSender.Line.About(
        app: .obsidian, place: "Clients/Acme", action: .create, canChoosePlace: true)
      #expect(
        rig.sender.lines(for: rig.meeting) == [
          why.1.map { .notByItself(about, client: client, $0) } ?? .excerptsOnly(about)
        ])
      #expect(rig.record == "none")
    }

    // MARK: - Problems

    /// The line for each reason, by hand from the plan's table.
    nonisolated static let problems: [(NoteSendFailure, String)] = [
      (.offline, "waiting"), (.serverUnavailable, "waiting"), (.vaultMissing, "vaultGone"),
      (.folderMissing, "folderGone"), (.permissionRefused, "permissionRefused"),
      (.signInNeeded, "signIn"), (.signInUnreadable, "signInUnreadable"),
      (.blockedByAdmin, "blockedByAdmin"), (.placeReadOnly, "placeReadOnly"),
      (.noteLocked, "noteLocked"), (.holdsPages, "holdsPages"), (.holdsFiles, "holdsFiles"),
      (.otherWorkspace, "otherWorkspace"), (.tooLarge, "tooLarge"),
      (.appChanged, "appChanged"), (.writeFailed, "failed"),
    ]

    @Test("a refused send says why, is reported once, and Try now sends it", arguments: problems)
    func refused(_ reason: NoteSendFailure, _ line: String) async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(reason), .refuses(reason)]
      rig.send()
      #expect(await rig.line() == line)
      #expect(rig.record == "wanted \(reason.rawValue)")
      rig.trigger?()
      #expect(await rig.line() == line)
      #expect(rig.emitted.map(\.reason) == (reason.retriesByItself ? [] : [reason]))
      #expect(rig.app.notes.isEmpty)

      #expect(rig.sender.menuState(rig.meeting, .obsidian) == .canSend)

      rig.app.answers = []
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
    }

    @Test("a sign-in to another workspace keeps a note that the user sent; the way back sends it")
    func otherWorkspaceAndBack() async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(.signInNeeded), .refuses(.otherWorkspace)]
      rig.send()
      #expect(await rig.line() == "signIn")
      rig.setup[.obsidian]?.turnOffForOtherWorkspace()
      rig.trigger?()
      #expect(await rig.line() == "otherWorkspace")
      #expect(rig.buttons == [.openSetup, .signIn, .cancel])
      #expect(rig.sender.failures().count == 1)

      rig.setup[.obsidian]?.isOn = true
      rig.trigger?()
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
    }

    @Test("a refused send can be canceled, and then it never goes by itself", arguments: problems)
    func cancelRefused(_ reason: NoteSendFailure, _ line: String) async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(reason)]
      rig.send()
      #expect(await rig.line() == line)
      #expect(rig.buttons.contains(.cancel))
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      rig.trigger?()
      await rig.sender.waitUntilIdle()
      #expect(rig.app.calls == ["create"])
      #expect(rig.app.notes.isEmpty)
    }

    @Test("a refused update can be canceled, and the note stays as it was")
    func cancelRefusedUpdate() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      let note = rig.app.notes
      rig.app.answers = [.refuses(.vaultMissing)]
      rig.sender.update(rig.meeting, .obsidian)
      #expect(await rig.line() == "vaultGone")
      #expect(rig.buttons == [.tryNow, .cancel])
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == "changed")
      rig.trigger?()
      await rig.sender.waitUntilIdle()
      #expect(rig.app.notes == note)
      #expect(rig.app.calls == ["update"])
    }

    @Test("Send after a refused send takes its place, also in another folder")
    func sendAfterRefusal() async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(.folderMissing)]
      rig.send()
      #expect(await rig.line() == "folderGone")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.canChoosePlace == true)
      #expect(rig.sender.place(of: rig.meeting, .obsidian) == Rig.place)
      rig.sender.send(rig.meeting, app: .obsidian, place: Rig.elsewhere, parts: NoteParts())
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.map(\.place) == [Rig.elsewhere])
      #expect(rig.onDisk?.receipt?.place == Rig.elsewhere)
    }

    @Test("saving the client just before Send does not send the refused note to its old folder")
    func changeJustBeforeSend() async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(.vaultMissing)]
      rig.send()
      _ = await rig.line()
      rig.sender.lookAtWaiting()
      rig.sender.send(rig.meeting, app: .obsidian, place: Rig.elsewhere, parts: NoteParts())
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.map(\.place) == [Rig.elsewhere])
      #expect(rig.app.calls == ["create", "create"])
    }

    @Test("offline is tried again after 1, 5 and 30 minutes, then at the next change around us")
    func retries() async throws {
      let rig = try Rig()
      rig.app.answers = Array(repeating: .refuses(.offline), count: 4)
      rig.sleeps = true
      rig.send()
      await MeetingCoordinatorTests.eventually("three retries") {
        rig.app.calls.count == 4 && !rig.sender.hasWorkInFlight
      }
      #expect(rig.slept == [.seconds(60), .seconds(300), .seconds(1800)])
      #expect(await rig.line() == "waiting")
      rig.trigger?()
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
    }

    @Test("typed text that cannot be saved stops the send")
    func typingNotSaved() async throws {
      let rig = try Rig()
      rig.typingSaves = false
      rig.send()
      #expect(await rig.line() == "typingNotSaved")
      #expect(rig.app.calls.isEmpty)
    }

    @Test("an automatic note that fails never goes to another folder by itself")
    func automaticStaysInItsPlace() async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.app.answers = [.refuses(.folderMissing)]
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "folderGone")
      #expect(rig.record == "wanted folderMissing")
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "folderGone")
      #expect(rig.app.calls == ["create"])

      rig.sender.chooseAnotherPlace(rig.meeting, Rig.elsewhere)
      #expect(await rig.line() == "saved")
      #expect(rig.onDisk?.receipt?.place == Rig.elsewhere)
      #expect(rig.emitted.map(\.by) == [.automatic, .click])
    }

    @Test("an automatic note that waited for its turn has the content that is chosen now")
    func automaticHasTheContentChosenNow() async throws {
      let rig = try Rig()
      let before = NoteParts(transcript: true)
      try rig.put(.owed)
      rig.owed?.parts = before
      var looks: [NoteParts?] = []
      rig.whileSavingTyping = { [unowned rig] in
        looks.append(rig.owed?.parts)
        // The user turns the transcript off after the note was made ready, before it is written.
        if looks.count == 2 { rig.owed?.parts = NoteParts() }
      }
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "saved")
      #expect(looks == [before, before])
      #expect(rig.onDisk?.receipt?.parts == NoteParts())
    }

    @Test("a click while an automatic note is made ready takes its place", arguments: [1, 2])
    func clickBeforeAutomaticWrite(_ look: Int) async throws {
      let rig = try Rig()
      try rig.put(.owed)
      var looks = 0
      rig.whileSavingTyping = { [unowned rig] in
        looks += 1
        guard looks == look else { return }
        rig.sender.send(rig.meeting, app: .obsidian, place: Rig.elsewhere, parts: NoteParts())
      }
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "saved")
      #expect(rig.onDisk?.receipt?.place == Rig.elsewhere)
      #expect(rig.app.calls == ["create"])
      #expect(rig.emitted.map(\.by) == [.click])
    }

    @Test(
      "a note whose vault or folder is the problem goes to the new one that its client gets",
      arguments: [NoteSendFailure.vaultMissing, .folderMissing, .placeReadOnly])
    func automaticFollowsTheClient(_ reason: NoteSendFailure) async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.app.answers = [.refuses(reason)]
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == Self.problems.first { $0.0 == reason }?.1)
      rig.owed = rig.request(.wanted, byClick: false, in: Rig.elsewhere)
      rig.trigger?()
      #expect(await rig.line() == "saved")
      #expect(rig.onDisk?.receipt?.place == Rig.elsewhere)
      #expect(rig.app.notes.count == 1)
    }

    @Test("a failed automatic note is tried again at the next launch while its rule asks for it")
    func automaticAtNextLaunch() async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.app.answers = [.refuses(.offline)]
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "waiting")

      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "saved")
      #expect(rig.emitted.map(\.by) == [.automatic])
    }

    @Test(
      "an automatic write that may have happened is not made again when no rule asks for it there",
      arguments: [FakeNotesApp.Answer.stopsBefore, .lostNoAnswer], [nil, Rig.elsewhere])
    func automaticWriteNotOwedAnyMore(
      _ answer: FakeNotesApp.Answer, newPlace: NotePlace?
    ) async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.app.answers = [answer]
      rig.app.beforeWrite = { [unowned rig] in
        rig.owed = newPlace.map { rig.request(.wanted, byClick: false, in: $0) }
      }
      rig.sender.contentReady(rig.meeting)
      await MeetingCoordinatorTests.eventually("the rule changed") {
        rig.app.calls == ["create"] && rig.owed?.place == newPlace
      }
      if answer == .stopsBefore {
        rig.sender = rig.makeSender()
        await rig.sender.launch([rig.meeting])
      }
      #expect(await rig.line() == (newPlace == nil ? "notSent" : "failed"))
      rig.trigger?()
      await rig.sender.waitUntilIdle()
      #expect(rig.app.calls == ["create"])
      #expect(rig.app.notes.isEmpty)
      #expect(rig.record == "wanted writeFailed")
      #expect(rig.onDisk?.pending?.place == Rig.place)
      #expect(rig.onDisk?.pending?.byClick == false)
    }

    enum Button: CaseIterable {
      case tryNow, withoutTranscript, createFolder, chooseFolder, sendInMenu
    }

    @Test(
      "a failed automatic note that no rule asks for any more keeps its place and waits for a click",
      arguments: Button.allCases)
    func automaticNotOwedAnyMore(_ button: Button) async throws {
      let rig = try Rig()
      try rig.put(.owed)
      rig.app.answers = [.refuses(.vaultMissing)]
      rig.sender.contentReady(rig.meeting)
      #expect(await rig.line() == "vaultGone")

      rig.owed = nil
      rig.setup[.obsidian]?.meetings =
        .obsidian(vaultPath: "/v", bookmark: nil, folder: "Meetings")
      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "notSent")
      rig.trigger?()
      #expect(await rig.line() == "notSent")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.place == Rig.place.displayName)
      #expect(rig.sender.menuState(rig.meeting, .obsidian) == .canSend)
      #expect(rig.app.calls == ["create"])

      switch button {
      case .tryNow: rig.sender.tryNow(rig.meeting, .obsidian)
      case .withoutTranscript: rig.sender.sendWithoutTranscript(rig.meeting, .obsidian)
      case .createFolder: rig.sender.createMissingFolder(rig.meeting, .obsidian)
      case .chooseFolder: rig.sender.chooseAnotherPlace(rig.meeting, Rig.elsewhere)
      case .sendInMenu: rig.send()
      }
      #expect(await rig.line() == "saved")
      #expect(
        rig.onDisk?.receipt?.place == (button == .chooseFolder ? Rig.elsewhere : Rig.place))
      #expect(rig.emitted.last?.by == .click)
    }

    @Test("in Notion a missing page is made again in the root page, and never the root page itself")
    func missingNotionPage() async throws {
      let notion = try await NotionRig()
      notion.notion.add(1, "Meetings")
      notion.notion.add(2, "Acme", under: FakeNotion.id(1))
      notion.notion.edit(FakeNotion.id(2)) { $0.isInTrash = true }
      let root = NotePlace.notion(pageID: FakeNotion.id(1), name: "Meetings")
      let rig = try Rig()
      rig.setup[.notion] = .init(isOn: true, parts: NoteParts(), meetings: root)
      rig.sender = rig.makeSender(notion.destination)
      rig.sender.send(
        rig.meeting, app: .notion, place: .notion(pageID: FakeNotion.id(2), name: "Acme"),
        parts: NoteParts())
      #expect(await rig.line() == "folderGone")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.isRootPage == false)

      rig.sender.createMissingFolder(rig.meeting, .notion)
      #expect(await rig.line() == "saved")
      #expect(notion.notion.children(of: FakeNotion.id(1)).map(\.title) == ["Acme", "Acme"])
      #expect(rig.sender.lines(for: rig.meeting).first?.about.place == "Acme")
      let made = await rig.sender.makePlace(named: "meetings", beside: root)
      #expect(made == .success(root))
    }

    @Test("when Notion's root page is gone, the line leads to the setup, and then to the new page")
    func missingRootPage() async throws {
      let notion = try await NotionRig()
      notion.notion.add(1, "Meetings")
      notion.notion.add(2, "Meetings")
      notion.notion.edit(FakeNotion.id(1)) { $0.isInTrash = true }
      let old = NotePlace.notion(pageID: FakeNotion.id(1), name: "Meetings")
      let new = NotePlace.notion(pageID: FakeNotion.id(2), name: "Meetings")
      let rig = try Rig()
      rig.setup[.notion] = .init(isOn: true, parts: NoteParts(), meetings: old)
      rig.sender = rig.makeSender(notion.destination)
      rig.sender.send(rig.meeting, app: .notion, place: old, parts: NoteParts())
      #expect(await rig.line() == "folderGone")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.isRootPage == true)

      rig.setup[.notion]?.meetings = new
      #expect(rig.sender.lines(for: rig.meeting).first?.about.isRootPage == false)
      rig.sender.createMissingFolder(rig.meeting, .notion)
      #expect(await rig.line() == "saved")
      #expect(notion.notion.children(of: FakeNotion.id(2)).map(\.title) == ["Pricing"])
    }

    @Test("a note that is too large can go without its transcript")
    func withoutTranscript() async throws {
      let rig = try Rig()
      rig.app.answers = [.refuses(.tooLarge)]
      rig.send(parts: NoteParts(transcript: true))
      #expect(await rig.line() == "tooLarge")
      rig.sender.sendWithoutTranscript(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.onDisk?.receipt?.parts == NoteParts(transcript: false))
    }

    @Test("Open shows the note; a note that is gone there can be sent again")
    func openAndGone() async throws {
      let rig = try Rig()
      try rig.put(.sent)
      rig.sender.open(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.shown == [FakeNotesApp.address])

      rig.app.notes = []
      rig.sender.open(rig.meeting, .obsidian)
      #expect(await rig.line() == "noteGone")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.canChoosePlace == false)
      #expect(rig.sender.place(of: rig.meeting, .obsidian) == Rig.place)
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.app.notes.count == 1)
      #expect(rig.record == "sent")
    }

    @Test("Send again makes no second note when the user has put the first one back")
    func noteWasPutBack() async throws {
      let rig = try Rig()
      try rig.put(.sent)
      let note = rig.app.notes
      rig.app.notes = []
      rig.sender.open(rig.meeting, .obsidian)
      #expect(await rig.line() == "noteGone")
      #expect(rig.buttons == [.sendAgain])

      // Nobody can say whether it is there, so nothing is made and nothing waits.
      rig.app.versionAnswer = .unknown(.serverUnavailable)
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == "notSent")
      #expect(rig.buttons == [.tryNow])
      #expect(rig.onDisk?.pending == nil)

      rig.app.versionAnswer = nil
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "noteGone")
      rig.app.notes = note
      rig.sender.sendAgain(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.shown == [FakeNotesApp.address])
      #expect(rig.app.notes == note)
      #expect(rig.app.calls.isEmpty)
      #expect(rig.record == "sent")
    }

    @Test("with two copies of a note, Open shows the app, and no button leads nowhere")
    func twoCopies() async throws {
      let rig = try Rig()
      try rig.put(.changed)
      rig.app.openingAnswer = .failed(.unclear)
      rig.sender.open(rig.meeting, .obsidian)
      #expect(await rig.line() == "changed")
      #expect(rig.shownApps == [.obsidian])

      rig.app.versionAnswer = .unknown(.unclear)
      rig.app.answers = [.refuses(.unclear)]
      rig.sender.update(rig.meeting, .obsidian)
      rig.sender.replaceTheirs(rig.meeting, .obsidian)
      #expect(await rig.line() == "failed")
      #expect(rig.record == "wanted writeFailed")
      rig.app.versionAnswer = nil
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
    }

    @Test("a sent note is followed to the vault that was chosen again at its new place")
    func vaultAtANewPlace() async throws {
      let rig = try Rig()
      let vault = try rig.makeVault(folder: "Clients")
      rig.sender = rig.makeSender(ObsidianDestination(format: .obsidian, trash: Rig.trash))
      let place = NotePlace.obsidian(vaultPath: vault.path, bookmark: nil, folder: "Clients")
      rig.sender.send(rig.meeting, app: .obsidian, place: place, parts: NoteParts())
      #expect(await rig.line() == "saved")
      rig.sender.pageLeft(rig.meeting)
      let moved = vault.deletingLastPathComponent().appending(path: "moved-\(UUID().uuidString)")
      try FileManager.default.moveItem(at: vault, to: moved)

      rig.sender.open(rig.meeting, .obsidian)
      #expect(await rig.line() == "vaultGone")
      #expect(rig.sender.lines(for: rig.meeting).first?.about.action == nil)
      rig.setup[.obsidian]?.meetings = .obsidian(
        vaultPath: moved.path, bookmark: nil, folder: "Meetings")
      rig.sender.tryNow(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.shown.count == 1)
      #expect(rig.onDisk?.receipt?.place.displayName == "Clients")
      rig.sender.undo(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.record == "stopped")
      #expect(
        try FileManager.default.contentsOfDirectory(
          atPath: moved.appending(path: "Clients").path) == [])
    }

    @Test("after a quit the note waits while the meeting is in work, and can be canceled")
    func inWorkAfterAQuit() async throws {
      let rig = try Rig()
      try rig.put(.writing)
      rig.source = nil
      await rig.sender.launch([rig.meeting])
      #expect(await rig.line() == "waiting")
      #expect(rig.record == "wanted")
      rig.sender.cancel(rig.meeting, .obsidian)
      #expect(await rig.line() == nil)
      #expect(rig.app.calls.isEmpty)
    }

    @Test("Create folder makes the missing folders in a real vault and sends the note there")
    func createMissingFolder() async throws {
      let rig = try Rig()
      let vault = try rig.makeVault()
      rig.sender = rig.makeSender(ObsidianDestination())
      let place = NotePlace.obsidian(vaultPath: vault.path, bookmark: nil, folder: "Clients/Acme")
      rig.sender.send(rig.meeting, app: .obsidian, place: place, parts: NoteParts())
      #expect(await rig.line() == "folderGone")
      rig.sender.createMissingFolder(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      let files = try FileManager.default.contentsOfDirectory(
        atPath: vault.appending(path: "Clients/Acme").path)
      #expect(files.count == 1)
      #expect(rig.onDisk?.receipt?.place.displayName == "Clients/Acme")
    }

    @Test("a folder that is made again is the folder of its clients too, for their next notes")
    func clientFollowsNewFolder() async throws {
      let rig = try Rig()
      let page = NotePlace.notion(pageID: "p", name: "Beta")
      rig.setup.clients.append(.init(name: "Beta", domains: ["beta.example"], place: page))
      rig.app.answers = [.refuses(.folderMissing)]
      rig.send()
      #expect(await rig.line() == "folderGone")
      // In Notes and in Notion, a new folder of the same name has a new address.
      rig.app.newFolder = Rig.elsewhere
      rig.sender.createMissingFolder(rig.meeting, .obsidian)
      #expect(await rig.line() == "saved")
      #expect(rig.setup.clients.map(\.place) == [Rig.elsewhere, page])
      #expect(rig.setup[.obsidian]?.meetings == Rig.elsewhere)
    }

    // MARK: - The menu and leaving the page

    @Test("the menu knows what can be done now")
    func menu() async throws {
      let rig = try Rig()
      func state() async -> MeetingNoteSender.MenuState {
        _ = await rig.line()
        return rig.sender.menuState(rig.meeting, .obsidian)
      }
      #expect(await state() == .canSend)
      let source = rig.source
      rig.source = nil
      #expect(await state() == .cannotSendNow)
      rig.source = source
      rig.setup[.obsidian]?.isOn = false
      #expect(await state() == .notSetUp)
      rig.setup[.obsidian]?.isOn = true
      rig.send()
      #expect(await state() == .sent(canUpdate: false))
      rig.source?.summary = "New text"
      #expect(await state() == .sent(canUpdate: true))
      rig.setup[.obsidian]?.isOn = false
      #expect(await state() == .sent(canUpdate: false))
    }

    @Test("redraws do not read the meeting again; a change does, and tells the page")
    func contentReadOnce() async throws {
      let rig = try Rig()
      rig.send()
      #expect(await rig.line() == "saved")
      func draw() -> MeetingNoteSender.MenuState {
        _ = rig.sender.lines(for: rig.meeting)
        return rig.sender.menuState(rig.meeting, .obsidian)
      }
      #expect(draw() == .sent(canUpdate: false))
      let reads = rig.sourceReads
      #expect(draw() == .sent(canUpdate: false))
      withObservationTracking {
        _ = draw()
      } onChange: {
        Task { @MainActor in rig.isToldToDraw = true }
      }
      #expect(rig.sourceReads == reads)

      rig.source?.summary = "New text"
      await MeetingCoordinatorTests.eventually("the page is told") { rig.isToldToDraw }
      #expect(draw() == .sent(canUpdate: true))
      #expect(draw() == .sent(canUpdate: true))
      #expect(rig.sourceReads == reads + 1)
    }

    @Test("Saved shows until the page is left")
    func pageLeft() async throws {
      let rig = try Rig()
      rig.send()
      #expect(await rig.line() == "saved")
      rig.sender.pageLeft(rig.meeting)
      #expect(await rig.line() == nil)
      #expect(rig.record == "sent")
    }
  }

  /// One meeting on disk, a notes app in memory, and a sender between them.
  @MainActor
  @Observable
  private final class Rig {
    nonisolated static let place = NotePlace.obsidian(
      vaultPath: "/v", bookmark: nil, folder: "Clients/Acme")
    nonisolated static let elsewhere = NotePlace.obsidian(
      vaultPath: "/other", bookmark: nil, folder: "Elsewhere")

    let store: MeetingStore
    let meeting: UUID
    let app = FakeNotesApp()
    var setup = NoteAppsSetup()
    var source: MeetingNoteSource? = MeetingNoteSource(
      title: "Pricing", date: Date(timeIntervalSince1970: 1_798_000_000), summary: "We agreed.")
    @ObservationIgnored var sourceReads = 0
    var isToldToDraw = false
    /// What a rule asks for, or why it waits.
    var owed: PendingNote?
    var waiting: SendDecision.Waiting?
    /// The meetings that a rule may send. Nil: no rule is on.
    var automatic: [UUID]?
    var exists = true
    var typingSaves = true
    /// False: a decision for writing finds typed text that is not saved.
    var isTypingSaved = true
    @ObservationIgnored var whileSavingTyping: (@MainActor () -> Void)?
    /// True: a retry's time passes at once. False: it never does.
    var sleeps = false
    var slept: [Duration] = []
    var shown: [URL] = []
    var shownApps: [NoteApp] = []
    var emitted: [MeetingNoteSentTelemetry] = []
    var trigger: (@MainActor () -> Void)?
    @ObservationIgnored lazy var sender = makeSender()
    /// Nothing goes to the Mac's own Trash.
    nonisolated static let trash: @Sendable (URL) throws -> Void = {
      try FileManager.default.removeItem(at: $0)
    }

    init() throws {
      store = MeetingStore(
        root: TestTemporaryDirectory.url.appending(path: "NoteSender-\(UUID().uuidString)"))
      meeting = try Self.addMeeting(to: store)
      setup[.obsidian] = .init(isOn: true, parts: NoteParts(), meetings: Self.place)
      setup.clients = [.init(name: "Acme", domains: ["acme.example"], place: Self.place)]
    }

    private static func addMeeting(to store: MeetingStore) throws -> UUID {
      let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      try store.create(record)
      return record.id
    }

    func addMeeting() throws -> UUID { try Self.addMeeting(to: store) }

    func makeSender(_ destination: (any NoteDestination)? = nil) -> MeetingNoteSender {
      MeetingNoteSender(
        dependencies: .init(
          destinations: [(destination ?? app).app: destination ?? app],
          setup: { [self] in setup },
          placeMadeAgain: { [self] in setup.replace($0, with: $1) },
          exists: { [self] _ in exists },
          source: { [self] _ in
            sourceReads += 1
            return source
          },
          flushTyping: { [self] _ in
            whileSavingTyping?()
            if typingSaves { isTypingSaved = true }
            return typingSaves
          },
          decide: { [self] _, _, forWriting in
            if let waiting { return .waits(waiting) }
            guard let owed, isTypingSaved || !forWriting else { return .nothing }
            return .owed(.init(app: owed.place.app, place: owed.place, parts: owed.parts))
          },
          automaticMeetings: { [self] in automatic },
          records: MeetingNoteRecords(
            writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) })),
          show: { [self] url, _ in shown.append(url) }, showApp: { [self] in shownApps.append($0) },
          watch: { [self] in
            trigger = $0
            return nil
          },
          now: { Date(timeIntervalSince1970: 1_798_000_100) },
          sleep: { @MainActor [self] duration in
            slept.append(duration)
            if !sleeps { throw CancellationError() }
          },
          emit: { [self] in emitted.append($0) }, log: { _ in }))
    }

    func send(_ id: UUID? = nil, parts: NoteParts = NoteParts()) {
      sender.send(id ?? meeting, app: .obsidian, place: Self.place, parts: parts)
    }

    /// The first line's name once everything asked for has ended.
    func line() async -> String? {
      _ = sender.lines(for: meeting)
      await sender.waitUntilIdle()
      return sender.lines(for: meeting).first.map {
        String(String(describing: $0).prefix { $0 != "(" })
      }
    }

    /// The buttons of the first line, as the page shows them.
    var buttons: [MeetingSendAction] {
      sender.lines(for: meeting).first.map {
        MeetingSendCopy.content(for: $0).buttons.map(\.action)
      } ?? []
    }

    var onDisk: SentNote? {
      guard case .loaded(let notes) = store.loadSentNotes(meeting: meeting) else { return nil }
      return notes[.obsidian]
    }

    /// Our file in words: the state, then the reason of its problem.
    var record: String {
      guard FileManager.default.fileExists(atPath: store.folder(for: meeting).path) else {
        return "gone"
      }
      let note = onDisk
      let state =
        note?.pending?.phase.rawValue ?? (note?.receipt != nil ? "sent" : nil)
        ?? (note?.stoppedAt != nil ? "stopped" : "none")
      return [state, note?.problem?.reason.rawValue].compactMap { $0 }.joined(separator: " ")
    }

    func request(
      _ phase: PendingNote.Phase, _ action: PendingNote.Action = .create, byClick: Bool = true,
      in place: NotePlace = place
    ) -> PendingNote {
      PendingNote(
        phase: phase, action: action, byClick: byClick, place: place, parts: NoteParts(),
        title: "Pricing", sourceHash: "old", at: Date(timeIntervalSince1970: 0))
    }

    /// An empty Obsidian vault on disk, with `folder` in it.
    func makeVault(folder: String? = nil) throws -> URL {
      let vault = TestTemporaryDirectory.url.appending(path: "vault-\(UUID().uuidString)")
      for name in [".obsidian", folder].compactMap(\.self) {
        try FileManager.default.createDirectory(
          at: vault.appending(path: name), withIntermediateDirectories: true)
      }
      return vault
    }

    /// Writes the files of a state as an earlier launch left them.
    func put(_ state: MeetingNoteSenderTests.State) throws {
      var note = SentNote()
      switch state {
      case .none: return
      case .owed:
        owed = request(.wanted, byClick: false)
        return
      case .wanted: note.pending = request(.wanted)
      case .writing: note.pending = request(.writing)
      case .unclear:
        note.pending = request(.writing)
        note.problem = NoteProblem(reason: .unclear, at: Date(timeIntervalSince1970: 0))
        app.findAnswer = .unknown(.unclear)
      case .sent, .changed:
        let marker = UUID()
        let made = app.add(marker, title: "Pricing", in: Self.place)
        note.receipt = NoteReceipt(
          markerID: marker, noteID: made.noteID, place: Self.place, title: "Pricing",
          parts: NoteParts(),
          sourceHash: state == .changed
            ? "old" : MeetingNoteBuilder.sourceHash(of: source!, parts: NoteParts()),
          theirVersion: made.version, sentAt: Date(timeIntervalSince1970: 0))
      case .stopped:
        owed = request(.wanted, byClick: false)
        note.stoppedAt = Date(timeIntervalSince1970: 0)
      }
      try store.saveSentNote(note, for: .obsidian, meeting: meeting)
    }

    func deleteMeeting() async throws {
      sender.look(meeting)
      exists = false
      await sender.cancelAndWait(meeting)
      try FileManager.default.removeItem(at: store.folder(for: meeting))
    }

    /// A folder that cannot be written fails every save of our record, and no read.
    func lockFolder(_ locked: Bool) throws {
      try FileManager.default.setAttributes(
        [.posixPermissions: locked ? 0o500 : 0o700], ofItemAtPath: store.folder(for: meeting).path)
    }
  }
#endif

/// A notes app that does what a test says.
@MainActor
@Observable
final class FakeNotesApp: NoteVersionPredicting {
  enum Answer: Equatable {
    case refuses(NoteSendFailure)
    case madeNoAnswer, lostNoAnswer
    /// Our app ends before or after the note is made: no answer ever comes.
    case stopsBefore, stopsAfter
  }
  struct Made: Equatable {
    let marker: UUID
    let noteID: String
    let place: NotePlace
    var title: String
    var version: String
    var written: WrittenNote { WrittenNote(noteID: noteID, title: title, version: version) }
  }
  static let address = URL(string: "obsidian://open?path=note")!

  nonisolated let app = NoteApp.obsidian
  var notes: [Made] = []
  /// The writes that were asked for.
  var calls: [String] = []
  /// What the next writes do. Empty: they work.
  var answers: [Answer] = []
  /// Replaces the search by marker, and the version of the note.
  var findAnswer: NoteLookup?
  var versionAnswer: NoteVersion?
  var openingAnswer: NoteOpening?
  var hasNoTrash = false
  /// Places that cannot be searched now.
  var unreachable: Set<NotePlace> = []
  /// What Create folder makes. Nil: the same place.
  var newFolder: NotePlace?
  @ObservationIgnored var beforeWrite: (() async -> Void)?

  func add(
    _ marker: UUID, title: String, in place: NotePlace, version: String = "v1"
  ) -> Made {
    let made = Made(
      marker: marker, noteID: "Acme/\(notes.count).md", place: place, title: title,
      version: version)
    notes.append(made)
    return made
  }

  func editNote() { notes[0].version += " edited" }

  /// `change` makes the note and returns the answer that says so.
  private func write<T: Sendable>(
    _ call: String, _ change: () -> T, refused: (NoteSendFailure) -> T, noAnswer: T
  ) async -> T {
    calls.append(call)
    await beforeWrite?()
    guard !answers.isEmpty else { return change() }
    switch answers.removeFirst() {
    case .refuses(let reason): return refused(reason)
    case .madeNoAnswer:
      _ = change()
      return noAnswer
    case .lostNoAnswer: return noAnswer
    case .stopsBefore: return await withUnsafeContinuation { (_: UnsafeContinuation<T, Never>) in }
    case .stopsAfter:
      _ = change()
      return await withUnsafeContinuation { (_: UnsafeContinuation<T, Never>) in }
    }
  }

  func find(_ attempt: PendingNote) async -> NoteLookup {
    if let findAnswer { return findAnswer }
    if unreachable.contains(attempt.place) { return .unknown(.vaultMissing) }
    return notes.first { $0.marker == attempt.id && $0.place == attempt.place }
      .map { .found($0.written) } ?? .absent
  }

  func create(_ note: MeetingNote, attempt: PendingNote) async -> NoteWrite {
    await write(
      "create",
      {
        .written(
          add(
            attempt.id, title: note.title, in: attempt.place,
            version: version(holding: note, marker: attempt.id)
          ).written)
      },
      refused: { .nothingWritten($0) }, noAnswer: .noAnswer)
  }

  func version(of receipt: NoteReceipt) async -> NoteVersion {
    if let versionAnswer { return versionAnswer }
    return notes.first { $0.noteID == receipt.noteID }.map { .version($0.version) } ?? .missing
  }

  nonisolated func version(holding note: MeetingNote, marker: UUID) -> String {
    String(describing: note)
  }

  func update(
    _ receipt: NoteReceipt, with note: MeetingNote, keepOldCopy: Bool
  ) async -> NoteWrite {
    await write(
      keepOldCopy ? "update, old copy kept" : "update",
      {
        guard let index = notes.firstIndex(where: { $0.noteID == receipt.noteID }) else {
          return .nothingWritten(.noteMissing)
        }
        notes[index].version = version(holding: note, marker: receipt.markerID)
        return .written(notes[index].written)
      }, refused: { .nothingWritten($0) }, noAnswer: .noAnswer)
  }

  func remove(_ receipt: NoteReceipt) async -> NoteRemoval {
    await write(
      "remove",
      {
        notes.removeAll { $0.noteID == receipt.noteID }
        return .removed
      }, refused: { .notRemoved($0) }, noAnswer: .noAnswer)
  }

  func removesForGood(_ receipt: NoteReceipt) async -> Bool { hasNoTrash }

  func opening(_ receipt: NoteReceipt) async -> NoteOpening {
    if let openingAnswer { return openingAnswer }
    return notes.contains { $0.noteID == receipt.noteID }
      ? .open(Self.address, orShow: nil) : .missing
  }

  func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    .success([])
  }

  func makePlace(
    named name: String, beside place: NotePlace
  ) async -> Result<NotePlace, NoteSendFailure> { .success(newFolder ?? place) }
}
