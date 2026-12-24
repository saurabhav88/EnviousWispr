import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When this fails, a note goes to a folder without the user's yes, or never goes.
@Suite(.tags(.productOutcome))
struct SendDecisionTests {
  typealias Facts = SendDecision.Facts
  typealias Invitee = ClientMatch.Invitee

  private static let now = Date(timeIntervalSince1970: 1_798_027_200)
  private static let day: TimeInterval = 24 * 60 * 60
  private static let since = now.addingTimeInterval(-30 * day)

  private static let clientPlace = NotePlace.obsidian(
    vaultPath: "/v", bookmark: nil, folder: "Clients/Acme")
  private static let meetingsPlace = NotePlace.obsidian(
    vaultPath: "/v", bookmark: nil, folder: "Meetings")
  private static let parts = NoteParts()

  private static let toClient = SendDecision.Decision.owed(
    .init(app: .obsidian, place: clientPlace, parts: parts))
  private static let toMeetings = SendDecision.Decision.owed(
    .init(app: .obsidian, place: meetingsPlace, parts: parts))

  private static func waits(
    _ reason: SendDecision.Reason, client: String? = "Acme", place: NotePlace = clientPlace
  ) -> SendDecision.Decision {
    .waits(.init(reason: reason, app: .obsidian, place: place, client: client))
  }

  private static let me = Invitee(name: "Me Myself", address: "me@ourco.com", isSelf: true)
  private static let dana = Invitee(name: "Dana Lée", address: "dana.lee@acme.com")

  private static func rule(
    _ name: String, _ domain: String, since: Date?, place: NotePlace = clientPlace
  ) -> NoteAppsSetup.ClientRule {
    .init(name: name, domains: [domain], place: place, automaticSince: since)
  }

  private static func setup(
    client: Date? = since, everyoneElse: Bool = false, on: Bool = true,
    parts: NoteParts = parts, extra: [NoteAppsSetup.ClientRule] = []
  ) -> NoteAppsSetup {
    var setup = NoteAppsSetup()
    setup[.obsidian] = .init(isOn: on, parts: parts, meetings: meetingsPlace)
    setup.clients = [rule("Acme", "acme.com", since: client)] + extra
    if everyoneElse { setup.everyoneElse = .init(app: .obsidian, automaticSince: since) }
    return setup
  }

  /// A meeting that goes to Acme's folder.
  private static func facts() -> Facts {
    Facts(
      now: now, startedAt: now.addingTimeInterval(-day), shownTitle: "Sync",
      setup: setup(), sent: SentNotes(), transcriptPublished: true, typingSaved: true,
      summaryBeingWritten: false, summaryOutOfDate: false, summaryWriter: .model,
      hasSummary: true, hasOwnNotes: true, hasTranscript: true, calendarUsable: true,
      event: CalendarEventFact(
        title: "Sync", start: now, end: now, rivalEvents: 0, isCanceled: false),
      invitees: [me, dana], ownDomains: ["ourco.com"], callNames: ["Me Myself", "dana lee"])
  }

  struct Row: Sendable, CustomTestStringConvertible {
    let name: String
    let change: @Sendable (inout Facts) -> Void
    let expected: SendDecision.Decision
    var testDescription: String { name }

    init(
      _ name: String, _ expected: SendDecision.Decision,
      _ change: @escaping @Sendable (inout Facts) -> Void
    ) {
      self.name = name
      self.change = change
      self.expected = expected
    }
  }

  private static func sent(
    in app: NoteApp = .obsidian, _ change: (inout SentNote) -> Void
  ) -> SentNotes {
    var note = SentNote()
    change(&note)
    var sent = SentNotes()
    sent[app] = note
    return sent
  }

  private static let receipt = NoteReceipt(
    markerID: UUID(), noteID: "n", place: clientPlace, title: "t", parts: parts,
    sourceHash: "h", theirVersion: "v", sentAt: now)

  private static let pending = PendingNote(
    phase: .writing, action: .create, byClick: false, place: meetingsPlace, parts: parts,
    title: "t", sourceHash: "h", at: now)

  /// An automatic note that did not reach Acme's folder.
  private static let failedForClient = PendingNote(
    phase: .wanted, action: .create, byClick: false, place: clientPlace, parts: parts,
    title: "t", sourceHash: "h", at: now)

  private static func invitees(_ others: Invitee...) -> [Invitee] { [me] + others }

  /// One condition fails in each row; the rest of the meeting is in order.
  static let conditions: [Row] = [
    Row("all in order", toClient) { _ in },
    Row("a: before the switch", .nothing) { $0.startedAt = since },
    Row("a: seven days old", .nothing) {
      $0.startedAt = now.addingTimeInterval(-7 * day)
    },
    Row("a: just under seven days", toClient) {
      $0.startedAt = now.addingTimeInterval(-7 * day + 1)
    },
    Row("b: no transcript", .nothing) { $0.transcriptPublished = false },
    Row("b: typing not saved", .nothing) { $0.typingSaved = false },
    Row("b: summary being written", .nothing) { $0.summaryBeingWritten = true },
    Row("b: excerpts", waits(.summaryExcerpts)) { $0.summaryWriter = .excerpts },
    Row("b: out of date", waits(.summaryOutOfDate)) { $0.summaryOutOfDate = true },
    Row("b: every part empty", .nothing) {
      $0.hasSummary = false
      $0.hasOwnNotes = false
    },
    Row("b: empty summary is left out", toClient) {
      $0.hasSummary = false
      $0.summaryWriter = nil
      $0.summaryOutOfDate = nil
    },
    Row("c: interview, shown title", .nothing) { $0.shownTitle = "Interview" },
    Row("c: interview, event title", .nothing) { $0.event?.title = "Entretien" },
    Row("c: already sent", .nothing) { $0.sent = sent { $0.receipt = receipt } },
    Row("c: stopped", .nothing) { $0.sent = sent { $0.stoppedAt = now } },
    Row("d: calendar off", waits(.calendarOff)) { $0.calendarUsable = false },
    Row("d: rule not automatic", .nothing) { $0.setup = setup(client: nil) },
    Row("e: canceled", waits(.notConfirmed)) { $0.event?.isCanceled = true },
    Row("e: declined", waits(.declined)) {
      var mine = me
      mine.declined = true
      $0.invitees = [mine, dana]
    },
    Row("e: two events", waits(.twoEvents)) { $0.event?.rivalEvents = 1 },
    Row("e: invitee without address", waits(.notConfirmed)) {
      $0.invitees = invitees(dana, Invitee(name: "Kim", address: nil))
    },
    Row("e: two outside domains", waits(.moreThanOneCompany)) {
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("e: two automatic clients", waits(.moreThanOneCompany)) {
      $0.setup = setup(extra: [rule("Other", "other.com", since: since)])
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("e: own entry without address", waits(.notConfirmed)) {
      var mine = me
      mine.address = nil
      $0.invitees = [mine, dana]
    },
    Row(
      "e: two clients, first listed switched on later",
      waits(.moreThanOneCompany, client: "Other")
    ) {
      $0.setup = setup(client: now, extra: [rule("Other", "other.com", since: since)])
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("e: two clients, last listed switched on later", waits(.moreThanOneCompany)) {
      $0.setup = setup(extra: [rule("Other", "other.com", since: now)])
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("e: two clients, first listed uses an app that is off", waits(.moreThanOneCompany)) {
      let notion = NotePlace.notion(pageID: "p", name: "Other")
      $0.setup.clients.insert(rule("Other", "other.com", since: since, place: notion), at: 0)
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("e: only the client declined", waits(.notConfirmed)) {
      var declined = dana
      declined.declined = true
      $0.invitees = invitees(declined)
    },
    Row("e: the first listed company declined", toClient) {
      let other = NotePlace.obsidian(vaultPath: "/v", bookmark: nil, folder: "Clients/Other")
      $0.setup.clients.insert(rule("Other", "other.com", since: since, place: other), at: 0)
      $0.invitees = invitees(
        dana, Invitee(name: nil, address: "kim@other.com", declined: true))
    },
    Row("f: the name in the call is of a declined invitee", waits(.notConfirmed)) {
      var declined = dana
      declined.declined = true
      $0.invitees = invitees(declined, Invitee(name: "Sam Ortiz", address: "sam@acme.com"))
    },
    Row("f: nobody of the client in the call", waits(.notConfirmed)) {
      $0.callNames = ["Me Myself", "Kim"]
    },
    Row("f: display name without case and accents", toClient) {
      $0.invitees = invitees(Invitee(name: "Dana Lée", address: "dl@acme.com"))
      $0.callNames = ["DANA LEE"]
    },
    Row("f: address words in any order", toClient) {
      $0.invitees = invitees(Invitee(name: nil, address: "dana.lee@acme.com"))
      $0.callNames = ["Lee Dana"]
    },
    Row("f: first name shared by two companies", waits(.notConfirmed)) {
      $0.invitees = invitees(
        Invitee(name: "Dana", address: "dana@acme.com"),
        Invitee(name: "Dana Fox", address: "fox@ourco.com"))
      $0.callNames = ["Dana"]
    },
    Row("f: first name shared, the colleague written last name first", waits(.notConfirmed)) {
      $0.invitees = invitees(
        Invitee(name: "Dana", address: "dana@acme.com"),
        Invitee(name: "Fox, Dana", address: "dfox@ourco.com"))
      $0.callNames = ["Dana"]
    },
    Row("f: first name shared, only in the colleague's address", waits(.notConfirmed)) {
      $0.invitees = invitees(
        Invitee(name: "Dana", address: "dana@acme.com"),
        Invitee(name: nil, address: "fox.dana@ourco.com"))
      $0.callNames = ["Dana"]
    },
    Row("f: first name of one company only", toClient) {
      $0.invitees = invitees(Invitee(name: "Dana", address: "dana@acme.com"))
      $0.callNames = ["DANA"]
    },
    Row("app off", .nothing) { $0.setup = setup(on: false) },
    Row(
      "no summary needed without that part",
      .owed(
        .init(app: .obsidian, place: clientPlace, parts: NoteParts(summary: false)))
    ) {
      $0.setup = setup(parts: NoteParts(summary: false))
      $0.summaryBeingWritten = nil
      $0.summaryWriter = nil
      $0.summaryOutOfDate = nil
    },
  ]

  static let missingEvidence: [Row] = [
    Row("sent record", .nothing) { $0.sent = nil },
    Row("transcript", .nothing) { $0.transcriptPublished = nil },
    Row("typing", .nothing) { $0.typingSaved = nil },
    Row("summary being written", .nothing) { $0.summaryBeingWritten = nil },
    Row("summary out of date", .nothing) { $0.summaryOutOfDate = nil },
    Row("summary writer", .nothing) { $0.summaryWriter = nil },
    Row("summary text", .nothing) { $0.hasSummary = nil },
    Row("own notes text", .nothing) { $0.hasOwnNotes = nil },
    Row("transcript text", .nothing) {
      $0.setup = setup(parts: NoteParts(transcript: true))
      $0.hasTranscript = nil
    },
    Row("calendar access", waits(.calendarOff)) { $0.calendarUsable = nil },
    Row("event", waits(.notConfirmed)) { $0.event = nil },
    Row("canceled flag", waits(.notConfirmed)) { $0.event?.isCanceled = nil },
    Row("rival events", waits(.notConfirmed)) { $0.event?.rivalEvents = nil },
    Row("invitees unreadable", .nothing) { $0.invitees = nil },
    Row("own domains", waits(.notConfirmed)) { $0.ownDomains = [] },
    Row("call names unreadable", waits(.notConfirmed)) { $0.callNames = nil },
    Row("call names empty", waits(.notConfirmed)) { $0.callNames = [] },
  ]

  @Test(arguments: conditions + missingEvidence)
  func clientFolder(_ row: Row) {
    var facts = Self.facts()
    row.change(&facts)
    #expect(SendDecision.owed(facts) == row.expected)
  }

  private static func unknownMeeting(_ facts: inout Facts) {
    facts.setup = setup(everyoneElse: true)
    facts.invitees = []
    facts.event = nil
    facts.callNames = nil
  }

  /// Acme's folder is in Notion, everyone else goes to Obsidian, and the calendar is off.
  private static func notionClient(_ facts: inout Facts) {
    let place = NotePlace.notion(pageID: "p", name: "Acme")
    facts.setup = setup(everyoneElse: true)
    facts.setup[.notion] = .init(isOn: true, parts: parts, meetings: place)
    facts.setup.clients = [rule("Acme", "acme.com", since: since, place: place)]
    facts.calendarUsable = false
  }

  static let meetings: [Row] = [
    Row("N1 on, no calendar facts", toMeetings) { unknownMeeting(&$0) },
    Row("N1 off, no calendar facts", .nothing) {
      unknownMeeting(&$0)
      $0.setup = setup()
    },
    Row("N1 on, proof passed: the client's folder", toClient) {
      $0.setup = setup(everyoneElse: true)
    },
    Row("N1 on, proof failed", toMeetings) {
      $0.setup = setup(everyoneElse: true)
      $0.callNames = nil
    },
    Row("N1 off, proof failed", waits(.notConfirmed)) { $0.callNames = nil },
    Row("N1 on, calendar off", toMeetings) {
      $0.setup = setup(everyoneElse: true)
      $0.calendarUsable = false
    },
    Row("N1 on, client switch off", .nothing) {
      $0.setup = setup(client: nil, everyoneElse: true)
    },
    Row("N1 on, client switch off, calendar off", .nothing) {
      $0.setup = setup(client: nil, everyoneElse: true)
      $0.calendarUsable = false
    },
    Row("N1 on, one of two clients switched off", waits(.moreThanOneCompany)) {
      $0.setup = setup(everyoneElse: true, extra: [rule("Other", "other.com", since: nil)])
      $0.invitees = invitees(dana, Invitee(name: nil, address: "kim@other.com"))
    },
    Row("N1 on, meeting before the client's switch", .nothing) {
      $0.setup = setup(client: now, everyoneElse: true)
    },
    Row("N1 on, a company with no rule", toMeetings) {
      $0.setup = setup(everyoneElse: true)
      $0.invitees = invitees(Invitee(name: nil, address: "kim@other.com"))
    },
    Row("N1 off, a company with no rule", .nothing) {
      $0.invitees = invitees(Invitee(name: nil, address: "kim@other.com"))
    },
    Row("N1 off, meeting before the client's switch", .nothing) {
      $0.setup = setup(client: now)
    },
    Row("N1 on, invitees unreadable", .nothing) {
      unknownMeeting(&$0)
      $0.invitees = nil
    },
    Row("N1 on, client in another app, not sent", toMeetings) { notionClient(&$0) },
    Row("N1 on, client's app turned off", .nothing) {
      notionClient(&$0)
      $0.setup[.notion]?.isOn = false
    },
    Row("N1 on, sent by click to another app: still to the client's folder", toClient) {
      $0.setup = setup(everyoneElse: true)
      $0.sent = sent(in: .notion) { $0.receipt = receipt }
    },
    Row("N1 on, already sent in the client's app", .nothing) {
      notionClient(&$0)
      $0.sent = sent(in: .notion) { $0.receipt = receipt }
    },
    Row("N1 on, stopped in the client's app", .nothing) {
      notionClient(&$0)
      $0.sent = sent(in: .notion) { $0.stoppedAt = now }
    },
    Row("N1 on, asked for in another app", .nothing) {
      unknownMeeting(&$0)
      $0.sent = sent(in: .notion) { $0.pending = pending }
    },
    Row("N1 on, refused in another app", .nothing) {
      unknownMeeting(&$0)
      $0.sent = sent(in: .notion) { $0.problem = NoteProblem(reason: .offline, at: now) }
    },
    Row("N1 on, an earlier try in the same app did not work", toMeetings) {
      unknownMeeting(&$0)
      $0.sent = sent { $0.problem = NoteProblem(reason: .offline, at: now) }
    },
    Row("N1 on, our own write to Meetings has no answer yet", toMeetings) {
      unknownMeeting(&$0)
      $0.sent = sent { $0.pending = pending }
    },
    Row("N1 on, failed for the client, then no proof: stays there", waits(.notConfirmed)) {
      $0.setup = setup(everyoneElse: true)
      $0.sent = sent { $0.pending = failedForClient }
      $0.callNames = nil
    },
    Row("N1 on, failed for the client, then calendar off", toMeetings) {
      $0.setup = setup(everyoneElse: true)
      $0.sent = sent { $0.pending = failedForClient }
      $0.calendarUsable = false
    },
    Row("N1 on, failed for the client, then switch off", .nothing) {
      $0.setup = setup(client: nil, everyoneElse: true)
      $0.sent = sent { $0.pending = failedForClient }
      $0.callNames = nil
    },
    Row("N1 on, client already sent", .nothing) {
      $0.setup = setup(everyoneElse: true)
      $0.sent = sent { $0.receipt = receipt }
    },
    Row("N1 on, interview", .nothing) {
      unknownMeeting(&$0)
      $0.shownTitle = "Interview"
    },
    Row("N1 on, excerpts", waits(.summaryExcerpts, client: nil, place: meetingsPlace)) {
      unknownMeeting(&$0)
      $0.summaryWriter = .excerpts
    },
    Row("N1 on, before the switch", .nothing) {
      unknownMeeting(&$0)
      $0.startedAt = since
    },
  ]

  @Test(arguments: meetings)
  func meetingsFolder(_ row: Row) {
    var facts = Self.facts()
    row.change(&facts)
    #expect(SendDecision.owed(facts) == row.expected)
  }

  @Test("a failed client note stays with its Notes folder when the folder gets a new name")
  func renamedNotesFolder() {
    func folder(_ id: String, _ name: String) -> NotePlace {
      .appleNotes(accountID: "a", folderID: id, name: name, account: nil)
    }
    var setup = NoteAppsSetup()
    setup[.appleNotes] = .init(isOn: true, parts: Self.parts, meetings: folder("m", "Meetings"))
    setup.clients = [Self.rule("Acme", "acme.com", since: Self.since, place: folder("c", "New"))]
    setup.everyoneElse = .init(app: .appleNotes, automaticSince: Self.since)
    var facts = Self.facts()
    facts.setup = setup
    facts.sent = Self.sent(in: .appleNotes) {
      $0.pending = PendingNote(
        phase: .wanted, action: .create, byClick: false, place: folder("c", "Old"),
        parts: Self.parts, title: "t", sourceHash: "h", at: Self.now)
    }
    facts.callNames = nil
    #expect(
      SendDecision.owed(facts)
        == .waits(
          .init(
            reason: .notConfirmed, app: .appleNotes, place: folder("c", "New"), client: "Acme")))
  }
}
