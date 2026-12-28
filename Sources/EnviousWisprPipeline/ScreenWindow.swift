import ApplicationServices
import EnviousWisprPostProcessing
import Foundation

/// The words in the focused window, from the text box outwards, and where each one came from (#5556
/// part 3).
///
/// Bounded in elements, characters and time. At a bound it stops and keeps what it has, so a large
/// window loses the parts that are far from the text box first. Slack with a long list at the side takes
/// about two seconds, so what is there is handed out on the way too.
struct ScreenWindow {
  private static let maxElements = 1_500
  private static let maxCharacters = 20_000
  /// A text box that does not say which part is visible gives this much on each side of the cursor.
  private static let besideCursor = 2_000
  private static let listPart = 100

  let system: ScreenReader.System
  let bundleID: String
  /// Only an email has receiver fields.
  let isMail: Bool
  /// The time the next request may take, or nil when there must be no next request.
  let timeout: () -> Float?
  /// Asked before each element. True: `found` is handed out now, and the read goes on.
  let isHandOut: () -> Bool
  let handOut: ([ScreenItem]) -> Void

  private var found: [ScreenItem] = []
  private var known: Set<String> = []
  private var characters = 0
  private var visited: Set<AXUIElement> = []
  private var frame: CGRect?

  init(
    system: ScreenReader.System, bundleID: String, isMail: Bool, timeout: @escaping () -> Float?,
    isHandOut: @escaping () -> Bool, handOut: @escaping ([ScreenItem]) -> Void
  ) {
    self.system = system
    self.bundleID = bundleID
    self.isMail = isMail
    self.timeout = timeout
    self.isHandOut = isHandOut
    self.handOut = handOut
  }

  mutating func items(around box: AXUIElement) -> [ScreenItem] {
    if let window = element(values(box, [kAXWindowAttribute])[0]) {
      let about = values(window, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute])
      add(Self.isTitledByTheChat(bundleID) ? .header : .title, about[0])
      frame = Self.frame(about[1], about[2])
    }
    for label in values(
      box, [kAXDescriptionAttribute, kAXTitleAttribute, kAXPlaceholderValueAttribute])
    {
      add(.boxLabel, label)
    }
    read(box)
    var about = values(box, [kAXRoleAttribute, kAXParentAttribute])
    while mayGoOn, about[0] as? String != kAXWindowRole, let outer = element(about[1]),
      visited.insert(outer).inserted
    {
      about = values(outer, [kAXRoleAttribute, kAXParentAttribute])
      // The other windows of the app were not in front of the user.
      if about[0] as? String == kAXApplicationRole { break }
      for child in children(of: outer, role: nil) { read(child) }
    }
    return found
  }

  private var mayGoOn: Bool {
    visited.count < Self.maxElements && characters < Self.maxCharacters && timeout() != nil
  }

  /// `top` and everything in it, in the order of the window.
  private mutating func read(_ top: AXUIElement) {
    var waiting = [top]
    while let next = waiting.popLast(), mayGoOn {
      if isHandOut() { handOut(found) }
      guard visited.insert(next).inserted else { continue }
      let about = values(
        next,
        [
          kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
          kAXIdentifierAttribute,
        ])
      let role = about[0] as? String
      guard about[1] as? String != kAXSecureTextFieldSubrole, !Self.isNoText.contains(role ?? ""),
        isInView(about[2], about[3])
      else { continue }
      let identifier = about[4] as? String
      switch role {
      case kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole:
        let isReceiver = isMail && isReceiverField(next, identifier)
        add(isReceiver ? .to : .text, visibleText(of: next))
        // Apple Mail: each receiver is a small field of its own in the field.
        for person in isReceiver ? children(of: next, role: role) : [] {
          add(.to, values(person, [kAXValueAttribute])[0])
        }
        continue
      case kAXStaticTextRole:
        // Messages has the rows of its list only as a description.
        let texts = values(next, [kAXValueAttribute, kAXDescriptionAttribute]).compactMap {
          $0 as? String
        }
        if let text = texts.first(where: { !$0.isEmpty }) {
          add(isMail && Self.isNameWithAddress(text) ? .to : .text, text as CFString)
          continue
        }
      default:
        for text in values(next, [kAXTitleAttribute, kAXDescriptionAttribute]) {
          add(identifier == Self.chatHeader ? .header : .text, text)
        }
      }
      waiting += children(of: next, role: role).reversed()
    }
  }

  private static let isNoText: Set<String> = [kAXScrollBarRole, kAXMenuBarRole]

  /// WhatsApp: the name at the top of the chat.
  private static let chatHeader = "NavigationBar_HeaderViewButton"

  /// Messages: the window has the name of the chat and nothing else as its title.
  private static func isTitledByTheChat(_ bundleID: String) -> Bool {
    bundleID == "com.apple.MobileSMS"
  }

  /// To, Cc and Bcc, by the identifier of the field (Outlook, Apple Mail) or by its label in small letters.
  private static let receiverIdentifiers: Set<String> = [
    "toTextField", "ccTextField", "bccTextField", "Mail.toField", "Mail.ccField", "Mail.bccField",
  ]
  private static let receiverLabels: Set<String> = [
    "to", "cc", "bcc", "to recipients", "cc recipients", "bcc recipients",
  ]

  /// Gmail: while the user is in the message, each receiver is a line of its own above it, "Danielle Brooks
  /// (danielle@example.com)".
  private static func isNameWithAddress(_ text: String) -> Bool {
    text.wholeMatch(of: /[^()@]+ \([^()@\s]+@[^()@\s]+\)/) != nil
  }

  private func isReceiverField(_ field: AXUIElement, _ identifier: String?) -> Bool {
    if let identifier, Self.receiverIdentifiers.contains(identifier) { return true }
    return values(field, [kAXDescriptionAttribute, kAXTitleAttribute]).contains {
      guard let label = ($0 as? String)?.lowercased() else { return false }
      return Self.receiverLabels.contains(label.hasSuffix(":") ? String(label.dropLast()) : label)
    }
  }

  private mutating func add(_ part: ScreenItem.Part, _ value: CFTypeRef?) {
    guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !text.isEmpty, characters < Self.maxCharacters,
      // A row often repeats the words of its cells.
      known.insert(part.rawValue + text).inserted
    else { return }
    let kept = String(text.prefix(Self.maxCharacters - characters))
    characters += kept.count
    found.append(ScreenItem(part, kept))
  }

  /// The visible part, else the part around the cursor, else a text that is short anyway.
  private func visibleText(of box: AXUIElement) -> CFTypeRef? {
    let about = values(
      box,
      [
        "AXVisibleCharacterRange", kAXSelectedTextRangeAttribute, kAXNumberOfCharactersAttribute,
      ])
    let most = Self.besideCursor * 2
    let length = about[2] as? Int ?? 0
    // The app sends these places. One outside the text says nothing: "no cursor" is the largest number.
    if let visible = Self.range(about[0]), visible.location >= 0, visible.location < length,
      visible.length > 0, visible.length < length
    {
      let shown = min(visible.length, most, length - visible.location)
      return text(of: box, CFRange(location: visible.location, length: shown))
    }
    guard length > most else { return values(box, [kAXValueAttribute])[0] }
    let cursor = Self.range(about[1])?.location ?? 0
    let start = (0...length).contains(cursor) ? max(0, cursor - Self.besideCursor) : 0
    return text(of: box, CFRange(location: start, length: min(most, length - start)))
  }

  private func text(of box: AXUIElement, _ range: CFRange) -> CFTypeRef? {
    timeout().flatMap { system.text(box, range, $0) } as CFTypeRef?
  }

  /// A long table gives the rows it shows, not all of them.
  private func children(of parent: AXUIElement, role: String?) -> [AXUIElement] {
    let shown =
      switch role {
      case kAXTableRole, kAXOutlineRole: all(kAXVisibleRowsAttribute, of: parent)
      case kAXListRole: all(kAXVisibleChildrenAttribute, of: parent)
      default: [AXUIElement]()
      }
    return shown.isEmpty ? all(kAXChildrenAttribute, of: parent) : shown
  }

  private func all(_ name: String, of parent: AXUIElement) -> [AXUIElement] {
    var all: [AXUIElement] = []
    while all.count < Self.maxElements - visited.count, let timeout = timeout() {
      let part = system.list(parent, name, all.count..<all.count + Self.listPart, timeout)
      all += part
      if part.count < Self.listPart { break }
    }
    return all
  }

  private func values(_ element: AXUIElement, _ names: [String]) -> [CFTypeRef?] {
    timeout().map { system.values(element, names, $0) } ?? names.map { _ in nil }
  }

  /// A web page lists what is scrolled away too. Something without a size may still hold something.
  private func isInView(_ position: CFTypeRef?, _ size: CFTypeRef?) -> Bool {
    guard let frame, let own = Self.frame(position, size), own.width > 0, own.height > 0 else {
      return true
    }
    return frame.intersects(own)
  }

  private func element(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXUIElement.self)
  }

  private static func frame(_ position: CFTypeRef?, _ size: CFTypeRef?) -> CGRect? {
    var rect = CGRect.zero
    guard let position = axValue(position), let size = axValue(size),
      AXValueGetValue(position, .cgPoint, &rect.origin), AXValueGetValue(size, .cgSize, &rect.size)
    else { return nil }
    return rect
  }

  private static func range(_ value: CFTypeRef?) -> CFRange? {
    var range = CFRange()
    guard let value = axValue(value), AXValueGetValue(value, .cfRange, &range) else { return nil }
    return range
  }

  private static func axValue(_ value: CFTypeRef?) -> AXValue? {
    guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    return unsafeDowncast(value, to: AXValue.self)
  }
}
