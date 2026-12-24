import EnviousWisprCore
import Foundation

/// Loads and saves the notes apps setup, `note-apps.json` (#5652). It holds client names: the
/// folder is 0700 and the file 0600.
public struct NoteAppsStore: Sendable {
  public static let fileName = "note-apps.json"

  private let directory: URL
  private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

  public init(directory: URL) {
    self.directory = directory
  }

  /// The setup of the build with this bundle id.
  public static func live(bundleID: String) -> NoteAppsStore {
    NoteAppsStore(
      directory: directory(in: StorageRoot.live.dataDirectory, bundleID: bundleID))
  }

  static func directory(in dataDirectory: URL, bundleID: String) -> URL {
    dataDirectory
      .appendingPathComponent("NoteApps", isDirectory: true)
      .appendingPathComponent(bundleID, isDirectory: true)
  }

  public enum Load: Sendable, Equatable {
    case loaded(NoteAppsSetup)
    /// No file: nothing is set up.
    case absent
    /// A newer build wrote it: read only.
    case newerFormat
    /// The file could not be used, so setup is needed again. A file that does not decode is
    /// moved aside; one that cannot be read at all stays where it is.
    case damaged
  }

  public enum SaveError: Error, Equatable {
    case newerFormat
    /// The existing file cannot be read, so it is not replaced.
    case existingUnreadable
  }

  public func load() -> Load {
    switch read() {
    case .loaded(let setup): return .loaded(setup)
    case .absent: return .absent
    case .newerFormat: return .newerFormat
    case .unreadable: return .damaged
    case .undecodable:
      // A failed move leaves the file in place; `save` tries again before it writes.
      try? moveAside()
      return .damaged
    }
  }

  /// Replaces the file atomically. Refuses to replace a newer format or a file that cannot be
  /// read, and moves a damaged file aside first.
  public func save(_ setup: NoteAppsSetup) throws {
    guard setup.formatVersion <= NoteAppsSetup.currentFormatVersion else {
      throw SaveError.newerFormat
    }
    switch read() {
    case .loaded, .absent: break
    case .newerFormat: throw SaveError.newerFormat
    case .unreadable: throw SaveError.existingUnreadable
    case .undecodable: try moveAside()
    }
    DurableJSONFile.prepareDirectory(at: directory)
    try DurableJSONFile.write(setup, to: fileURL, tempPrefix: ".note-apps")
  }

  private enum Read {
    case loaded(NoteAppsSetup)
    case absent, newerFormat, unreadable, undecodable
  }

  private func read() -> Read {
    let data: Data
    do {
      data = try Data(contentsOf: fileURL)
    } catch {
      var info = stat()
      return lstat(fileURL.path, &info) != 0 && errno == ENOENT ? .absent : .unreadable
    }
    // The version first: a newer file may not decode as this build's shape.
    struct Header: Decodable { let formatVersion: Int }
    let decoder = JSONDecoder()
    guard let header = try? decoder.decode(Header.self, from: data) else { return .undecodable }
    guard header.formatVersion <= NoteAppsSetup.currentFormatVersion else { return .newerFormat }
    guard let setup = try? decoder.decode(NoteAppsSetup.self, from: data) else {
      return .undecodable
    }
    return .loaded(setup)
  }

  /// Renames the file to `note-apps.damaged-<date>.json`. An earlier one is never replaced.
  private func moveAside() throws {
    let date = Date().ISO8601Format().replacingOccurrences(of: ":", with: "")
    var target = directory.appendingPathComponent("note-apps.damaged-\(date).json")
    if FileManager.default.fileExists(atPath: target.path) {
      target = directory.appendingPathComponent(
        "note-apps.damaged-\(date)-\(UUID().uuidString).json")
    }
    try FileManager.default.moveItem(at: fileURL, to: target)
  }
}
