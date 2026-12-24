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
    action: PendingNote.Action? = .create, canChoosePlace: Bool = true, isOn: Bool = true
  ) -> Line.About {
    Line.About(app: app, place: place, action: action, canChoosePlace: canChoosePlace, isOn: isOn)
  }

  /// Its write may have happened.
  nonisolated static var unconfirmed: Line.About {
    var about = about(.notion)
    about.canClose = true
    return about
  }

  /// The page that all our other Notion pages are in.
  nonisolated static var rootPage: Line.About {
    var root = about(.notion, place: "Meetings")
    root.isRootPage = true
    return root
  }

  @Test("another page for the root page is chosen in the setup, any other one here")
  func whereAPageIsChosen() {
    for line in [Line.folderGone, Line.placeReadOnly] {
      #expect(
        MeetingSendCopy.content(for: line(Self.rootPage)).buttons.map(\.action) == [.openSetup])
      #expect(
        MeetingSendCopy.content(for: line(Self.about(.notion))).buttons.first?.action
          == .choosePlace)
    }
  }

  @Test("the line shows the sign-in while the browser is open")
  func signingIn() throws {
    let waiting = try #require(MeetingSendCopy.signingIn(.waitingForBrowser))
    #expect(
      Self.shown(waiting)
        == " | Waiting for Notion in your browser | Open browser again, Cancel (quiet)")
    #expect(waiting.buttons.map(\.action) == [.openBrowserAgain, .cancelSignIn])
    #expect(MeetingSendCopy.signingIn(.finishing).map(Self.shown) == " | Finishing the sign-in… | ")
    #expect(MeetingSendCopy.signingIn(.notAllowed) == nil)
  }

  /// "title | text | buttons". After a button: "!" destructive, "(quiet)", "(x)" the close glyph.
  static func shown(_ content: MeetingSendLineContent) -> String {
    let buttons = content.buttons.map { button in
      switch button.style {
      case .primary: button.label
      case .quiet: button.label + " (quiet)"
      case .destructive: button.label + "!"
      case .close: button.label + " (x)"
      }
    }
    return [content.title ?? "", content.text, buttons.joined(separator: ", ")]
      .joined(separator: " | ")
  }

  nonisolated static let lines: [(Line, String)] = [
    (.sending(about(.notion)), " | Sending to Notion… | "),
    (.sending(about(.notion, action: .remove)), " | Removing from Notion… | "),
    (.saved(about()), " | Saved to Clients/Acme in Obsidian | Open, Undo (quiet)"),
    (.saved(about(place: "")), " | Saved to Obsidian | Open, Undo (quiet)"),
    (.saved(about(action: .update)), " | Saved to Clients/Acme in Obsidian | Open"),
    (.changed(about()), " | You changed this meeting after it was sent. | Update in Obsidian"),
    (
      .conflict(about()),
      "The note in Obsidian has changes too. | Replacing it removes those changes. | Keep it, Replace it!"
    ),
    (
      .askRemove(about()),
      " | You changed this note in Obsidian. Remove it anyway? | Remove!, Keep it"
    ),
    (
      .askRemove(
        .init(
          app: .appleNotes, place: "Meetings", action: .remove, canChoosePlace: false,
          removesForGood: true)),
      "You changed this note in Apple Notes. Remove it anyway? | You cannot get it back. | Remove!, Keep it"
    ),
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
      " | Waiting to send to Notion. It goes when Notion can be reached. | Try now, Cancel (quiet)"
    ),
    (
      .waiting(about(.notion, action: .remove)),
      " | Waiting to remove this note from Notion. | Try now, Cancel (quiet)"
    ),
    (
      .notByItself(about(), client: "Acme", .declined),
      " | Not sent to Acme by itself: you declined this event. | "
    ),
    (
      .notByItself(about(place: "Meetings"), client: nil, .summaryOutOfDate),
      " | Not sent to Meetings by itself: the summary is out of date. | "
    ),
    (
      .excerptsOnly(about()),
      " | The AI could not write this summary, so we did not send it by itself. | "
    ),
    (
      .notSent(about(), .folderMissing),
      "This note was not sent. | The folder Clients/Acme is gone. | Choose folder…, Create it (quiet)"
    ),
    (
      .unclear(about(.notion)),
      " | We could not confirm that this note was saved. Look in Notion before you send it again. | Open Notion, Send again (quiet), Close (x)"
    ),
    (.secondCopy(about()), " | Sending again may make a second copy. | Send again, Cancel (quiet)"),
    (.noteGone(about()), " | We cannot find this note in Obsidian. | Send again"),
    (.noteGone(about(isOn: false)), " | We cannot find this note in Obsidian. | "),
    (
      .folderGone(about()),
      " | The folder Clients/Acme is gone. | Choose folder…, Create it (quiet)"
    ),
    (.folderGone(about(canChoosePlace: false)), " | The folder Clients/Acme is gone. | Try again"),
    (
      .folderGone(about(.notion, place: "")),
      " | The page is gone. | Choose page…, Create it (quiet)"
    ),
    (.folderGone(rootPage), " | The page Meetings is gone. | Choose page…"),
    (.placeReadOnly(rootPage), " | You cannot add notes to this Notion page. | Choose page…"),
    (
      .holdsPages(about(.notion, action: .update)),
      "Not updated in Notion. | This note holds other pages. Move them out of it, then try again. | Try again"
    ),
    (
      .otherWorkspace(about(.notion, action: .remove, canChoosePlace: false)),
      "Not removed from Notion. | This note belongs to another Notion workspace. | Sign in"
    ),
    (
      .otherWorkspace(unconfirmed),
      " | This note belongs to another Notion workspace. | Choose page…, Sign in (quiet), Close (x)"
    ),
    (
      .vaultGone(about()),
      "Not sent to Obsidian. | We cannot find your Work vault. | Choose vault…, Try again (quiet)"
    ),
    (
      .vaultGone(about(action: nil, canChoosePlace: false)),
      " | We cannot find your Work vault. | Try again"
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
      .holdsFiles(about(.appleNotes, action: .update)),
      "Not updated in Apple Notes. | This note holds pictures or files. Move them out of it, then try again. | Try again"
    ),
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

  /// Every reason, as an automatic note that will not go by itself any more shows it.
  nonisolated static let notSent: [NoteSendFailure: String] = [
    .offline: "Notion could not be reached. | Try again",
    .serverUnavailable: "Notion could not be reached. | Try again",
    .unclear:
      "We could not confirm that this note was saved. Look in Notion before you send it again. | Open Notion, Send again (quiet), Close (x)",
    .vaultMissing: "We cannot find your vault. | Choose vault…, Try again (quiet)",
    .folderMissing: "The page Clients/Acme is gone. | Choose page…, Create it (quiet)",
    .permissionRefused: "EnviousWispr may not use Notion. | Try again",
    .signInNeeded: "Sign in to Notion again to send notes. | Sign in",
    .signInUnreadable: "We cannot read your Notion sign-in right now. | Try again",
    .blockedByAdmin: "Your Notion admin must allow EnviousWispr. | Try again",
    .placeReadOnly: "You cannot add notes to this Notion page. | Choose page…",
    .noteLocked: "This note is locked. | Try again",
    .holdsPages: "This note holds other pages. Move them out of it, then try again. | Try again",
    .otherWorkspace:
      "This note belongs to another Notion workspace. | Choose page…, Sign in (quiet)",
    .holdsFiles:
      "This note holds pictures or files. Move them out of it, then try again. | Try again",
    .tooLarge: "This note is too long for Notion with the transcript. | Send without transcript",
    .appChanged: "Update EnviousWispr to send to Notion. | ",
    .typingNotSaved: "Your latest notes could not be saved, so we did not send this. | Try again",
    .writeFailed: "We could not write the note. | Try again",
    .recordNotSaved: "We could not write the note. | Try again",
    .noteMissing: "We cannot find this note in Notion. | Send again",
  ]

  @Test("every reason has its words and buttons", arguments: NoteSendFailure.allCases)
  func everyReason(_ failure: NoteSendFailure) throws {
    let expected = try #require(Self.notSent[failure], "no expected words for \(failure)")
    let content = MeetingSendCopy.content(for: .notSent(Self.about(.notion), failure))
    #expect(Self.shown(content) == "This note was not sent. | " + expected)
    #expect(content.buttons.filter { $0.style == .primary }.count <= 1)
  }

  @Test(
    "a write that did not work says what is still true",
    arguments: [NoteSendFailure.writeFailed, .recordNotSaved])
  func writeSentences(_ failure: NoteSendFailure) {
    let words = [PendingNote.Action.create, .update, .remove].map {
      MeetingSendCopy.words(failure, Self.about(action: $0))
    }
    #expect(
      words == [
        "We could not write the note.", "The old note is still there.", "The note is still there.",
      ])
    #expect(
      Self.shown(MeetingSendCopy.content(for: .failed(Self.about(action: .remove))))
        == "Not removed from Obsidian. | The note is still there. | Try again")
  }

  @Test("a note that did not go and is still asked for can be canceled, once")
  func cancel() {
    var asked = Self.about()
    asked.canCancel = true
    #expect(
      Self.shown(MeetingSendCopy.content(for: .vaultGone(asked)))
        == "Not sent to Obsidian. | We cannot find your vault. | Choose vault…, Try again (quiet), Cancel (quiet)"
    )
    #expect(
      Self.shown(MeetingSendCopy.content(for: .notSent(asked, .offline)))
        == "This note was not sent. | Obsidian could not be reached. | Try again, Cancel (quiet)")
    let waiting = MeetingSendCopy.content(for: .waiting(asked)).buttons.map(\.action)
    #expect(waiting == [.tryNow, .cancel])
  }

  @Test("a write that can still happen closes with one X and has no Cancel")
  func close() {
    var started = Self.about(canChoosePlace: false)
    started.canClose = true
    #expect(
      MeetingSendCopy.content(for: .vaultGone(started)).buttons.map(\.action)
        == [.tryNow, .closeUnclear])
    #expect(
      MeetingSendCopy.content(for: .unclear(started)).buttons.map(\.action)
        == [.open, .sendAgain, .closeUnclear])
  }

  @Test("where no other place can be chosen, only Try again is offered")
  func noOtherPlace() {
    let there = Self.about(canChoosePlace: false)
    #expect(
      Self.shown(MeetingSendCopy.content(for: .vaultGone(there)))
        == "Not sent to Obsidian. | We cannot find your vault. | Try again")
    #expect(
      Self.shown(MeetingSendCopy.content(for: .placeReadOnly(there)))
        == " | You cannot add notes to this folder. | Try again")
  }

  nonisolated static let reasons: [(Line.Reason, String)] = [
    (.declined, "you declined this event"),
    (.twoEvents, "two events were at the same time"),
    (.severalCompanies, "more than one company was invited"),
    (.notConfirmed, "we could not confirm who was in the call"),
    (.summaryOutOfDate, "the summary is out of date"),
    (.calendarOff, "calendar is off"),
  ]

  @Test("each reason for not going by itself is said in the plan's words", arguments: reasons)
  func notByItself(_ reason: Line.Reason, _ words: String) {
    let content = MeetingSendCopy.content(
      for: .notByItself(Self.about(), client: "Acme", reason))
    #expect(Self.shown(content) == " | Not sent to Acme by itself: \(words). | ")
  }

  @Test("the tick box and a client that was not saved are said in the plan's words")
  func futureMeetings() {
    #expect(
      String(localized: MeetingSendCopy.futureMeetings("Acme"))
        == "Send future meetings with Acme here")
    #expect(
      String(localized: MeetingSendCopy.futureMeetingsLine)
        == "They go by themselves when we can confirm who was in the call.")
    #expect(MeetingSendCopy.clientNotSaved == "We could not save this choice.")
  }

  @Test("no line, menu title or pop-up text has a long dash")
  func noDashes() {
    var texts = Self.lines.map { Self.shown(MeetingSendCopy.content(for: $0.0)) }
    texts += NoteSendFailure.allCases.map {
      Self.shown(MeetingSendCopy.content(for: .notSent(Self.about(.notion), $0)))
    }
    texts += Self.reasons.map { MeetingSendCopy.reason($0.0) }
    for app in NoteApp.allCases {
      texts += [
        MeetingSendCopy.appName(app), MeetingSendCopy.menuSend(app), MeetingSendCopy.sending(app),
        MeetingSendCopy.menuSent(app), MeetingSendCopy.menuRemove(app),
        MeetingSendCopy.popUpTitle([app]), MeetingSendCopy.placeLabel(app),
        MeetingSendCopy.newPlaceTag(app), MeetingSendCopy.newPlaceItem(app),
        MeetingSendCopy.newPlaceName(app),
      ]
    }
    texts += [
      MeetingSendCopy.menuSetUp(), MeetingSendCopy.menuSendSeveral(), MeetingSendCopy.open,
      MeetingSendCopy.update, MeetingSendCopy.updateTheApp,
      MeetingSendCopy.popUpTitle([.obsidian, .notion]), MeetingSendCopy.popUpUnknownClient,
      MeetingSendCopy.appChoice, MeetingSendCopy.change,
      MeetingSendCopy.createPlaceButton, MeetingSendCopy.chooseFolderTitle,
      MeetingSendCopy.choosePageTitle, MeetingSendCopy.send, MeetingSendCopy.cancel,
      MeetingSendCopy.notAVault, MeetingSendCopy.vaultNotSaved,
      MeetingSendCopy.popUpInterview, MeetingSendCopy.popUpClient("Acme"),
      MeetingSendCopy.popUpClient("Acme", people: "Dana"),
      MeetingSendCopy.popUpClient("Acme", first: "Dana", second: "Sam", more: 2),
      MeetingSendCopy.interviewsFolder, String(localized: MeetingSendCopy.futureMeetings("Acme")),
      String(localized: MeetingSendCopy.futureMeetingsLine), MeetingSendCopy.clientNotSaved,
    ]
    for text in texts {
      #expect(!text.contains("\u{2013}") && !text.contains("\u{2014}"), "\(text)")
    }
  }
}
