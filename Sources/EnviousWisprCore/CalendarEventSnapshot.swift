import Foundation

/// The calendar event a meeting matched at its start, read once on the Mac (#4286): only its
/// title, times and invited people, and how certain the match was (#5652). Plain values, so no
/// EventKit object leaves the calendar read. Event notes, location, links and identifiers are
/// deliberately not carried.
public struct CalendarEventSnapshot: Sendable, Equatable {
  /// Trimmed and at most 120 characters, as the meeting's name has always been.
  public var title: String
  public var start: Date
  public var end: Date
  /// Invited people in the calendar's order; rooms, resources and groups are left out.
  public var attendees: [AttendeeFact]
  /// How many other named timed events were also near the meeting's start (#5652).
  public var rivalEvents: Int
  public var isCanceled: Bool

  public init(
    title: String, start: Date, end: Date, attendees: [AttendeeFact], rivalEvents: Int,
    isCanceled: Bool
  ) {
    self.title = title
    self.start = start
    self.end = end
    self.attendees = attendees
    self.rivalEvents = rivalEvents
    self.isCanceled = isCanceled
  }
}
