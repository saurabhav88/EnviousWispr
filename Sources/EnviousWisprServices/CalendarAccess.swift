@preconcurrency import EventKit
import EnviousWisprCore
import Foundation

/// The user's calendar, read on the Mac to name EnviousMeet meetings and note who was invited
/// (#4017 R1, R5; #4286).
///
/// It only reads: it never creates, changes or deletes an event. What it reads is saved with the
/// meeting on the Mac; the invited people also go into the meeting's summary request, which
/// reaches only the summary provider the user chose. macOS 14 offers "full access" or "write
/// only" for events; reading events needs full access, so that is what it asks for (`NSCalendarsFullAccessUsageDescription`, plus the
/// `com.apple.security.personal-information.calendars` entitlement Hardened Runtime requires).
public enum CalendarAccess {
  public enum Status: String, Sendable, Equatable {
    case granted
    case denied
    /// macOS has not asked yet.
    case notAsked
    /// Restricted by a device profile.
    case unavailable
  }

  public static func status() -> Status {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .fullAccess: return .granted
    // Write-only access cannot read titles; full access is granted in System Settings,
    // so it reads like a refusal and offers that page.
    case .denied, .writeOnly: return .denied
    case .notDetermined: return .notAsked
    case .restricted: return .unavailable
    @unknown default: return .unavailable
    }
  }

  /// Makes macOS ask for full calendar access. Returns `true` when EventKit confirms full
  /// access was granted, allowing callers to honor a confirmed grant immediately even if a
  /// follow-up `authorizationStatus` check stalls.
  public static func request() async -> Bool {
    let store = EKEventStore()
    return (try? await store.requestFullAccessToEvents()) ?? false
  }

  /// Closed outcome of a calendar lookup attempt (#5742). Contains no event content.
  public enum LookupOutcome: String, Sendable, Equatable {
    case disabled
    case denied
    case noMatch = "no_match"
    case ambiguous
    case busy
    case timeout
    case matched
  }

  /// Privacy-safe outcome and candidate count from reading the calendar for a meeting Start.
  public struct LookupResult: Sendable, Equatable {
    public let snapshot: CalendarEventSnapshot?
    public let outcome: LookupOutcome
    public let candidateCount: Int
    public let authStatus: Status?

    public init(
      snapshot: CalendarEventSnapshot?, outcome: LookupOutcome, candidateCount: Int,
      authStatus: Status? = nil
    ) {
      self.snapshot = snapshot
      self.outcome = outcome
      self.candidateCount = max(0, candidateCount)
      self.authStatus = authStatus
    }
  }

  /// The event a meeting that starts at `date` matches, as plain values (#4017 R5; #4286): an
  /// event whose time span contains `date` (with ten minutes of slack each side), skipping
  /// all-day events. When several match, one with a meeting link or a location wins; still
  /// several, or none, gives nil (a wrong name is worse than the date). The title and the
  /// invited people come from that one event, with the count of other named events near `date`
  /// and whether it is canceled (#5652). Nil without full access.
  public static func eventSnapshot(at date: Date) -> CalendarEventSnapshot? {
    eventSnapshotResult(at: date).snapshot
  }

  /// Reads the matching event and returns a privacy-safe outcome describing any miss (#5742).
  public static func eventSnapshotResult(at date: Date) -> LookupResult {
    let currentStatus = status()
    guard currentStatus == .granted else {
      return LookupResult(
        snapshot: nil, outcome: .denied, candidateCount: 0, authStatus: currentStatus)
    }
    let store = EKEventStore()
    let slack: TimeInterval = 10 * 60
    let predicate = store.predicateForEvents(
      withStart: date.addingTimeInterval(-slack), end: date.addingTimeInterval(slack),
      calendars: nil)
    let candidates = store.events(matching: predicate).filter { event in
      !event.isAllDay
        && event.startDate.addingTimeInterval(-slack) <= date
        && date <= event.endDate.addingTimeInterval(slack)
    }
    let values = candidates.map {
      Candidate(title: $0.title, hasMeetingPlace: $0.url != nil || !($0.location ?? "").isEmpty)
    }
    let picked = pickResult(values)
    guard
      let index = picked.index,
      let title = cleanTitle(candidates[index].title)
    else {
      return LookupResult(
        snapshot: nil, outcome: picked.outcome, candidateCount: picked.candidateCount,
        authStatus: currentStatus)
    }
    let event = candidates[index]
    let snapshot = CalendarEventSnapshot(
      title: title, start: event.startDate, end: event.endDate,
      attendees: attendees(of: event), rivalEvents: rivalEvents(values, besides: index),
      isCanceled: event.status == .canceled)
    return LookupResult(
      snapshot: snapshot, outcome: .matched, candidateCount: picked.candidateCount,
      authStatus: currentStatus)
  }

  /// The choice rule on plain values, so it can be tested without a calendar.
  public struct Candidate: Sendable, Equatable {
    public let title: String?
    public let hasMeetingPlace: Bool
    public init(title: String?, hasMeetingPlace: Bool) {
      self.title = title
      self.hasMeetingPlace = hasMeetingPlace
    }
  }

  /// The index of the one event to use, or nil: events with a blank title never count; among
  /// the rest, those with a meeting link or a place win; exactly one must remain.
  public static func pick(_ candidates: [Candidate]) -> Int? {
    pickResult(candidates).index
  }

  /// Outcome-bearing version of `pick(_:)` for privacy-safe diagnostics (#5742).
  public static func pickResult(_ candidates: [Candidate]) -> (
    index: Int?, outcome: LookupOutcome, candidateCount: Int
  ) {
    let named = candidates.indices.filter { cleanTitle(candidates[$0].title) != nil }
    guard !named.isEmpty else { return (nil, .noMatch, candidates.count) }
    let preferred = named.filter { candidates[$0].hasMeetingPlace }
    let pool = preferred.isEmpty ? named : preferred
    guard pool.count == 1 else { return (nil, .ambiguous, candidates.count) }
    return (pool[0], .matched, candidates.count)
  }

  /// How many events other than the one at `index` have a title, counted before the
  /// meeting-link-or-place preference in `pick` (#5652).
  public static func rivalEvents(_ candidates: [Candidate], besides index: Int) -> Int {
    candidates.indices.filter { $0 != index && cleanTitle(candidates[$0].title) != nil }.count
  }

  /// The title trimmed and cut to 120 characters, or nil when blank.
  public static func cleanTitle(_ title: String?) -> String? {
    let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : String(trimmed.prefix(120))
  }

  /// One calendar participant as plain values: its address (to recognise the organizer) and
  /// the invited person it maps to, if any.
  typealias ParticipantInput = (url: URL?, fact: AttendeeFact?)

  private static func participantInput(_ participant: EKParticipant) -> ParticipantInput {
    (
      participant.url,
      attendee(
        name: participant.name, url: participant.url, type: participant.participantType,
        role: participant.participantRole, status: participant.participantStatus,
        isCurrentUser: participant.isCurrentUser, isOrganizer: false)
    )
  }

  private static func attendees(of event: EKEvent) -> [AttendeeFact] {
    attendees(
      (event.attendees ?? []).map { participantInput($0) },
      organizer: event.organizer.map { participantInput($0) })
  }

  /// The event's invited people in the calendar's order. The organizer is marked on the
  /// attendee with the same address, or added when the calendar lists it only as organizer;
  /// a display name never identifies anyone.
  static func attendees(
    _ participants: [ParticipantInput], organizer: ParticipantInput?
  ) -> [AttendeeFact] {
    let organizerURL = organizer?.url
    var people: [AttendeeFact] = []
    var organizerListed = false
    for participant in participants {
      let isOrganizer = organizerURL != nil && participant.url == organizerURL
      if isOrganizer { organizerListed = true }
      if var person = participant.fact {
        person.isOrganizer = isOrganizer
        people.append(person)
      }
    }
    if !organizerListed, var person = organizer?.fact {
      person.isOrganizer = true
      people.append(person)
    }
    return people
  }

  /// One participant as an invited person, on plain values so it can be tested without a
  /// calendar. Rooms, resources and groups give nil. The email is taken only from a `mailto:`
  /// address, lowercased.
  public static func attendee(
    name: String?, url: URL?, type: EKParticipantType, role: EKParticipantRole,
    status: EKParticipantStatus, isCurrentUser: Bool, isOrganizer: Bool
  ) -> AttendeeFact? {
    switch type {
    case .person, .unknown: break
    case .room, .resource, .group: return nil
    @unknown default: return nil
    }
    var email: String?
    if let url, url.scheme?.lowercased() == "mailto" {
      let address = url.absoluteString.dropFirst("mailto:".count)
        .removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if let address, !address.isEmpty { email = address }
    }
    return AttendeeFact(
      name: name, email: email, role: attendeeRole(role), status: attendeeStatus(status),
      isSelf: isCurrentUser, isOrganizer: isOrganizer)
  }

  static func attendeeRole(_ role: EKParticipantRole) -> AttendeeFact.Role {
    switch role {
    case .required: return .required
    case .optional: return .optional
    case .chair: return .chair
    case .nonParticipant: return .nonParticipant
    case .unknown: return .unknown
    @unknown default: return .unknown
    }
  }

  static func attendeeStatus(_ status: EKParticipantStatus) -> AttendeeFact.Status {
    switch status {
    case .accepted: return .accepted
    case .declined: return .declined
    case .tentative: return .tentative
    case .pending: return .pending
    case .delegated: return .delegated
    case .completed: return .completed
    case .inProcess: return .inProcess
    case .unknown: return .unknown
    @unknown default: return .unknown
    }
  }
}
