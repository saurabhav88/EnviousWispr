import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprServices
import Foundation
import Observation
import os

/// Collects what `SendDecision` and `ClientMatch` need to know about a meeting (#5652).
///
/// They read an empty list as "nobody", so a thing that is not read yet never reaches them:
/// nothing goes, the thing is read, and then the meeting is looked at again.
@MainActor
@Observable
final class MeetingSendRules {
  struct Dependencies {
    /// The setup, or nil when its file cannot be used now.
    var setup: @MainActor () -> NoteAppsSetup?
    /// Nil for a meeting that is gone or being deleted.
    var record: @MainActor (UUID) -> MeetingRecord?
    var meetings: @MainActor () -> [MeetingRecord]
    /// Every saved meeting was read, so the user's own mail domains are complete.
    var hasReadEveryMeeting: @MainActor () -> Bool
    /// Another number after the meeting got a new call log.
    var callLogVersion: @MainActor (UUID) -> Int
    /// The names of the other people in the call. Nil: they cannot be read.
    var readCallNames: @MainActor (UUID) async -> [String]?
    var usesCalendar: @MainActor () -> Bool
    var calendarAccess: @MainActor () -> CalendarAccess.Status
    /// Asks macOS for the access again. False: no answer.
    var readCalendarAccess: @MainActor () async -> Bool
    /// Whether the published transcript has words. Nil: it is not known.
    var hasTranscript: @MainActor (UUID) -> Bool?
    var summaryHold: @MainActor (UUID) -> MeetingSummaryOwner.NoteHold?
    var isSummaryOutOfDate: @MainActor (UUID) -> Bool
    /// Something that was missing for this meeting is known now.
    var lookAgain: @MainActor (UUID) -> Void
    /// The same for every meeting.
    var lookAtAll: @MainActor () -> Void
    var now: @MainActor () -> Date = { Date() }
  }

  private struct CallNames {
    let version: Int
    let names: [String]?
  }

  private enum Known {
    case facts(SendDecision.Facts)
    /// No rule can send this meeting.
    case nothing
    /// Something is still being read, or the meeting is still in work.
    case notYet
  }

  private var knownCallNames: [UUID: CallNames] = [:]
  /// macOS has answered, so "not asked" is its answer and not only our start value.
  private var hasCalendarAnswer = false
  /// Tells the views that a kept answer is out of date.
  private var keptChanges = 0

  @ObservationIgnored private let documents: MeetingDocumentsOwner
  @ObservationIgnored private let deps: Dependencies
  @ObservationIgnored private var readingDocuments: Set<UUID> = []
  @ObservationIgnored private var readingCallNames: Set<UUID> = []
  @ObservationIgnored private var isReadingCalendar = false
  @ObservationIgnored private let transcripts = KeptAnswers<Bool?>()
  @ObservationIgnored private let outOfDate = KeptAnswers<Bool>()

  init(documents: MeetingDocumentsOwner, dependencies: Dependencies) {
    self.documents = documents
    deps = dependencies
    followCalendar()
  }

  // MARK: - May it go alone

  /// `sent`: the meeting's record as the sender holds it. `forWriting`: a note is written next, so
  /// typing that is not saved stops it. The page is drawn without that, so its line stays while
  /// the user types.
  func decision(for meetingID: UUID, sent: SentNotes, forWriting: Bool) -> SendDecision.Decision {
    guard case .facts(let facts) = known(meetingID, sent: sent, forWriting: forWriting) else {
      return .nothing
    }
    return SendDecision.owed(facts)
  }

  /// The answer for this meeting may still change without the user: something is being read,
  /// transcribed or summarized.
  func isUndecided(_ meetingID: UUID) -> Bool {
    switch known(meetingID, sent: SentNotes(), forWriting: false) {
    case .notYet: true
    case .nothing: false
    case .facts:
      switch deps.summaryHold(meetingID) {
      case .working: true
      case .failed: false
      case nil: documents.manifest(meetingID)?.summaryPending == true
      }
    }
  }

  /// The meetings that a rule may still send. Nil: no rule sends anything by itself.
  func automaticMeetings() -> [UUID]? {
    guard automaticSince != nil else { return nil }
    return deps.meetings().filter { $0.state == .ready && mayGoByItself($0) }.map(\.id)
  }

  /// When this meeting gets too old to be sent by itself.
  func automaticEnds(_ meetingID: UUID) -> Date? {
    deps.record(meetingID)?.createdAt.addingTimeInterval(SendDecision.maximumAge)
  }

  /// When the first of the rules was turned on. Nil: no rule sends anything by itself.
  private var automaticSince: Date? {
    guard let setup = deps.setup() else { return nil }
    return (setup.clients.map(\.automaticSince) + [setup.everyoneElse?.automaticSince])
      .compactMap(\.self).min()
  }

  /// The meeting is not too old, and it started after a rule was turned on.
  private func mayGoByItself(_ record: MeetingRecord) -> Bool {
    guard let automaticSince else { return false }
    return record.createdAt > automaticSince
      && deps.now().timeIntervalSince(record.createdAt) < SendDecision.maximumAge
  }

  /// The page asks at every redraw, so nothing is read for a meeting that no rule can send.
  private func known(_ meetingID: UUID, sent: SentNotes, forWriting: Bool) -> Known {
    guard let setup = deps.setup(), let record = deps.record(meetingID), mayGoByItself(record)
    else { return .nothing }
    switch record.state {
    case .ready: break
    case .recording, .stopping, .interrupted, .queued, .processing: return .notYet
    case .failed, .notesOnly: return .nothing
    }

    // All are asked, so that everything missing is read at the same time.
    let documentsRead = areDocumentsRead(meetingID)
    let call = callNames(record)
    let calendar = isCalendarUsable()
    if documentsRead == false { return .nothing }
    guard documentsRead == true, let call, let calendar, deps.hasReadEveryMeeting(),
      let hasWords = hasTranscript(meetingID, forWriting: forWriting)
    else { return .notYet }

    let manifest = documents.manifest(meetingID)
    let hasSummary = Self.hasText(documents.summary(meetingID))
    let isTypingSaved =
      !documents.hasUnsavedNotes(meetingID) && !documents.hasUnsavedSummary(meetingID)
    return .facts(
      SendDecision.Facts(
        now: deps.now(), startedAt: record.createdAt,
        shownTitle: MeetingsPresentation.title(record), setup: setup, sent: sent,
        transcriptPublished: true, typingSaved: !forWriting || isTypingSaved,
        summaryBeingWritten: manifest?.summaryPending == true
          || manifest?.summaryMissed == true
          || deps.summaryHold(meetingID) != nil,
        summaryOutOfDate: hasSummary && isOutOfDate(meetingID, forWriting: forWriting),
        summaryWriter: manifest?.summary?.writer, hasSummary: hasSummary,
        hasOwnNotes: Self.hasText(documents.notes(meetingID)), hasTranscript: hasWords,
        calendarUsable: calendar, event: event(meetingID), invitees: invitees(meetingID),
        ownDomains: documents.ownDomains, callNames: call.names))
  }

  private static func hasText(_ text: String?) -> Bool {
    text?.contains { !$0.isWhitespace } == true
  }

  // MARK: - Who was it with

  /// The folder that the user is offered. Only the user's click sends the note there.
  func suggestion(for meetingID: UUID) -> ClientMatch.Suggestion {
    guard let record = deps.record(meetingID) else { return .meetings }
    _ = areDocumentsRead(meetingID)
    return ClientMatch.suggestion(
      .init(
        shownTitle: MeetingsPresentation.title(record), eventTitle: event(meetingID)?.title,
        calendarUsable: isCalendarUsable() == true, invitees: invitees(meetingID) ?? [],
        ownDomains: deps.hasReadEveryMeeting() ? documents.ownDomains : [],
        rules: deps.setup()?.clients ?? []))
  }

  /// The people of a client with these mail domains, as the invitation names them. The user's
  /// colleagues are not among them.
  func people(for meetingID: UUID, of domains: [String]) -> [String] {
    MeetingParticipants.resolve(attendees: documents.context(meetingID)?.attendees ?? [])
      .filter { person in
        !person.isSelf && person.status != .declined
          && ClientMatch.Invitee(person).domain.map(domains.contains) == true
      }
      .compactMap { $0.name ?? $0.email }
  }

  private func event(_ meetingID: UUID) -> CalendarEventFact? {
    documents.context(meetingID)?.calendarEvents.first
  }

  /// Empty: the meeting has no calendar facts. Nil: they cannot be read. An invitation that names
  /// nobody is a person we do not know.
  private func invitees(_ meetingID: UUID) -> [ClientMatch.Invitee]? {
    guard !documents.hasUnknownFacts(meetingID) else { return nil }
    guard let context = documents.context(meetingID) else { return [] }
    let nameless = context.facts.filter {
      $0.kind == MeetingFact.attendeeKind
        && MeetingParticipants.resolve(attendees: [$0.attendee].compactMap { $0 }).isEmpty
    }
    return MeetingParticipants.resolve(attendees: context.attendees).map { ClientMatch.Invitee($0) }
      + nameless.map { _ in ClientMatch.Invitee(name: nil, address: nil) }
  }

  // MARK: - What must be read first

  /// Nil: not yet. False: they cannot be read.
  private func areDocumentsRead(_ meetingID: UUID) -> Bool? {
    switch documents.loadState(meetingID) {
    case .loaded: return true
    case .failed: return false
    case .notLoaded, .loading: break
    }
    if readingDocuments.insert(meetingID).inserted {
      Task { [weak self, documents] in
        await documents.load(meetingID)
        guard let self else { return }
        readingDocuments.remove(meetingID)
        switch documents.loadState(meetingID) {
        case .loaded, .failed: deps.lookAgain(meetingID)
        case .notLoaded, .loading: break
        }
      }
    }
    return nil
  }

  /// Nil: not yet. Delete audio takes the names away too, also those that we have read.
  private func callNames(_ record: MeetingRecord) -> CallNames? {
    let meetingID = record.id
    let version = deps.callLogVersion(meetingID)
    guard record.audioKept else { return CallNames(version: version, names: []) }
    if let known = knownCallNames[meetingID], known.version == version { return known }
    if readingCallNames.insert(meetingID).inserted {
      Task { [weak self] in
        guard let self else { return }
        let names = await deps.readCallNames(meetingID)
        readingCallNames.remove(meetingID)
        knownCallNames[meetingID] = CallNames(version: version, names: names)
        deps.lookAgain(meetingID)
      }
    }
    return nil
  }

  /// Nil: not yet.
  private func isCalendarUsable() -> Bool? {
    guard deps.usesCalendar() else { return false }
    switch deps.calendarAccess() {
    case .granted: return true
    case .denied, .unavailable: return false
    case .notAsked: break
    }
    if hasCalendarAnswer { return false }
    if !isReadingCalendar {
      isReadingCalendar = true
      Task { [weak self] in
        await self?.readCalendarAccess()
        self?.isReadingCalendar = false
      }
    }
    return nil
  }

  /// Nobody tells us when the access is taken away, so it is read again when a rule needs it.
  func refreshCalendarAccess() async {
    guard automaticSince != nil, deps.usesCalendar() else { return }
    await readCalendarAccess()
  }

  private func readCalendarAccess() async {
    let isAnswered = await deps.readCalendarAccess()
    guard isAnswered, !hasCalendarAnswer else { return }
    hasCalendarAnswer = true
    deps.lookAtAll()
  }

  private func followCalendar() {
    withObservationTracking {
      _ = deps.usesCalendar()
      _ = deps.calendarAccess()
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.followCalendar()
        self.deps.lookAtAll()
      }
    }
  }

  // MARK: - What needs the whole transcript

  /// Nil: not yet.
  private func hasTranscript(_ meetingID: UUID, forWriting: Bool) -> Bool? {
    guard !forWriting else { return deps.hasTranscript(meetingID) }
    _ = keptChanges
    let answer = transcripts.answer(meetingID) {
      deps.hasTranscript(meetingID)
    } onChange: { [weak self] in
      guard let self else { return }
      keptChanges += 1
      if !transcripts.has(meetingID) { deps.lookAgain(meetingID) }
    }
    if answer == nil { transcripts.forget(meetingID) }
    return answer
  }

  private func isOutOfDate(_ meetingID: UUID, forWriting: Bool) -> Bool {
    guard !forWriting else { return deps.isSummaryOutOfDate(meetingID) }
    _ = keptChanges
    return outOfDate.answer(meetingID) {
      deps.isSummaryOutOfDate(meetingID)
    } onChange: { [weak self] in
      self?.keptChanges += 1
    }
  }
}

/// Answers that the page needs at every redraw, each kept until something it read has changed.
@MainActor
private final class KeptAnswers<Answer> {
  private struct Kept {
    let answer: Answer
    let isCurrent: OSAllocatedUnfairLock<Bool>
  }

  private var kept: [UUID: Kept] = [:]

  func answer(
    _ meetingID: UUID, _ read: () -> Answer, onChange: @escaping @MainActor () -> Void
  ) -> Answer {
    if let known = kept[meetingID], known.isCurrent.withLock({ $0 }) { return known.answer }
    let isCurrent = OSAllocatedUnfairLock(initialState: true)
    let answer = withObservationTracking(read) {
      isCurrent.withLock { $0 = false }
      Task { @MainActor in onChange() }
    }
    kept[meetingID] = Kept(answer: answer, isCurrent: isCurrent)
    return answer
  }

  func has(_ meetingID: UUID) -> Bool { kept[meetingID] != nil }

  func forget(_ meetingID: UUID) { kept[meetingID] = nil }
}
