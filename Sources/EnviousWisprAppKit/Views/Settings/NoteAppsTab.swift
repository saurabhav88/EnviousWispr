import EnviousWisprCore
import EnviousWisprNoteApps
import SwiftUI

/// The Note Apps tab (#5652): where meeting notes are sent, one row per app this build can send to.
struct NoteAppsTab: View {
  @Environment(NoteAppsModel.self) private var noteApps
  @Environment(\.appleNotesSetupEvents) private var appleNotesEvents
  @Environment(\.notionAccess) private var notion
  @State private var setup: Setup?
  /// Nil until it is known.
  @State private var notionStatus: NotionSessionStatus?

  /// The setup window that is open.
  private enum Setup: Identifiable {
    case obsidian(NoteAppSetupModel)
    case notion(NotionSetupModel)
    case appleNotes(AppleNotesSetupModel)

    var id: ObjectIdentifier {
      switch self {
      case .obsidian(let model): ObjectIdentifier(model)
      case .notion(let model): ObjectIdentifier(model)
      case .appleNotes(let model): ObjectIdentifier(model)
      }
    }
  }

  var body: some View {
    SettingsContentView {
      VStack(alignment: .leading, spacing: 16) {
        if let notice = NoteAppsCopy.stateNotice(noteApps.state) {
          InsetNotice(verbatim: notice, systemImage: "exclamationmark.triangle", tint: .stWarning) {
            EmptyView()
          }
        }
        BrandedSection(header: NoteAppsCopy.sendNotesTo) {
          ForEach(Self.apps, id: \.self) { app in
            BrandedRow(showDivider: app != Self.apps.last) { row(app) }
          }
        }
        NoteAppClientsSection()
        Text(NoteAppsCopy.privacy)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 4)
      }
    }
    // On the tab, not on a row, so the sheet's controls do not take the row's search place.
    .sheet(
      item: $setup,
      // The window can find out that the Notion sign-in has ended.
      onDismiss: { Task { await readNotionStatus() } }
    ) { setup in
      switch setup {
      case .obsidian(let model): NoteAppSetupSheet(model: model)
      case .notion(let model): NotionSetupSheet(model: model)
      case .appleNotes(let model): AppleNotesSetupSheet(model: model)
      }
    }
    .task(id: notion?.signIn.phase) { await readNotionStatus() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in
      Task { await readNotionStatus() }
    }
  }

  /// The apps this build can send to.
  static let apps = NoteApp.allCases

  @ViewBuilder
  private func row(_ app: NoteApp) -> some View {
    switch app {
    case .obsidian: obsidianRow
    case .notion: notionRow
    case .appleNotes: appleNotesRow
    }
  }

  private var obsidianRow: some View {
    let app = noteApps.setup[.obsidian]
    return SettingsRow(
      map: .id(.meetingNoteAppObsidian), icon: "folder", help: NoteAppsCopy.obsidianHelp
    ) {
      control(
        isOn: app?.isOn == true, setUpName: NoteAppsCopy.setUpObsidian,
        changeName: NoteAppsCopy.changeObsidian
      ) {
        Task {
          let model = await NoteAppSetupModel.open(noteApps: noteApps)
          // Another click on a slow disk.
          if setup == nil { setup = .obsidian(model) }
        }
      }
    }
    .stateShortLine(app.flatMap(NoteAppsCopy.onLine))
  }

  private var notionRow: some View {
    let app = noteApps.setup[.notion]
    let row = NotionRowState(app: app, status: notionStatus, now: Date())
    return SettingsRow(
      map: .id(.meetingNoteAppNotion), icon: "doc.text", help: NoteAppsCopy.notionHelp
    ) {
      HStack(spacing: 10) {
        control(
          isOn: app?.isOn == true, showsOn: row.showsOn, setUpName: NoteAppsCopy.setUpNotion,
          changeName: NoteAppsCopy.changeNotion
        ) { openNotion(signsIn: false) }
        if row.hasSignIn {
          Button {
            openNotion(signsIn: true)
          } label: {
            EnviousButtonLabel(NoteAppsCopy.signIn)
          }
          .settingsButton(isEnabled: noteApps.state != .readOnly)
          .accessibilityLabel(Text(NoteAppsCopy.signInToNotion))
        }
      }
    }
    .stateShortLine(row.line)
  }

  /// `signsIn`: the browser opens at once, and the window shows the wait for it.
  private func openNotion(signsIn: Bool) {
    guard let notion else { return }
    Task {
      let model = await NotionSetupModel.open(noteApps: noteApps, access: notion, signsIn: signsIn)
      // Another click meanwhile.
      if setup == nil { setup = .notion(model) }
    }
  }

  private func readNotionStatus() async {
    guard let notion else { return }
    notionStatus = await notion.status()
  }

  private var appleNotesRow: some View {
    let app = noteApps.setup[.appleNotes]
    return SettingsRow(
      map: .id(.meetingNoteAppAppleNotes), icon: "note.text", help: NoteAppsCopy.appleNotesHelp
    ) {
      control(
        isOn: app?.isOn == true, setUpName: NoteAppsCopy.setUpAppleNotes,
        changeName: NoteAppsCopy.changeAppleNotes
      ) {
        guard let appleNotesEvents else { return }
        setup = .appleNotes(AppleNotesSetupModel(noteApps: noteApps, events: appleNotesEvents))
      }
    }
    .stateShortLine(app.flatMap(NoteAppsCopy.onLine))
  }

  /// "On", and the button that opens the app's setup. The two names are for VoiceOver.
  private func control(
    isOn: Bool, showsOn: Bool = true, setUpName: LocalizedStringResource,
    changeName: LocalizedStringResource, open: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 10) {
      if isOn, showsOn {
        HStack(spacing: 4) {
          Image(systemName: "checkmark")
            .accessibilityHidden(true)
          Text("On", comment: "Note Apps tab: the app is set up and on.")
        }
        .font(.stHelper)
        .foregroundStyle(.stSuccess)
      }
      Button(action: open) {
        EnviousButtonLabel(isOn ? NoteAppsCopy.change : NoteAppsCopy.setUp)
      }
      .settingsButton(isEnabled: noteApps.state != .readOnly)
      .accessibilityLabel(Text(isOn ? changeName : setUpName))
    }
  }
}

/// The Notion row's line and buttons (#5652). An app that is on needs a sign-in that still works.
struct NotionRowState: Equatable {
  /// Nil: the usual line.
  let line: String?
  /// False: it is on, but nothing can be sent before a new sign-in.
  var showsOn = true
  var hasSignIn = false

  init(
    app: NoteAppsSetup.AppSetup?, status: NotionSessionStatus?, now: Date,
    locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent
  ) {
    guard let app, app.isOn else {
      line = nil
      return
    }
    let about = NotionSetupModel.about(place: "")
    switch status {
    case .ended, .signedOut:
      line = MeetingSendCopy.words(.signInNeeded, about)
      showsOn = false
      hasSignIn = true
    case .unreadable:
      line = MeetingSendCopy.words(.signInUnreadable, about)
    case .signedIn(_, let since) where NotionSession.asksAgainSoon(since: since, now: now):
      line = NoteAppsCopy.signInAgain(
        by: NotionSession.signInEnds(since: since), locale: locale, timeZone: timeZone)
      hasSignIn = true
    case .signedIn, nil:
      line = NoteAppsCopy.onLine(app)
    }
  }
}

/// The tab's words.
enum NoteAppsCopy {
  static let obsidianName = "Obsidian"
  static let notionName = "Notion"
  static let sendNotesTo = LocalizedStringResource(
    "Send notes to", comment: "Note Apps tab: heading above the notes apps.")
  static let obsidianShort = LocalizedStringResource(
    "Choose the vault for your notes.",
    comment: "Note Apps tab: the line under Obsidian before it is set up.")
  static let obsidianHelp = LocalizedStringResource(
    "A meeting note is a file in your Obsidian vault. A vault is the folder where Obsidian keeps your notes.",
    comment: "Note Apps tab: help for the Obsidian row.")
  static let notionShort = LocalizedStringResource(
    "Sign in with your Notion account.",
    comment: "Note Apps tab: the line under Notion before it is set up.")
  static let notionHelp = LocalizedStringResource(
    "A meeting note is a page in your Notion, under the page that you choose.",
    comment: "Note Apps tab: help for the Notion row.")
  static let appleNotesName = LocalizedStringResource(
    "Apple Notes", comment: "Name of the Apple Notes app, in send texts.")
  static let appleNotesShort = LocalizedStringResource(
    "Your Mac asks for permission once.",
    comment: "Note Apps tab: the line under Apple Notes before it is set up.")
  static let appleNotesHelp = LocalizedStringResource(
    "A meeting note is a new note in the Notes app on this Mac, in the folder that you choose.",
    comment: "Note Apps tab: help for the Apple Notes row.")
  static let privacy = LocalizedStringResource(
    "Notes go straight from this Mac to the app you choose. Envious Labs never receives them.",
    comment: "Note Apps tab: the last line.")
  static var saveFailed: String {
    String(
      localized: "Your choice could not be saved. Try again.",
      comment: "Note app setup: the settings file could not be written.")
  }
  static let setUp = LocalizedStringResource(
    "noteApps.setUp", defaultValue: "Set up",
    comment: "Note Apps tab: button that opens an app's setup.")
  static let change = LocalizedStringResource(
    "Change", comment: "Note Apps tab: button that changes an app's setup.")
  static let setUpObsidian = LocalizedStringResource(
    "Set up Obsidian", comment: "Note app setup: the title of the Obsidian setup window.")
  static let changeObsidian = LocalizedStringResource(
    "Change Obsidian", comment: "VoiceOver: the button that changes the Obsidian setup.")
  static let setUpNotion = LocalizedStringResource(
    "Set up Notion", comment: "Note app setup: the title of the Notion setup window.")
  static let changeNotion = LocalizedStringResource(
    "Change Notion", comment: "VoiceOver: the button that changes the Notion setup.")
  static let signIn = LocalizedStringResource(
    "Sign in", comment: "Note Apps tab, Notion row: button that signs in to Notion again.")
  static let signInToNotion = LocalizedStringResource(
    "Sign in to Notion", comment: "VoiceOver: the Sign in button of the Notion row.")
  static let setUpAppleNotes = LocalizedStringResource(
    "Set up Apple Notes", comment: "Note app setup: the title of the Apple Notes setup window.")
  static let changeAppleNotes = LocalizedStringResource(
    "Change Apple Notes", comment: "VoiceOver: the button that changes the Apple Notes setup.")

  /// One plain sentence when the saved settings cannot be used as they are.
  static func stateNotice(_ state: NoteAppsModel.State) -> String? {
    switch state {
    case .ready: nil
    case .needsSetupAgain:
      String(
        localized: "Your note app settings could not be read. Set up your apps again.",
        comment: "Note Apps tab: the settings file was damaged.")
    case .readOnly:
      String(
        localized:
          "A newer version of EnviousWispr saved these settings, so you cannot change them here.",
        comment: "Note Apps tab: the settings file is from a newer version.")
    }
  }

  /// The Notion row's line in the last two weeks of a sign-in.
  static func signInAgain(by end: Date, locale: Locale, timeZone: TimeZone) -> String {
    let day = Date.FormatStyle(locale: locale, timeZone: timeZone).day().month(.wide)
    return String(
      localized: "Sign in again by \(end.formatted(day)).",
      comment:
        "Note Apps tab: the Notion row when the sign-in ends soon. The value is a day and a month, such as 12 March."
    )
  }

  /// The row's line when the app is on: where notes go, then what is sent. Nil: the usual line.
  static func onLine(_ app: NoteAppsSetup.AppSetup) -> String? {
    guard app.isOn, let place = placeSentence(app.meetings), let sends = sendsSentence(app.parts)
    else { return nil }
    return "\(place) \(sends)"
  }

  private static func placeSentence(_ place: NotePlace) -> String? {
    switch place {
    case .obsidian(let path, _, _):
      return String(
        localized: "\(URL(filePath: path).lastPathComponent) vault.",
        comment:
          "Note Apps tab: the Obsidian row when on, first sentence. The value is the vault's name.")
    case .appleNotes(_, _, let name, _):
      return String(
        localized: "\(name) folder.",
        comment:
          "Note Apps tab: the Apple Notes row when on, first sentence. The value is the folder's name."
      )
    case .notion(_, let name, _):
      return String(
        localized: "\(name) page.",
        comment:
          "Note Apps tab: the Notion row when on, first sentence. The value is the page's name.")
    }
  }

  private static func sendsSentence(_ parts: NoteParts) -> String? {
    switch (parts.summary, parts.ownNotes, parts.transcript) {
    case (true, true, true):
      String(
        localized: "Sends the summary, your notes and the full transcript.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (true, true, false):
      String(
        localized: "Sends the summary and your notes.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (true, false, true):
      String(
        localized: "Sends the summary and the full transcript.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (false, true, true):
      String(
        localized: "Sends your notes and the full transcript.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (true, false, false):
      String(
        localized: "Sends the summary.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (false, true, false):
      String(
        localized: "Sends your notes.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (false, false, true):
      String(
        localized: "Sends the full transcript.",
        comment: "Note Apps tab: the row of an app that is on, second sentence.")
    case (false, false, false):
      nil
    }
  }
}
