import EnviousWisprCore
import SwiftUI

/// What one row of the Clients section says and allows (#5652).
struct NoteAppClientRowState: Equatable {
  let name: String
  let line: String
  let isOn: Bool
  let switchEnabled: Bool
  let editEnabled: Bool
  /// What VoiceOver says for the switch and for Edit.
  let switchName: String
  let editName: String

  static func client(
    _ client: NoteAppsSetup.ClientRule, setup: NoteAppsSetup, state: NoteAppsModel.State
  ) -> NoteAppClientRowState {
    let app = client.place.app
    let isAppOn = setup.appsOn.contains(app)
    let writable = state != .readOnly
    return NoteAppClientRowState(
      name: client.name,
      line: isAppOn
        ? NoteAppClientsCopy.clientLine(app, MeetingSendPopover.name(of: client.place))
        : NoteAppClientsCopy.appIsOff(app),
      isOn: client.automaticSince != nil,
      switchEnabled: writable && isAppOn,
      editEnabled: writable,
      switchName: NoteAppClientsCopy.sendAutomatically(client.name),
      editName: NoteAppClientsCopy.editClientName(client.name))
  }

  static func everyoneElse(
    setup: NoteAppsSetup, state: NoteAppsModel.State
  ) -> NoteAppClientRowState {
    let enabled = state != .readOnly && !setup.appsOn.isEmpty
    let line: String
    if let everyone = setup.everyoneElse {
      if setup.appsOn.contains(everyone.app), let meetings = setup[everyone.app]?.meetings {
        line = NoteAppClientsCopy.goesByItself(
          MeetingSendPopover.name(of: meetings), everyone.app)
      } else {
        line = NoteAppClientsCopy.appIsOff(everyone.app)
      }
    } else {
      line = String(localized: NoteAppClientsCopy.everyoneElseOff)
    }
    return NoteAppClientRowState(
      name: String(localized: NoteAppClientsCopy.everyoneElse), line: line,
      isOn: setup.everyoneElse != nil, switchEnabled: enabled, editEnabled: enabled,
      switchName: NoteAppClientsCopy.sendOthersAutomatically,
      editName: NoteAppClientsCopy.editEveryoneElse)
  }
}

/// What turning the "Everyone else" switch on does.
enum NoteAppEveryoneElseSwitch: Equatable {
  case nothing
  case turnOn(NoteApp)
  /// Two or more apps are on, so the user says which one.
  case ask([NoteApp])

  static func turningOn(appsOn: [NoteApp]) -> NoteAppEveryoneElseSwitch {
    switch appsOn.count {
    case 0: .nothing
    case 1: .turnOn(appsOn[0])
    default: .ask(appsOn)
    }
  }

  /// Makes the vault's Meetings folder when it is not there, or the first note would have no
  /// place. Nil: the switch is on. Else why it stays off.
  @MainActor
  static func turnOn(
    _ app: NoteApp, in noteApps: NoteAppsModel, sender: (any MeetingSendPlacing)?
  ) async -> String? {
    if let meetings = noteApps.setup[app]?.meetings,
      let folder = MeetingSendPopover.folderToMake(named: nil, place: meetings, isNew: true)
    {
      let made = await sender?.makePlace(named: folder, beside: meetings) ?? .failure(.writeFailed)
      if case .failure(let reason) = made {
        return MeetingSendCopy.placeWords(
          reason,
          .init(app: app, place: meetings.displayName, action: .create, canChoosePlace: true),
          making: true)
      }
    }
    return noteApps.turnOnEveryoneElse(app: app) ? nil : NoteAppsCopy.saveFailed
  }
}

/// The Clients section of the Note Apps tab (#5652): one row per client and "Everyone else".
struct NoteAppClientsSection: View {
  @Environment(NoteAppsModel.self) private var noteApps
  @Environment(MeetingNoteSender.self) private var sender: MeetingNoteSender?
  @State private var editing: NoteAppClientEditModel?
  @State private var asking: [NoteApp] = []
  /// Why a switch stays where it was.
  @State private var problem: String?
  @State private var isTurningOn = false

  /// By name, as the user reads them.
  static func sorted(
    _ clients: [NoteAppsSetup.ClientRule]
  ) -> [NoteAppsSetup.ClientRule] {
    clients.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  var body: some View {
    let setup = noteApps.setup
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .firstTextBaseline) {
        BrandedSectionHeader(title: String(localized: NoteAppClientsCopy.clients))
        Spacer(minLength: 8)
        Text(NoteAppClientsCopy.sendAutomaticallyHeading)
          .font(.stHelper)
          .foregroundStyle(.stTextSecondary)
          .padding(.trailing, 4)
          .padding(.bottom, 6)
      }
      BrandedSection {
        if setup.clients.isEmpty {
          BrandedRow { emptyRow }
        }
        ForEach(Self.sorted(setup.clients)) { client in
          BrandedRow { clientRow(client) }
        }
        BrandedRow(showDivider: false) { everyoneElseRow }
      }
      if let problem {
        InsetNotice(
          verbatim: problem, systemImage: "exclamationmark.triangle", tint: .stError
        ) { EmptyView() }
        .padding(.top, 8)
      }
    }
    .sheet(item: $editing) { NoteAppClientEditSheet(model: $0) }
    .confirmationDialog(
      Text(NoteAppClientsCopy.whichApp), isPresented: isAsking, titleVisibility: .visible
    ) {
      ForEach(asking, id: \.self) { app in
        Button(MeetingSendCopy.appName(app)) { turnOnEveryoneElse(app) }
      }
      Button(MeetingSendCopy.cancel, role: .cancel) {}
    }
  }

  private func turnOnEveryoneElse(_ app: NoteApp) {
    guard !isTurningOn else { return }
    isTurningOn = true
    Task {
      problem = await NoteAppEveryoneElseSwitch.turnOn(app, in: noteApps, sender: sender)
      isTurningOn = false
    }
  }

  private func say(ifNotSaved isSaved: Bool) {
    problem = isSaved ? nil : NoteAppsCopy.saveFailed
  }

  private var isAsking: Binding<Bool> {
    Binding(get: { !asking.isEmpty }, set: { if !$0 { asking = [] } })
  }

  private var emptyRow: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(NoteAppClientsCopy.noClients)
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
      Text(NoteAppClientsCopy.noClientsLine)
        .font(.stRowHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  /// A client is the user's own data, so its row has no Settings Map identity.
  private func clientRow(_ client: NoteAppsSetup.ClientRule) -> some View {
    let row = NoteAppClientRowState.client(client, setup: noteApps.setup, state: noteApps.state)
    return HStack(spacing: 11) {
      SettingsRowIcon(systemName: "building.2")
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: row.name)
          .font(.stRowLabel)
          .foregroundStyle(.stTextPrimary)
          .fixedSize(horizontal: false, vertical: true)
        Text(verbatim: row.line)
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      editButton(row) {
        editing = NoteAppClientEditModel(subject: .client(client.id), noteApps: noteApps)
      }
      automaticSwitch(row) { say(ifNotSaved: noteApps.setAutomatic($0, client: client.id)) }
    }
  }

  private var everyoneElseRow: some View {
    let row = NoteAppClientRowState.everyoneElse(setup: noteApps.setup, state: noteApps.state)
    return SettingsRow(
      map: .id(.meetingSendEveryoneElse), icon: "person.2",
      help: NoteAppClientsCopy.everyoneElseHelp
    ) {
      HStack(spacing: 10) {
        // The switch is the row's search arrival, not Edit.
        editButton(row) {
          editing = NoteAppClientEditModel(subject: .everyoneElse, noteApps: noteApps)
        }
        .settingsArrivalWithoutInheritedPlace()
        automaticSwitch(row) { isOn in
          guard isOn else {
            return say(ifNotSaved: noteApps.turnOffEveryoneElse())
          }
          switch NoteAppEveryoneElseSwitch.turningOn(appsOn: noteApps.setup.appsOn) {
          case .nothing: break
          case .turnOn(let app): turnOnEveryoneElse(app)
          case .ask(let apps): asking = apps
          }
        }
      }
    }
    .stateShortLine(row.line)
  }

  private func editButton(
    _ row: NoteAppClientRowState, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      EnviousButtonLabel(NoteAppClientsCopy.edit)
    }
    .settingsButton(.quiet, isEnabled: row.editEnabled)
    .accessibilityLabel(Text(verbatim: row.editName))
  }

  private func automaticSwitch(
    _ row: NoteAppClientRowState, set: @escaping @MainActor (Bool) -> Void
  ) -> some View {
    Toggle("", isOn: Binding(get: { row.isOn }, set: { set($0) }))
      .labelsHidden()
      .toggleStyle(BrandedToggleStyle(arrivalFocusEnabled: row.switchEnabled))
      .fixedSize()
      .disabled(!row.switchEnabled)
      .accessibilityLabel(Text(verbatim: row.switchName))
  }
}

/// The Clients section's words and its edit window's.
enum NoteAppClientsCopy {
  static let clients = LocalizedStringResource(
    "Clients", comment: "Note Apps tab: heading above the list of clients.")
  static let sendAutomaticallyHeading = LocalizedStringResource(
    "Send automatically",
    comment: "Note Apps tab: beside the Clients heading, above the switches.")
  static let noClients = LocalizedStringResource(
    "No clients yet", comment: "Note Apps tab: the Clients list is empty.")
  static let noClientsLine = LocalizedStringResource(
    "A client appears here after you choose to send its future meetings.",
    comment: "Note Apps tab: the line under No clients yet.")
  static let everyoneElse = LocalizedStringResource(
    "Everyone else",
    comment: "Note Apps tab: the row, and its edit window, for meetings with no client.")
  static let everyoneElseOff = LocalizedStringResource(
    "Goes to the Meetings folder when you click Send.",
    comment: "Note Apps tab: the Everyone else row while its switch is off.")
  static let everyoneElseHelp = LocalizedStringResource(
    "With the switch on, meetings with no client go to your Meetings folder by themselves. Interviews, and clients whose switch is off, still wait for your click.",
    comment: "Note Apps tab: help for the Everyone else row.")
  static let edit = LocalizedStringResource(
    "Edit", comment: "Note Apps tab: button that edits a client or Everyone else.")
  static let whichApp = LocalizedStringResource(
    "Which app gets these notes?",
    comment: "Note Apps tab: asked when Everyone else is turned on and several apps are on.")

  static var editEveryoneElse: String {
    String(
      localized: "Edit everyone else",
      comment: "VoiceOver: the Edit button of the Everyone else row.")
  }

  static var sendOthersAutomatically: String {
    String(
      localized: "Send all other notes automatically",
      comment: "VoiceOver: the switch of the Everyone else row.")
  }

  static func sendAutomatically(_ client: String) -> String {
    String(
      localized: "Send \(client) notes automatically",
      comment: "VoiceOver: a client's switch. %@ is the client's name.")
  }

  static func editClientName(_ client: String) -> String {
    String(
      localized: "Edit \(client)",
      comment: "VoiceOver: a client's Edit button. %@ is the client's name.")
  }

  static func clientLine(_ app: NoteApp, _ folder: String) -> String {
    String(
      localized: "\(MeetingSendCopy.appName(app)), \(folder)",
      comment: "Note Apps tab: a client's row. First a notes app, then its folder or page.")
  }

  static func appIsOff(_ app: NoteApp) -> String {
    String(
      localized: "\(MeetingSendCopy.appName(app)) is off, so these notes are not sent.",
      comment: "Note Apps tab: a row whose notes app is off. %@ is a notes app.")
  }

  static func goesByItself(_ folder: String, _ app: NoteApp) -> String {
    String(
      localized: "Goes to \(folder) in \(MeetingSendCopy.appName(app)) by itself.",
      comment:
        "Note Apps tab: the Everyone else row while its switch is on. First the folder, then the notes app."
    )
  }
}
