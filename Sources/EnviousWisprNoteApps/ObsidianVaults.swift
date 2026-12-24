import EnviousWisprCore
import Foundation

/// The vaults that Obsidian knows, read from its own list (#5652). Read only.
public struct ObsidianVaults: Sendable {
  private let listFile: URL

  public init(
    listFile: URL = URL.homeDirectory
      .appending(path: "Library/Application Support/obsidian/obsidian.json")
  ) {
    self.listFile = listFile
  }

  /// Vaults that exist: an open one first, then the one used last. A missing or damaged list
  /// gives none.
  public func vaults() -> [URL] {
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
      .filter { isVault($0) }
  }

  /// A vault is a folder that has a `.obsidian` folder.
  public func isVault(_ url: URL) -> Bool {
    var isFolder: ObjCBool = false
    let settings = url.appending(path: ".obsidian", directoryHint: .isDirectory)
    return FileManager.default.fileExists(
      atPath: settings.path(percentEncoded: false), isDirectory: &isFolder) && isFolder.boolValue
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

extension NotePlace {
  /// `folder` in a vault that the user chose. The bookmark finds the vault after it moved.
  public static func folder(_ folder: String, inVault vault: URL) -> NotePlace {
    .obsidian(
      vaultPath: ObsidianDestination.path(vault), bookmark: try? vault.bookmarkData(),
      folder: folder)
  }

  /// The folder of the same name in another vault. A place in another app stays as it is.
  public func moved(toVault vault: URL) -> NotePlace {
    guard case .obsidian(_, _, let folder) = self else { return self }
    return .folder(folder, inVault: vault)
  }
}
