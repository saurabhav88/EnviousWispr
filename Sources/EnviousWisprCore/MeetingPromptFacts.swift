import Foundation

/// What a meeting's summary is told about the meeting besides its words (#4286): when it started
/// and how long was recorded (from the app's own record), the call app, and the matched calendar
/// event's title and invited people (from the saved facts). Never the transcript language, a
/// wall-clock length, an AI title or a speaker's identity.
public struct MeetingPromptFacts: Sendable, Equatable {
  public var startedAt: Date
  public var recordedDurationMs: Int
  public var callAppName: String?
  public var calendarTitle: String?
  public var participants: [MeetingParticipant]
  public var scheduledDurationMinutes: Int?
  public var userName: String?
  public var userContext: String?
  public var selfEmailDomain: String?
  public var selfIsOrganizer: Bool
  /// The names a calling site showed for the other party (#5466), each once, in order. Never a
  /// phone number: a number tells the summary nothing about who spoke.
  public var callPartyNames: [String]

  public init(
    startedAt: Date, recordedDurationMs: Int, callAppName: String?, calendarTitle: String?,
    participants: [MeetingParticipant], scheduledDurationMinutes: Int? = nil,
    userName: String? = nil, userContext: String? = nil, selfEmailDomain: String? = nil,
    selfIsOrganizer: Bool = false, callPartyNames: [String] = []
  ) {
    self.startedAt = startedAt
    self.recordedDurationMs = recordedDurationMs
    self.callAppName = callAppName
    self.calendarTitle = calendarTitle
    self.participants = participants
    self.scheduledDurationMinutes = scheduledDurationMinutes
    self.userName = userName
    self.userContext = userContext
    self.selfEmailDomain = selfEmailDomain
    self.selfIsOrganizer = selfIsOrganizer
    self.callPartyNames = callPartyNames
  }

  /// The facts of a meeting from its record's values and its saved context. The calendar title
  /// is the first saved calendar event's; the participants come from the saved attendees.
  public init(
    startedAt: Date, recordedDurationMs: Int, callApp: CallAppFamily?, context: MeetingContext?
  ) {
    let firstEvent = context?.calendarEvents.first
    let scheduledMins: Int?
    if let firstEvent, firstEvent.end > firstEvent.start {
      scheduledMins = max(
        1, Int((firstEvent.end.timeIntervalSince(firstEvent.start) / 60.0).rounded()))
    } else {
      scheduledMins = nil
    }
    let resolved = MeetingParticipants.resolve(attendees: context?.attendees ?? [])
    let selfEntry = resolved.first(where: \.isSelf)
    self.init(
      startedAt: startedAt, recordedDurationMs: recordedDurationMs,
      callAppName: callApp?.displayName, calendarTitle: firstEvent?.title,
      participants: resolved, scheduledDurationMinutes: scheduledMins,
      userName: selfEntry?.name, userContext: nil, selfEmailDomain: selfEntry?.emailDomain,
      selfIsOrganizer: selfEntry?.isOrganizer ?? false,
      callPartyNames: Self.uniqueNames(context?.callParties ?? []))
  }

  static func uniqueNames(_ parties: [CallPartyFact]) -> [String] {
    var seen = Set<String>()
    return parties.compactMap(\.name).filter { seen.insert($0).inserted }
  }
}
