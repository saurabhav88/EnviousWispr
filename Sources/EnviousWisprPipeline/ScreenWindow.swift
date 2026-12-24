import ApplicationServices
import EnviousWisprPostProcessing
import Foundation

/// The words in the focused window, from the text box outwards, and where each one came from (#5556
/// part 3).
///
/// Bounded in elements, characters and time. At a bound it stops and keeps what it has, so a large
/// window loses the parts that are far from the text box first.
struct ScreenWindow {
  private static let maxElements = 1_500
  private static let maxCharacters = 20_000
  /// A text box that does not say which part is visible gives this much on each side of the cursor.
  private static let besideCursor = 2_000
  private static let listPart = 100

  let system: ScreenReader.System
  /// Only an email has receiver fields.
  let isMail: Bool
  /// The time the next request may take, or nil when there must be no next request.
  let timeout: () -> Float?

  private var found: [ScreenItem] = []
  private var known: Set<String> = []
  private var characters = 0
  private var visited: Set<AXUIElement> = []
  private var frame: CGRect?

  init(system: ScreenReader.System, isMail: Bool, timeout: @escaping () -> Float?) {
    self.system = system
    self.isMail = isMail
    self.timeout = timeout
  }

  mutating func items(around box: AXUIElement) -> [ScreenItem] {
    if let window = element(values(box, [kAXWindowAttribute])[0]) {
      let about = values(window, [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute])
      add(.title, about[0])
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
        continue
      case kAXStaticTextRole:
        add(.text, values(next, [kAXValueAttribute])[0])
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

  /// To, Cc and Bcc, by the identifier of the field or by its label in small letters. The check of real
  /// mail apps before the merge may add a word here.
  private static let receiverIdentifiers: Set<String> = [
    "toTextField", "ccTextField", "bccTextField",
  ]
  private static let receiverLabels: Set<String> = [
    "to", "cc", "bcc", "to recipients", "cc recipients", "bcc recipients",
  ]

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
    if let visible = Self.range(about[0]), visible.length > 0, visible.length < length {
      return text(of: box, CFRange(location: visible.location, length: min(visible.length, most)))
    }
    guard length > most else { return values(box, [kAXValueAttribute])[0] }
    let start = max(0, (Self.range(about[1])?.location ?? 0) - Self.besideCursor)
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
