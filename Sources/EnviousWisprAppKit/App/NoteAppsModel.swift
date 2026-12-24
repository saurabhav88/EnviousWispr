import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprStorage
import Foundation

/// The notes apps setup as the app uses it (#5652): which apps are on, what they get, and which
/// client goes where. The file is read at the first use.
@MainActor
@Observable
final class NoteAppsModel {
  enum State: Equatable {
    case ready
    /// The file was damaged. Nothing is set up until the user does it again.
    case needsSetupAgain
    /// A newer build wrote the file. Nothing here may change it.
    case readOnly
  }

  var setup: NoteAppsSetup { current.setup }
  var state: State { current.state }

  /// Called after each saved change.
  @ObservationIgnored var onChange: @MainActor () -> Void = {}

  private let store: NoteAppsStore
  @ObservationIgnored private let now: @MainActor () -> Date
  /// Not observed, so the first read may happen while a view is drawn. `revision` tells the
  /// views about later changes.
  @ObservationIgnored private var loaded: (setup: NoteAppsSetup, state: State)?
  private var revision = 0

  init(store: NoteAppsStore, now: @escaping @MainActor () -> Date = Date.init) {
    self.store = store
    self.now = now
  }

  /// Saves a change, on disk first. False: nothing changed.
  @discardableResult
  func save(_ change: (inout NoteAppsSetup) -> Void) -> Bool {
    let before = current
    guard before.state != .readOnly else { return false }
    var next = before.setup
    change(&next)
    if next == before.setup, before.state == .ready { return true }
    do {
      try store.save(next)
    } catch {
      return false
    }
    loaded = (next, .ready)
    revision += 1
    onChange()
    return true
  }

  /// The saved Notion page is in one workspace. After a sign-in to another one, Notion is off until
  /// the user chooses a page there or signs in to the first one again.
  func signedInToNotion(workspaceID: String?) {
    guard let app = setup[.notion], let saved = app.meetings.workspaceID, let workspaceID else {
      return
    }
    if saved != workspaceID, app.isOn {
      save { $0[.notion]?.turnOffForOtherWorkspace() }
    } else if saved == workspaceID, app.isInOtherWorkspace == true {
      save { $0[.notion]?.isOn = true }
    }
  }

  /// Hides the line above the Meetings list until a newer failure.
  @discardableResult
  func closeFailureLine() -> Bool {
    let closedAt = now()
    return save { $0.failureLineClosedAt = closedAt }
  }

  // MARK: - Clients

  /// Adds a client. A domain is in one client only, so when one of these is in a client already,
  /// that client gets the name and the place. `goesByItself` turns its automatic sending on;
  /// else that stays as it was.
  @discardableResult
  func addClient(
    name: String, domains: [String], place: NotePlace, goesByItself: Bool = false
  ) -> Bool {
    var unique: [String] = []
    for domain in domains.map({ $0.lowercased() }) where !unique.contains(domain) {
      unique.append(domain)
    }
    let now = now()
    let since = goesByItself ? now : nil
    return save { setup in
      let holds = { (client: NoteAppsSetup.ClientRule) in
        client.domains.contains(where: unique.contains)
      }
      guard let index = setup.clients.firstIndex(where: holds) else {
        var client = NoteAppsSetup.ClientRule(name: name, domains: unique, place: place)
        client.automaticSince = since
        setup.clients.append(client)
        return
      }
      setup.clients[index].name = name
      setup.clients[index].move(to: place, now: now)
      if setup.clients[index].automaticSince == nil { setup.clients[index].automaticSince = since }
      for other in setup.clients.indices where other != index {
        setup.clients[other].domains.removeAll(where: unique.contains)
      }
      let kept = setup.clients[index].domains
      setup.clients[index].domains = kept + unique.filter { !kept.contains($0) }
    }
  }

  /// Saves an edited client. Its domains and its switch stay as they are saved.
  @discardableResult
  func saveClient(_ client: NoteAppsSetup.ClientRule) -> Bool {
    let now = now()
    return changeClient(client.id) {
      $0.name = client.name
      $0.move(to: client.place, now: now)
    }
  }

  /// Notes that were sent stay where they are.
  @discardableResult
  func removeClient(_ id: UUID) -> Bool {
    guard setup.clients.contains(where: { $0.id == id }) else { return false }
    return save { $0.clients.removeAll { $0.id == id } }
  }

  @discardableResult
  func setAutomatic(_ isOn: Bool, client id: UUID) -> Bool {
    let since = isOn ? now() : nil
    return changeClient(id) { $0.automaticSince = since }
  }

  // MARK: - Everyone else

  /// Every other meeting goes to this app's Meetings folder by itself.
  @discardableResult
  func turnOnEveryoneElse(app: NoteApp) -> Bool {
    let since = now()
    return save { $0.everyoneElse = .init(app: app, automaticSince: since) }
  }

  @discardableResult
  func turnOffEveryoneElse() -> Bool {
    save { $0.everyoneElse = nil }
  }

  /// Saves the Meetings folder of an app. Automatic sending, when on, moves to that app and
  /// keeps its date.
  @discardableResult
  func saveEveryoneElse(app: NoteApp, meetings: NotePlace) -> Bool {
    guard setup[app] != nil else { return false }
    return save { setup in
      setup[app]?.meetings = meetings
      setup.everyoneElse?.app = app
    }
  }

  private func changeClient(
    _ id: UUID, _ change: (inout NoteAppsSetup.ClientRule) -> Void
  ) -> Bool {
    guard setup.clients.contains(where: { $0.id == id }) else { return false }
    return save { setup in
      guard let index = setup.clients.firstIndex(where: { $0.id == id }) else { return }
      change(&setup.clients[index])
    }
  }

  private var current: (setup: NoteAppsSetup, state: State) {
    _ = revision
    if let loaded { return loaded }
    let first: (NoteAppsSetup, State) =
      switch store.load() {
      case .loaded(let setup): (setup, .ready)
      case .absent: (NoteAppsSetup(), .ready)
      case .damaged: (NoteAppsSetup(), .needsSetupAgain)
      case .newerFormat: (NoteAppsSetup(), .readOnly)
      }
    loaded = first
    return first
  }
}

extension NoteAppsSetup.ClientRule {
  /// Another app gets only later meetings by itself: the notes of before are in the old app.
  fileprivate mutating func move(to place: NotePlace, now: Date) {
    if automaticSince != nil, place.app != self.place.app { automaticSince = now }
    self.place = place
  }
}

extension NoteAppsSetup {
  /// A page or a folder that is made again has a new address. What went to the old one goes there.
  mutating func replace(_ gone: NotePlace, with made: NotePlace) {
    if let meetings = self[gone.app]?.meetings, meetings.isSamePlace(as: gone) {
      self[gone.app]?.meetings = made
    }
    for index in clients.indices where clients[index].place.isSamePlace(as: gone) {
      clients[index].place = made
    }
  }

  /// There is one vault. Another one takes the folders of the same names, also those of clients.
  mutating func useVault(_ vault: ObsidianVault) {
    if let meetings = self[.obsidian]?.meetings {
      self[.obsidian]?.meetings = meetings.moved(to: vault)
    }
    for index in clients.indices {
      clients[index].place = clients[index].place.moved(to: vault)
    }
  }
}
