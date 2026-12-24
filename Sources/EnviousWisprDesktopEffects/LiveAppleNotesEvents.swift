import AppKit
import EnviousWisprNoteApps
import Foundation

/// Apple Notes through raw Apple events (#5652). All requests run one at a time on a private
/// queue, and each waits at most 30 seconds for Notes. Notes is started hidden when needed.
public struct LiveAppleNotesEvents: AppleNotesEvents {
  private static let bundleID = "com.apple.Notes"
  private static let timeLimit: TimeInterval = 30
  /// Time for a started Notes to take events.
  private static let launchPause: TimeInterval = 2
  private static let queue = DispatchQueue(label: "com.enviouswispr.apple-notes")

  private let askUserIfNeeded: Bool

  /// `askUserIfNeeded`: macOS may show its permission question. Without it, a permission that was
  /// never given is a refusal.
  public init(askUserIfNeeded: Bool = false) {
    self.askUserIfNeeded = askUserIfNeeded
  }

  public func accounts() async -> AppleNotesAnswer<[AppleNotesAccount]> {
    await run {
      let all = Self.every("acct", .null())
      var ids = Self.strings(try Self.get(Self.property("ID  ", of: all)))
      let first = try? Self.string(of: "ID  ", Self.property("dfac", of: .null()))
      if let index = ids.firstIndex(where: { $0 == first }) {
        ids.insert(ids.remove(at: index), at: 0)
      }
      return try ids.map { accountID in
        let account = Self.object("acct", id: accountID)
        let folders = Self.every("cfol", account)
        let folderIDs = Self.strings(try Self.get(Self.property("ID  ", of: folders)))
        let names = Self.strings(try Self.get(Self.property("pnam", of: folders)))
        return AppleNotesAccount(
          id: accountID,
          name: try Self.string(of: "pnam", account),
          folders: zip(folderIDs, names).map {
            AppleNotesFolder(id: $0, name: $1, isRecentlyDeleted: Self.inRecentlyDeleted($1))
          })
      }
    }
  }

  public func makeFolder(named name: String, accountID: String) async -> AppleNotesAnswer<String> {
    await run {
      try Self.make(
        "cfol", in: Self.object("acct", id: accountID), property: "pnam", value: name)
    }
  }

  public func createNote(folderID: String, body: String) async -> AppleNotesAnswer<String> {
    await run {
      try Self.make("note", in: Self.object("cfol", id: folderID), property: "body", value: body)
    }
  }

  public func state(noteID: String) async -> AppleNotesAnswer<AppleNotesState> {
    await run {
      let note = Self.object("note", id: noteID)
      let folder = try Self.get(Self.property("cntr", of: note))
      let folderName = try Self.string(of: "pnam", folder)
      let locked = try Self.get(Self.property("pwpr", of: note)).booleanValue
      let body = locked ? "" : try Self.string(of: "body", note)
      guard let modified = try Self.get(Self.property("asmo", of: note)).dateValue else {
        throw Refused(code: Int(errAECoercionFail))
      }
      return AppleNotesState(
        body: body, modified: modified,
        isInRecentlyDeleted: Self.inRecentlyDeleted(folderName), isLocked: locked)
    }
  }

  /// Notes does not count a PDF as an attachment and does not show it in the HTML (macOS 27). The
  /// note's text has U+FFFC in the place of each item, a PDF too.
  public func embeddedItems(noteID: String) async -> AppleNotesAnswer<Int> {
    await run {
      let note = Self.object("note", id: noteID)
      let attachments = try Self.send("core", "cnte", note, [("kocl", Self.type("atts"))])
      let text = try Self.string(of: "text", note)
      return max(
        Int(attachments.int32Value), text.unicodeScalars.count(where: { $0 == "\u{FFFC}" }))
    }
  }

  public func setBody(noteID: String, body: String) async -> AppleNotesAnswer<Void> {
    await run {
      _ = try Self.send(
        "core", "setd", Self.property("body", of: Self.object("note", id: noteID)),
        [("data", NSAppleEventDescriptor(string: body))])
    }
  }

  public func delete(noteID: String) async -> AppleNotesAnswer<Void> {
    await run { _ = try Self.send("core", "delo", Self.object("note", id: noteID)) }
  }

  public func show(noteID: String) async -> AppleNotesAnswer<Void> {
    await run {
      _ = try Self.send("note", "show", Self.object("note", id: noteID))
      NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?
        .activate()
    }
  }

  public func notes(
    inFolder folderID: String, endingWith line: String
  ) async -> AppleNotesAnswer<[String]> {
    await run {
      let folder = Self.object("cfol", id: folderID)
      let count = try Self.send(
        "core", "cnte", folder, [("kocl", Self.type("note"))]
      ).int32Value
      guard count > 0 else { return [] }
      let texts = Self.strings(try Self.get(Self.property("text", of: Self.every("note", folder))))
      func ends(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(line)
      }
      return try texts.enumerated().filter { ends($0.element) }.compactMap { index, _ in
        let id = try Self.string(of: "ID  ", Self.element("note", at: index + 1, of: folder))
        // The folder can change between the two requests, so the note is read again by its id.
        return ends(try Self.string(of: "text", Self.object("note", id: id))) ? id : nil
      }
    }
  }

  // MARK: - Running

  private struct Refused: Error { let code: Int }
  private struct NoAnswer: Error {}

  private func run<Value: Sendable>(
    _ body: @escaping @Sendable () throws -> Value
  ) async -> AppleNotesAnswer<Value> {
    let ask = askUserIfNeeded
    return await withCheckedContinuation { continuation in
      Self.queue.async {
        do {
          try Self.prepare(askUserIfNeeded: ask)
          continuation.resume(returning: .answered(try body()))
        } catch let refused as Refused {
          continuation.resume(returning: .refused(code: refused.code))
        } catch {
          continuation.resume(returning: .noAnswer)
        }
      }
    }
  }

  /// Starts Notes hidden when it is not running, and checks the permission.
  private static func prepare(askUserIfNeeded: Bool) throws {
    if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
      try startNotes()
    }
    guard let target = NSAppleEventDescriptor(bundleIdentifier: bundleID).aeDesc else {
      throw Refused(code: Int(procNotFound))
    }
    let status = AEDeterminePermissionToAutomateTarget(
      target, typeWildCard, typeWildCard, askUserIfNeeded)
    switch status {
    case noErr: return
    // Not asked yet: nothing may be sent, the same as a refusal.
    case OSStatus(errAEEventWouldRequireUserConsent):
      throw Refused(code: Int(errAEEventNotPermitted))
    default: throw Refused(code: Int(status))
    }
  }

  private static func startNotes() throws {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      throw Refused(code: Int(procNotFound))
    }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.hides = true
    let done = DispatchSemaphore(value: 0)
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
      done.signal()
    }
    // A Notes that did not start makes the permission check answer that it is not running.
    if done.wait(timeout: .now() + timeLimit) == .success {
      Thread.sleep(forTimeInterval: launchPause)
    }
  }

  // MARK: - Apple events

  private static func code(_ text: String) -> UInt32 {
    text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
  }

  private static func type(_ name: String) -> NSAppleEventDescriptor {
    NSAppleEventDescriptor(typeCode: code(name))
  }

  private static func specifier(
    _ want: String, form: String, _ data: NSAppleEventDescriptor,
    of container: NSAppleEventDescriptor
  ) -> NSAppleEventDescriptor {
    let record = NSAppleEventDescriptor.record()
    record.setDescriptor(type(want), forKeyword: code("want"))
    record.setDescriptor(
      NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
    record.setDescriptor(data, forKeyword: code("seld"))
    record.setDescriptor(container, forKeyword: code("from"))
    return record.coerce(toDescriptorType: code("obj ")) ?? record
  }

  private static func property(
    _ name: String, of object: NSAppleEventDescriptor
  ) -> NSAppleEventDescriptor {
    specifier("prop", form: "prop", type(name), of: object)
  }

  private static func every(
    _ kind: String, _ container: NSAppleEventDescriptor
  ) -> NSAppleEventDescriptor {
    var all = code("all ")
    let ordinal =
      NSAppleEventDescriptor(descriptorType: code("abso"), bytes: &all, length: 4) ?? .null()
    return specifier(kind, form: "indx", ordinal, of: container)
  }

  private static func element(
    _ kind: String, at index: Int, of container: NSAppleEventDescriptor
  ) -> NSAppleEventDescriptor {
    specifier(kind, form: "indx", NSAppleEventDescriptor(int32: Int32(index)), of: container)
  }

  private static func object(_ kind: String, id: String) -> NSAppleEventDescriptor {
    specifier(kind, form: "ID  ", NSAppleEventDescriptor(string: id), of: .null())
  }

  private static func send(
    _ eventClass: String, _ eventID: String, _ direct: NSAppleEventDescriptor?,
    _ parameters: [(String, NSAppleEventDescriptor)] = []
  ) throws -> NSAppleEventDescriptor {
    let event = NSAppleEventDescriptor.appleEvent(
      withEventClass: code(eventClass), eventID: code(eventID),
      targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID),
      returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    if let direct { event.setParam(direct, forKeyword: code("----")) }
    for (keyword, value) in parameters { event.setParam(value, forKeyword: code(keyword)) }
    let reply: NSAppleEventDescriptor
    do {
      reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeLimit)
    } catch {
      throw failure((error as NSError).code)
    }
    if let number = reply.paramDescriptor(forKeyword: code("errn"))?.int32Value, number != 0 {
      throw failure(Int(number))
    }
    return reply.paramDescriptor(forKeyword: code("----")) ?? .null()
  }

  /// A time limit, or a Notes that went away mid-request, leaves the outcome unknown.
  private static func failure(_ number: Int) -> any Error {
    number == Int(errAETimeout) || number == Int(connectionInvalid)
      ? NoAnswer() : Refused(code: number)
  }

  private static func get(_ object: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
    try send("core", "getd", object)
  }

  private static func string(
    of name: String, _ object: NSAppleEventDescriptor
  ) throws -> String {
    guard let value = try get(property(name, of: object)).stringValue else {
      throw Refused(code: Int(errAECoercionFail))
    }
    return value
  }

  private static func strings(_ list: NSAppleEventDescriptor) -> [String] {
    guard list.numberOfItems > 0 else { return [] }
    return (1...list.numberOfItems).map { list.atIndex($0)?.stringValue ?? "" }
  }

  /// Makes a folder or note at the end of `container` and returns its id.
  private static func make(
    _ kind: String, in container: NSAppleEventDescriptor, property name: String, value: String
  ) throws -> String {
    let location = NSAppleEventDescriptor.record()
    location.setDescriptor(container, forKeyword: code("kobj"))
    location.setDescriptor(
      NSAppleEventDescriptor(enumCode: code("end ")), forKeyword: code("kpos"))
    let properties = NSAppleEventDescriptor.record()
    properties.setDescriptor(NSAppleEventDescriptor(string: value), forKeyword: code(name))
    let made = try send(
      "core", "crel", nil,
      [
        ("kocl", type(kind)),
        ("insh", location.coerce(toDescriptorType: code("insl")) ?? location),
        ("prdt", properties),
      ])
    // Without its id the new item cannot be named, although Notes made it.
    guard let id = try? string(of: "ID  ", made) else { throw NoAnswer() }
    return id
  }

  // MARK: - Recently Deleted

  private static let englishName = "Recently Deleted"

  private static func inRecentlyDeleted(_ folderName: String) -> AppleNotesInRecentlyDeleted {
    if folderName == englishName { return .yes }
    guard let names = recentlyDeletedNames else { return .cannotTell }
    return names.contains(folderName) ? .yes : .no
  }

  /// The folder's name in every language of Notes at once, because Notes gives no other sign of
  /// it and its language need not be ours. So a user's own folder with such a name is not shown.
  /// Nil when the list cannot be read.
  private static let recentlyDeletedNames: Set<String>? = {
    let table = URL(
      filePath:
        "/System/Library/PrivateFrameworks/NotesShared.framework/Resources/Localizable.loctable")
    guard let languages = NSDictionary(contentsOf: table) as? [String: Any] else { return nil }
    let names = languages.values.compactMap {
      ($0 as? [String: Any])?[englishName] as? String
    }
    return names.isEmpty ? nil : Set(names)
  }()
}
