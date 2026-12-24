import EnviousWisprCore
import EnviousWisprNoteApps
import Foundation

/// Collects what a meeting's note is made from, as the meeting page shows it (#5652).
enum MeetingNoteSourceBuilder {
  /// `row` is the meeting's committed transcript. Nil: a meeting that has only notes.
  static func source(
    record: MeetingRecord, row: Transcript?, info: MeetingHistoryInfo?, context: MeetingContext?,
    summary: String?, ownNotes: String?
  ) -> MeetingNoteSource {
    var turns: [Turn] = []
    if let row,
      case .visible(let visible, _) = MeetingHistoryPresentation.project(
        row, info: info, showEcho: false)
    {
      turns = visible
    }
    return MeetingNoteSource(
      title: MeetingsPresentation.title(record), date: record.createdAt,
      speakers: row.map { namedSpeakers(turns, in: $0) } ?? [], invited: invited(context),
      summary: summary, ownNotes: ownNotes, transcript: row.map { lines(turns, in: $0) } ?? [])
  }

  /// People who speak in the shown transcript and have a name of their own, in the order in
  /// which they first speak. "Speaker 1", "You" and "Call" are labels that the app made.
  private static func namedSpeakers(_ turns: [Turn], in row: Transcript) -> [String] {
    let nobody = [
      TurnAssembler.unknownSpeakerID, TurnAssembler.bothSpeakersID, SingleSpeakerParagraphs.speakerID,
    ]
    var names: [String] = []
    for id in turns.map(\.speakerId) where !nobody.contains(id) {
      guard row.speakerNameSource(for: id) != nil, let name = row.speakerNames?[id],
        !names.contains(name)
      else { continue }
      names.append(name)
    }
    return names
  }

  /// Everybody on the calendar event but the user and those who declined.
  private static func invited(_ context: MeetingContext?) -> [String] {
    MeetingParticipants.resolve(attendees: context?.attendees ?? [])
      .filter { $0.status != .declined && !$0.isSelf }
      .compactMap { $0.name ?? $0.email }
  }

  private static func lines(_ turns: [Turn], in row: Transcript) -> [MeetingNoteSource.Line] {
    let shown =
      TranscriptDocumentPresenter.render(
        turns: turns, rawText: row.text, speakerNames: row.speakerNames ?? [:], mode: .cleaned,
        timesOn: false, documentFinished: true, diffLookup: { _ in nil }) ?? []
    return zip(turns, shown).compactMap { turn, line in
      guard case .plain(let text) = line.content else { return nil }
      return MeetingNoteSource.Line(
        speaker: speaker(turn, line.speakerName), seconds: TimeInterval(turn.startMs ?? 0) / 1000,
        text: MeetingGapPresentation.localized(text, forms: .interface))
    }
  }

  private static func speaker(_ turn: Turn, _ name: String?) -> String {
    // A transcript of one voice has paragraphs, not speakers.
    if turn.speakerId == SingleSpeakerParagraphs.speakerID { return "" }
    return name
      ?? String(
        localized: "Unknown speaker",
        comment: "Transcript turn header when the speaker has no name.")
  }
}

extension NoteHeadings {
  /// The headings in the app's language.
  static var interface: NoteHeadings {
    NoteHeadings(
      people: String(
        localized: "People",
        comment: "Meeting note sent to a notes app: heading above the names of who was in the call."),
      invited: String(
        localized: "Invited",
        comment:
          "Meeting note sent to a notes app: heading above the names of who was invited, when we do not know who was in the call."),
      myNotes: String(
        localized: "My notes",
        comment: "Meeting note sent to a notes app: heading above the notes the user typed."),
      transcript: String(
        localized: "Transcript",
        comment: "Meeting note sent to a notes app: heading above the meeting's transcript."))
  }
}
