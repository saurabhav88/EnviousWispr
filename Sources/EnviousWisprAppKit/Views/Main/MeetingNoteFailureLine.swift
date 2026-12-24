import SwiftUI

/// The line above the Meetings list about notes that were not sent (#5652), drawn as the lines
/// under a meeting's title are.
struct MeetingNoteFailureLine: View {
  let summary: MeetingNoteFailureSummary
  let open: (UUID) -> Void
  let close: () -> Void

  var body: some View {
    MeetingSendLineBody(content: Self.content(for: summary)) { action in
      Self.perform(action, summary: summary, open: open, close: close)
    }
  }

  static func content(for summary: MeetingNoteFailureSummary) -> MeetingSendLineContent {
    MeetingSendLineContent(
      text: String(localized: summary.text), systemImage: "exclamationmark.triangle",
      tone: .error,
      buttons: [
        MeetingSendButton(
          action: .open,
          label: String(
            localized: "Show",
            comment: "History, Meetings: button that opens the meeting whose note was not sent.")),
        MeetingSendButton(
          action: .closeUnclear,
          label: String(
            localized: "Close",
            comment: "History, Meetings: VoiceOver name of the close X of the line above the list."),
          style: .close),
      ])
  }

  /// The line has two buttons: the close X, and Show.
  static func perform(
    _ action: MeetingSendAction, summary: MeetingNoteFailureSummary, open: (UUID) -> Void,
    close: () -> Void
  ) {
    if action == .closeUnclear {
      close()
    } else {
      open(summary.newestMeetingID)
    }
  }
}
