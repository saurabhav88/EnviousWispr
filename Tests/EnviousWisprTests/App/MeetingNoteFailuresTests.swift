import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprNoteApps
@testable import EnviousWisprStorage

#if DEBUG
  /// #5652: when these fail, a failed note is never seen, or the line above the Meetings list
  /// comes back after Close.
  @MainActor
  @Suite("Notes that were not sent (#5652)", .tags(.productOutcome), .timeLimit(.minutes(1)))
  struct MeetingNoteFailuresTests {

    enum Counted: Equatable { case no, notSent, unconfirmed }

    struct Row: CustomTestStringConvertible {
      let testDescription: String
      var phase: PendingNote.Phase? = .wanted
      var action = PendingNote.Action.create
      var byClick = true
      var reason: NoteSendFailure? = .folderMissing
      var ruleStillAsks = false
      var appIsOn = true
      var isDeleted = false
      let counted: Counted
    }

    nonisolated static let table: [Row] = [
      Row(testDescription: "a click's note that was refused", counted: .notSent),
      Row(
        testDescription: "an automatic note that was refused", byClick: false, reason: .writeFailed,
        ruleStillAsks: true, counted: .notSent),
      Row(testDescription: "a note that only waits", reason: .offline, counted: .no),
      Row(
        testDescription: "an automatic note that waits", byClick: false, reason: .offline,
        ruleStillAsks: true, counted: .no),
      Row(
        testDescription: "an automatic note whose time is over", byClick: false, reason: .offline,
        counted: .notSent),
      Row(
        testDescription: "a note that could not be confirmed", phase: .writing, reason: .unclear,
        counted: .unconfirmed),
      Row(
        testDescription: "a started write whose vault is gone", phase: .writing,
        reason: .vaultMissing, counted: .unconfirmed),
      Row(testDescription: "a write that runs", phase: .writing, reason: nil, counted: .no),
      Row(testDescription: "a request without a problem", reason: nil, counted: .no),
      Row(testDescription: "a failed update", action: .update, counted: .no),
      Row(testDescription: "a failed removal", action: .remove, counted: .no),
      Row(
        testDescription: "a sent note that is gone there", phase: nil, reason: .noteMissing,
        counted: .no),
      Row(testDescription: "a note of an app that is off", appIsOn: false, counted: .no),
      Row(testDescription: "a meeting that is being deleted", isDeleted: true, counted: .no),
    ]

    @Test("only a new note that needs the user is counted", arguments: table)
    func counts(_ row: Row) async throws {
      let rig = try Rig()
      var note = SentNote()
      note.pending = row.phase.map {
        PendingNote(
          phase: $0, action: row.action, byClick: row.byClick, place: Rig.place,
          parts: NoteParts(), title: "Pricing", sourceHash: "h", at: rig.clock.date)
      }
      note.problem = row.reason.map { NoteProblem(reason: $0, at: rig.clock.date) }
      try rig.store.saveSentNote(note, for: .obsidian, meeting: rig.meeting)
      rig.ruleAsks = row.ruleStillAsks
      rig.setup[.obsidian]?.isOn = row.appIsOn
      await rig.read()
      rig.exists = !row.isDeleted

      let found = rig.sender.failures()
      #expect(found.count == (row.counted == .no ? 0 : 1))
      #expect(found.first?.couldNotConfirm != (row.counted == .notSent))
      #expect(found.allSatisfy { $0.meetingID == rig.meeting && $0.app == .obsidian })
    }

    @Test("after Close the same failure stays hidden, also after a new launch; a newer one shows")
    func closeHolds() async throws {
      let rig = try Rig()
      let model = NoteAppsModel(
        store: NoteAppsStore(directory: rig.store.root.appending(path: "setup")),
        now: { rig.clock.date })
      var summary: MeetingNoteFailureSummary? {
        MeetingNoteFailureSummary(
          rig.sender.failures(), closedAt: model.setup.failureLineClosedAt)
      }

      rig.app.answers = [.refuses(.vaultMissing)]
      rig.sender.send(rig.meeting, app: .obsidian, place: Rig.place, parts: NoteParts())
      await rig.sender.waitUntilIdle()
      #expect(summary?.newestMeetingID == rig.meeting)
      let first = rig.sender.failures().first?.at

      rig.clock.date += 10
      #expect(model.closeFailureLine())
      #expect(summary == nil)

      rig.clock.date += 10
      rig.app.answers = [.refuses(.vaultMissing)]
      rig.sender.tryNow(rig.meeting, .obsidian)
      await rig.sender.waitUntilIdle()
      #expect(rig.app.calls == ["create", "create"])
      #expect(rig.sender.failures().first?.at == first)
      #expect(summary == nil)

      rig.clock.date += 10
      rig.app.answers = [.refuses(.vaultMissing)]
      rig.sender = rig.makeSender()
      await rig.sender.launch([rig.meeting])
      await rig.sender.waitUntilIdle()
      #expect(rig.app.calls.count == 3)
      #expect(rig.sender.failures().first?.at == first)
      #expect(summary == nil)

      rig.clock.date += 10
      rig.app.answers = [.refuses(.folderMissing)]
      rig.sender.tryNow(rig.meeting, .obsidian)
      await rig.sender.waitUntilIdle()
      #expect(rig.sender.failures().first?.at == rig.clock.date)
      #expect(summary?.count == 1)
    }

    @Test("a note whose time ended after Close shows, and a second Close hides it")
    func timeEndedAfterClose() async throws {
      let rig = try Rig()
      let end = rig.clock.date + 100
      var note = SentNote()
      note.pending = PendingNote(
        phase: .wanted, action: .create, byClick: false, place: Rig.place, parts: NoteParts(),
        title: "Pricing", sourceHash: "h", at: rig.clock.date)
      note.problem = NoteProblem(reason: .offline, at: rig.clock.date)
      try rig.store.saveSentNote(note, for: .obsidian, meeting: rig.meeting)
      rig.automaticEnds = end
      rig.ruleAsks = true
      await rig.read()
      #expect(rig.sender.failures().isEmpty, "a rule still sends it")

      let closedBefore = rig.clock.date + 10
      rig.clock.date = end + 5
      rig.ruleAsks = false
      #expect(MeetingNoteFailureSummary(rig.sender.failures(), closedAt: closedBefore)?.count == 1)
      #expect(MeetingNoteFailureSummary(rig.sender.failures(), closedAt: rig.clock.date) == nil)
    }

    @Test("a note whose rule was turned off counts from its problem, not from a later day")
    func ruleTurnedOff() async throws {
      let rig = try Rig()
      let began = rig.clock.date
      var note = SentNote()
      note.pending = PendingNote(
        phase: .wanted, action: .create, byClick: false, place: Rig.place, parts: NoteParts(),
        title: "Pricing", sourceHash: "h", at: began)
      note.problem = NoteProblem(reason: .offline, at: began)
      try rig.store.saveSentNote(note, for: .obsidian, meeting: rig.meeting)
      rig.automaticEnds = began + 100
      rig.clock.date = began + 10
      await rig.read()
      #expect(rig.sender.failures().first?.at == began)
    }

    /// One meeting on disk and a sender that reads it.
    @MainActor
    private final class Rig {
      static let place = NotePlace.obsidian(vaultPath: "/v", bookmark: nil, folder: "Meetings")

      final class Clock {
        var date = Date(timeIntervalSince1970: 1_798_000_000)
      }

      let store: MeetingStore
      let meeting: UUID
      let app = FakeNotesApp()
      let clock = Clock()
      var setup = NoteAppsSetup()
      var ruleAsks = false
      var automaticEnds: Date?
      var exists = true
      lazy var sender = makeSender()

      init() throws {
        store = MeetingStore(
          root: TestTemporaryDirectory.url.appending(path: "NoteFailures-\(UUID().uuidString)"))
        let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
        try store.create(record)
        meeting = record.id
        setup[.obsidian] = .init(isOn: true, parts: NoteParts(), meetings: Self.place)
      }

      func makeSender() -> MeetingNoteSender {
        MeetingNoteSender(
          dependencies: .init(
            destinations: [.obsidian: app], setup: { [self] in setup },
            exists: { [self] _ in exists },
            source: { _ in
              MeetingNoteSource(
                title: "Pricing", date: Date(timeIntervalSince1970: 1_798_000_000),
                summary: "We agreed.")
            },
            flushTyping: { _ in true },
            decide: { [self] _, _, _ in
              ruleAsks
                ? .owed(.init(app: .obsidian, place: Self.place, parts: NoteParts())) : .nothing
            },
            automaticEnds: { [self] _ in automaticEnds },
            records: MeetingNoteRecords(
              writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) })),
            show: { _, _ in }, showApp: { _ in }, watch: { _ in nil },
            now: { [clock] in clock.date }, sleep: { _ in throw CancellationError() },
            emit: { _ in }, log: { _ in }))
      }

      /// Reads the meeting's record into memory and writes nothing.
      func read() async {
        _ = sender.lines(for: meeting)
        await sender.waitUntilIdle()
      }
    }
  }
#endif
