import EnviousWisprCore
import Foundation

/// A new note that did not arrive and needs the user (#5652).
struct MeetingNoteFailure: Equatable {
  let meetingID: UUID
  let app: NoteApp
  /// When it first failed for its present reason.
  let at: Date
  /// The note may be there.
  let couldNotConfirm: Bool
}

/// What the line above the Meetings list says.
struct MeetingNoteFailureSummary: Equatable {
  let count: Int
  /// Nil: the notes are for more than one app.
  let app: NoteApp?
  let couldNotConfirm: Bool
  /// The meeting that Show opens.
  let newestMeetingID: UUID

  /// Nil: nothing newer than the last Close. Notes that surely did not arrive are counted alone;
  /// the unconfirmed ones only when no other is left, so none of them is called "not sent".
  init?(_ failures: [MeetingNoteFailure], closedAt: Date?) {
    let new = failures.filter { failure in closedAt.map { failure.at > $0 } ?? true }
    let notSent = new.filter { !$0.couldNotConfirm }
    let named = notSent.isEmpty ? new : notSent
    guard let newest = named.max(by: { $0.at < $1.at }) else { return nil }
    count = named.count
    app = named.allSatisfy { $0.app == newest.app } ? newest.app : nil
    couldNotConfirm = notSent.isEmpty
    newestMeetingID = newest.meetingID
  }

  /// One note is always for one app. Its sentences are written out, because the catalog tool keeps
  /// no singular form for English.
  var text: LocalizedStringResource {
    let appName = app.map(MeetingSendCopy.appName)
    switch (couldNotConfirm, appName) {
    case (false, let name?) where count == 1:
      return LocalizedStringResource(
        "1 note was not sent to \(name).",
        comment: "History, Meetings: the line above the list, for one note. %@ is a notes app.")
    case (true, let name?) where count == 1:
      return LocalizedStringResource(
        "We could not confirm 1 note in \(name).",
        comment:
          "History, Meetings: the line above the list, for one note that may be there. %@ is a notes app."
      )
    case (false, let name?):
      return LocalizedStringResource(
        "\(count) notes were not sent to \(name).",
        comment:
          "History, Meetings: the line above the list. The number counts notes; %@ is a notes app.")
    case (false, nil):
      return LocalizedStringResource(
        "\(count) notes were not sent.",
        comment:
          "History, Meetings: the line above the list, for more than one notes app. The number counts notes."
      )
    case (true, let name?):
      return LocalizedStringResource(
        "We could not confirm \(count) notes in \(name).",
        comment:
          "History, Meetings: the line above the list, for notes that may be there. %@ is a notes app."
      )
    case (true, nil):
      return LocalizedStringResource(
        "We could not confirm \(count) notes.",
        comment:
          "History, Meetings: the line above the list, for notes that may be in more than one app.")
    }
  }
}
