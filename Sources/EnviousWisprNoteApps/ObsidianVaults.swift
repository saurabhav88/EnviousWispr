import EnviousWisprCore
import Foundation
import os

/// A vault as it was found on its disk. It holds all that our setup saves, so keeping a vault
/// reads no disk.
public struct ObsidianVault: Sendable, Hashable {
  /// Without a slash at its end.
  public let path: String
  /// Finds the vault after it moved.
  let bookmark: Data?
  /// Where the path leads. The same for two paths of one folder.
  private let realPath: String

  public var name: String { URL(filePath: path).lastPathComponent }

  /// Nil: the folder is not a vault. Reads the disk.
  init?(at folder: URL) {
    guard Self.isVault(folder) else { return nil }
    path = ObsidianDestination.path(folder)
    bookmark = try? folder.bookmarkData()
    realPath = ObsidianDestination.path(folder.resolvingSymlinksInPath())
  }

  /// The vault of a saved place, as it was saved.
  public init?(savedIn place: NotePlace) {
    guard case .obsidian(let vaultPath, let bookmark, _) = place, !vaultPath.isEmpty else {
      return nil
    }
    path = ObsidianDestination.path(URL(filePath: vaultPath, directoryHint: .isDirectory))
    self.bookmark = bookmark
    realPath = path
  }

  public func isSame(as other: ObsidianVault) -> Bool { realPath == other.realPath }

  /// A vault is a folder that has a `.obsidian` folder.
  private static func isVault(_ folder: URL) -> Bool {
    var isFolder: ObjCBool = false
    let settings = folder.appending(path: ".obsidian", directoryHint: .isDirectory)
    return FileManager.default.fileExists(
      atPath: settings.path(percentEncoded: false), isDirectory: &isFolder) && isFolder.boolValue
  }

  /// The folder of a saved vault: where the bookmark leads (it follows a moved folder), else the
  /// saved path. Nil: no vault is there. Reads the disk.
  static func folder(path: String, bookmark: Data?) -> URL? {
    if let bookmark {
      var stale = false
      if let url = try? URL(
        resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
        relativeTo: nil, bookmarkDataIsStale: &stale),
        // A vault that was thrown away is gone, although the bookmark still finds it.
        !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes"),
        isVault(url)
      {
        return url
      }
    }
    let url = URL(filePath: path, directoryHint: .isDirectory)
    return !path.isEmpty && isVault(url) ? url : nil
  }
}

/// Looks for vaults on disk, for the setup (#5652). Read only. Each look has its own time limit
/// and none waits for another, so a disk that does not answer hides only its own vaults.
public struct ObsidianVaults: Sendable {
  public enum Look: Sendable, Equatable {
    case vault(ObsidianVault)
    case notAVault
    case noAnswer
  }

  /// The vaults in Obsidian's own list that are there.
  public struct Listed: Sendable {
    /// An open one first, then the one used last.
    public var vaults: [ObsidianVault] = []
    /// One for each folder that did not answer in time. The Mac may be asking the user whether
    /// the app may read it, so the answer can still come.
    public var waiting: [Task<ObsidianVault?, Never>] = []
  }

  private let listFile: URL
  private let timeLimit: Double
  private let vault: @Sendable (URL) -> ObsidianVault?

  public init(
    listFile: URL = URL.homeDirectory
      .appending(path: "Library/Application Support/obsidian/obsidian.json")
  ) {
    self.init(listFile: listFile, timeLimit: 3) { ObsidianVault(at: $0) }
  }

  init(listFile: URL, timeLimit: Double, vault: @escaping @Sendable (URL) -> ObsidianVault?) {
    self.listFile = listFile
    self.timeLimit = timeLimit
    self.vault = vault
  }

  /// A missing or damaged list gives none.
  public func listed() async -> Listed {
    let folders = await read(orElse: []) { listedFolders() }
    let looks = folders.map { folder in Task { await answer(of: folder) } }
    let seconds = timeLimit
    let answers = looks.map { look in
      Task {
        await withOffActorOrderedDeadline(
          seconds: seconds, operation: { await look.value }, onTimeout: {})
      }
    }
    var listed = Listed()
    for (look, answer) in zip(looks, answers) {
      switch await answer.value {
      case .some(let found): if let found { listed.vaults.append(found) }
      case .none: listed.waiting.append(look)
      }
    }
    return listed
  }

  /// Waits as long as the disk needs.
  private func answer(of folder: URL) async -> ObsidianVault? {
    await withCheckedContinuation { done in
      DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: vault(folder)) }
    }
  }

  public func look(at folder: URL) async -> Look {
    await read(orElse: .noAnswer) { vault(folder).map(Look.vault) ?? .notAVault }
  }

  /// Where a saved vault is now.
  public func look(at saved: ObsidianVault) async -> Look {
    await read(orElse: .noAnswer) {
      ObsidianVault.folder(path: saved.path, bookmark: saved.bookmark)
        .flatMap { vault($0) }.map(Look.vault) ?? .notAVault
    }
  }

  private func read<T: Sendable>(
    orElse late: T, _ work: @escaping @Sendable () -> T
  ) async -> T {
    await onDisk(.global(qos: .userInitiated), within: timeLimit, orElse: late, work)
  }

  private func listedFolders() -> [URL] {
    guard let data = try? Data(contentsOf: listFile),
      let list = try? JSONDecoder().decode(List.self, from: data)
    else { return [] }
    return list.vaults.values
      .sorted { one, other in
        if (one.open ?? false) != (other.open ?? false) { return one.open ?? false }
        if (one.ts ?? 0) != (other.ts ?? 0) { return (one.ts ?? 0) > (other.ts ?? 0) }
        return one.path < other.path
      }
      .map { URL(filePath: $0.path, directoryHint: .isDirectory) }
  }

  private struct List: Decodable {
    struct Entry: Decodable {
      let path: String
      let ts: Double?
      let open: Bool?
    }

    let vaults: [String: Entry]
  }
}

/// A disk that does not answer, such as a network disk that went away, can hold a call for ever.
/// Then the caller goes on with `late`. Work that did not start in time is left out.
func onDisk<T: Sendable>(
  _ queue: DispatchQueue, within seconds: Double, orElse late: T,
  _ work: @escaping @Sendable () -> T
) async -> T {
  let isLate = OSAllocatedUnfairLock(initialState: false)
  let answer = await withOffActorOrderedDeadline(
    seconds: seconds,
    operation: {
      await withCheckedContinuation { done in
        queue.async { done.resume(returning: isLate.withLock { $0 } ? late : work()) }
      }
    },
    onTimeout: { isLate.withLock { $0 = true } })
  return answer ?? late
}

extension NotePlace {
  public static func folder(_ folder: String, in vault: ObsidianVault) -> NotePlace {
    .obsidian(vaultPath: vault.path, bookmark: vault.bookmark, folder: folder)
  }

  /// The folder of the same name in another vault. A place in another app stays as it is.
  public func moved(to vault: ObsidianVault) -> NotePlace {
    guard case .obsidian(_, _, let folder) = self else { return self }
    return .folder(folder, in: vault)
  }
}
