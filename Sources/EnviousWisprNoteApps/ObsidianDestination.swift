import CryptoKit
import EnviousWisprCore
import Foundation

/// How a note reads as an Obsidian file: its text, its file name, and our marker in it.
struct ObsidianNoteFormat: Sendable {
  let text: @Sendable (MeetingNote, UUID, TimeZone) -> String
  /// Without the extension.
  let fileName: @Sendable (MeetingNote, TimeZone) -> String
  /// Given a note's front matter.
  let marker: @Sendable (String) -> UUID?

  static let obsidian = ObsidianNoteFormat(
    text: { ObsidianNoteText.text(of: $0, marker: $1, timeZone: $2) },
    fileName: { ObsidianNoteText.fileName(for: $0, timeZone: $1) },
    marker: { ObsidianNoteText.marker(in: $0) })
}

/// An adapter that knows the version of a note before it writes it. So the sender can tell its own
/// update, whose answer was lost, from a change that somebody made there.
public protocol NoteVersionPredicting: NoteDestination {
  /// The version of the receipt's note once it holds `note`.
  func version(of receipt: NoteReceipt, holding note: MeetingNote) -> String
}

/// Meeting notes as files in an Obsidian vault (#5652). `noteID` is the note's path in the vault.
///
/// We are the only writer of our own note and every write ends before the answer, so a search
/// that read everything and found nothing proves that the note is not there.
public struct ObsidianDestination: NoteVersionPredicting {
  public var app: NoteApp { .obsidian }

  private let format: ObsidianNoteFormat
  private let timeZone: TimeZone
  private let trash: @Sendable (URL) throws -> Void

  public init() { self.init(format: .obsidian) }

  init(
    format: ObsidianNoteFormat,
    timeZone: TimeZone = .current,
    trash: @escaping @Sendable (URL) throws -> Void = {
      try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }
  ) {
    self.format = format
    self.timeZone = timeZone
    self.trash = trash
  }

  /// The highest number in "Name 2".
  private static let lastNumber = 50
  private static let headBytes = 4_096
  private static let longestFrontMatter = 65_536
  private static let folderDepth = 3

  // MARK: - NoteDestination

  @concurrent
  public func find(_ attempt: PendingNote) async -> NoteLookup {
    guard case .obsidian(let vaultPath, let bookmark, let folder) = attempt.place,
      let root = vaultRoot(vaultPath: vaultPath, bookmark: bookmark)
    else { return .unknown(.vaultMissing) }
    // Only a vault that cannot be listed is unreadable as a whole. A single folder or note that
    // cannot be read keeps its own reason.
    guard (try? Self.names(in: root)) != nil else { return .unknown(.vaultMissing) }

    let planned = Self.numbered(attempt.title).compactMap { name -> String? in
      Self.isFileName(name) ? Self.join(folder, name + ".md") : nil
    }
    for path in planned {
      if case .marker(attempt.id) = read(root.appending(path: path)) {
        return found(path, in: root)
      }
    }
    switch search(for: attempt.id, under: root, folder: folder) {
    case .one(let path): return found(path, in: root)
    case .none: return .absent
    case .unknown(let reason): return .unknown(reason)
    }
  }

  @concurrent
  public func create(_ note: MeetingNote, attempt: PendingNote) async -> NoteWrite {
    guard case .obsidian(let vaultPath, let bookmark, let folder) = attempt.place,
      let root = vaultRoot(vaultPath: vaultPath, bookmark: bookmark)
    else { return .nothingWritten(.vaultMissing) }
    guard let target = Self.folderURL(folder, in: root), Self.isFolder(target) else {
      return .nothingWritten(.folderMissing)
    }
    let name = format.fileName(note, timeZone)
    guard Self.isFileName(name) else { return .nothingWritten(.writeFailed) }
    let data = Data(format.text(note, attempt.id, timeZone).utf8)

    do {
      let written = try placeNew(data, named: name, in: target)
      return .written(
        WrittenNote(
          noteID: Self.join(folder, written + ".md"), title: written,
          version: Self.hash(data)))
    } catch {
      return .nothingWritten(Self.reason(for: error))
    }
  }

  @concurrent
  public func version(of receipt: NoteReceipt) async -> NoteVersion {
    switch locate(receipt) {
    case .at(let url, _):
      do {
        return .version(Self.hash(try Data(contentsOf: url)))
      } catch {
        return .unknown(Self.readReason(for: error))
      }
    case .missing: return .missing
    case .unknown(let reason): return .unknown(reason)
    }
  }

  @concurrent
  public func update(
    _ receipt: NoteReceipt, with note: MeetingNote, keepOldCopy: Bool
  ) async -> NoteWrite {
    let url: URL
    let path: String
    switch locate(receipt) {
    case .at(let foundURL, let foundPath): (url, path) = (foundURL, foundPath)
    case .missing: return .nothingWritten(.noteMissing)
    case .unknown(let reason): return .nothingWritten(reason)
    }
    let title = url.deletingPathExtension().lastPathComponent
    let folder = url.deletingLastPathComponent()
    let data = updated(receipt, with: note)

    do {
      if keepOldCopy {
        try trashCopy(of: try Data(contentsOf: url), named: title, in: folder)
      }
      let temporary = try writeTemporary(data, in: folder)
      // After a successful rename there is nothing left to remove.
      defer { try? FileManager.default.removeItem(at: temporary) }
      try Self.coordinate(url, options: .forReplacing) { target in
        guard rename(Self.path(temporary), Self.path(target)) == 0 else { throw Self.posix(errno) }
      }
    } catch {
      return .nothingWritten(Self.reason(for: error))
    }
    return .written(WrittenNote(noteID: path, title: title, version: Self.hash(data)))
  }

  public func version(of receipt: NoteReceipt, holding note: MeetingNote) -> String {
    Self.hash(updated(receipt, with: note))
  }

  /// The whole file after an update.
  private func updated(_ receipt: NoteReceipt, with note: MeetingNote) -> Data {
    Data(format.text(note, receipt.markerID, timeZone).utf8)
  }

  @concurrent
  public func remove(_ receipt: NoteReceipt) async -> NoteRemoval {
    switch locate(receipt) {
    case .at(let url, _):
      do {
        try trash(url)
        return .removed
      } catch {
        return .notRemoved(Self.reason(for: error))
      }
    case .missing: return .missing
    case .unknown(let reason): return .notRemoved(reason)
    }
  }

  @concurrent
  public func opening(_ receipt: NoteReceipt) async -> NoteOpening {
    switch locate(receipt) {
    case .at(let url, _):
      // Only unreserved characters stay, so `#`, `&`, `%` and `/` cannot change the address.
      let unreserved = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
      guard
        let encoded = Self.path(url).addingPercentEncoding(withAllowedCharacters: unreserved),
        let address = URL(string: "obsidian://open?path=" + encoded)
      else { return .failed(.unclear) }
      return .open(address, orShow: url)
    case .missing: return .missing
    case .unknown(let reason): return .failed(reason)
    }
  }

  @concurrent
  public func places(near place: NotePlace) async -> Result<[NotePlace], NoteSendFailure> {
    guard case .obsidian(let vaultPath, let bookmark, _) = place,
      let root = vaultRoot(vaultPath: vaultPath, bookmark: bookmark)
    else { return .failure(.vaultMissing) }

    var folders: [[String]] = []
    func walk(_ parts: [String]) throws {
      let url = root.appending(path: parts.joined(separator: "/"))
      for name in try Self.names(in: url) where !name.hasPrefix(".") {
        let child = parts + [name]
        guard Self.isFolder(url.appending(path: name)) else { continue }
        folders.append(child)
        // A folder that cannot be listed is still a folder; its content is left out.
        if child.count < Self.folderDepth { try? walk(child) }
      }
    }
    do {
      try walk([])
    } catch {
      return .failure(Self.readReason(for: error))
    }
    let sorted = folders.sorted { one, other in
      for (a, b) in zip(one, other) where a != b {
        return a.localizedStandardCompare(b) == .orderedAscending
      }
      return one.count < other.count
    }
    return .success(
      ([""] + sorted.map { $0.joined(separator: "/") }).map {
        .obsidian(vaultPath: Self.path(root), bookmark: bookmark, folder: $0)
      })
  }

  @concurrent
  public func makePlace(
    named name: String, beside place: NotePlace
  ) async -> Result<NotePlace, NoteSendFailure> {
    guard case .obsidian(let vaultPath, let bookmark, let folder) = place,
      let root = vaultRoot(vaultPath: vaultPath, bookmark: bookmark)
    else { return .failure(.vaultMissing) }

    // A folder name cannot hold these, and a leading dot would hide it.
    var clean = name.replacingOccurrences(of: "/", with: "-")
      .replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    while clean.hasPrefix(".") { clean.removeFirst() }
    guard !clean.isEmpty else { return .failure(.writeFailed) }

    let parent = folder.split(separator: "/").dropLast().joined(separator: "/")
    guard let parentURL = Self.folderURL(parent, in: root) else {
      return .failure(.folderMissing)
    }
    func result(_ name: String) -> Result<NotePlace, NoteSendFailure> {
      .success(
        .obsidian(
          vaultPath: Self.path(root), bookmark: bookmark, folder: Self.join(parent, name)))
    }
    do {
      // The folders around it can be gone too.
      try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
      let there = try Self.names(in: parentURL).first {
        $0.caseInsensitiveCompare(clean) == .orderedSame
          && Self.isFolder(parentURL.appending(path: $0))
      }
      if let there { return result(there) }
      try FileManager.default.createDirectory(
        at: parentURL.appending(path: clean), withIntermediateDirectories: false)
    } catch {
      return .failure(Self.reason(for: error))
    }
    return result(clean)
  }

  // MARK: - Finding

  private enum Head {
    case marker(UUID)
    case noMarker
    case missing
    case unreadable(NoteSendFailure)
  }

  private enum Search {
    case one(String)
    case none
    case unknown(NoteSendFailure)
  }

  private enum Location {
    case at(URL, String)
    case missing
    case unknown(NoteSendFailure)
  }

  /// The vault: where the bookmark leads (it follows a moved folder), else the stored path.
  private func vaultRoot(vaultPath: String, bookmark: Data?) -> URL? {
    let vaults = ObsidianVaults()
    if let bookmark {
      var stale = false
      if let url = try? URL(
        resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
        relativeTo: nil, bookmarkDataIsStale: &stale),
        // A vault that was thrown away is gone, although the bookmark still finds it.
        !url.pathComponents.contains(".Trash"), !url.pathComponents.contains(".Trashes"),
        vaults.isVault(url)
      {
        return url
      }
    }
    let url = URL(filePath: vaultPath, directoryHint: .isDirectory)
    return !vaultPath.isEmpty && vaults.isVault(url) ? url : nil
  }

  /// The note of a receipt: at its stored path when the marker agrees, else wherever it is now.
  private func locate(_ receipt: NoteReceipt) -> Location {
    guard case .obsidian(let vaultPath, let bookmark, let folder) = receipt.place,
      let root = vaultRoot(vaultPath: vaultPath, bookmark: bookmark)
    else { return .unknown(.vaultMissing) }

    if Self.folderURL(receipt.noteID, in: root) != nil,
      case .marker(receipt.markerID) = read(root.appending(path: receipt.noteID))
    {
      return .at(root.appending(path: receipt.noteID), receipt.noteID)
    }
    switch search(for: receipt.markerID, under: root, folder: folder) {
    case .one(let path): return .at(root.appending(path: path), path)
    case .none: return .missing
    case .unknown(let reason): return .unknown(reason)
    }
  }

  /// The planned folder first, then the whole vault. Two notes with one marker in the same
  /// search give no answer: we cannot tell which is ours.
  private func search(for marker: UUID, under root: URL, folder: String) -> Search {
    var blocked: NoteSendFailure?

    func matches(in relative: String, recurse: Bool, seen: inout Set<String>) -> [String] {
      let url = root.appending(path: relative)
      // A link can lead back to a folder that was read already.
      guard seen.insert(url.resolvingSymlinksInPath().path(percentEncoded: false)).inserted else {
        return []
      }
      let names: [String]
      do {
        names = try Self.names(in: url)
      } catch {
        blocked = Self.readReason(for: error)
        return []
      }
      var result: [String] = []
      for name in names.sorted() where !name.hasPrefix(".") {
        let child = Self.join(relative, name)
        let childURL = root.appending(path: child)
        if Self.isFolder(childURL) {
          if recurse { result += matches(in: child, recurse: true, seen: &seen) }
        } else if childURL.pathExtension.lowercased() == "md" {
          switch read(childURL) {
          case .marker(marker): result.append(child)
          case .unreadable(let reason): blocked = reason
          case .marker, .noMarker, .missing: break
          }
        }
      }
      return result
    }

    if let url = Self.folderURL(folder, in: root), Self.isFolder(url) {
      var seen = Set<String>()
      let here = matches(in: folder, recurse: false, seen: &seen)
      if here.count == 1 { return .one(here[0]) }
      if here.count > 1 { return .unknown(.unclear) }
      // The vault walk below reads this folder again and reports what blocks it.
      blocked = nil
    }
    var seen = Set<String>()
    let all = matches(in: "", recurse: true, seen: &seen)
    if all.count == 1 { return .one(all[0]) }
    if all.count > 1 { return .unknown(.unclear) }
    if let blocked { return .unknown(blocked) }
    return .none
  }

  /// Reads the front matter and nothing after it.
  private func read(_ url: URL) -> Head {
    do {
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var data = try handle.read(upToCount: Self.headBytes) ?? Data()
      while true {
        var text = String(decoding: data, as: UTF8.self)
          .replacingOccurrences(of: "\r\n", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard text.hasPrefix("---\n") else { return .noMarker }
        let afterOpening = text.index(text.startIndex, offsetBy: 3)
        if let end = text.range(of: "\n---\n", range: afterOpening..<text.endIndex) {
          return format.marker(String(text[..<end.upperBound])).map(Head.marker) ?? .noMarker
        }
        // A long list of people can make the front matter longer than the first read.
        guard data.count < Self.longestFrontMatter,
          let more = try handle.read(upToCount: Self.headBytes), !more.isEmpty
        else { return .noMarker }
        data.append(more)
      }
    } catch {
      return Self.isMissing(error) ? .missing : .unreadable(Self.readReason(for: error))
    }
  }

  private func found(_ path: String, in root: URL) -> NoteLookup {
    let url = root.appending(path: path)
    do {
      return .found(
        WrittenNote(
          noteID: path, title: url.deletingPathExtension().lastPathComponent,
          version: Self.hash(try Data(contentsOf: url))))
    } catch {
      return .unknown(Self.readReason(for: error))
    }
  }

  // MARK: - Writing

  /// A hidden file with the whole text, on disk before it gets its real name.
  private func writeTemporary(_ data: Data, in folder: URL) throws -> URL {
    let url = folder.appending(path: ".enviousmeet-\(UUID().uuidString).tmp")
    let descriptor = open(Self.path(url), O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard descriptor >= 0 else { throw Self.posix(errno) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
    do {
      try handle.write(contentsOf: data)
      guard fsync(descriptor) == 0 else { throw Self.posix(errno) }
      try handle.close()
    } catch {
      try? handle.close()
      try? FileManager.default.removeItem(at: url)
      throw error
    }
    return url
  }

  /// Writes a new file and never replaces one. Returns the name it got, without the extension.
  private func placeNew(_ data: Data, named name: String, in folder: URL) throws -> String {
    let temporary = try writeTemporary(data, in: folder)
    defer { try? FileManager.default.removeItem(at: temporary) }
    for candidate in Self.numbered(name) {
      var taken = false
      try Self.coordinate(folder.appending(path: candidate + ".md"), options: []) { target in
        if renamex_np(Self.path(temporary), Self.path(target), UInt32(RENAME_EXCL)) != 0 {
          let code = errno
          guard code == EEXIST else { throw Self.posix(code) }
          taken = true
        }
      }
      if !taken { return candidate }
    }
    throw Self.posix(EEXIST)
  }

  /// Puts the old text in the Trash, as a file beside the note so that Put Back works.
  private func trashCopy(of data: Data, named name: String, in folder: URL) throws {
    let copy = folder.appending(path: try placeNew(data, named: name, in: folder) + ".md")
    do {
      try trash(copy)
    } catch {
      try? FileManager.default.removeItem(at: copy)
      throw error
    }
  }

  private static func coordinate(
    _ url: URL, options: NSFileCoordinator.WritingOptions, _ write: (URL) throws -> Void
  ) throws {
    var coordination: NSError?
    var result: Result<Void, any Error>?
    NSFileCoordinator().coordinate(
      writingItemAt: url, options: options, error: &coordination
    ) { granted in
      result = Result { try write(granted) }
    }
    if let coordination { throw coordination }
    guard let result else { throw posix(EIO) }
    try result.get()
  }

  // MARK: - Small things

  /// "Name", "Name 2", up to the last number.
  private static func numbered(_ name: String) -> [String] {
    [name] + (2...lastNumber).map { "\(name) \($0)" }
  }

  private static func isFileName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
  }

  private static func join(_ folder: String, _ name: String) -> String {
    folder.isEmpty ? name : folder + "/" + name
  }

  /// Nil for a path that could leave the vault.
  private static func folderURL(_ relative: String, in root: URL) -> URL? {
    if relative.isEmpty { return root }
    let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    return root.appending(path: relative)
  }

  private static func path(_ url: URL) -> String {
    var path = url.path(percentEncoded: false)
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    return path
  }

  private static func isFolder(_ url: URL) -> Bool {
    var isFolder: ObjCBool = false
    return FileManager.default.fileExists(atPath: path(url), isDirectory: &isFolder)
      && isFolder.boolValue
  }

  /// A linked folder is listed like any other.
  private static func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: path(folder.resolvingSymlinksInPath()))
  }

  private static func hash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func posix(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
  }

  private static func isMissing(_ error: any Error) -> Bool {
    let error = error as NSError
    return
      (error.domain == NSCocoaErrorDomain
      && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
      || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
  }

  /// Why a write failed.
  private static func reason(for error: any Error) -> NoteSendFailure {
    isPermission(error) ? .permissionRefused : .writeFailed
  }

  /// Why a read failed. Nothing was written, so it is never `.writeFailed`.
  private static func readReason(for error: any Error) -> NoteSendFailure {
    isPermission(error) ? .permissionRefused : .unclear
  }

  private static func isPermission(_ error: any Error) -> Bool {
    let error = error as NSError
    switch error.domain {
    case NSPOSIXErrorDomain:
      return error.code == Int(EACCES) || error.code == Int(EPERM)
    case NSCocoaErrorDomain:
      return error.code == NSFileReadNoPermissionError || error.code == NSFileWriteNoPermissionError
    default:
      return false
    }
  }
}
