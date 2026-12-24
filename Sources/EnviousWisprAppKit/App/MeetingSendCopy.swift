import EnviousWisprCore
import Foundation

/// What a button under a meeting's title asks for (#5652).
enum MeetingSendAction: String, Hashable, CaseIterable {
  case open, undo, update, keepTheirs, replaceTheirs, remove, keepNote, tryNow, cancel
  case sendAgain, confirmSendAgain, closeUnclear, choosePlace, createFolder, chooseVault
  case signIn, openBrowserAgain, cancelSignIn, openSetup, openSystemSettings
  case sendWithoutTranscript
}

struct MeetingSendButton: Equatable {
  enum Style: Equatable {
    case primary, quiet, destructive
    /// The close glyph. `label` is what VoiceOver says.
    case close
  }

  let action: MeetingSendAction
  let label: String
  var style: Style = .primary
}

/// One line under a meeting's title, as words.
struct MeetingSendLineContent: Equatable {
  enum Tone: Equatable { case accent, success, warning, error }

  /// The first line, in the reading colour. Nil: the text stands alone.
  var title: String?
  var text: String
  var systemImage: String
  var tone: Tone
  var busy = false
  var buttons: [MeetingSendButton] = []
}

/// Every word of sending a meeting's note: the More menu, the pop-up and the page lines.
enum MeetingSendCopy {

  static func appName(_ app: NoteApp) -> String {
    switch app {
    case .obsidian:
      String(localized: "Obsidian", comment: "Name of the Obsidian notes app, in send texts.")
    case .notion:
      String(localized: "Notion", comment: "Name of the Notion app, in send texts.")
    case .appleNotes:
      String(localized: "Apple Notes", comment: "Name of the Apple Notes app, in send texts.")
    }
  }

  // MARK: - More menu

  static func menuSetUp() -> String {
    String(
      localized: "Send to a notes app…",
      comment: "Meeting page, More menu: no notes app is set up; opens the setup.")
  }

  static func menuSend(_ app: NoteApp) -> String {
    String(
      localized: "Send to \(appName(app))…",
      comment: "Meeting page, More menu: sends the meeting's note. %@ is a notes app.")
  }

  static func menuSendSeveral() -> String {
    String(
      localized: "Send to notes app…",
      comment: "Meeting page, More menu: two or three notes apps are on.")
  }

  static func sending(_ app: NoteApp) -> String {
    String(
      localized: "Sending to \(appName(app))…",
      comment: "Meeting page: the note is on its way. %@ is a notes app.")
  }

  static func menuSent(_ app: NoteApp) -> String {
    String(
      localized: "In \(appName(app))",
      comment: "Meeting page, More menu: the note was sent; opens its actions. %@ is a notes app.")
  }

  static var open: String {
    String(localized: "Open", comment: "Meeting page: shows the sent note in the notes app.")
  }

  static var update: String {
    String(localized: "Update", comment: "Meeting page, More menu: sends the new text to the note.")
  }

  static func menuRemove(_ app: NoteApp) -> String {
    String(
      localized: "Remove from \(appName(app))…",
      comment: "Meeting page, More menu: removes the sent note. %@ is a notes app.")
  }

  static var updateTheApp: String {
    String(
      localized: "Update EnviousWispr",
      comment: "Meeting page: a newer version of the app wrote this meeting's send record.")
  }

  // MARK: - Pop-up

  static func popUpTitle(_ apps: [NoteApp]) -> String {
    if apps.count == 1, let app = apps.first {
      return String(
        localized: "Send to \(appName(app))",
        comment: "Send pop-up: its title. %@ is a notes app.")
    }
    return String(
      localized: "Send to a notes app", comment: "Send pop-up: its title with two or more apps on.")
  }

  static var popUpUnknownClient: String {
    String(
      localized: "We do not know the client of this meeting",
      comment: "Send pop-up: the grey line under its title.")
  }

  static var popUpInterview: String {
    String(
      localized: "The title has the word Interview.",
      comment: "Send pop-up: the grey line under its title, why the Interviews folder is suggested."
    )
  }

  static func popUpClient(_ client: String) -> String {
    String(
      localized: "\(client), from your calendar.",
      comment: "Send pop-up: the grey line under its title. %@ is the client's company.")
  }

  static func popUpClient(_ client: String, people: String) -> String {
    String(
      localized: "\(client). \(people), from your calendar.",
      comment:
        "Send pop-up: the grey line under its title. First %@ is the client's company, then one to three invited people as a list, like Dana Lee and Sam Ortiz."
    )
  }

  static func popUpClient(
    _ client: String, first: String, second: String, more: Int
  ) -> String {
    String(
      localized: "\(client). \(first), \(second) and \(more) more, from your calendar.",
      comment:
        "Send pop-up: the grey line under its title. The client's company, two invited people, and how many more were invited, always 2 or more."
    )
  }

  static var interviewsFolder: String {
    String(
      localized: "Interviews",
      comment: "Send pop-up: the name of the folder for the notes of job interviews.")
  }

  static func futureMeetings(_ client: String) -> LocalizedStringResource {
    LocalizedStringResource(
      "Send future meetings with \(client) here",
      comment: "Send pop-up: the tick box under the folder. %@ is the client's company.")
  }

  static let futureMeetingsLine = LocalizedStringResource(
    "They go by themselves when we can confirm who was in the call.",
    comment: "Send pop-up: the grey line of the tick box about a client's future meetings.")

  static var clientNotSaved: String {
    String(
      localized: "We could not save this choice.",
      comment: "Send pop-up: the client could not be saved, so the note was not sent.")
  }

  static var appChoice: String {
    String(localized: "Notes app", comment: "Send pop-up: VoiceOver name of the app choice.")
  }

  static func placeLabel(_ app: NoteApp) -> String {
    switch app {
    case .obsidian, .appleNotes:
      String(
        localized: "Folder", comment: "Send pop-up: where the note goes, in Obsidian or Notes.")
    case .notion:
      String(localized: "Page", comment: "Send pop-up: the Notion page that gets the note.")
    }
  }

  static var change: String {
    String(localized: "Change…", comment: "Send pop-up: picks another folder or page.")
  }

  static func newPlaceTag(_ app: NoteApp) -> String {
    switch app {
    case .obsidian, .appleNotes:
      String(localized: "New folder", comment: "Send pop-up: this folder does not exist yet.")
    case .notion:
      String(localized: "New page", comment: "Send pop-up: this Notion page does not exist yet.")
    }
  }

  static func newPlaceItem(_ app: NoteApp) -> String {
    switch app {
    case .obsidian, .appleNotes:
      String(localized: "New folder…", comment: "Send pop-up, folder list: makes a new folder.")
    case .notion:
      String(localized: "New page…", comment: "Send pop-up, page list: makes a new Notion page.")
    }
  }

  static func newPlaceName(_ app: NoteApp) -> String {
    switch app {
    case .obsidian, .appleNotes:
      String(localized: "Folder name", comment: "Send pop-up: the field for a new folder's name.")
    case .notion:
      String(localized: "Page name", comment: "Send pop-up: the field for a new page's name.")
    }
  }

  static var createPlaceButton: String {
    String(localized: "Create", comment: "Send pop-up: makes the new folder.")
  }

  static var chooseFolderTitle: String {
    String(localized: "Choose folder", comment: "Pop-up title: picks another folder for the note.")
  }

  static var choosePageTitle: String {
    String(
      localized: "Choose page", comment: "Pop-up title: picks another Notion page for the note.")
  }

  static var send: String {
    String(localized: "Send", comment: "Send pop-up: sends the note.")
  }

  static var cancel: String {
    String(localized: "Cancel", comment: "Meeting page, send: closes or stops without sending.")
  }

  // MARK: - Choosing a vault

  static var notAVault: String {
    String(
      localized: "This is not an Obsidian vault.",
      comment: "Meeting page: the folder chosen as vault has no Obsidian settings.")
  }

  static var vaultNotSaved: String {
    String(
      localized: "Your choice could not be saved.",
      comment: "Meeting page: the chosen Obsidian vault could not be saved.")
  }

  // MARK: - Page lines

  static func reason(_ reason: MeetingNoteSender.Line.Reason) -> String {
    switch reason {
    case .declined:
      String(localized: "you declined this event", comment: "Why a note did not go by itself.")
    case .twoEvents:
      String(
        localized: "two events were at the same time", comment: "Why a note did not go by itself.")
    case .severalCompanies:
      String(
        localized: "more than one company was invited", comment: "Why a note did not go by itself.")
    case .notConfirmed:
      String(
        localized: "we could not confirm who was in the call",
        comment: "Why a note did not go by itself.")
    case .summaryOutOfDate:
      String(localized: "the summary is out of date", comment: "Why a note did not go by itself.")
    case .calendarOff:
      String(localized: "calendar is off", comment: "Why a note did not go by itself.")
    }
  }

  /// What is wrong, in one sentence. `vaultName`: the vault of the note, when known.
  static func words(
    _ failure: NoteSendFailure, _ about: MeetingNoteSender.Line.About, vaultName: String? = nil
  ) -> String {
    let app = appName(about.app)
    switch failure {
    case .offline, .serverUnavailable:
      return String(
        localized: "\(app) could not be reached.",
        comment: "Meeting page: why an automatic note was not sent. %@ is a notes app.")
    case .unclear:
      return String(
        localized:
          "We could not confirm that this note was saved. Look in \(app) before you send it again.",
        comment: "Meeting page: the note may or may not be there. %@ is a notes app.")
    case .vaultMissing:
      if let vaultName {
        return String(
          localized: "We cannot find your \(vaultName) vault.",
          comment: "Meeting page: the Obsidian vault is gone. %@ is its folder name.")
      }
      return String(
        localized: "We cannot find your vault.", comment: "Meeting page: the vault is gone.")
    case .folderMissing:
      switch (about.app, about.place.isEmpty) {
      case (.notion, true):
        return String(
          localized: "The page is gone.", comment: "Meeting page: the Notion page is gone.")
      case (.notion, false):
        return String(
          localized: "The page \(about.place) is gone.",
          comment: "Meeting page: the Notion page for the note is gone. %@ is the page.")
      case (.obsidian, true), (.appleNotes, true):
        return String(
          localized: "The folder is gone.", comment: "Meeting page: the folder is gone.")
      case (.obsidian, false), (.appleNotes, false):
        return String(
          localized: "The folder \(about.place) is gone.",
          comment: "Meeting page: the folder for the note is gone. %@ is the folder.")
      }
    case .permissionRefused:
      switch about.app {
      case .appleNotes:
        return String(
          localized: "EnviousWispr may not use Notes.",
          comment: "Meeting page: macOS refused access to the Notes app.")
      case .obsidian, .notion:
        return String(
          localized: "EnviousWispr may not use \(app).",
          comment: "Meeting page: access to the notes app was refused. %@ is a notes app.")
      }
    case .signInNeeded:
      return String(
        localized: "Sign in to \(app) again to send notes.",
        comment: "Meeting page: the sign-in ended. %@ is a notes app.")
    case .signInUnreadable:
      return String(
        localized: "We cannot read your \(app) sign-in right now.",
        comment: "Meeting page: the saved sign-in cannot be read. %@ is a notes app.")
    case .blockedByAdmin:
      return String(
        localized: "Your \(app) admin must allow EnviousWispr.",
        comment: "Meeting page: the workspace admin blocks the app. %@ is a notes app.")
    case .placeReadOnly:
      switch about.app {
      case .notion:
        return String(
          localized: "You cannot add notes to this Notion page.",
          comment: "Meeting page: the Notion page is read only.")
      case .obsidian, .appleNotes:
        return String(
          localized: "You cannot add notes to this folder.",
          comment: "Meeting page: the folder is read only.")
      }
    case .noteLocked:
      return String(localized: "This note is locked.", comment: "Meeting page: the note is locked.")
    case .otherWorkspace:
      return String(
        localized: "This note belongs to another Notion workspace.",
        comment:
          "Meeting page: the note, or the page for it, is in a Notion workspace that the user is not signed in to now."
      )
    case .holdsPages:
      return String(
        localized: "This note holds other pages. Move them out of it, then try again.",
        comment: "Meeting page: a Notion note with the user's own pages in it cannot be updated.")
    case .holdsFiles:
      return String(
        localized:
          "This note holds pictures or files. Move them out of it, then try again.",
        comment:
          "Meeting page: a note in Apple Notes with the user's own pictures or files in it cannot be updated."
      )
    case .tooLarge:
      return String(
        localized: "This note is too long for \(app) with the transcript.",
        comment: "Meeting page: the note is too large. %@ is a notes app.")
    case .appChanged:
      return String(
        localized: "Update EnviousWispr to send to \(app).",
        comment: "Meeting page: the notes app changed and needs a newer version. %@ is a notes app."
      )
    case .typingNotSaved:
      return String(
        localized: "Your latest notes could not be saved, so we did not send this.",
        comment: "Meeting page: the user's typing could not be saved first.")
    case .writeFailed, .recordNotSaved:
      switch about.action {
      case .create, nil:
        return String(
          localized: "We could not write the note.",
          comment: "Meeting page: the note could not be written.")
      case .update:
        return String(
          localized: "The old note is still there.",
          comment: "Meeting page: an update did not work.")
      case .remove:
        return String(
          localized: "The note is still there.", comment: "Meeting page: a removal did not work.")
      }
    case .noteMissing:
      return String(
        localized: "We cannot find this note in \(app).",
        comment: "Meeting page: the sent note is gone. %@ is a notes app.")
    }
  }

  /// Why the pop-up has no folder list or no new folder. No note was on its way, so no sentence
  /// here speaks about one.
  static func placeWords(
    _ failure: NoteSendFailure, _ about: MeetingNoteSender.Line.About, making: Bool
  ) -> String {
    switch failure {
    case .unclear, .writeFailed, .recordNotSaved, .typingNotSaved, .noteMissing, .noteLocked,
      .holdsPages, .holdsFiles, .tooLarge:
      switch (about.app, making) {
      case (.notion, true):
        return String(
          localized: "We could not make this page.",
          comment: "Send pop-up: the new Notion page could not be made.")
      case (.notion, false):
        return String(
          localized: "We could not read your pages.",
          comment: "Send pop-up: the list of Notion pages could not be read.")
      case (.obsidian, true), (.appleNotes, true):
        return String(
          localized: "We could not make this folder.",
          comment: "Send pop-up: the new folder could not be made.")
      case (.obsidian, false), (.appleNotes, false):
        return String(
          localized: "We could not read your folders.",
          comment: "Send pop-up: the list of folders could not be read.")
      }
    case .offline, .serverUnavailable, .vaultMissing, .folderMissing, .permissionRefused,
      .signInNeeded, .otherWorkspace, .signInUnreadable, .blockedByAdmin, .placeReadOnly,
      .appChanged:
      return words(failure, about)
    }
  }

  /// Nil also when the write may have happened: then we do not know that it was not done.
  private static func notDone(_ about: MeetingNoteSender.Line.About) -> String? {
    if about.canClose { return nil }
    let app = appName(about.app)
    switch about.action {
    case nil: return nil
    case .create:
      return String(
        localized: "Not sent to \(app).", comment: "Meeting page: first line. %@ is a notes app.")
    case .update:
      return String(
        localized: "Not updated in \(app).", comment: "Meeting page: first line. %@ is a notes app."
      )
    case .remove:
      return String(
        localized: "Not removed from \(app).",
        comment: "Meeting page: first line. %@ is a notes app.")
    }
  }

  private static func button(
    _ action: MeetingSendAction, _ app: NoteApp, _ style: MeetingSendButton.Style = .primary
  ) -> MeetingSendButton {
    let label: String =
      switch action {
      case .open:
        open
      case .undo:
        String(localized: "Undo", comment: "Meeting page: takes the sent note out again.")
      case .update:
        String(
          localized: "Update in \(appName(app))",
          comment: "Meeting page button: sends the changed meeting. %@ is a notes app.")
      case .keepTheirs, .keepNote:
        String(localized: "Keep it", comment: "Meeting page button: leaves the note alone.")
      case .replaceTheirs:
        String(localized: "Replace it", comment: "Meeting page button: replaces the note's text.")
      case .remove:
        String(localized: "Remove", comment: "Meeting page button: removes the note.")
      case .tryNow:
        String(localized: "Try again", comment: "Meeting page button: does the send again.")
      case .cancel:
        cancel
      case .sendAgain, .confirmSendAgain:
        String(localized: "Send again", comment: "Meeting page button: sends the note again.")
      case .closeUnclear:
        String(localized: "Close", comment: "Meeting page: VoiceOver name of the line's close X.")
      case .choosePlace, .openSetup:
        switch app {
        case .notion:
          String(localized: "Choose page…", comment: "Meeting page button: picks another page.")
        case .obsidian, .appleNotes:
          String(localized: "Choose folder…", comment: "Meeting page button: picks a folder.")
        }
      case .createFolder:
        String(
          localized: "Create it", comment: "Meeting page button: makes the missing folder or page.")
      case .chooseVault:
        String(localized: "Choose vault…", comment: "Meeting page button: picks the vault folder.")
      case .signIn:
        String(localized: "Sign in", comment: "Meeting page button: signs in to the notes app.")
      case .openBrowserAgain:
        String(localized: NotionSetupCopy.openBrowserAgain)
      case .cancelSignIn:
        String(localized: NotionSetupCopy.cancelSignIn)
      case .openSystemSettings:
        String(
          localized: "Open System Settings",
          comment: "Meeting page button: opens the macOS setting that allows Notes.")
      case .sendWithoutTranscript:
        String(
          localized: "Send without transcript",
          comment: "Meeting page button: sends the note without the transcript.")
      }
    return MeetingSendButton(action: action, label: label, style: style)
  }

  /// The buttons for a reason, also for an automatic note whose time is over.
  private static func buttons(
    _ failure: NoteSendFailure, _ about: MeetingNoteSender.Line.About
  ) -> [MeetingSendButton] {
    let app = about.app
    let again = button(.tryNow, app)
    switch failure {
    case .offline, .serverUnavailable:
      return [button(.tryNow, app)]
    case .unclear:
      return [
        MeetingSendButton(action: .open, label: openApp(app)), button(.sendAgain, app, .quiet),
        button(.closeUnclear, app, .close),
      ]
    case .vaultMissing:
      return about.canChoosePlace
        ? [button(.chooseVault, app), button(.tryNow, app, .quiet)] : [again]
    case .folderMissing:
      guard about.canChoosePlace else { return [again] }
      return about.isRootPage
        ? [button(.openSetup, app)]
        : [button(.choosePlace, app), button(.createFolder, app, .quiet)]
    case .permissionRefused:
      switch app {
      case .appleNotes: return [button(.openSystemSettings, app)]
      case .obsidian, .notion: return [again]
      }
    case .signInNeeded:
      return [button(.signIn, app)]
    case .otherWorkspace:
      guard about.canChoosePlace, !about.isRootPage else { return [button(.signIn, app)] }
      // While the app is off for its workspace, only the setup can choose a page.
      return [
        button(about.isOn ? .choosePlace : .openSetup, app), button(.signIn, app, .quiet),
      ]
    case .placeReadOnly:
      guard about.canChoosePlace else { return [again] }
      return [button(about.isRootPage ? .openSetup : .choosePlace, app)]
    case .signInUnreadable, .blockedByAdmin, .noteLocked, .holdsPages, .holdsFiles, .typingNotSaved,
      .writeFailed, .recordNotSaved:
      return [again]
    case .tooLarge:
      return [button(.sendWithoutTranscript, app)]
    case .appChanged:
      return []
    case .noteMissing:
      return about.isOn ? [button(.sendAgain, app)] : []
    }
  }

  private static func openApp(_ app: NoteApp) -> String {
    String(
      localized: "Open \(appName(app))",
      comment: "Meeting page button: opens the notes app to look. %@ is a notes app.")
  }

  /// A line that asks for a sign-in to Notion, while the user signs in. Nil: nobody does.
  static func signingIn(_ phase: NotionSignInCoordinator.Phase) -> MeetingSendLineContent? {
    switch phase {
    case .waitingForBrowser:
      return MeetingSendLineContent(
        text: String(localized: NotionSetupCopy.waiting), systemImage: "person.2", tone: .accent,
        busy: true,
        buttons: [
          button(.openBrowserAgain, .notion), button(.cancelSignIn, .notion, .quiet),
        ])
    case .finishing:
      return MeetingSendLineContent(
        text: String(localized: NotionSetupCopy.finishing), systemImage: "person.2", tone: .accent,
        busy: true)
    case .idle, .signedIn, .notAllowed, .failed: return nil
    }
  }

  static func content(
    for line: MeetingNoteSender.Line, vaultName: String? = nil
  ) -> MeetingSendLineContent {
    let about = line.about
    let app = appName(about.app)

    func problem(_ failure: NoteSendFailure, title: String? = nil) -> MeetingSendLineContent {
      MeetingSendLineContent(
        title: title, text: words(failure, about, vaultName: vaultName),
        systemImage: "exclamationmark.triangle", tone: .error,
        buttons: buttons(failure, about)
          + (about.canCancel ? [button(.cancel, about.app, .quiet)] : [])
          + (about.canClose && failure != .unclear
            ? [button(.closeUnclear, about.app, .close)] : []))
    }
    func question(
      title: String? = nil, _ text: String, _ buttons: [MeetingSendButton]
    ) -> MeetingSendLineContent {
      MeetingSendLineContent(
        title: title, text: text, systemImage: "exclamationmark.triangle", tone: .warning,
        buttons: buttons)
    }

    switch line {
    case .sending:
      let text =
        about.action == .remove
        ? String(
          localized: "Removing from \(app)…",
          comment: "Meeting page: the sent note is being removed. %@ is a notes app.")
        : sending(about.app)
      return MeetingSendLineContent(
        text: text, systemImage: "paperplane", tone: .accent, busy: true)
    case .saved:
      let text =
        about.place.isEmpty
        ? String(
          localized: "Saved to \(app)", comment: "Meeting page: the note was sent. %@ is the app.")
        : String(
          localized: "Saved to \(about.place) in \(app)",
          comment: "Meeting page: the note was sent. First %@ is the folder, second the app.")
      return MeetingSendLineContent(
        text: text, systemImage: "checkmark.circle.fill", tone: .success,
        // Undo removes the note. After an update that is not what the word says.
        buttons: about.action == .update
          ? [button(.open, about.app)]
          : [button(.open, about.app), button(.undo, about.app, .quiet)])
    case .changed:
      return MeetingSendLineContent(
        text: String(
          localized: "You changed this meeting after it was sent.",
          comment: "Meeting page: the meeting differs from the sent note."),
        systemImage: "pencil", tone: .accent, buttons: [button(.update, about.app)])
    case .conflict:
      return question(
        title: String(
          localized: "The note in \(app) has changes too.",
          comment: "Meeting page: the sent note was edited there. %@ is a notes app."),
        String(
          localized: "Replacing it removes those changes.",
          comment: "Meeting page: the second line of the question."),
        [button(.keepTheirs, about.app), button(.replaceTheirs, about.app, .destructive)])
    case .askRemove:
      let ask = String(
        localized: "You changed this note in \(app). Remove it anyway?",
        comment: "Meeting page: asks before removing an edited note. %@ is a notes app.")
      let buttons = [button(.remove, about.app, .destructive), button(.keepNote, about.app)]
      guard about.removesForGood else { return question(ask, buttons) }
      return question(
        title: ask,
        String(
          localized: "You cannot get it back.",
          comment:
            "Meeting page: under the question before removing an edited note, when the notes app has no trash for it."
        ), buttons)
    case .cannotSeeChanges:
      if about.action == .remove {
        return question(
          String(
            localized:
              "This removes the note from \(app), with any changes you made there.",
            comment: "Meeting page: asks before removing. %@ is a notes app."),
          [button(.remove, about.app, .destructive), button(.keepNote, about.app)])
      }
      return question(
        String(
          localized: "Update replaces the note in \(app), with any changes you made there.",
          comment: "Meeting page: asks before updating. %@ is a notes app."),
        [button(.replaceTheirs, about.app, .destructive), button(.keepTheirs, about.app)])
    case .waiting:
      return MeetingSendLineContent(
        text: about.action == .remove
          ? String(
            localized: "Waiting to remove this note from \(app).",
            comment:
              "Meeting page: the notes app cannot be reached now, and the note is removed when it can. %@ is a notes app."
          )
          : String(
            localized: "Waiting to send to \(app). It goes when \(app) can be reached.",
            comment: "Meeting page: the app cannot be reached now. Both %@ are the notes app."),
        systemImage: "clock", tone: .warning,
        buttons: [
          MeetingSendButton(
            action: .tryNow,
            label: String(localized: "Try now", comment: "Meeting page button: sends now.")),
          button(.cancel, about.app, .quiet),
        ])
    case .notByItself(let about, let client, let why):
      // A note for the vault itself has no folder to name.
      let target = client ?? (about.place.isEmpty ? app : about.place)
      return MeetingSendLineContent(
        text: String(
          localized: "Not sent to \(target) by itself: \(reason(why)).",
          comment:
            "Meeting page: an automatic note did not go. First %@ is a client or folder, then why."
        ),
        systemImage: "info.circle", tone: .accent)
    case .excerptsOnly:
      return MeetingSendLineContent(
        text: String(
          localized: "The AI could not write this summary, so we did not send it by itself.",
          comment: "Meeting page: the summary is only excerpts."),
        systemImage: "info.circle", tone: .accent)
    case .notSent(_, let failure):
      var content = problem(
        failure,
        title: String(
          localized: "This note was not sent.",
          comment: "Meeting page: the time for an automatic note is over."))
      content.tone = .warning
      return content
    case .unclear:
      var content = problem(.unclear)
      content.systemImage = "questionmark.circle"
      content.tone = .warning
      return content
    case .secondCopy:
      return question(
        String(
          localized: "Sending again may make a second copy.",
          comment: "Meeting page: asks before sending again."),
        [button(.confirmSendAgain, about.app), button(.cancel, about.app, .quiet)])
    case .noteGone:
      return problem(.noteMissing)
    case .folderGone:
      return problem(.folderMissing)
    case .vaultGone:
      return problem(.vaultMissing, title: notDone(about))
    case .signIn:
      return problem(.signInNeeded)
    case .signInUnreadable:
      return problem(.signInUnreadable)
    case .placeReadOnly:
      return problem(.placeReadOnly)
    case .blockedByAdmin:
      return problem(.blockedByAdmin)
    case .permissionRefused:
      return problem(.permissionRefused)
    case .noteLocked:
      return problem(.noteLocked)
    case .holdsPages:
      return problem(.holdsPages, title: notDone(about))
    case .otherWorkspace:
      return problem(.otherWorkspace, title: notDone(about))
    case .holdsFiles:
      return problem(.holdsFiles, title: notDone(about))
    case .tooLarge:
      return problem(.tooLarge)
    case .appChanged:
      return problem(.appChanged)
    case .typingNotSaved:
      return problem(.typingNotSaved)
    case .failed:
      return problem(.writeFailed, title: notDone(about))
    }
  }
}
