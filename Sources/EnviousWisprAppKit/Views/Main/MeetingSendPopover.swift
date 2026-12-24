import EnviousWisprCore
import SwiftUI

/// The small pop-up that sends a meeting's note, or picks another folder for one (#5652).
/// Closing it changes nothing.
struct MeetingSendPopover: View {
  let popUp: MeetingSendPopUp
  let sender: MeetingNoteSender
  let noteApps: NoteAppsModel
  let close: () -> Void

  @State private var picked: NoteApp?
  /// The folder or page that the user chose here.
  @State private var chosen: NotePlace?
  @State private var list = FolderList.loading
  @State private var newName: String?
  @State private var problem: String?
  @State private var working = false
  @State private var sending: Task<Void, Never>?
  @FocusState private var nameFocused: Bool

  private var apps: [NoteApp] {
    switch popUp.mode {
    case .send(let apps): apps
    case .choosePlace(let app): [app]
    }
  }

  private var app: NoteApp? { picked ?? apps.first }

  private var startPlace: NotePlace? {
    guard let app else { return nil }
    switch popUp.mode {
    case .send: return noteApps.setup[app]?.meetings
    case .choosePlace: return sender.place(of: popUp.meetingID, app)
    }
  }

  private var place: NotePlace? { chosen ?? startPlace }

  private var places: [NotePlace]? {
    if case .found(let places) = list { places } else { nil }
  }

  private var isNewFolder: Bool {
    guard let place, let places else { return false }
    return Self.isNew(place, among: places)
  }

  /// The folder or page is not there yet.
  static func isNew(_ place: NotePlace, among places: [NotePlace]) -> Bool {
    guard case .obsidian(_, _, let folder) = place else { return !places.contains(place) }
    return !folder.isEmpty
      && !places.contains { $0.displayName.caseInsensitiveCompare(folder) == .orderedSame }
  }

  /// What we know of the folders beside the start place.
  enum FolderList: Equatable {
    case loading
    case found([NotePlace])
    case failed

    init(_ answer: Result<[NotePlace], NoteSendFailure>) {
      self =
        switch answer {
        case .success(let places): .found(places)
        case .failure: .failed
        }
    }
  }

  /// Send waits for the folder list: without it we cannot tell that a folder must be made first.
  /// A list that failed does not block Send: the sender then records why and the page offers the
  /// fix, such as Choose vault.
  static func canSend(place: NotePlace?, list: FolderList, working: Bool) -> Bool {
    place != nil && list != .loading && !working
  }

  /// `made` can be a folder that was there already; the list holds each one once.
  static func adding(_ made: NotePlace, to places: [NotePlace]) -> [NotePlace] {
    places.contains(made) ? places : places + [made]
  }

  /// The folder that must be made before the note can go: the one that is being named, else a
  /// place that is not there yet.
  static func folderToMake(named typed: String?, place: NotePlace, isNew: Bool) -> String? {
    let typed = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !typed.isEmpty { return typed }
    guard isNew, case .obsidian(_, _, let folder) = place else { return nil }
    return folder.split(separator: "/").last.map(String.init)
  }

  /// Makes the folder first when one is asked for, then hands the note over. Returns why the
  /// folder could not be made; then, and when the pop-up closed meanwhile, nothing is sent.
  static func confirm(
    _ popUp: MeetingSendPopUp, app: NoteApp, place: NotePlace, parts: NoteParts?,
    making folder: String?, sender: some MeetingSendPlacing
  ) async -> NoteSendFailure? {
    var target = place
    if let folder {
      switch await sender.makePlace(named: folder, beside: place) {
      case .success(let made): target = made
      case .failure(let reason): return reason
      }
      guard !Task.isCancelled else { return nil }
    }
    switch popUp.mode {
    case .send:
      if let parts { sender.send(popUp.meetingID, app: app, place: target, parts: parts) }
    case .choosePlace:
      sender.chooseAnotherPlace(popUp.meetingID, target)
    }
    return nil
  }

  /// A vault's root has no folder name; it is shown with the vault's name.
  static func name(of place: NotePlace) -> String {
    if case .obsidian(let path, _, let folder) = place, folder.isEmpty {
      return URL(filePath: path).lastPathComponent
    }
    return place.displayName
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(verbatim: title)
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
        if case .send = popUp.mode {
          Text(verbatim: MeetingSendCopy.popUpUnknownClient)
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      if apps.count > 1 {
        BrandedSegmentedPicker(
          options: apps.map { (MeetingSendCopy.appName($0), nil, $0) },
          selection: Binding(
            get: { app ?? .obsidian },
            set: {
              picked = $0
              chosen = nil
              list = .loading
              newName = nil
              problem = nil
            })
        )
        .accessibilityLabel(Text(verbatim: MeetingSendCopy.appChoice))
      }
      if let app, let place { placeRow(app, place) }
      if newName != nil { newFolderRow }
      if let problem {
        Text(verbatim: problem)
          .font(.stHelper)
          .foregroundStyle(.stError)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: DesignSpacing.md) {
        Spacer(minLength: 0)
        Button(action: close) {
          EnviousButtonLabel(verbatim: MeetingSendCopy.cancel)
        }
        .settingsButton(.quiet, isEnabled: true, shortcut: .cancelAction)
        Button(action: confirm) {
          EnviousButtonLabel(verbatim: MeetingSendCopy.send)
        }
        // While a folder is being named, Return belongs to the name field.
        .settingsButton(
          .filled, isEnabled: canSend, shortcut: newName == nil ? .defaultAction : nil
        )
        .disabled(!canSend)
      }
    }
    .padding(DesignSpacing.xxl)
    .frame(width: 320)
    .task(id: app) {
      guard let start = startPlace else { return }
      let found = await sender.places(near: start)
      guard !Task.isCancelled else { return }
      list = FolderList(found)
      if case .failure(let reason) = found { show(reason, making: false) }
    }
    .onDisappear { sending?.cancel() }
  }

  private var title: String {
    if case .choosePlace(let app) = popUp.mode {
      return app == .notion ? MeetingSendCopy.choosePageTitle : MeetingSendCopy.chooseFolderTitle
    }
    return MeetingSendCopy.popUpTitle(apps)
  }

  private var canSend: Bool {
    Self.canSend(place: place, list: list, working: working)
  }

  private func placeRow(_ app: NoteApp, _ place: NotePlace) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      Text(verbatim: MeetingSendCopy.placeLabel(app))
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
      HStack(spacing: DesignSpacing.md) {
        Image(systemName: "folder")
          .foregroundStyle(.stAccent)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 0) {
          Text(verbatim: Self.name(of: place))
            .font(.stBody)
            .foregroundStyle(.stTextPrimary)
            .fixedSize(horizontal: false, vertical: true)
          if isNewFolder {
            Text(verbatim: MeetingSendCopy.newFolderTag)
              .font(.stHelper)
              .foregroundStyle(.stTextSecondary)
          }
        }
        Spacer(minLength: 0)
        changeMenu(place)
      }
      .padding(DesignSpacing.md)
      .background(Color.stInputBg, in: RoundedRectangle(cornerRadius: DesignRadius.md))
      .overlay(
        RoundedRectangle(cornerRadius: DesignRadius.md)
          .strokeBorder(Color.stInputBorder, lineWidth: 1))
    }
  }

  /// The Mac's own menu under a button, drawn as `SettingsMenuPicker` draws its button.
  private func changeMenu(_ place: NotePlace) -> some View {
    Menu {
      Picker(
        selection: Binding(
          get: { place },
          set: {
            chosen = $0
            problem = nil
          })
      ) {
        ForEach(places ?? [], id: \.self) { Text(verbatim: Self.name(of: $0)).tag($0) }
      } label: {
        Text(verbatim: MeetingSendCopy.change)
      }
      .pickerStyle(.inline)
      .labelsHidden()
      Divider()
      Button(MeetingSendCopy.newFolderItem) {
        newName = ""
        problem = nil
        nameFocused = true
      }
    } label: {
      EnviousButtonLabel(verbatim: MeetingSendCopy.change)
        .modifier(
          EnviousButtonFace(
            emphasis: .quiet, shape: .roundedRect, size: .regular, paintsEnabled: true))
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .fixedSize()
  }

  private var newFolderRow: some View {
    HStack(spacing: DesignSpacing.md) {
      TextField(
        MeetingSendCopy.newFolderName,
        text: Binding(get: { newName ?? "" }, set: { newName = $0 })
      )
      .settingsFieldChrome(focused: $nameFocused)
      .focused($nameFocused)
      .onSubmit(createFolder)
      Button(action: createFolder) {
        EnviousButtonLabel(verbatim: MeetingSendCopy.createFolderButton)
      }
      .settingsButton(.outlined, isEnabled: canCreate)
      .disabled(!canCreate)
    }
  }

  private var canCreate: Bool {
    !working && !(newName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func createFolder() {
    guard canCreate, let name = newName, let place else { return }
    working = true
    Task {
      switch await sender.makePlace(named: name, beside: place) {
      case .success(let made):
        chosen = made
        if let places { list = .found(Self.adding(made, to: places)) }
        newName = nil
        problem = nil
      case .failure(let reason): show(reason, making: true)
      }
      working = false
    }
  }

  private func confirm() {
    guard canSend, let app, let place else { return }
    let parts = noteApps.setup[app]?.parts
    let folder = Self.folderToMake(named: newName, place: place, isNew: isNewFolder)
    working = true
    sending = Task {
      let reason = await Self.confirm(
        popUp, app: app, place: place, parts: parts, making: folder, sender: sender)
      guard !Task.isCancelled else { return }
      if let reason {
        show(reason, making: true)
        working = false
      } else {
        close()
      }
    }
  }

  private func show(_ reason: NoteSendFailure, making: Bool) {
    guard let app else { return }
    problem = MeetingSendCopy.placeWords(
      reason,
      .init(app: app, place: place?.displayName ?? "", action: .create, canChoosePlace: true),
      making: making)
  }
}

/// What the pop-up asks of `MeetingNoteSender`.
@MainActor
protocol MeetingSendPlacing {
  func makePlace(named name: String, beside place: NotePlace) async
    -> Result<NotePlace, NoteSendFailure>
  func send(_ meetingID: UUID, app: NoteApp, place: NotePlace, parts: NoteParts)
  func chooseAnotherPlace(_ meetingID: UUID, _ place: NotePlace)
}

extension MeetingNoteSender: MeetingSendPlacing {}
