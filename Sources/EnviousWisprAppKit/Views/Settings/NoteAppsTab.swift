import EnviousWisprCore
import SwiftUI

/// The Note Apps tab (#5652): where meeting notes are sent, one row per app this build can send to.
struct NoteAppsTab: View {
  @Environment(NoteAppsModel.self) private var noteApps
  @State private var setup: NoteAppSetupModel?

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
    .sheet(item: $setup) { NoteAppSetupSheet(model: $0) }
  }

  /// The apps this build can send to.
  static let apps: [NoteApp] = NoteApp.allCases.filter { app in
    switch app {
    case .obsidian: true
    case .notion, .appleNotes: false
    }
  }

  @ViewBuilder
  private func row(_ app: NoteApp) -> some View {
    switch app {
    case .obsidian: obsidianRow
    case .notion, .appleNotes: EmptyView()
    }
  }

  private var obsidianRow: some View {
    let app = noteApps.setup[.obsidian]
    let isOn = app?.isOn == true
    return SettingsRow(
      map: .id(.meetingNoteAppObsidian), icon: "folder", help: NoteAppsCopy.obsidianHelp
    ) {
      HStack(spacing: 10) {
        if isOn {
          HStack(spacing: 4) {
            Image(systemName: "checkmark")
              .accessibilityHidden(true)
            Text("On", comment: "Note Apps tab: the app is set up and on.")
          }
          .font(.stHelper)
          .foregroundStyle(.stSuccess)
        }
        Button {
          Task {
            let model = await NoteAppSetupModel.open(noteApps: noteApps)
            // A second click on a slow disk.
            if setup == nil { setup = model }
          }
        } label: {
          EnviousButtonLabel(isOn ? NoteAppsCopy.change : NoteAppsCopy.setUp)
        }
        .settingsButton(isEnabled: noteApps.state != .readOnly)
        .accessibilityLabel(
          Text(isOn ? NoteAppsCopy.changeObsidian : NoteAppsCopy.setUpObsidian))
      }
    }
    .stateShortLine(app.flatMap(NoteAppsCopy.onLine))
  }
}

/// The tab's words.
enum NoteAppsCopy {
  static let obsidianName = "Obsidian"
  static let sendNotesTo = LocalizedStringResource(
    "Send notes to", comment: "Note Apps tab: heading above the notes apps.")
  static let obsidianShort = LocalizedStringResource(
    "Choose the vault for your notes.",
    comment: "Note Apps tab: the line under Obsidian before it is set up.")
  static let obsidianHelp = LocalizedStringResource(
    "A meeting note is a file in your Obsidian vault. A vault is the folder where Obsidian keeps your notes.",
    comment: "Note Apps tab: help for the Obsidian row.")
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

  /// The row's line when the app is on: the vault and what is sent. Nil: the usual line.
  static func onLine(_ app: NoteAppsSetup.AppSetup) -> String? {
    guard app.isOn, case .obsidian(let path, _, _) = app.meetings else { return nil }
    let vault = URL(filePath: path).lastPathComponent
    let parts = app.parts
    switch (parts.summary, parts.ownNotes, parts.transcript) {
    case (true, true, true):
      return String(
        localized: "\(vault) vault. Sends the summary, your notes and the full transcript.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (true, true, false):
      return String(
        localized: "\(vault) vault. Sends the summary and your notes.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (true, false, true):
      return String(
        localized: "\(vault) vault. Sends the summary and the full transcript.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (false, true, true):
      return String(
        localized: "\(vault) vault. Sends your notes and the full transcript.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (true, false, false):
      return String(
        localized: "\(vault) vault. Sends the summary.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (false, true, false):
      return String(
        localized: "\(vault) vault. Sends your notes.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (false, false, true):
      return String(
        localized: "\(vault) vault. Sends the full transcript.",
        comment: "Note Apps tab: the Obsidian row when on. The value is the vault's name.")
    case (false, false, false):
      return nil
    }
  }
}
