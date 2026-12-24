import EnviousWisprCore
import SwiftUI

/// The choices of the edit window of a client or of "Everyone else" (#5652). Nothing is saved
/// until Save, and nothing is removed until the user says yes.
@MainActor
@Observable
final class NoteAppClientEditModel: Identifiable {
  enum Subject: Equatable {
    case client(UUID)
    case everyoneElse
  }

  let subject: Subject
  var name: String
  /// Shown, not editable.
  let domains: [String]
  private(set) var app: NoteApp
  /// The folder or page that the user chose here.
  var chosen: NotePlace?
  var isConfirmingRemove = false
  private(set) var saveFailed = false

  /// The saved client as the window opened it. Nil for "Everyone else".
  @ObservationIgnored let client: NoteAppsSetup.ClientRule?
  /// The app that the window opened with.
  @ObservationIgnored private let ownApp: NoteApp
  @ObservationIgnored private let noteApps: NoteAppsModel

  init(subject: Subject, noteApps: NoteAppsModel) {
    self.subject = subject
    self.noteApps = noteApps
    let setup = noteApps.setup
    let first = setup.appsOn.first ?? .obsidian
    switch subject {
    case .client(let id):
      let client = setup.clients.first { $0.id == id }
      self.client = client
      name = client?.name ?? ""
      domains = client?.domains ?? []
      ownApp = client?.place.app ?? first
    case .everyoneElse:
      client = nil
      name = ""
      domains = []
      ownApp = setup.everyoneElse?.app ?? first
    }
    app = ownApp
  }

  /// What the app choice offers: the apps that are on, and the one the window opened with, so
  /// that a client can leave an app that is off. Empty: there is no choice to show.
  var apps: [NoteApp] {
    let on = noteApps.setup.appsOn
    let offered = NoteApp.allCases.filter { on.contains($0) || $0 == ownApp }
    return offered.count > 1 ? offered : []
  }

  /// The client's own folder in its own app, else the app's Meetings folder.
  var startPlace: NotePlace? {
    if let client, client.place.app == app { return client.place }
    return noteApps.setup[app]?.meetings
  }

  var place: NotePlace? { chosen ?? startPlace }

  func select(_ app: NoteApp) {
    self.app = app
    chosen = nil
    saveFailed = false
  }

  /// With one space between words, as the notes apps' `makePlace` names a folder. The send pop-up
  /// looks for the folder by this name.
  private var cleanName: String {
    name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  var canSave: Bool {
    guard noteApps.state != .readOnly, place != nil else { return false }
    return subject == .everyoneElse || !cleanName.isEmpty
  }

  /// False: nothing changed, and the window stays open.
  func save(place: NotePlace) -> Bool {
    guard canSave else { return false }
    let ok: Bool
    if var edited = client {
      edited.name = cleanName
      edited.place = place
      ok = noteApps.saveClient(edited)
    } else {
      ok = noteApps.saveEveryoneElse(app: place.app, meetings: place)
    }
    saveFailed = !ok
    return ok
  }

  /// Where later meetings of a removed client go by themselves. Nil: they wait for a click.
  var placeAfterRemoving: NotePlace? {
    let setup = noteApps.setup
    guard let app = setup.everyoneElse?.app, setup.appsOn.contains(app) else { return nil }
    return setup[app]?.meetings
  }

  /// The yes to "Remove Acme?".
  func remove() -> Bool {
    guard let client else { return false }
    let ok = noteApps.removeClient(client.id)
    saveFailed = !ok
    return ok
  }
}

/// Edits a client, or the Meetings folder of "Everyone else" (#5652).
struct NoteAppClientEditSheet: View {
  @Bindable var model: NoteAppClientEditModel
  @Environment(\.dismiss) private var dismiss
  @Environment(MeetingNoteSender.self) private var sender: MeetingNoteSender?

  @State private var list = MeetingSendPopover.FolderList.loading
  @State private var newName: String?
  @State private var problem: String?
  @State private var working = false
  @State private var saving: Task<Void, Never>?
  @FocusState private var nameFocused: Bool

  private var isClient: Bool { model.subject != .everyoneElse }

  private var place: NotePlace? { model.place.map(list.asListed) }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      header
      if isClient { clientFields }
      if !model.apps.isEmpty {
        BrandedSegmentedPicker(
          options: model.apps.map { (MeetingSendCopy.appName($0), nil, $0) },
          selection: Binding(
            get: { model.app },
            set: {
              // The picker assigns on every click, and a click on the current app must keep
              // the folder choice and the list.
              guard $0 != model.app else { return }
              model.select($0)
              list = .loading
              newName = nil
              problem = nil
            })
        )
        // Without its own element, the name would replace the names of the apps.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: MeetingSendCopy.appChoice))
        // The folder that is being made belongs to the app that is chosen now.
        .disabled(working)
      }
      if let place {
        NoteAppPlaceField(
          app: model.app, place: place, list: $list, chosen: $model.chosen, newName: $newName,
          problem: $problem, working: $working,
          makePlace: { await makePlace(named: $0, beside: $1) },
          failed: { show($0, making: true) })
      }
      if let problem { errorLine(problem) }
      if model.saveFailed { errorLine(NoteAppsCopy.saveFailed) }
      buttons
    }
    .padding(20)
    .frame(width: 440)
    .sunlitSheet()
    .task(id: model.app) {
      guard let start = model.startPlace else { return }
      let found = await places(near: start)
      guard !Task.isCancelled else { return }
      list = MeetingSendPopover.FolderList(found)
      if case .failure(let reason) = found { show(reason, making: false) }
    }
    .onDisappear { saving?.cancel() }
    .confirmationDialog(
      Text(verbatim: NoteAppClientEditCopy.removeTitle(model.client?.name ?? "")),
      isPresented: $model.isConfirmingRemove, titleVisibility: .visible
    ) {
      Button(String(localized: NoteAppClientEditCopy.removeClient), role: .destructive) {
        if model.remove() { dismiss() }
      }
      Button(MeetingSendCopy.cancel, role: .cancel) {}
    } message: {
      if let client = model.client {
        Text(
          verbatim: NoteAppClientEditCopy.removeMessage(
            client.name, client.place.app, next: model.placeAfterRemoving))
      }
    }
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline) {
      Text(isClient ? NoteAppClientEditCopy.title : NoteAppClientsCopy.everyoneElse)
        .font(.stRowTitle)
        .foregroundStyle(.stTextPrimary)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 8)
      Button {
        dismiss()
      } label: {
        EnviousCloseGlyph()
      }
      .buttonStyle(.plain)
      .keyboardShortcut(.cancelAction)
      .accessibilityLabel(Text(NoteAppClientEditCopy.close))
    }
  }

  @ViewBuilder
  private var clientFields: some View {
    VStack(alignment: .leading, spacing: 5) {
      label(NoteAppClientEditCopy.name)
      TextField(String(localized: NoteAppClientEditCopy.name), text: $model.name)
        .accessibilityLabel(Text(NoteAppClientEditCopy.name))
        .settingsFieldChrome(focused: $nameFocused)
        .focused($nameFocused)
    }
    VStack(alignment: .leading, spacing: 5) {
      label(NoteAppClientEditCopy.domains)
      Text(verbatim: model.domains.joined(separator: ", "))
        .font(.stBody)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func label(_ text: LocalizedStringResource) -> some View {
    Text(text)
      .font(.stRowLabel)
      .foregroundStyle(.stTextPrimary)
  }

  private func errorLine(_ text: String) -> some View {
    Text(verbatim: text)
      .font(.stHelper)
      .foregroundStyle(.stError)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var buttons: some View {
    HStack(spacing: 8) {
      if isClient {
        Button(role: .destructive) {
          model.isConfirmingRemove = true
        } label: {
          EnviousButtonLabel(NoteAppClientEditCopy.removeClient)
        }
        .settingsButton(isEnabled: !working)
      }
      Spacer()
      Button(action: save) {
        EnviousButtonLabel(NoteAppClientEditCopy.save)
      }
      // While a folder is being named, Return belongs to the name field.
      .settingsButton(
        .filled, isEnabled: canSave, shortcut: newName == nil ? .defaultAction : nil)
    }
  }

  private var canSave: Bool {
    model.canSave
      && MeetingSendPopover.canSend(place: model.place, list: list, working: working)
  }

  /// Makes the folder first when one is asked for, as the send pop-up does.
  private func save() {
    guard canSave, let place else { return }
    var isNew = false
    if case .found(let places) = list { isNew = MeetingSendPopover.isNew(place, among: places) }
    let folder = MeetingSendPopover.folderToMake(named: newName, place: place, isNew: isNew)
    working = true
    saving = Task {
      var target = place
      if let folder {
        switch await makePlace(named: folder, beside: place) {
        case .success(let made): target = made
        case .failure(let reason):
          show(reason, making: true)
          working = false
          return
        }
      }
      guard !Task.isCancelled else { return }
      if model.save(place: target) { dismiss() }
      working = false
    }
  }

  private func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    await sender?.places(near: place) ?? .failure(.writeFailed)
  }

  private func makePlace(
    named name: String, beside place: NotePlace
  ) async -> Result<NotePlace, NoteSendFailure> {
    await sender?.makePlace(named: name, beside: place) ?? .failure(.writeFailed)
  }

  private func show(_ reason: NoteSendFailure, making: Bool) {
    problem = MeetingSendCopy.placeWords(
      reason,
      .init(
        app: model.app, place: place?.displayName ?? "", action: .create,
        canChoosePlace: true),
      making: making)
  }
}

/// The edit window's words.
enum NoteAppClientEditCopy {
  static let title = LocalizedStringResource(
    "Edit client", comment: "Note Apps tab: title of a client's edit window.")
  static let name = LocalizedStringResource(
    "Name", comment: "Client edit window: the field with the client's name.")
  static let domains = LocalizedStringResource(
    "Email domains",
    comment: "Client edit window: heading above the client's email domains, such as acme.com.")
  static let removeClient = LocalizedStringResource(
    "Remove client", comment: "Client edit window: button that removes the client.")
  static let save = LocalizedStringResource(
    "Save", comment: "Client edit window: save the changes.")
  static let close = LocalizedStringResource(
    "Close", comment: "VoiceOver: the X that closes a client's edit window.")

  static func removeTitle(_ client: String) -> String {
    String(
      localized: "Remove \(client)?",
      comment: "Client edit window: asked before a client is removed. %@ is the client's name.")
  }

  static func removeMessage(_ client: String, _ app: NoteApp, next: NotePlace?) -> String {
    if let next {
      return String(
        localized:
          "Notes that you already sent stay in \(MeetingSendCopy.appName(app)). Future \(client) meetings go to \(MeetingSendPopover.name(of: next)) in \(MeetingSendCopy.appName(next.app)) by themselves.",
        comment:
          "Client edit window: under Remove Acme?, while Everyone else is sent automatically. A notes app, the client's name, then a folder and its notes app."
      )
    }
    return String(
      localized:
        "Notes that you already sent stay in \(MeetingSendCopy.appName(app)). Future \(client) meetings wait for your click.",
      comment:
        "Client edit window: under Remove Acme? First a notes app, then the client's name.")
  }
}
