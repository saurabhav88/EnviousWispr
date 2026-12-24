import EnviousWisprCore
import EnviousWisprNoteApps
import EnviousWisprStorage
import Foundation

/// The notes apps setup as the app uses it (#5652): which apps are on, what they get, and which
/// client goes where. The file is read at the first use, never at launch.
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
  /// Not observed, so the first read may happen while a view is drawn. `revision` tells the
  /// views about later changes.
  @ObservationIgnored private var loaded: (setup: NoteAppsSetup, state: State)?
  private var revision = 0

  init(store: NoteAppsStore) {
    self.store = store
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

extension NoteAppsSetup {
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
