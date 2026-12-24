import EnviousWisprCore
import Foundation

/// A Notion page that the user can choose to hold the notes.
public struct NotionPageChoice: Sendable, Equatable, Identifiable {
  public let id: String
  /// Empty for a page without a title.
  public let title: String

  public init(id: String, title: String) {
    self.id = id
    self.title = title
  }
}

/// What the setup window asks Notion (#5652).
extension NotionDestination {
  /// Without words: the pages that the user used lately, then their own, shared and favorite ones.
  /// One list that fails does not hide the others. With words: what Notion's search finds.
  /// Databases are left out, and no page is there twice.
  @concurrent
  public func pages(
    matching words: String?
  ) async -> Result<[NotionPageChoice], NoteSendFailure> {
    let limit = limit()
    let query = words?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !query.isEmpty {
      // No highlight, so that no text of the user comes back.
      return await choices(
        .search,
        ["query": .text(query), "page_size": .number(25), "max_highlight_length": .number(0)],
        within: limit)
    }
    var found: [NotionPageChoice] = []
    var firstFailure: NoteSendFailure?
    var hasList = false
    for source in ["recent", "private", "shared", "favorites"] {
      switch await choices(
        .listPages, ["source": .text(source), "limit": .number(50)], within: limit)
      {
      case .success(let pages):
        hasList = true
        found += pages
      case .failure(let reason):
        firstFailure = firstFailure ?? reason
      }
    }
    if !hasList, let firstFailure { return .failure(firstFailure) }
    return .success(Self.unique(found))
  }

  /// The page `name` directly under the chosen page, made when it is not there. The answer is
  /// `placeReadOnly` when the user may not write there: Notion tells it only when we write. So a
  /// page that was there gets its own title again, which changes nothing.
  @concurrent
  public func makeRoot(
    named name: String, under page: NotionPageChoice
  ) async -> Result<NotePlace, NoteSendFailure> {
    let found = await findOrMake(named: name, under: .notion(pageID: page.id, name: page.title))
    guard case .success((.notion(let id, let title, _), isNew: false)) = found else {
      return found.map(\.place)
    }
    do throws(NotionFailure) {
      try await change(
        id,
        [
          "command": "update_properties",
          "properties": ["title": .text(NotionNoteText.escaped(title))],
        ], within: limit())
      return found.map(\.place)
    } catch {
      return .failure(error == .missing ? .folderMissing : error.reason)
    }
  }

  private func choices(
    _ tool: NotionMCPClient.Tool, _ arguments: NotionJSON, within limit: NotionTimeLimit
  ) async -> Result<[NotionPageChoice], NoteSendFailure> {
    do throws(NotionFailure) {
      let reply: NotionPageList = try await client.call(tool, arguments, within: limit)
      // Entries, and not one that we know how to read: the reply has another shape now.
      guard reply.results.isEmpty || reply.results.contains(where: { $0.type != nil }) else {
        return .failure(.appChanged)
      }
      return .success(
        Self.unique(
          reply.results.compactMap { entry in
            guard entry.type == "page", let id = entry.id else { return nil }
            return NotionPageChoice(id: id, title: entry.title)
          }))
    } catch {
      return .failure(error == .missing ? .folderMissing : error.reason)
    }
  }

  private static func unique(_ pages: [NotionPageChoice]) -> [NotionPageChoice] {
    var seen: Set<String> = []
    return pages.filter { seen.insert($0.id).inserted }
  }
}

/// The reply of `notion-list-pages`, and of `notion-search` as far as we read it.
private struct NotionPageList: Decodable, Sendable {
  struct Entry: Decodable, Sendable {
    /// Nil, like `id`, for an entry that we cannot read.
    let type: String?
    let id: String?
    let title: String

    private enum Key: String, CodingKey { case type, id, url, title }

    /// Never throws, so that one odd entry does not hide the others.
    init(from decoder: any Decoder) {
      let container = try? decoder.container(keyedBy: Key.self)
      func text(_ key: Key) -> String? { try? container?.decode(String.self, forKey: key) }
      let id = [Key.id, .url].lazy.compactMap { text($0).flatMap { NotionPage.id(in: $0) } }.first
      self.id = id
      type = id == nil ? nil : text(.type)
      title = text(.title) ?? ""
    }
  }

  let results: [Entry]
}
