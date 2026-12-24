import EnviousWisprAppKitTestSupport
import EnviousWisprNoteApps
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprStorage

/// #5652: when these fail, a note goes to the wrong folder or never goes.
@MainActor
@Suite("What lets a note go by itself (#5652)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingSendRulesTests {
  nonisolated static let now = Date(timeIntervalSince1970: 1_798_027_200)
  nonisolated static let day: TimeInterval = 24 * 60 * 60

  static func folder(_ name: String) -> NotePlace {
    .obsidian(vaultPath: "/v", bookmark: nil, folder: name)
  }

  static func goes(to name: String, _ parts: NoteParts = NoteParts()) -> SendDecision.Decision {
    .owed(
      .init(
        app: .obsidian, place: folder(name), parts: parts, client: name == "Meetings" ? nil : acme))
  }

  static let acme = UUID()

  /// The saved calendar facts of a call with Dana of Acme. Bo of another company declined.
  static func callFacts() -> [MeetingFact] {
    func person(
      _ name: String, _ email: String, isSelf: Bool = false,
      status: AttendeeFact.Status = .accepted
    ) -> MeetingFact {
      AttendeeFact(
        name: name, email: email, role: .required, status: status, isSelf: isSelf,
        isOrganizer: isSelf
      ).fact(source: MeetingFact.eventKitSource, capturedAt: now)
    }
    return [
      CalendarEventFact(title: "Sync", start: now, end: now, rivalEvents: 0, isCanceled: false)
        .fact(source: MeetingFact.eventKitSource, capturedAt: now),
      person("Me Myself", "me@ourco.com", isSelf: true), person("Dana Lee", "dana@acme.com"),
      person("Bo", "bo@other.org", status: .declined),
    ]
  }

  // MARK: - Nothing goes before everything is read

  enum Missing: CaseIterable {
    case documents
    /// The facts of the meeting were saved just now, and its documents are not read yet.
    case context
    case ownDomains, callNames, calendarAccess
  }

  /// "Everyone else" is on, so a thing taken as empty would send the note to Meetings.
  @Test(
    "nothing goes until everything is read, and then the client gets the note",
    arguments: Missing.allCases)
  func notReadYet(_ missing: Missing) async throws {
    let world = try World(missing: missing, facts: missing == .context ? nil : Self.callFacts())
    if missing == .context {
      #expect(await world.documents.recordFacts(world.id, Self.callFacts()))
    }
    #expect(world.decide() == .nothing)
    let looks = missing == .ownDomains || missing == .calendarAccess ? 2 : 1
    await MeetingCoordinatorTests.eventually("the rest is read") {
      world.looks == looks && (world.looksAtAll > 0) == (missing != .calendarAccess)
    }
    #expect(world.decide() == .nothing)
    #expect(world.rules.isUndecided(world.id))

    world.gates[missing]?.open()
    if missing == .ownDomains {
      // The launch looks at every meeting after it has read them all.
      world.hasReadEveryMeeting = true
    } else {
      await MeetingCoordinatorTests.eventually("looked at again") {
        world.looks == 2 && world.looksAtAll > 0
      }
    }
    #expect(world.decide() == Self.goes(to: "Acme"))
    #expect(!world.rules.isUndecided(world.id))
  }

  enum SavedFacts { case absent, unreadable, newer }

  @Test(
    "no calendar facts means nobody was invited; facts that cannot be read send nothing",
    arguments: [(SavedFacts.absent, true), (.unreadable, false), (.newer, false)])
  func savedFacts(_ facts: SavedFacts, _ goes: Bool) async throws {
    let world = try World(facts: nil)
    let file = world.store.contextURL(for: world.id)
    switch facts {
    case .absent: break
    case .unreadable: try Data("{nope".utf8).write(to: file)
    case .newer: try Data(#"{"formatVersion": 99, "facts": []}"#.utf8).write(to: file)
    }
    await world.readEverything()
    #expect(world.decide() == (goes ? Self.goes(to: "Meetings") : .nothing))
  }

  @Test("a new call log is read once more before the next answer; a list that fails proves nothing")
  func newCallLog() async throws {
    let world = try World()
    await world.readEverything()
    #expect(world.decide() == Self.goes(to: "Acme"))
    world.callNames = nil
    #expect(world.decide() == Self.goes(to: "Acme"))
    world.callLogVersion += 1
    #expect(world.decide() == .nothing)
    await MeetingCoordinatorTests.eventually("looked at again") { world.looks == 3 }
    #expect(world.decide() == Self.goes(to: "Meetings"))
    #expect(world.reads.filter { $0 == "call names" }.count == 2)
  }

  @Test("Delete audio takes the call's names away, so the client's note waits for a click")
  func audioDeleted() async throws {
    let world = try World()
    world.setup.everyoneElse = nil
    await world.readEverything()
    #expect(world.decide(forWriting: true) == Self.goes(to: "Acme"))
    world.record.audioKept = false
    let waits = SendDecision.Decision.waits(
      .init(reason: .notConfirmed, app: .obsidian, place: Self.folder("Acme"), client: "Acme"))
    #expect(world.decide() == waits)
    #expect(world.decide(forWriting: true) == waits)
    #expect(world.rules.isUndecided(world.id) == false, "only the user can go on")
  }

  // MARK: - The summary and typing

  @Test("a summary that is owed, in work or failed holds the note; one nobody asked for does not")
  func summary() async throws {
    let world = try World()
    await world.readEverything()
    #expect(await world.documents.setSummaryPending(world.id, true))
    #expect(world.decide() == .nothing)
    #expect(world.rules.isUndecided(world.id))
    #expect(await world.documents.setSummaryPending(world.id, false))
    world.hold = .working
    #expect(world.decide() == .nothing)
    #expect(world.rules.isUndecided(world.id))
    world.hold = .failed
    #expect(world.decide() == .nothing)
    #expect(!world.rules.isUndecided(world.id), "only the user can go on")

    world.hold = nil
    #expect(world.decide() == Self.goes(to: "Acme"))
    #expect(await world.documents.setSummaryPending(world.id, false, missed: true))
    #expect(world.decide() == .nothing, "Write again failed; the older summary does not go")
    #expect(!world.rules.isUndecided(world.id))

    let withoutSummary = NoteParts(summary: false)
    world.setup[.obsidian]?.parts = withoutSummary
    #expect(world.decide() == Self.goes(to: "Acme", withoutSummary))

    let neverAsked = try World(summary: nil)
    await neverAsked.readEverything()
    #expect(neverAsked.decide() == Self.goes(to: "Acme"))
    #expect(await neverAsked.documents.setSummaryPending(neverAsked.id, false, missed: true))
    #expect(neverAsked.decide() == .nothing, "one was asked for and did not come")
    #expect(!neverAsked.rules.isUndecided(neverAsked.id))
  }

  @Test("unsaved typing stops the writing, and not what the page shows")
  func typing() async throws {
    let world = try World()
    await world.readEverything()
    world.documents.setNotes(world.id, "Call them back today")
    #expect(world.decide() == Self.goes(to: "Acme"))
    #expect(world.decide(forWriting: true) == .nothing)
    #expect(await world.documents.flush(world.id))
    #expect(world.decide(forWriting: true) == Self.goes(to: "Acme"))
  }

  // MARK: - Cost

  enum NoRule: CaseIterable {
    case tooOld, startedBeforeTheRules, rulesAreOff
  }

  @Test("a meeting that no rule can send reads nothing", arguments: NoRule.allCases)
  func readsNothing(_ why: NoRule) async throws {
    let world = try World(createdAt: Self.now - (why == .tooOld ? 7 : 1) * Self.day)
    switch why {
    case .tooOld: break
    case .startedBeforeTheRules:
      world.setup.clients[0].automaticSince = Self.now
      world.setup.everyoneElse?.automaticSince = Self.now
    case .rulesAreOff:
      world.setup.clients[0].automaticSince = nil
      world.setup.everyoneElse = nil
    }
    #expect(world.rules.automaticMeetings() == (why == .rulesAreOff ? nil : []))
    #expect(world.decide() == .nothing)
    #expect(!world.rules.isUndecided(world.id))
    if why == .rulesAreOff { await world.rules.refreshCalendarAccess() }
    await MeetingCoordinatorTests.drainMeetingFiles()
    #expect(world.reads.isEmpty)
    #expect(world.documents.loadState(world.id) == .notLoaded)
  }

  @Test("a redraw does not read the transcript again; a change does, and one that is late is seen")
  func transcriptReadOnce() async throws {
    let world = try World()
    await world.readEverything()
    #expect(world.rules.automaticMeetings() == [world.id])
    #expect(world.decide() == Self.goes(to: "Acme"))
    #expect(world.rules.automaticEnds(world.id) == Self.now + 6 * Self.day)
    let reads = world.reads
    #expect(world.decide() == Self.goes(to: "Acme"))
    #expect(world.reads == reads)

    world.hasWords = nil
    #expect(world.decide() == .nothing)
    #expect(world.reads == reads + ["transcript"])
    await MeetingCoordinatorTests.drainMeetingFiles()
    let looks = world.looks
    world.hasWords = true
    await MeetingCoordinatorTests.eventually("looked at again") { world.looks > looks }
    #expect(world.decide() == Self.goes(to: "Acme"))
  }

  // MARK: - The calendar and the people

  @Test("the calendar setting and its access each look at every meeting again")
  func calendarChanges() async throws {
    let world = try World()
    world.setup.everyoneElse = nil
    await world.readEverything()
    let off = SendDecision.Decision.waits(
      .init(reason: .calendarOff, app: .obsidian, place: Self.folder("Acme"), client: "Acme"))
    let changes: [(@MainActor () -> Void, SendDecision.Decision)] = [
      ({ world.usesCalendar = false }, off), ({ world.usesCalendar = true }, Self.goes(to: "Acme")),
      ({ world.access = .denied }, off), ({ world.access = .granted }, Self.goes(to: "Acme")),
    ]
    for (change, answer) in changes {
      let looks = world.looksAtAll
      change()
      await MeetingCoordinatorTests.eventually("looked at all") { world.looksAtAll > looks }
      #expect(world.decide() == answer)
    }
  }

  @Test("the suggestion names the client and the others who were invited and did not decline")
  func suggestion() async throws {
    let world = try World()
    #expect(world.rules.suggestion(for: world.id) == .meetings)
    await world.readEverything()
    #expect(
      world.rules.suggestion(for: world.id) == .client(.existing(world.setup.clients[0])))
    #expect(world.rules.people(for: world.id, of: ["acme.com"]) == ["Dana Lee"])
    #expect(world.rules.people(for: world.id, of: ["other.com"]).isEmpty)
  }
}

/// One finished meeting on disk, and everything else that the rules ask for.
@MainActor
@Observable
private final class World {
  typealias Missing = MeetingSendRulesTests.Missing

  let store: MeetingStore
  var record: MeetingRecord
  let documents: MeetingDocumentsOwner
  /// Each read waits for its gate. Only the gate of what is missing starts closed.
  let gates: [Missing: MeetingCoordinatorTests.Gate]
  var setup = NoteAppsSetup()
  var hasReadEveryMeeting: Bool
  var callLogVersion = 0
  var callNames: [String]? = ["dana lee"]
  var usesCalendar = true
  var access = CalendarAccess.Status.notAsked
  var hasWords: Bool? = true
  var hold: MeetingSummaryOwner.NoteHold?
  private(set) var looks = 0
  private(set) var looksAtAll = 0
  @ObservationIgnored private(set) var reads: [String] = []
  @ObservationIgnored lazy var rules = makeRules()

  var id: UUID { record.id }

  init(
    missing: Missing? = nil, facts: [MeetingFact]? = MeetingSendRulesTests.callFacts(),
    summary: String? = "We agreed.",
    createdAt: Date = MeetingSendRulesTests.now - MeetingSendRulesTests.day
  ) throws {
    store = MeetingStore(
      root: TestTemporaryDirectory.url.appending(path: "SendRules-\(UUID().uuidString)"))
    var record = MeetingRecord(
      title: "Sync", createdAt: createdAt, engine: .parakeet,
      trackStatus: [.microphone: .captured])
    try store.create(record)
    record.state = .ready
    try store.save(record)
    self.record = record
    if let facts { try store.appendFacts(facts, meeting: record.id) }
    _ = try store.saveNotes("Call them back", revision: 1, meeting: record.id)
    if let summary {
      _ = try store.saveSummary(
        summary, origin: .generated, inputs: MeetingSummaryStaleNoticeTests.written,
        writer: .model, meeting: record.id)
    }
    var gates: [Missing: MeetingCoordinatorTests.Gate] = [:]
    for thing in Missing.allCases {
      gates[thing] = MeetingCoordinatorTests.Gate()
      if thing != missing { gates[thing]?.open() }
    }
    self.gates = gates
    hasReadEveryMeeting = missing != .ownDomains
    documents = MeetingDocumentsOwner(
      writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) }),
      dependencies: .init(
        debounce: {}, log: { _ in },
        afterDocumentsRead: { [gates] in
          await gates[.documents]?.wait()
          await gates[.context]?.wait()
        }))

    let since = MeetingSendRulesTests.now - 30 * MeetingSendRulesTests.day
    setup[.obsidian] = .init(
      isOn: true, parts: NoteParts(), meetings: MeetingSendRulesTests.folder("Meetings"))
    setup.clients = [
      .init(
        id: MeetingSendRulesTests.acme, name: "Acme", domains: ["acme.com"],
        place: MeetingSendRulesTests.folder("Acme"), automaticSince: since)
    ]
    setup.everyoneElse = .init(app: .obsidian, automaticSince: since)
  }

  private func makeRules() -> MeetingSendRules {
    MeetingSendRules(
      documents: documents,
      dependencies: .init(
        setup: { [self] in setup }, record: { [self] in $0 == id ? record : nil },
        meetings: { [self] in [record] }, hasReadEveryMeeting: { [self] in hasReadEveryMeeting },
        callLogVersion: { [self] _ in callLogVersion },
        readCallNames: { [self] _ in
          reads.append("call names")
          await gates[.callNames]?.wait()
          return callNames
        },
        usesCalendar: { [self] in usesCalendar }, calendarAccess: { [self] in access },
        readCalendarAccess: { [self] in
          reads.append("calendar access")
          await gates[.calendarAccess]?.wait()
          if access == .notAsked { access = .granted }
          return true
        },
        hasTranscript: { [self] _ in
          reads.append("transcript")
          return hasWords
        },
        summaryHold: { [self] _ in hold }, isSummaryOutOfDate: { _ in false },
        lookAgain: { [self] _ in looks += 1 }, lookAtAll: { [self] in looksAtAll += 1 },
        now: { MeetingSendRulesTests.now }))
  }

  func decide(forWriting: Bool = false) -> SendDecision.Decision {
    rules.decision(for: id, sent: SentNotes(), forWriting: forWriting)
  }

  /// The first question reads everything.
  func readEverything() async {
    _ = decide()
    await MeetingCoordinatorTests.eventually("everything is read") { [self] in
      looks == 2 && looksAtAll > 0
    }
  }
}
