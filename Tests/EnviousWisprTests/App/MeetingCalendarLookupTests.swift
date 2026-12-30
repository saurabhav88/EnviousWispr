import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices

/// #4017 R5, R11; #4286: which calendar event a meeting uses. When these fail, a meeting is named
/// after the wrong event or saves the wrong event's invited people, or a slow calendar holds up
/// the Start.
@Suite("Meeting calendar name", .tags(.productOutcome))
struct MeetingCalendarLookupTests {
  private typealias Candidate = CalendarAccess.Candidate

  private static func snapshot(_ title: String) -> CalendarEventSnapshot {
    CalendarEventSnapshot(
      title: title, start: Date(), end: Date(), attendees: [], rivalEvents: 0, isCanceled: false)
  }

  @Test("one event is used; none gives nil")
  func singleAndNone() {
    #expect(CalendarAccess.pick([Candidate(title: "Standup", hasMeetingPlace: false)]) == 0)
    #expect(CalendarAccess.pick([]) == nil)
  }

  @Test("two plain events are ambiguous: no event rather than a wrong one")
  func ambiguous() {
    let two = [
      Candidate(title: "Lunch", hasMeetingPlace: false),
      Candidate(title: "Focus time", hasMeetingPlace: false),
    ]
    #expect(CalendarAccess.pick(two) == nil)
  }

  @Test("two events that both have a meeting link or place are still ambiguous")
  func twoPreferredAmbiguous() {
    let two = [
      Candidate(title: "Acme call", hasMeetingPlace: true),
      Candidate(title: "Beta call", hasMeetingPlace: true),
      Candidate(title: "Focus time", hasMeetingPlace: false),
    ]
    #expect(CalendarAccess.pick(two) == nil)
  }

  @Test("an event with a meeting link or place wins, and its position is the one used")
  func meetingPlaceWins() {
    let events = [
      Candidate(title: "Focus time", hasMeetingPlace: false),
      Candidate(title: "Acme renewal call", hasMeetingPlace: true),
    ]
    #expect(CalendarAccess.pick(events) == 1)
  }

  @Test("other named events count as rivals, with or without a link; blank titles do not")
  func rivals() {
    let call = Candidate(title: "Acme call", hasMeetingPlace: true)
    #expect(CalendarAccess.rivalEvents([call], besides: 0) == 0)
    let events = [
      Candidate(title: "Focus time", hasMeetingPlace: false), call,
      Candidate(title: "  ", hasMeetingPlace: true),
    ]
    #expect(CalendarAccess.pick(events) == 1)
    #expect(CalendarAccess.rivalEvents(events, besides: 1) == 1)
  }

  @Test("blank titles never count, and long ones are cut to 120 characters")
  func blankAndLong() {
    #expect(CalendarAccess.pick([Candidate(title: "   ", hasMeetingPlace: true)]) == nil)
    #expect(
      CalendarAccess.pick([
        Candidate(title: " ", hasMeetingPlace: true), Candidate(title: "Real", hasMeetingPlace: false),
      ]) == 1)
    #expect(CalendarAccess.cleanTitle("  Weekly sync  ") == "Weekly sync")
    #expect(CalendarAccess.cleanTitle(String(repeating: "a", count: 300))?.count == 120)
    #expect(CalendarAccess.cleanTitle(nil) == nil)
  }

  @Test("a calendar read that does not return in time leaves the meeting without an event")
  func slowReadIsBounded() async {
    let release = DispatchSemaphore(value: 0)
    let lane = MeetingCalendarLookup.Lane()
    let found = await MeetingCalendarLookup.lookup(
      at: Date(), bound: .milliseconds(50), lane: lane
    ) { _ in
      // Blocks past the bound; released after the Start has moved on.
      release.wait()
      return CalendarAccess.LookupResult(
        snapshot: Self.snapshot("Too late"), outcome: .matched, candidateCount: 1,
        authStatus: .granted)
    }
    #expect(found.result.snapshot == nil)
    #expect(found.result.outcome == .timeout)
    #expect(found.result.candidateCount == 0)
    // While that read is stuck, the next Start skips the lookup at once.
    let started = ContinuousClock.now
    let next = await MeetingCalendarLookup.lookup(at: Date(), bound: .seconds(5), lane: lane) { _ in
      CalendarAccess.LookupResult(
        snapshot: Self.snapshot("Never read"), outcome: .matched, candidateCount: 1,
        authStatus: .granted)
    }
    #expect(next.result.snapshot == nil)
    #expect(next.result.outcome == .busy)
    #expect(next.result.candidateCount == 0)
    #expect(ContinuousClock.now - started < .seconds(5))
    release.signal()
  }

  @Test("a read that returns in time gives its event")
  func fastReadNames() async {
    let found = await MeetingCalendarLookup.lookup(
      at: Date(), bound: .seconds(5), lane: MeetingCalendarLookup.Lane()
    ) { _ in
      CalendarAccess.LookupResult(
        snapshot: Self.snapshot("Weekly sync"), outcome: .matched, candidateCount: 1,
        authStatus: .granted)
    }
    #expect(found.result.snapshot?.title == "Weekly sync")
    #expect(found.result.outcome == .matched)
    #expect(found.result.candidateCount == 1)
  }

  @Test("pickResult and diagnostic lines report every outcome without private event text")
  @MainActor
  func outcomeDiagnosticsArePrivacySafe() async {
    let empty = CalendarAccess.pickResult([])
    #expect(empty.index == nil && empty.outcome == .noMatch && empty.candidateCount == 0)
    let two = CalendarAccess.pickResult([
      Candidate(title: "Lunch", hasMeetingPlace: false),
      Candidate(title: "Focus time", hasMeetingPlace: false),
    ])
    #expect(two.index == nil && two.outcome == .ambiguous && two.candidateCount == 2)
    let matched = CalendarAccess.pickResult([
      Candidate(title: "Focus time", hasMeetingPlace: false),
      Candidate(title: "Secret Board Meeting", hasMeetingPlace: true),
    ])
    #expect(matched.index == 1 && matched.outcome == .matched && matched.candidateCount == 2)

    let attendee = AttendeeFact(
      name: "Dana Private", email: "dana@secret.example", role: .required, status: .accepted,
      isSelf: false, isOrganizer: true)
    let secretSnapshot = CalendarEventSnapshot(
      title: "Secret Board Meeting", start: Date(), end: Date(), attendees: [attendee],
      rivalEvents: 1, isCanceled: false)
    var lines: [String] = []
    let log: @MainActor (String) -> Void = { lines.append($0) }

    _ = await MeetingWiring.calendarAtStart(Date(), enabled: false, log: log)
    let denied = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, lane: MeetingCalendarLookup.Lane(),
      read: { _ in
        CalendarAccess.LookupResult(
          snapshot: nil, outcome: .denied, candidateCount: 0, authStatus: .denied)
      }, log: log)
    #expect(denied == nil)
    _ = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, lane: MeetingCalendarLookup.Lane(),
      read: { _ in
        CalendarAccess.LookupResult(
          snapshot: nil, outcome: .noMatch, candidateCount: 1, authStatus: .granted)
      }, log: log)
    _ = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, lane: MeetingCalendarLookup.Lane(),
      read: { _ in
        CalendarAccess.LookupResult(
          snapshot: nil, outcome: .ambiguous, candidateCount: 2, authStatus: .granted)
      }, log: log)
    let picked = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, lane: MeetingCalendarLookup.Lane(),
      read: { _ in
        CalendarAccess.LookupResult(
          snapshot: secretSnapshot, outcome: .matched, candidateCount: 2, authStatus: .granted)
      }, log: log)
    #expect(picked?.title == "Secret Board Meeting")

    let stuckLane = MeetingCalendarLookup.Lane()
    let release = DispatchSemaphore(value: 0)
    _ = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, bound: .milliseconds(30), lane: stuckLane,
      read: { _ in
        release.wait()
        return CalendarAccess.LookupResult(
          snapshot: secretSnapshot, outcome: .matched, candidateCount: 2, authStatus: .granted)
      }, log: log)
    _ = await MeetingWiring.calendarAtStart(
      Date(), enabled: true, bound: .seconds(5), lane: stuckLane,
      read: { _ in
        CalendarAccess.LookupResult(
          snapshot: secretSnapshot, outcome: .matched, candidateCount: 2, authStatus: .granted)
      }, log: log)
    release.signal()

    let expected = [
      "outcome=disabled candidates=0",
      "outcome=denied candidates=0",
      "outcome=no_match candidates=1",
      "outcome=ambiguous candidates=2",
      "outcome=matched candidates=2",
      "outcome=timeout candidates=0",
      "outcome=busy candidates=0",
    ]
    #expect(lines.count == expected.count)
    for (line, fragment) in zip(lines, expected) {
      #expect(line.hasPrefix("MEETING_CALENDAR_LOOKUP "))
      #expect(line.contains(fragment))
      for secret in ["Secret Board Meeting", "Dana Private", "dana@secret.example"] {
        #expect(line.contains(secret) == false)
      }
    }
    #expect(lines[1].contains("auth=denied"))
    #expect(lines[4].contains("auth=granted"))
  }
}
