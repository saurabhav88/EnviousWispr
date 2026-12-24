import Foundation

/// Facts about one meeting that are not the user's words: who was invited, which calendar event
/// it was, and later facts from other sources (#4286). Saved as `context.json` beside
/// `meeting.json`. Each fact names its own kind and source as open strings, so a build that does
/// not know a kind keeps it unchanged when it adds facts, and no future kind needs a format
/// refusal. A future change to this SHAPE (not a new kind) gets a new file name instead.
public struct MeetingContext: Sendable, Equatable, Codable {
  /// Written for new files. Not a read gate: every field is open, so any readable file is read.
  public static let currentFormatVersion = 1

  public var formatVersion: Int
  public var facts: [MeetingFact]

  public init(facts: [MeetingFact] = []) {
    formatVersion = Self.currentFormatVersion
    self.facts = facts
  }

  /// Adds facts after the existing ones. Existing facts, including kinds this build does not
  /// know, are never rebuilt, so their values survive the rewrite unchanged.
  public mutating func append(_ newFacts: [MeetingFact]) {
    facts.append(contentsOf: newFacts)
  }

  /// The calendar event facts, in file order, that this build can read.
  public var calendarEvents: [CalendarEventFact] { facts.compactMap(\.calendarEvent) }

  /// The invited people, in file order, that this build can read.
  public var attendees: [AttendeeFact] { facts.compactMap(\.attendee) }

  /// The other parties a calling site showed during the call, in file order (#5466).
  public var callParties: [CallPartyFact] { facts.compactMap(\.callParty) }
  /// What History search matches a meeting's people by: each invited person's name, email and
  /// email domain, in invite order (#4286), then each call party's name, number as shown and
  /// number as digits only (#5466), so "2039548879" finds "(203) 954-8879".
  public var searchTerms: [String] {
    var terms: [String] = []
    for person in MeetingParticipants.resolve(attendees: attendees) {
      terms.append(contentsOf: [person.name, person.email, person.emailDomain].compactMap { $0 })
    }
    for party in callParties {
      let digits = party.number.map(CallerLabel.digits).flatMap { $0.isEmpty ? nil : $0 }
      terms.append(contentsOf: [party.name, party.number, digits].compactMap { $0 })
    }
    return terms
  }
}

/// One fact: what it is (`kind`), where it came from (`source`), when it was captured, and its
/// value as a JSON tree. Kinds known in #4286 Phase A: `calendarEvent`, `attendee`.
public struct MeetingFact: Sendable, Equatable, Codable {
  public static let calendarEventKind = "calendarEvent"
  public static let attendeeKind = "attendee"
  /// The macOS Calendar app, read through EventKit.
  public static let eventKitSource = "calendar.eventkit"
  /// The other party of a phone call a calling site's page showed (#5466).
  public static let callPartyKind = "callParty"
  /// Google Voice's in-call panel, read from the browser page during the call.
  public static let googleVoicePageSource = "page.google_voice"

  public var kind: String
  public var source: String
  public var capturedAt: Date
  public var value: MeetingFactValue

  public init(kind: String, source: String, capturedAt: Date, value: MeetingFactValue) {
    self.kind = kind
    self.source = source
    self.capturedAt = capturedAt
    self.value = value
  }
}

/// A JSON value kept exactly as read, so a fact this build does not understand, or keys it does
/// not know inside a fact it does, are written back unchanged. Numbers are `Double`, as in JSON;
/// integers beyond 2^53 lose precision, which no Phase A fact uses.
public indirect enum MeetingFactValue: Sendable, Equatable, Codable {
  case string(String)
  case number(Double)
  case bool(Bool)
  case null
  case array([MeetingFactValue])
  case object([String: MeetingFactValue])

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      // Before Double: a JSON true/false never decodes as a number, and 0/1 never as a Bool.
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([MeetingFactValue].self) {
      self = .array(value)
    } else if let value = try? container.decode([String: MeetingFactValue].self) {
      self = .object(value)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "not a JSON value")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .number(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    case .null: try container.encodeNil()
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }

  var stringValue: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  var numberValue: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  var boolValue: Bool? {
    if case .bool(let value) = self { return value }
    return nil
  }

  var objectValue: [String: MeetingFactValue]? {
    if case .object(let value) = self { return value }
    return nil
  }
}

/// The calendar event a meeting matched at its start: only what #4286 Phase A uses. Times are
/// stored as seconds since the reference date, the same clock `meeting.json` uses.
public struct CalendarEventFact: Sendable, Equatable {
  public var title: String
  public var start: Date
  public var end: Date
  /// How many other named timed events were also near the meeting's start (#5652). Nil when
  /// unknown (a file written before this key), never zero.
  public var rivalEvents: Int?
  /// Whether the calendar showed the event as canceled (#5652). Nil when unknown, never false.
  public var isCanceled: Bool?

  public init(
    title: String, start: Date, end: Date, rivalEvents: Int? = nil, isCanceled: Bool? = nil
  ) {
    self.title = title
    self.start = start
    self.end = end
    self.rivalEvents = rivalEvents
    self.isCanceled = isCanceled
  }

  public func fact(source: String, capturedAt: Date) -> MeetingFact {
    var object: [String: MeetingFactValue] = [
      "title": .string(title),
      "start": .number(start.timeIntervalSinceReferenceDate),
      "end": .number(end.timeIntervalSinceReferenceDate),
    ]
    if let rivalEvents { object["rivalEvents"] = .number(Double(rivalEvents)) }
    if let isCanceled { object["isCanceled"] = .bool(isCanceled) }
    return MeetingFact(
      kind: MeetingFact.calendarEventKind, source: source, capturedAt: capturedAt,
      value: .object(object))
  }
}

/// One person invited to the meeting's calendar event. An invitation says nothing about who
/// attended, who spoke, which voice is whose, or which company anyone works for.
public struct AttendeeFact: Sendable, Equatable {
  public enum Role: String, Sendable, Equatable {
    case required, optional, chair, nonParticipant, unknown
  }

  public enum Status: String, Sendable, Equatable {
    case accepted, declined, tentative, pending, delegated, completed, inProcess, unknown
  }

  public var name: String?
  public var email: String?
  public var role: Role
  public var status: Status
  public var isSelf: Bool
  public var isOrganizer: Bool

  public init(
    name: String?, email: String?, role: Role, status: Status, isSelf: Bool, isOrganizer: Bool
  ) {
    self.name = name
    self.email = email
    self.role = role
    self.status = status
    self.isSelf = isSelf
    self.isOrganizer = isOrganizer
  }

  public func fact(source: String, capturedAt: Date) -> MeetingFact {
    var object: [String: MeetingFactValue] = [
      "role": .string(role.rawValue),
      "status": .string(status.rawValue),
      "isSelf": .bool(isSelf),
      "isOrganizer": .bool(isOrganizer),
    ]
    if let name { object["name"] = .string(name) }
    if let email { object["email"] = .string(email) }
    return MeetingFact(
      kind: MeetingFact.attendeeKind, source: source, capturedAt: capturedAt,
      value: .object(object))
  }
}

/// The other party of a phone call, as a calling site's in-call panel showed it (#5466): a
/// contact name, a phone number, or both. Kept on this Mac with the meeting; never sent to us.
public struct CallPartyFact: Sendable, Equatable, Hashable {
  public var name: String?
  public var number: String?

  /// Nil when there is neither a name nor a number.
  public init?(name: String?, number: String?) {
    let name = name.flatMap { $0.isEmpty ? nil : $0 }
    let number = number.flatMap { $0.isEmpty ? nil : $0 }
    guard name != nil || number != nil else { return nil }
    self.name = name
    self.number = number
  }

  /// What a person calls this party: the name, else the number.
  public var label: String { name ?? number ?? "" }

  public func fact(source: String, capturedAt: Date) -> MeetingFact {
    var object: [String: MeetingFactValue] = [:]
    if let name { object["name"] = .string(name) }
    if let number { object["number"] = .string(number) }
    return MeetingFact(
      kind: MeetingFact.callPartyKind, source: source, capturedAt: capturedAt,
      value: .object(object))
  }
}

extension MeetingFact {
  /// This fact as a call's other party, or nil for another kind or a value with neither a name
  /// nor a number.
  public var callParty: CallPartyFact? {
    guard kind == Self.callPartyKind, let object = value.objectValue else { return nil }
    return CallPartyFact(name: object["name"]?.stringValue, number: object["number"]?.stringValue)
  }

  /// This fact as a calendar event, or nil for another kind or a value missing its title, start
  /// or end. Keys this build does not know are ignored here and kept in `value`.
  public var calendarEvent: CalendarEventFact? {
    guard kind == Self.calendarEventKind, let object = value.objectValue,
      let title = object["title"]?.stringValue,
      let start = object["start"]?.numberValue,
      let end = object["end"]?.numberValue
    else { return nil }
    return CalendarEventFact(
      title: title, start: Date(timeIntervalSinceReferenceDate: start),
      end: Date(timeIntervalSinceReferenceDate: end),
      rivalEvents: object["rivalEvents"]?.numberValue.flatMap { Int(exactly: $0) },
      isCanceled: object["isCanceled"]?.boolValue)
  }

  /// This fact as an invited person, or nil for another kind or a value with neither a name nor
  /// an email. A role or status this build does not know reads as `unknown`; the stored text is
  /// kept in `value`.
  public var attendee: AttendeeFact? {
    guard kind == Self.attendeeKind, let object = value.objectValue else { return nil }
    let name = object["name"]?.stringValue
    let email = object["email"]?.stringValue
    guard name != nil || email != nil else { return nil }
    return AttendeeFact(
      name: name, email: email,
      role: object["role"]?.stringValue.flatMap(AttendeeFact.Role.init(rawValue:)) ?? .unknown,
      status: object["status"]?.stringValue.flatMap(AttendeeFact.Status.init(rawValue:))
        ?? .unknown,
      isSelf: object["isSelf"]?.boolValue ?? false,
      isOrganizer: object["isOrganizer"]?.boolValue ?? false)
  }
}

/// The facts a meeting saves from the calendar event it matched at its start (#4286): one
/// `calendarEvent` fact and one `attendee` fact per invited person, in the calendar's order, all
/// stamped with the same source and capture time. Who those people are is derived later
/// (`MeetingParticipants`), never merged here.
public enum MeetingCalendarFacts {
  public static func facts(from snapshot: CalendarEventSnapshot, at capturedAt: Date)
    -> [MeetingFact]
  {
    let source = MeetingFact.eventKitSource
    let event = CalendarEventFact(
      title: snapshot.title, start: snapshot.start, end: snapshot.end,
      rivalEvents: snapshot.rivalEvents, isCanceled: snapshot.isCanceled)
    return [event.fact(source: source, capturedAt: capturedAt)]
      + snapshot.attendees.map { $0.fact(source: source, capturedAt: capturedAt) }
  }
}
