/// The one `meeting.note_sent` row (#5652): one per finished send, update or remove of a meeting
/// note. Shape only: closed values and flags, never a name, folder, title, domain, path or id.
public struct MeetingNoteSentTelemetry: Equatable, Sendable {
  /// Who started the attempt.
  public enum By: String, Sendable, CaseIterable {
    case click, automatic
  }

  public enum Outcome: String, Sendable, CaseIterable {
    case done, failed
    /// No answer came and the note could not be found. It may be there.
    case unsure
    /// The note was changed in the other app.
    case conflict
  }

  public let app: NoteApp
  public let action: PendingNote.Action
  public let by: By
  public let outcome: Outcome
  /// Nil when `outcome` is `done`.
  public let reason: NoteSendFailure?
  public let parts: NoteParts
  /// A client rule chose the place.
  public let knownClient: Bool

  public init(
    app: NoteApp, action: PendingNote.Action, by: By, outcome: Outcome,
    reason: NoteSendFailure?, parts: NoteParts, knownClient: Bool
  ) {
    self.app = app
    self.action = action
    self.by = by
    self.outcome = outcome
    self.reason = reason
    self.parts = parts
    self.knownClient = knownClient
  }
}
