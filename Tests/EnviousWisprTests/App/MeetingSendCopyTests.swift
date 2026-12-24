import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #5652: when these fail, a line on the meeting page says something that is not true, or offers
/// a button that does something else.
@MainActor
@Suite("Meeting page send words (#5652)", .tags(.productOutcome))
struct MeetingSendCopyTests {
  typealias Line = MeetingNoteSender.Line

  nonisolated static func about(
    _ app: NoteApp = .obsidian, place: String = "Clients/Acme",
    action: PendingNote.Action = .create, canChoosePlace: Bool = true
  ) -> Line.About {
    Line.About(app: app, place: place, action: action, canChoosePlace: canChoosePlace)
  }

  /// "title | text | buttons". A destructive button ends in "!".
  static func shown(_ content: MeetingSendLineContent) -> String {
    let buttons = content.buttons.map { $0.label + ($0.style == .destructive ? "!" : "") }
    return [content.title ?? "", content.text, buttons.joined(separator: ", ")]
      .joined(separator: " | ")
  }

  nonisolated static let lines: [(Line, String)] = [
    (.sending(about(.notion)), " | Sending to Notion… | "),
    (.saved(about()), " | Saved to Clients/Acme in Obsidian | Open, Undo"),
    (.saved(about(place: "")), " | Saved to Obsidian | Open, Undo"),
    (.changed(about()), " | You changed this meeting after it was sent. | Update in Obsidian"),
    (
      .conflict(about()),
      "The note in Obsidian has changes too. | Replacing it removes those changes. | Keep it, Replace it!"
    ),
    (.askRemove(about()), " | You changed this note in Obsidian. Remove it anyway? | Remove!, Keep it"),
    (
      .cannotSeeChanges(about(.appleNotes, action: .update)),
      " | Update replaces the note in Apple Notes, with any changes you made there. | Replace it!, Keep it"
    ),
    (
      .cannotSeeChanges(about(.appleNotes, action: .remove)),
      " | This removes the note from Apple Notes, with any changes you made there. | Remove!, Keep it"
    ),
    (
      .waiting(about(.notion)),
      " | Waiting to send to Notion. It goes when Notion can be reached. | Try now, Cancel"
    ),
    (
      .notByItself(about(), client: "Acme", .declined),
      " | Not sent to Acme by itself: you declined this event. | "
    ),
    (
      .excerptsOnly(about()),
      " | The AI could not write this summary, so we did not send it by itself. | "
    ),
    (
      .notSent(about(), .folderMissing),
      "This note was not sent. | The folder Clients/Acme is gone. | Choose folder…, Create it"
    ),
    (
      .unclear(about(.notion)),
      " | We could not confirm that this note was saved. Look in Notion before you send it again. | Open Notion, Send again, Close"
    ),
    (.secondCopy(about()), " | Sending again may make a second copy. | Send again, Cancel"),
    (.noteGone(about()), " | We cannot find this note in Obsidian. | Send again"),
    (.folderGone(about()), " | The folder Clients/Acme is gone. | Choose folder…, Create it"),
    (.folderGone(about(canChoosePlace: false)), " | The folder Clients/Acme is gone. | Try again"),
    (
      .vaultGone(about()),
      "Not sent to Obsidian. | We cannot find your Work vault. | Choose vault…, Try again"
    ),
    (.signIn(about(.notion)), " | Sign in to Notion again to send notes. | Sign in"),
    (
      .signInUnreadable(about(.notion)),
      " | We cannot read your Notion sign-in right now. | Try again"
    ),
    (.placeReadOnly(about(.notion)), " | You cannot add notes to this Notion page. | Choose page…"),
    (.blockedByAdmin(about(.notion)), " | Your Notion admin must allow EnviousWispr. | Try again"),
    (
      .permissionRefused(about(.appleNotes)),
      " | EnviousWispr may not use Notes. | Open System Settings"
    ),
    (.noteLocked(about(.appleNotes)), " | This note is locked. | Try again"),
    (
      .tooLarge(about(.notion)),
      " | This note is too long for Notion with the transcript. | Send without transcript"
    ),
    (.appChanged(about(.notion)), " | Update EnviousWispr to send to Notion. | "),
    (
      .typingNotSaved(about()),
      " | Your latest notes could not be saved, so we did not send this. | Try again"
    ),
    (
      .failed(about(action: .update)),
      "Not updated in Obsidian. | The old note is still there. | Try again"
    ),
  ]

  @Test("each line says the plan's words and offers the plan's buttons", arguments: lines)
  func words(_ line: Line, _ expected: String) {
    let content = MeetingSendCopy.content(for: line, vaultName: "Work")
    #expect(Self.shown(content) == expected)
  }

  @Test("every reason has words without a dash, and no line has two main buttons")
  func everyReason() {
    let lines =
      Self.lines.map(\.0) + NoteSendFailure.allCases.map { .notSent(Self.about(.notion), $0) }
    for line in lines {
      let content = MeetingSendCopy.content(for: line)
      #expect(!content.text.isEmpty)
      #expect(content.buttons.filter { $0.style == .primary }.count <= 1, "\(content.text)")
      let all = Self.shown(content)
      #expect(!all.contains("\u{2013}") && !all.contains("\u{2014}"), "\(all)")
    }
  }
}
