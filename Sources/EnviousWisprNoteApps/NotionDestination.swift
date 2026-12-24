import EnviousWisprCore
import Foundation
import os

/// Meeting notes as pages in Notion (#5652). `noteID` is the page's id.
///
/// A page lists its child pages at once, so a whole list without our note proves that the note
/// is not there. Notion's own search finds a new page too late, so `find` never uses it.
public struct NotionDestination: NoteDestination {
  public var app: NoteApp { .notion }

  private static let placeDepth = 3
  /// Most plans allow 180 requests a minute, and a send right after this needs some of them.
  private static let mostPlaceReads = 150

  let client: NotionMCPClient
  let limit: @Sendable () -> NotionTimeLimit
  private let locale: Locale
  private let timeZone: TimeZone
  /// The ids of our notes that a search for places met, so that each one costs one read only.
  private let knownNotes = OSAllocatedUnfairLock<Set<String>>(initialState: [])

  /// `appVersion`: Notion gets it with our name when we connect.
  public init(session: NotionSession, http: @escaping NotionHTTP, appVersion: String) {
    self.init(client: NotionMCPClient(http: http, session: session, appVersion: appVersion))
  }

  init(
    client: NotionMCPClient, locale: Locale = .current, timeZone: TimeZone = .current,
    limit: @escaping @Sendable () -> NotionTimeLimit = { NotionTimeLimit() }
  ) {
    self.client = client
    self.locale = locale
    self.timeZone = timeZone
    self.limit = limit
  }

  // MARK: - NoteDestination

  @concurrent
  public func find(_ attempt: PendingNote) async -> NoteLookup {
    let limit = limit()
    let marker = NoteMarker.line(attempt.id)
    let planned = NotionPage.comparable(attempt.title)
    var found: [WrittenNote] = []
    var sawCutPage = false
    do throws(NotionFailure) {
      let list = try await read(try await pageID(of: attempt.place), within: limit)
      // A page in the trash shows no children, which proves nothing.
      guard !list.isInTrash else { return .unknown(.folderMissing) }
      guard !list.isCut, let children = list.children else { return .unknown(.unclear) }
      for child in children where NotionPage.comparable(child.title) == planned {
        guard let page = try await readIfThere(child.id, within: limit) else { continue }
        if page.isWhole(with: marker) {
          found.append(WrittenNote(noteID: child.id, title: attempt.title, version: page.version))
        } else if page.content.contains(marker) {
          return .unknown(.unclear)
        } else if page.isCut {
          sawCutPage = true
        }
      }
    } catch {
      return .unknown(error == .missing ? .folderMissing : error.reason)
    }
    // Of two copies we cannot tell which one is ours.
    guard found.count < 2 else { return .unknown(.unclear) }
    if let note = found.first { return .found(note) }
    return sawCutPage ? .unknown(.unclear) : .absent
  }

  /// The page gets the attempt's title, because `find` looks for that one.
  @concurrent
  public func create(_ note: MeetingNote, attempt: PendingNote) async -> NoteWrite {
    let limit = limit()
    let body = NotionNoteText.text(
      of: note, marker: attempt.id, locale: locale, timeZone: timeZone)
    do throws(NotionFailure) {
      let parent = try await pageID(of: attempt.place)
      let id = try await makePage(titled: attempt.title, body: body, under: parent, within: limit)
      return await readBack(id, marker: attempt.id, title: attempt.title, within: limit)
    } catch {
      return Self.write(error, missing: .folderMissing)
    }
  }

  @concurrent
  public func version(of receipt: NoteReceipt) async -> NoteVersion {
    do throws(NotionFailure) {
      _ = try await pageID(of: receipt.place)
      guard let page = try await readIfThere(receipt.noteID, within: limit()) else {
        return .missing
      }
      return page.isCut ? .unknown(.unclear) : .version(page.version)
    } catch {
      return .unknown(error.reason)
    }
  }

  /// Notion keeps the old text in the page's history, so `keepOldCopy` changes nothing.
  ///
  /// A changed title goes first, and when it fails nothing else is written. When the text fails
  /// after it, the receipt keeps the old title, so the next update sends both again. The version
  /// covers only the text, so a title that is already new is no conflict.
  ///
  /// A title that the user wrote in Notion stays, unless they chose to replace the note.
  @concurrent
  public func update(
    _ receipt: NoteReceipt, with note: MeetingNote, keepOldCopy: Bool
  ) async -> NoteWrite {
    do throws(NotionFailure) {
      _ = try await pageID(of: receipt.place)
    } catch {
      return .nothingWritten(error.reason)
    }
    let limit = limit()
    let body = NotionNoteText.text(
      of: note, marker: receipt.markerID, locale: locale, timeZone: timeZone)
    var sendsTitle = note.title != receipt.title
    if sendsTitle, !keepOldCopy {
      do throws(NotionFailure) {
        guard let page = try await readIfThere(receipt.noteID, within: limit) else {
          return .nothingWritten(.noteMissing)
        }
        sendsTitle = page.isTitled(receipt.title) || page.isTitled(note.title)
      } catch {
        // Only a read failed, so there is nothing to confirm.
        return .nothingWritten(error.reason == .unclear ? .writeFailed : error.reason)
      }
    }
    if sendsTitle {
      do throws(NotionFailure) {
        try await change(
          receipt.noteID,
          [
            "command": "update_properties",
            "properties": ["title": .text(NotionNoteText.escaped(note.title))],
          ], within: limit)
      } catch {
        return Self.write(error, missing: .noteMissing)
      }
    }
    do throws(NotionFailure) {
      try await change(
        receipt.noteID, ["command": "replace_content", "new_str": .text(body)], within: limit)
    } catch {
      // Notion never replaces the text of a page that holds pages or databases: they would be lost.
      if error == .refused(.appChanged),
        let page = try? await readIfThere(receipt.noteID, within: limit),
        page.holdsPagesOrDatabases
      {
        return .nothingWritten(.holdsPages)
      }
      return Self.write(error, missing: .noteMissing)
    }
    return await readBack(
      receipt.noteID, marker: receipt.markerID, title: note.title, within: limit)
  }

  @concurrent
  public func remove(_ receipt: NoteReceipt) async -> NoteRemoval {
    do throws(NotionFailure) {
      _ = try await pageID(of: receipt.place)
      let reply: Deleted = try await client.call(
        .deletePages, ["page_ids": [.text(receipt.noteID)], "user_confirmed": .flag(true)],
        within: limit())
      let isRemoved = reply.results.contains {
        NotionPage.id(in: $0.id) == NotionPage.id(in: receipt.noteID)
      }
      return isRemoved ? .removed : .noAnswer
    } catch {
      switch error {
      case .missing: return .missing
      case .refused(let reason): return .notRemoved(reason)
      case .noAnswer: return .noAnswer
      }
    }
  }

  /// Asks Notion nothing, so Open works without a sign-in.
  public func opening(_ receipt: NoteReceipt) async -> NoteOpening {
    guard let id = NotionPage.id(in: receipt.noteID),
      let url = URL(string: "https://app.notion.com/p/" + id.filter { $0 != "-" })
    else { return .missing }
    return .open(url, orShow: nil)
  }

  /// The page itself, then the pages under it, at most three levels deep and the nearest first.
  /// A list that Notion cut is shown as far as it goes. Our own limits, the time for the whole
  /// look and the number of reads, end it with what was read, and the other pages are left out. A
  /// page that Notion does not let us read fails the look, and so does a list of child pages that
  /// we need and cannot read to its end on a page that Notion did not cut.
  @concurrent
  public func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    do throws(NotionFailure) {
      let limit = limit()
      let page = try await read(try await pageID(of: place), within: limit)
      guard !page.isInTrash else { return .failure(.folderMissing) }
      let pages = try await pages(under: page, within: limit)
      let workspace = await client.workspaceID()
      return .success(
        [place] + pages.map { .notion(pageID: $0.id, name: $0.title, workspaceID: workspace) })
    } catch {
      return .failure(error == .missing ? .folderMissing : error.reason)
    }
  }

  /// Our notes are pages too, and one can have its client's name. So a page counts only after we
  /// read it.
  private func pages(
    under root: NotionPage, within limit: NotionTimeLimit
  ) async throws(NotionFailure) -> [NotionPage.Child] {
    var result: [NotionPage.Child] = []
    var level = try listed(under: root)
    var readsLeft = Self.mostPlaceReads
    do throws(NotionFailure) {
      for depth in 1...Self.placeDepth {
        var next: [NotionPage.Child] = []
        let notes = knownNotes.withLock { $0 }
        for child in level where !notes.contains(child.id) {
          guard readsLeft > 0 else { return result }
          readsLeft -= 1
          // Nil: gone meanwhile.
          guard let page = try await readIfThere(child.id, within: limit) else { continue }
          if page.isNote {
            knownNotes.withLock { _ = $0.insert(child.id) }
          } else {
            result.append(child)
            // The pages under the last level are not shown, so their list is not needed.
            if depth < Self.placeDepth { next += try listed(under: page) }
          }
        }
        level = next
      }
    } catch {
      guard limit.isOver else { throw error }
    }
    return result
  }

  /// A list that cannot be read on a page that Notion did not cut would hide its pages.
  private func listed(under page: NotionPage) throws(NotionFailure) -> [NotionPage.Child] {
    if let children = page.children { return children }
    guard page.isCut else { throw .noAnswer(.unclear) }
    return []
  }

  /// A client's page goes under the page that the user chose, not beside it.
  @concurrent
  public func makePlace(
    named name: String, beside place: NotePlace
  ) async -> Result<NotePlace, NoteSendFailure> {
    await findOrMake(named: name, under: place).map(\.place)
  }

  func findOrMake(
    named name: String, under place: NotePlace
  ) async -> Result<(place: NotePlace, isNew: Bool), NoteSendFailure> {
    let title = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !title.isEmpty else { return .failure(.writeFailed) }
    let limit = limit()
    do throws(NotionFailure) {
      let root = try await pageID(of: place)
      let workspace = await client.workspaceID()
      let page = try await read(root, within: limit)
      guard !page.isInTrash else { return .failure(.folderMissing) }
      // A new page's title may be stored with its escapes in view (see `makePage`).
      let wanted = title.replacingOccurrences(of: "\\", with: "")
      for child in page.children ?? []
      where child.title.replacingOccurrences(of: "\\", with: "")
        .caseInsensitiveCompare(wanted) == .orderedSame
      {
        // One of our notes can have the client's name.
        guard let there = try await readIfThere(child.id, within: limit), !there.isNote else {
          continue
        }
        return .success(
          (.notion(pageID: child.id, name: child.title, workspaceID: workspace), isNew: false))
      }
      // It may be in the part that we did not get, and then this would be a second one.
      guard !page.isCut, page.children != nil else { return .failure(.unclear) }
      let id = try await makePage(titled: title, body: nil, under: root, within: limit)
      return .success((.notion(pageID: id, name: title, workspaceID: workspace), isNew: true))
    } catch {
      return .failure(error == .missing ? .folderMissing : error.reason)
    }
  }

  // MARK: - Requests

  /// The page's id, when the sign-in is for the page's workspace. Notion says that a page of
  /// another one is gone, and then a note that is still there would count as removed.
  private func pageID(of place: NotePlace) async throws(NotionFailure) -> String {
    guard case .notion(let id, _, let workspace) = place else { throw .missing }
    if let workspace, let now = await client.workspaceID(), workspace != now {
      throw .refused(.otherWorkspace)
    }
    return id
  }

  private struct Created: Decodable, Sendable {
    struct Page: Decodable, Sendable { let id: String }
    let pages: [Page]
  }

  /// Notion can also answer that it will change the page later. That reply has no page id.
  private struct Changed: Decodable, Sendable { let page_id: String }

  private struct Deleted: Decodable, Sendable {
    struct Page: Decodable, Sendable { let id: String }
    let results: [Page]
  }

  /// The title gets the same escapes as in an update, where Notion documents it as Markdown. For a
  /// new page this is not proven: Notion does not say it, and the live check sent no title with
  /// marks. If Notion takes it as it stands, the user sees the backslashes.
  private func makePage(
    titled title: String, body: String?, under parent: String, within limit: NotionTimeLimit
  ) async throws(NotionFailure) -> String {
    var page: [String: NotionJSON] = [
      "properties": ["title": .text(NotionNoteText.escaped(title))]
    ]
    if let body { page["content"] = .text(body) }
    let reply: Created = try await client.call(
      .createPages,
      ["parent": ["type": "page_id", "page_id": .text(parent)], "pages": [.object(page)]],
      within: limit)
    guard let id = reply.pages.first.flatMap({ NotionPage.id(in: $0.id) }) else {
      throw .noAnswer(.unclear)
    }
    return id
  }

  func change(
    _ id: String, _ command: [String: NotionJSON], within limit: NotionTimeLimit
  ) async throws(NotionFailure) {
    let arguments = command.merging(["page_id": .text(id)]) { mine, _ in mine }
    let _: Changed = try await client.call(.updatePage, .object(arguments), within: limit)
  }

  private func read(
    _ id: String, within limit: NotionTimeLimit
  ) async throws(NotionFailure) -> NotionPage {
    let reply: NotionPage.Reply = try await client.call(
      .fetch, ["id": .text(id)], within: limit)
    guard let page = NotionPage(reply) else { throw .noAnswer(.appChanged) }
    return page
  }

  /// Nil for a page that is gone or in the trash.
  private func readIfThere(
    _ id: String, within limit: NotionTimeLimit
  ) async throws(NotionFailure) -> NotionPage? {
    do throws(NotionFailure) {
      let page = try await read(id, within: limit)
      return page.isInTrash ? nil : page
    } catch {
      if error == .missing { return nil }
      throw error
    }
  }

  /// A note counts as written only when Notion shows it whole. Its version is the hash of that
  /// text, because Notion writes our text in its own way.
  private func readBack(
    _ id: String, marker: UUID, title: String, within limit: NotionTimeLimit
  ) async -> NoteWrite {
    guard let page = try? await readIfThere(id, within: limit),
      page.isWhole(with: NoteMarker.line(marker))
    else { return .noAnswer }
    return .written(WrittenNote(noteID: id, title: title, version: page.version))
  }

  private static func write(_ failure: NotionFailure, missing: NoteSendFailure) -> NoteWrite {
    switch failure {
    case .refused(let reason): .nothingWritten(reason)
    case .missing: .nothingWritten(missing)
    case .noAnswer: .noAnswer
    }
  }
}

/// One page as `notion-fetch` shows it.
struct NotionPage: Sendable {
  struct Child: Sendable, Equatable {
    let id: String
    let title: String
  }

  struct Reply: Decodable, Sendable {
    let text: String
    let truncated: Bool?
    let unknown_block_count: Int?
    let unknown_block_ids: [String]?
  }

  /// The text of the page and nothing around it, which holds the time of the request.
  let content: String
  /// As Notion wrote it. Nil when it cannot be read.
  let title: String?
  let isInTrash: Bool
  /// Notion left something out.
  let isCut: Bool

  /// Nil when the reply does not look like a page.
  init?(_ reply: Reply) {
    let text = reply.text
    guard let open = text.range(of: "<page url=\""),
      let tag = text[open.upperBound...].firstIndex(of: ">").map({ text[open.upperBound..<$0] })
    else { return nil }
    isInTrash = tag.split(separator: " ").contains("deleted")
    title = Self.title(in: text[tag.endIndex...])
    isCut =
      reply.truncated == true || (reply.unknown_block_count ?? 0) > 0
      || reply.unknown_block_ids?.isEmpty == false

    let start = text.range(of: "\n<content>\n", range: tag.endIndex..<text.endIndex)
    let end = text.range(of: "\n</content>", options: .backwards)
    if let start, let end {
      // For no text at all, both share one line end.
      content =
        start.upperBound <= end.lowerBound
        ? String(text[start.upperBound..<end.lowerBound]) : ""
    } else if isCut || text[tag.endIndex...].contains("<blank-page>") {
      content = ""
    } else {
      return nil
    }
  }

  var version: String { MeetingDocumentHash.sha256(content) }

  /// Not proven: whether Notion shows a title's marks here with its escapes. So both forms count,
  /// without backslashes. Any other change, also of one mark or symbol, is the user's own title.
  func isTitled(_ other: String) -> Bool {
    guard let title else { return false }
    let plain = { (text: String) in
      text.replacingOccurrences(of: "\\", with: "")
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    return [title, Self.shown(title[...])].contains { plain($0) == plain(other) }
  }

  /// All of our note is there: its last line is our marker.
  func isWhole(with marker: String) -> Bool {
    let last = content.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
    return !isCut && last?.trimmingCharacters(in: .whitespaces) == marker
  }

  /// One of our notes, also when the user wrote more under our marker.
  var isNote: Bool {
    content.split(whereSeparator: \.isNewline).contains { line in
      let line = line.trimmingCharacters(in: .whitespaces)
      let id = UUID(uuidString: "\(line.suffix(8))-0000-0000-0000-000000000000")
      return id.map(NoteMarker.line) == line
    }
  }

  var holdsPagesOrDatabases: Bool {
    ["<page url=\"", "<database url=\""].contains { tag in
      // Text that only looks like one has a backslash before it.
      content.ranges(of: tag).contains { content[..<$0.lowerBound].last != "\\" }
    }
  }

  /// The pages in this page, in its order. Nil when the list cannot be read to its end.
  var children: [Child]? {
    var result: [Child] = []
    var rest = content[...]
    while let open = rest.range(of: "<page url=\"") {
      let after = rest[open.upperBound...]
      // Text that only looks like a page has a backslash before it.
      if rest[..<open.lowerBound].last == "\\" {
        rest = after
        continue
      }
      guard let urlEnd = after.firstIndex(of: "\""), let id = Self.id(in: after[..<urlEnd]),
        let tagEnd = after[urlEnd...].firstIndex(of: ">"),
        let close = after[tagEnd...].range(of: "</page>")
      else { return nil }
      let title = after[after.index(after: tagEnd)..<close.lowerBound]
      result.append(Child(id: id, title: Self.shown(title)))
      rest = after[close.upperBound...]
    }
    return result
  }

  // MARK: - Ids and titles

  /// The page id in an id or an address, always written as Notion writes it.
  static func id(in text: some StringProtocol) -> String? {
    let path = text.prefix { $0 != "?" && $0 != "#" }
    let digits = path.lowercased().filter { $0 != "-" }.suffix(32)
    guard digits.count == 32, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
      return nil
    }
    var id = ""
    for (index, digit) in digits.enumerated() {
      if [8, 12, 16, 20].contains(index) { id += "-" }
      id.append(digit)
    }
    return id
  }

  /// The properties stand before the text of the page, so the user's text cannot be taken for them.
  private static func title(in page: Substring) -> String? {
    struct Properties: Decodable { let title: String }
    guard let open = page.range(of: "\n<properties>\n"),
      let close = page[open.upperBound...].range(of: "\n</properties>"),
      page.range(of: "\n<content>\n").map({ open.lowerBound < $0.lowerBound }) ?? true
    else { return nil }
    let json = Data(page[open.upperBound..<close.lowerBound].utf8)
    return (try? JSONDecoder().decode(Properties.self, from: json))?.title
  }

  private static let entities = [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&amp;", "&")]

  /// A title as the user sees it, without Notion's escapes. After a backslash, `&amp;` is text.
  private static func shown(_ markdown: Substring) -> String {
    var result = ""
    var rest = markdown
    while let character = rest.popFirst() {
      if character == "\\", let escaped = rest.popFirst() {
        result.append(escaped)
      } else if character == "&",
        let (name, mark) = entities.first(where: { rest.hasPrefix($0.0.dropFirst()) })
      {
        result += mark
        rest = rest.dropFirst(name.count - 1)
      } else {
        result.append(character)
      }
    }
    return result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// Only the letters and numbers of a title, because Notion may write its marks in another way.
  /// Too many matches cost a read. A note is adopted by its marker alone.
  static func comparable(_ title: String) -> String {
    title.lowercased().filter { $0.isLetter || $0.isNumber }
  }
}
