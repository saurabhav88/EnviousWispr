import EnviousWisprCore
import SwiftUI

/// The small pop-up that sends a meeting's note, or picks another folder for one (#5652).
/// Closing it without Send changes nothing.
struct MeetingSendPopover: View {
  let popUp: MeetingSendPopUp
  let sender: MeetingNoteSender
  let noteApps: NoteAppsModel
  /// Read while the view is drawn, because the answer can change while the pop-up is open.
  let suggestion: @MainActor () -> MeetingSendSuggestion
  let close: () -> Void

  @State private var picked: NoteApp?
  /// The folder or page that the user chose here.
  @State private var chosen: NotePlace?
  @State private var lists: [NoteApp: FolderList] = [:]
  @State private var newName: String?
  /// The domains of the client that the box was ticked for. Another client starts without a tick.
  @State private var tickedFor: [String]?
  @State private var problem: String?
  @State private var working = false
  @State private var sending: Task<Void, Never>?

  private var apps: [NoteApp] {
    switch popUp.mode {
    case .send(let apps): apps
    case .choosePlace(let app): [app]
    }
  }

  private var app: NoteApp? {
    if let app = picked ?? chosen?.app { return app }
    switch popUp.mode {
    case .send: return suggestion().firstApp(of: apps)
    case .choosePlace(let app): return app
    }
  }

  private var list: FolderList { app.flatMap { lists[$0] } ?? .loading }

  /// A place of the shown app that is known without its folder list.
  private var savedPlace: NotePlace? {
    guard let app else { return nil }
    switch popUp.mode {
    case .send: return noteApps.setup[app]?.meetings
    case .choosePlace: return sender.place(of: popUp.meetingID, app)
    }
  }

  private var start: MeetingSendSuggestion.Start? {
    if let chosen, chosen.app == app { return .init(place: chosen) }
    switch popUp.mode {
    case .send: return savedPlace.flatMap { suggestion().start(meetings: $0, list: list) }
    case .choosePlace: return savedPlace.map { .init(place: list.asListed($0)) }
    }
  }

  private var place: NotePlace? { start?.place }

  private var places: [NotePlace]? {
    if case .found(let places) = list { places } else { nil }
  }

  private var isNewFolder: Bool {
    guard let place, let places else { return false }
    return Self.isNew(place, among: places)
  }

  /// The folder or page is not there yet.
  static func isNew(_ place: NotePlace, among places: [NotePlace]) -> Bool {
    guard case .obsidian(_, _, let folder) = place else {
      return !places.contains { $0.isSamePlace(as: place) }
    }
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

    /// `place` with the name that it has now. A page and a Notes folder keep their id when the
    /// user gives them another name; a vault folder is its name.
    func asListed(_ place: NotePlace) -> NotePlace {
      guard case .found(let places) = self, place.app != .obsidian else { return place }
      return places.first { $0.isSamePlace(as: place) } ?? place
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
    places.contains { $0.isSamePlace(as: made) } ? places : places + [made]
  }

  /// The folder that must be made before the note can go: the one that is being named or that the
  /// pop-up starts with, else a place that is not there yet.
  static func folderToMake(named typed: String?, place: NotePlace, isNew: Bool) -> String? {
    let typed = (typed ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !typed.isEmpty { return typed }
    guard isNew, case .obsidian(_, _, let folder) = place else { return nil }
    return folder.split(separator: "/").last.map(String.init)
  }

  /// Why Send did nothing.
  enum Refusal: Equatable {
    case place(NoteSendFailure)
    case clientNotSaved
  }

  /// Makes the folder first when one is asked for, then saves the client, then hands the note
  /// over. After a refusal, and when the pop-up closed meanwhile, nothing is sent.
  static func confirm(
    _ popUp: MeetingSendPopUp, app: NoteApp, place: NotePlace, parts: NoteParts?,
    making folder: String?, sender: some MeetingSendPlacing, saveClient: (NotePlace) -> Bool
  ) async -> Refusal? {
    var target = place
    if let folder {
      switch await sender.makePlace(named: folder, beside: place) {
      case .success(let made): target = made
      case .failure(let reason): return .place(reason)
      }
      guard !Task.isCancelled else { return nil }
    }
    switch popUp.mode {
    case .send:
      guard let parts else { return nil }
      guard saveClient(target) else { return .clientNotSaved }
      sender.send(popUp.meetingID, app: app, place: target, parts: parts)
    case .choosePlace:
      sender.chooseAnotherPlace(popUp.meetingID, target)
    }
    return nil
  }

  /// A vault's root has no folder name; it is shown with the vault's name.
  /// `places`: the list it is shown in, so that two folders of one name can be told apart.
  nonisolated static func name(of place: NotePlace, among places: [NotePlace] = []) -> String {
    if case .obsidian(let path, _, let folder) = place, folder.isEmpty {
      return URL(filePath: path).lastPathComponent
    }
    return place.displayName(among: places)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(verbatim: title)
          .font(.stRowTitle)
          .foregroundStyle(.stTextPrimary)
        if case .send = popUp.mode {
          Text(verbatim: suggestion().sentence)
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
              // The picker assigns on every click. A click on the current app must keep the
              // folder choice and the list.
              guard $0 != app else { return }
              picked = $0
              chosen = nil
              lists[$0] = nil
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
      if let app {
        if let start {
          NoteAppPlaceField(
            app: app, place: start.place, startsNew: start.newName,
            list: Binding(get: { lists[app] ?? .loading }, set: { lists[app] = $0 }),
            chosen: $chosen, newName: naming(beside: start.place), problem: $problem,
            working: $working,
            makePlace: { await sender.makePlace(named: $0, beside: $1) },
            failed: { show($0, for: app, making: true) })
        } else if list == .loading {
          waitingPlace(app)
        }
      }
      if asksForFuture, let client {
        NoteAppTickRow(
          title: MeetingSendCopy.futureMeetings(client.name),
          line: MeetingSendCopy.futureMeetingsLine,
          isOn: Binding(
            get: { tickedFor == client.domains },
            set: { tickedFor = $0 ? client.domains : nil }))
      }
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
      problem = nil
      guard let app, let start = savedPlace else { return }
      let found = await sender.places(near: start)
      guard !Task.isCancelled else { return }
      lists[app] = FolderList(found)
      if case .failure(let reason) = found { show(reason, for: app, making: false) }
    }
    .onDisappear { sending?.cancel() }
  }

  /// The field without a folder, until the list is there.
  private func waitingPlace(_ app: NoteApp) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      Text(verbatim: MeetingSendCopy.placeLabel(app))
        .font(.stRowLabel)
        .foregroundStyle(.stTextPrimary)
      NoteAppFolderField(name: " ", path: "") {
        Button {
        } label: {
          EnviousButtonLabel(verbatim: MeetingSendCopy.change)
        }
        .settingsButton(.quiet, isEnabled: false)
        .disabled(true)
      }
    }
  }

  /// The new folder is made beside `place`, so that place stays from the moment it is named.
  private func naming(beside place: NotePlace) -> Binding<String?> {
    Binding(
      get: { newName },
      set: {
        newName = $0
        if $0 != nil { chosen = place }
      })
  }

  private var client: MeetingSendSuggestion.Client? {
    guard case .send = popUp.mode else { return nil }
    return suggestion().client
  }

  private var asksForFuture: Bool {
    client != nil && suggestion().asksForFuture(place: place, isNaming: isNaming)
  }

  private var isNaming: Bool {
    (newName ?? start?.newName)?.contains { !$0.isWhitespace } == true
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

  private func confirm() {
    guard canSend, let app, let place else { return }
    let targetApp = app
    let parts = noteApps.setup[targetApp]?.parts
    let folder = Self.folderToMake(
      named: newName ?? start?.newName, place: place, isNew: isNewFolder)
    let shown = suggestion()
    let isTicked = asksForFuture && tickedFor == client?.domains
    working = true
    sending = Task {
      let refusal = await Self.confirm(
        popUp, app: targetApp, place: place, parts: parts, making: folder, sender: sender,
        saveClient: { shown.saveClient(goesByItself: isTicked, place: $0, in: noteApps) })
      guard !Task.isCancelled else { return }
      switch refusal {
      case .place(let reason): show(reason, for: targetApp, making: true)
      case .clientNotSaved: problem = MeetingSendCopy.clientNotSaved
      case nil: return close()
      }
      working = false
    }
  }

  private func show(_ reason: NoteSendFailure, for targetApp: NoteApp?, making: Bool) {
    guard let targetApp else { return }
    problem = MeetingSendCopy.placeWords(
      reason,
      .init(
        app: targetApp, place: start?.newName ?? place?.displayName ?? "", action: .create,
        canChoosePlace: true),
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
