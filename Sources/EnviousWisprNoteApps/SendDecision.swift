import EnviousWisprCore
import Foundation

/// Whether a meeting's note is sent without a click (#5652). This is the only place that allows
/// an automatic write, and anything unknown means that no note goes.
public enum SendDecision {
  /// What is known about one meeting. Nil always means "not known", never false or zero.
  public struct Facts: Sendable, Equatable {
    public var now: Date
    public var startedAt: Date
    public var shownTitle: String
    public var setup: NoteAppsSetup
    /// Nil when the sent record cannot be read. A meeting never sent has an empty record.
    public var sent: SentNotes?
    public var transcriptPublished: Bool?
    public var typingSaved: Bool?
    public var summaryBeingWritten: Bool?
    public var summaryOutOfDate: Bool?
    public var summaryWriter: MeetingDocumentsManifest.Writer?
    /// Whether each part has any text.
    public var hasSummary: Bool?
    public var hasOwnNotes: Bool?
    public var hasTranscript: Bool?
    /// The calendar setting is on and access is granted now.
    public var calendarUsable: Bool?
    /// The saved calendar event. Nil when the meeting has none.
    public var event: CalendarEventFact?
    /// The saved invited people. Empty when the meeting has no calendar facts. Nil when they
    /// could not be read.
    public var invitees: [ClientMatch.Invitee]?
    public var ownDomains: Set<String>
    /// The names the call showed. Nil when they could not be read.
    public var callNames: [String]?

    public init(
      now: Date, startedAt: Date, shownTitle: String, setup: NoteAppsSetup, sent: SentNotes?,
      transcriptPublished: Bool?, typingSaved: Bool?, summaryBeingWritten: Bool?,
      summaryOutOfDate: Bool?, summaryWriter: MeetingDocumentsManifest.Writer?, hasSummary: Bool?,
      hasOwnNotes: Bool?, hasTranscript: Bool?, calendarUsable: Bool?, event: CalendarEventFact?,
      invitees: [ClientMatch.Invitee]?, ownDomains: Set<String>, callNames: [String]?
    ) {
      self.now = now
      self.startedAt = startedAt
      self.shownTitle = shownTitle
      self.setup = setup
      self.sent = sent
      self.transcriptPublished = transcriptPublished
      self.typingSaved = typingSaved
      self.summaryBeingWritten = summaryBeingWritten
      self.summaryOutOfDate = summaryOutOfDate
      self.summaryWriter = summaryWriter
      self.hasSummary = hasSummary
      self.hasOwnNotes = hasOwnNotes
      self.hasTranscript = hasTranscript
      self.calendarUsable = calendarUsable
      self.event = event
      self.invitees = invitees
      self.ownDomains = ownDomains
      self.callNames = callNames
    }
  }

  /// One reason per sentence that the meeting page can show.
  public enum Reason: Sendable, Equatable, CaseIterable {
    case declined, twoEvents, moreThanOneCompany, notConfirmed, summaryOutOfDate, calendarOff
    case summaryExcerpts
  }

  public struct Owed: Sendable, Equatable {
    public let app: NoteApp
    public let place: NotePlace
    public let parts: NoteParts
    /// The client whose rule asks. Nil for Everyone else.
    public let client: UUID?

    public init(app: NoteApp, place: NotePlace, parts: NoteParts, client: UUID? = nil) {
      self.app = app
      self.place = place
      self.parts = parts
      self.client = client
    }
  }

  /// A note that waits for a click, and where that click sends it.
  public struct Waiting: Sendable, Equatable {
    public let reason: Reason
    public let app: NoteApp
    public let place: NotePlace
    /// The client's name. Nil for Meetings.
    public let client: String?

    public init(reason: Reason, app: NoteApp, place: NotePlace, client: String?) {
      self.reason = reason
      self.app = app
      self.place = place
      self.client = client
    }
  }

  public enum Decision: Sendable, Equatable {
    case owed(Owed)
    /// The page says why the note did not go.
    case waits(Waiting)
    /// Nothing goes and nothing is said.
    case nothing
  }

  /// No older meeting is sent by itself.
  public static let maximumAge: TimeInterval = 7 * 24 * 60 * 60

  public static func owed(_ facts: Facts) -> Decision {
    // Without the invitees, a client whose switch is off cannot be ruled out.
    guard let invitees = facts.invitees else { return .nothing }
    let rules = automaticRules(for: invitees, facts: facts)
    // A rule switched on after the meeting does not choose a send.
    let checked = rules.compactMap {
      rule -> (rule: NoteAppsSetup.ClientRule, ready: Readiness)? in
      guard let since = rule.automaticSince, facts.startedAt > since else { return nil }
      return (rule, commonPart(facts, app: rule.place.app, since: since))
    }
    // Several rules are here only when the call proves no one of them, so the one whose app can
    // say most speaks, whatever the order of the list.
    guard let (rule, ready) = checked.max(by: { $0.ready.rank < $1.ready.rank }) else {
      return toMeetings(facts, invitees: invitees)
    }

    let failure = proofFailure(facts, rule: rule, invitees: invitees)
    let clientDecision = decision(
      ready, failure: failure, app: rule.place.app, place: rule.place, client: rule)
    guard failure != nil else { return clientDecision }
    let meetings = toMeetings(facts, invitees: invitees)
    switch meetings {
    case .owed: return meetings
    case .waits, .nothing: return clientDecision
    }
  }

  /// The automatic rules of the clients who were invited: only the rule of the one company in
  /// the call when there is one.
  private static func automaticRules(for invitees: [ClientMatch.Invitee], facts: Facts)
    -> [NoteAppsSetup.ClientRule]
  {
    let invited = Set(invitees.filter { !$0.isSelf }.compactMap(\.domain))
    let rules = facts.setup.clients.filter {
      $0.automaticSince != nil && !invited.isDisjoint(with: $0.domains)
    }
    let outside = ClientMatch.outsideDomains(invitees, ownDomains: ownDomains(facts))
    if outside.count == 1, let domain = outside.first,
      let rule = rules.first(where: { $0.domains.contains(domain) })
    {
      return [rule]
    }
    return rules
  }

  private static func toMeetings(
    _ facts: Facts, invitees: [ClientMatch.Invitee]
  ) -> Decision {
    guard let everyone = facts.setup.everyoneElse, let sent = facts.sent else { return .nothing }
    // Meetings is never a second place: anything sent, asked for, stopped or failed in another
    // app keeps the meeting there.
    let isInAnotherApp = NoteApp.allCases.contains {
      $0 != everyone.app && sent[$0].map { $0 != SentNote() } == true
    }
    // The user did not say yes for a client whose switch is off, or was off at the meeting. Nor
    // for one whose own app is off: its notes do not move to another app.
    let invited = Set(invitees.filter { !$0.isSelf }.compactMap(\.domain))
    let waitsForAClick = facts.setup.clients.contains { client in
      !invited.isDisjoint(with: client.domains)
        && (client.automaticSince.map { facts.startedAt > $0 } != true
          || facts.setup[client.place.app]?.isOn != true)
    }
    guard !isInAnotherApp, !waitsForAClick, let place = facts.setup[everyone.app]?.meetings,
      place.app == everyone.app
    else { return .nothing }
    // A note that did not reach a client's folder stays with that client when the proof is gone
    // at the next look, also after the client got another folder. Only turning off the calendar
    // or the client's switch decides again.
    let asked = sent[everyone.app]?.pending
    let staysWithAClient =
      facts.calendarUsable != false && asked?.place.isSamePlace(as: place) != true
      && facts.setup.clients.contains { $0.automaticSince != nil && $0.id == asked?.client }
    guard !staysWithAClient else { return .nothing }
    let ready = commonPart(facts, app: everyone.app, since: everyone.automaticSince)
    return decision(ready, failure: nil, app: everyone.app, place: place, client: nil)
  }

  /// What the note itself is missing is said before a missing proof.
  private static func decision(
    _ ready: Readiness, failure: Reason?, app: NoteApp, place: NotePlace,
    client: NoteAppsSetup.ClientRule?
  ) -> Decision {
    let reason: Reason
    switch ready {
    case .stop(nil): return .nothing
    case .stop(let missing?): reason = missing
    case .ready(let parts):
      guard let failure else {
        return .owed(Owed(app: app, place: place, parts: parts, client: client?.id))
      }
      reason = failure
    }
    return .waits(Waiting(reason: reason, app: app, place: place, client: client?.name))
  }

  /// Sent, or the user said not to send it by itself.
  private static func isDone(_ note: SentNote?) -> Bool {
    note?.receipt != nil || note?.stoppedAt != nil
  }

  private enum Readiness {
    case ready(NoteParts)
    /// With the reason that the page can show, if there is one.
    case stop(Reason?)

    var rank: Int {
      switch self {
      case .ready: 2
      case .stop(.some): 1
      case .stop(nil): 0
      }
    }
  }

  /// Conditions a to c, for one app. Only an unfinished summary gives a reason, so age and
  /// "never send this one" are looked at first.
  private static func commonPart(_ facts: Facts, app: NoteApp, since: Date) -> Readiness {
    let nothing = Readiness.stop(nil)
    guard let setup = facts.setup[app], setup.isOn else { return nothing }
    // a
    guard facts.startedAt > since, facts.now.timeIntervalSince(facts.startedAt) < maximumAge
    else { return nothing }
    // c
    guard !ClientMatch.isInterview(facts.shownTitle),
      facts.event.map({ ClientMatch.isInterview($0.title) }) != true,
      let sent = facts.sent, !isDone(sent[app])
    else { return nothing }
    // b
    let parts = setup.parts
    guard facts.transcriptPublished == true, facts.typingSaved == true else { return nothing }
    var hasText = false
    if parts.summary {
      guard facts.summaryBeingWritten == false, let hasSummary = facts.hasSummary else {
        return nothing
      }
      if hasSummary {
        switch facts.summaryWriter {
        case .model: break
        case .excerpts: return .stop(.summaryExcerpts)
        case nil: return nothing
        }
        guard let outOfDate = facts.summaryOutOfDate else { return nothing }
        if outOfDate { return .stop(.summaryOutOfDate) }
        hasText = true
      }
    }
    if parts.ownNotes {
      guard let has = facts.hasOwnNotes else { return nothing }
      hasText = hasText || has
    }
    if parts.transcript {
      guard let has = facts.hasTranscript else { return nothing }
      hasText = hasText || has
    }
    return hasText ? .ready(parts) : nothing
  }

  /// Conditions d to f, in order. Nil when the call is proven to be this client's.
  private static func proofFailure(
    _ facts: Facts, rule: NoteAppsSetup.ClientRule, invitees: [ClientMatch.Invitee]
  ) -> Reason? {
    // d
    guard facts.calendarUsable == true else { return .calendarOff }
    // e
    guard let event = facts.event, event.isCanceled == false else { return .notConfirmed }
    if invitees.contains(where: { $0.isSelf && $0.declined }) { return .declined }
    guard let rivals = event.rivalEvents else { return .notConfirmed }
    if rivals != 0 { return .twoEvents }
    if invitees.contains(where: { !$0.declined && $0.domain == nil }) {
      return .notConfirmed
    }
    let own = ownDomains(facts)
    guard !own.isEmpty else { return .notConfirmed }
    let outside = ClientMatch.outsideDomains(invitees, ownDomains: own)
    if outside.count > 1 { return .moreThanOneCompany }
    guard let domain = outside.first, rule.domains.contains(domain) else { return .notConfirmed }
    // f
    let proven = (facts.callNames ?? []).contains {
      proves($0, domain: domain, invitees: invitees)
    }
    return proven ? nil : .notConfirmed
  }

  private static func ownDomains(_ facts: Facts) -> Set<String> {
    Set(facts.ownDomains.map { $0.lowercased() })
  }

  /// Whether `callName` is an invitee of the company at `domain`, and cannot as well be someone
  /// of another company. One first name that both companies have proves nothing, wherever it
  /// stands in the name: calendars also write "Fox, Dana".
  private static func proves(
    _ callName: String, domain: String, invitees: [ClientMatch.Invitee]
  ) -> Bool {
    let words = ClientMatch.words(callName)
    guard !words.isEmpty else { return false }
    let isClient = invitees.contains {
      !$0.isSelf && !$0.declined && $0.domain == domain && isNamed(words, $0)
    }
    let isAlsoOther = invitees.contains {
      guard $0.isSelf || $0.domain != domain else { return false }
      if isNamed(words, $0) { return true }
      guard words.count == 1 else { return false }
      return [$0.name, localPart($0)].contains {
        $0.map(ClientMatch.words)?.contains(words[0]) == true
      }
    }
    return isClient && !isAlsoOther
  }

  /// The same name, or the same words as the address before the "@" in any order.
  private static func isNamed(_ words: [String], _ invitee: ClientMatch.Invitee) -> Bool {
    if let name = invitee.name, ClientMatch.words(name) == words { return true }
    guard let local = localPart(invitee) else { return false }
    return ClientMatch.words(local).sorted() == words.sorted()
  }

  private static func localPart(_ invitee: ClientMatch.Invitee) -> String? {
    guard let address = invitee.address, let at = address.lastIndex(of: "@") else { return nil }
    return String(address[..<at])
  }
}
