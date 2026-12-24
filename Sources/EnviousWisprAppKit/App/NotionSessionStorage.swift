import EnviousWisprLLM
import EnviousWisprNoteApps

extension NotionSessionStore {
  /// Release builds: the Data Protection Keychain. Dev builds: the owner-only file.
  static let live = NotionSessionStore(
    read: { try SystemSessionStorage.notion.read() },
    write: { try SystemSessionStorage.notion.write($0) })
}
