import AppKit
import CoreFoundation
import CoreGraphics
import EnviousWisprCore

/// Modifier key codes that can act as standalone hotkeys.
/// These are the physical key codes reported by NSEvent / Carbon for each modifier key.
public enum ModifierKeyCodes {
  public static let leftCommand: UInt16 = 55
  public static let rightCommand: UInt16 = 54
  public static let leftOption: UInt16 = 58
  public static let rightOption: UInt16 = 61
  public static let leftShift: UInt16 = 56
  public static let rightShift: UInt16 = 60
  public static let leftControl: UInt16 = 59
  public static let rightControl: UInt16 = 62
  /// The Globe / Fn key (`kVK_Function`). Measured on real hardware (#1987): it
  /// emits `.flagsChanged` with `.function` present on press and absent on
  /// release, seen by the same NSEvent monitors the other eight use.
  package static let globe: UInt16 = 63

  /// The ONE mapping of standalone modifier key code to the flag it sets while held.
  ///
  /// Membership and flag are the same fact, so they are stored once. Before #1987
  /// this fact lived in two private switches, one on the dispatch path and one on
  /// the capture view, plus a separately maintained membership list, so adding a
  /// key meant remembering all three. Deriving
  /// membership from the mapping makes "a member with no flag" unrepresentable
  /// rather than merely guarded: that state would make `flags.contains(flag)` true
  /// on release as well as press, so push-to-talk would start recording and never
  /// stop.
  private static let flagsByKeyCode: [UInt16: NSEvent.ModifierFlags] = [
    leftCommand: .command, rightCommand: .command,
    leftOption: .option, rightOption: .option,
    leftShift: .shift, rightShift: .shift,
    leftControl: .control, rightControl: .control,
    globe: .function,
  ]

  public static let all: Set<UInt16> = Set(flagsByKeyCode.keys)

  /// Returns true if the given key code is a standalone modifier key.
  public static func isModifierOnly(_ keyCode: UInt16) -> Bool {
    flagsByKeyCode[keyCode] != nil
  }

  /// The modifier flag this standalone key sets while held, or nil if the key code
  /// is not a standalone modifier.
  ///
  /// Optional by design. An empty-set return would be indistinguishable from a real
  /// flag to `OptionSet.contains`, which is a superset test: `anything.contains([])`
  /// is always true.
  package static func flag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
    flagsByKeyCode[keyCode]
  }

  /// Caps Lock (`kVK_CapsLock`). Not a standalone modifier hotkey, and never a held key.
  package static let capsLock: UInt16 = 57

  /// Whether this key takes part in held-ordinary-key tracking: the ONE membership test (event
  /// admission, boundary readings and the keys a boundary asks about; a reading never adds a key,
  /// #5234). Standalone modifiers are tracked by their flags instead. Caps Lock is excluded
  /// because `CGEventSource.keyState` answers it down for as long as Caps Lock is switched on, which
  /// refused every push-to-talk start until it was switched off (#4642).
  package static func isHeldOrdinaryKey(_ keyCode: UInt16) -> Bool {
    flag(for: keyCode) == nil && keyCode != capsLock
  }

}

/// Single eligibility and family-metadata authority for Sticky Keys single-modifier Toggle tap (#5060).
///
/// Only bare `Option` (Left `58`, Right `61`) and bare `Control` (Left `59`, Right `62`) are
/// eligible. `Command` and `Shift` are excluded so Cmd+V paste, system shortcuts, capitalization,
/// and macOS's 5x-Shift Sticky Keys shortcut are never intercepted; `Globe` is untouched by
/// `IOHIDKeyboardFilter::processStickyKeys`.
package enum StickyKeysModifierPolicy {
  package struct FamilyInfo: Sendable, Equatable {
    package let keyCode: UInt16
    package let leftKeyCode: UInt16
    package let rightKeyCode: UInt16
    package let flag: NSEvent.ModifierFlags
    package let cgFlag: CGEventFlags
    package let familySideBits: UInt64
    package let stripBits: UInt64

    package init(
      keyCode: UInt16, leftKeyCode: UInt16, rightKeyCode: UInt16,
      flag: NSEvent.ModifierFlags, cgFlag: CGEventFlags, familySideBits: UInt64
    ) {
      self.keyCode = keyCode
      self.leftKeyCode = leftKeyCode
      self.rightKeyCode = rightKeyCode
      self.flag = flag
      self.cgFlag = cgFlag
      self.familySideBits = familySideBits
      self.stripBits = UInt64(flag.rawValue) | familySideBits
    }
  }

  package static func isSupportedBareModifier(
    keyCode: UInt16, modifiers: NSEvent.ModifierFlags
  ) -> Bool {
    guard modifiers.isEmpty else { return false }
    switch keyCode {
    case ModifierKeyCodes.leftOption, ModifierKeyCodes.rightOption,
      ModifierKeyCodes.leftControl, ModifierKeyCodes.rightControl:
      return true
    default:
      return false
    }
  }

  package static func isSupportedBareModifier(_ binding: ShortcutBinding) -> Bool {
    guard case .keyboard(let keyCode, let modifiers) = binding else { return false }
    return isSupportedBareModifier(keyCode: keyCode, modifiers: modifiers)
  }

  package static func familyInfo(for binding: ShortcutBinding) -> FamilyInfo? {
    guard case .keyboard(let keyCode, let modifiers) = binding,
      isSupportedBareModifier(keyCode: keyCode, modifiers: modifiers)
    else { return nil }
    let sideBits = KeyStateTracker.familySideBits(forKey: keyCode)
    switch keyCode {
    case ModifierKeyCodes.leftOption, ModifierKeyCodes.rightOption:
      return FamilyInfo(
        keyCode: keyCode,
        leftKeyCode: ModifierKeyCodes.leftOption,
        rightKeyCode: ModifierKeyCodes.rightOption,
        flag: .option,
        cgFlag: .maskAlternate,
        familySideBits: sideBits)
    case ModifierKeyCodes.leftControl, ModifierKeyCodes.rightControl:
      return FamilyInfo(
        keyCode: keyCode,
        leftKeyCode: ModifierKeyCodes.leftControl,
        rightKeyCode: ModifierKeyCodes.rightControl,
        flag: .control,
        cgFlag: .maskControl,
        familySideBits: sideBits)
    default:
      return nil
    }
  }

  /// What one macOS Sticky Keys transition (`NX_SUBTYPE_STICKYKEYS_*`, `IOLLEvent.h`) means for
  /// a record family (#5060). macOS reports Sticky Keys per modifier family, already merged across
  /// left and right keys, so the subtype is the whole truth: Option is `ALTERNATE`, Control is
  /// `CONTROL`. Measured on macOS 27.3 (run 20261211-091817-5060, `capture/ENUMERATION.md`):
  /// three taps give `DOWN`, `LOCK`, `UP`; a latch released by typing gives `DOWN`, `UP`.
  package enum StickyTransition: Sendable, Equatable {
    /// The family latched: a tap from clear (`*_DOWN`).
    case latched
    /// The family locked: a second tap (`*_LOCK`). No `flagsChanged` accompanies it.
    case locked
    /// The family released (`*_UP`): the unlock tap from a lock, or a latch that typing or a
    /// click used up.
    case released
    /// Sticky Keys itself turned on or off (`ON`, `OFF`); every family is clear.
    case reset
  }

  /// `NX_SUBTYPE_STICKYKEYS_*` subtypes span `ON` (100) through `FN_UP` (134).
  package static let stickyKeysSubtypes = 100...134
  package static let stickyKeysOffSubtype = 101
  private static let stickyKeysOn = 100
  private static let stickyDown = 110
  private static let stickyLock = 120
  private static let stickyUp = 130
  /// Offset of a family within each `DOWN`/`LOCK`/`UP` block: `SHIFT` 0, `CONTROL` 1,
  /// `ALTERNATE` 2, `COMMAND` 3, `FN` 4.
  private static func stickyFamilyOffset(_ flag: NSEvent.ModifierFlags) -> Int? {
    switch flag {
    case .control: return 1
    case .option: return 2
    default: return nil
    }
  }

  package static func stickyTransition(
    subtype: Int, family flag: NSEvent.ModifierFlags
  ) -> StickyTransition? {
    if subtype == stickyKeysOn || subtype == stickyKeysOffSubtype { return .reset }
    guard let offset = stickyFamilyOffset(flag) else { return nil }
    switch subtype {
    case stickyDown + offset: return .latched
    case stickyLock + offset: return .locked
    case stickyUp + offset: return .released
    default: return nil
    }
  }

  package static func activeRecordFamily(
    enabled: Bool, mode: RecordingMode, record: ShortcutBinding
  ) -> NSEvent.ModifierFlags? {
    guard enabled, mode == .toggle, let info = familyInfo(for: record) else { return nil }
    return info.flag
  }
}

/// Live macOS Universal Access Sticky Keys preference reader (#5060).
///
/// Synchronizes `com.apple.universalaccess` before reading `stickyKey`; never call on the
/// `CGEventTap` callback thread.
package enum StickyKeysStatus {
  private static let domain = "com.apple.universalaccess"
  private static let key = "stickyKey"

  package static var isOn: Bool {
    let cfDomain = domain as CFString
    CFPreferencesAppSynchronize(cfDomain)
    return CFPreferencesCopyAppValue(key as CFString, cfDomain) as? Bool ?? false
  }
}

/// Converts key codes and modifiers to human-readable symbols
public enum KeySymbols {
  /// Convert modifier flags to symbol string (e.g., "⌘⌥⇧⌃")
  public static func symbolsForModifiers(_ flags: NSEvent.ModifierFlags) -> String {
    var symbols = ""
    if flags.contains(.control) { symbols += "⌃" }
    if flags.contains(.option) { symbols += "⌥" }
    if flags.contains(.shift) { symbols += "⇧" }
    if flags.contains(.command) { symbols += "⌘" }
    return symbols
  }

  /// Convert key code to readable name
  public static func nameForKeyCode(_ keyCode: UInt16) -> String {
    if let name = knownName(for: keyCode) { return name }
    return String(
      localized: "keyName.unknown",
      defaultValue: "Key \(String(keyCode))",
      comment: "Last-resort keyboard key name. %@ is the numeric key code.")
  }

  /// The key's name, or nil for a key code this table does not know. Callers decide on this,
  /// never on the text of the fallback, which becomes translatable (#3142).
  package static func knownName(for keyCode: UInt16) -> String? {
    switch keyCode {
    case 0: return "A"
    case 1: return "S"
    case 2: return "D"
    case 3: return "F"
    case 4: return "H"
    case 5: return "G"
    case 6: return "Z"
    case 7: return "X"
    case 8: return "C"
    case 9: return "V"
    case 11: return "B"
    case 12: return "Q"
    case 13: return "W"
    case 14: return "E"
    case 15: return "R"
    case 16: return "Y"
    case 17: return "T"
    case 18: return "1"
    case 19: return "2"
    case 20: return "3"
    case 21: return "4"
    case 22: return "6"
    case 23: return "5"
    case 24: return "="
    case 25: return "9"
    case 26: return "7"
    case 27: return "-"
    case 28: return "8"
    case 29: return "0"
    case 30: return "]"
    case 31: return "O"
    case 32: return "U"
    case 33: return "["
    case 34: return "I"
    case 35: return "P"
    case 36:
      return String(
        localized: "keyName.return", defaultValue: "Return",
        comment: "Keyboard key name shown in keybind labels. The Return (Enter) key.")
    case 37: return "L"
    case 38: return "J"
    case 39: return "'"
    case 40: return "K"
    case 41: return ";"
    case 42: return "\\"
    case 43: return ","
    case 44: return "/"
    case 45: return "N"
    case 46: return "M"
    case 47: return "."
    case 48:
      return String(
        localized: "keyName.tab", defaultValue: "Tab",
        comment: "Keyboard key name shown in keybind labels. The Tab key.")
    case 49:
      return String(
        localized: "keyName.space", defaultValue: "Space",
        comment: "Keyboard key name shown in keybind labels. The space bar.")
    case 50: return "`"
    case 51:
      return String(
        localized: "keyName.delete", defaultValue: "Delete",
        comment:
          "Keyboard key name shown in keybind labels. The Delete (backspace) key, not the action.")
    case 53:
      return String(
        localized: "keyName.escape", defaultValue: "Escape",
        comment: "Keyboard key name shown in keybind labels. The Escape key.")
    case 96: return "F5"
    case 97: return "F6"
    case 98: return "F7"
    case 99: return "F3"
    case 100: return "F8"
    case 101: return "F9"
    case 103: return "F11"
    case 105: return "F13"
    case 107: return "F14"
    case 109: return "F10"
    case 111: return "F12"
    case 113: return "F15"
    case 118: return "F4"
    case 119:
      return String(
        localized: "keyName.end", defaultValue: "End",
        comment: "Keyboard key name shown in keybind labels. The End key.")
    case 120: return "F2"
    case 121:
      return String(
        localized: "keyName.pageDown", defaultValue: "Page Down",
        comment: "Keyboard key name shown in keybind labels. The Page Down key.")
    case 122: return "F1"
    case 123: return "←"
    case 124: return "→"
    case 125: return "↓"
    case 126: return "↑"
    default: return nil
    }
  }

  /// Format a complete hotkey as readable string (e.g., "⌥ Space").
  ///
  /// When the keyCode is a modifier key and modifiers is empty the hotkey is
  /// treated as modifier-only and formatted via `formatModifierOnly`.
  public static func format(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
    // Modifier-only hotkey: keyCode is itself a modifier key, no additional modifiers.
    if ModifierKeyCodes.isModifierOnly(keyCode) && modifiers.isEmpty {
      return formatModifierOnly(modifiers, keyCode: keyCode)
    }
    let modSymbols = symbolsForModifiers(modifiers)
    let keyName = nameForKeyCode(keyCode)
    if modSymbols.isEmpty {
      return keyName
    }
    return "\(modSymbols) \(keyName)"
  }

  /// Alias for `format` — used by HotkeyService for display strings.
  public static func formatHotkey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String {
    format(keyCode: keyCode, modifiers: modifiers)
  }

  /// Spoken projection of a shortcut, for accessibility VALUES only.
  ///
  /// Separate from `format` because the visible label leads with an emoji, and a
  /// screen reader announcing "globe showing Europe-Africa Globe (Fn)" is worse
  /// than useless to the person this key most helps. Presentation-only: nothing
  /// may key behaviour off the returned string.
  package static func accessibilityDescription(
    keyCode: UInt16,
    modifiers: NSEvent.ModifierFlags
  ) -> String {
    if keyCode == ModifierKeyCodes.globe {
      return String(
        localized: "keyName.globe.spoken", defaultValue: "Globe or Function key",
        comment: "VoiceOver name of the Globe (Fn) key; no symbols.")
    }
    return format(keyCode: keyCode, modifiers: modifiers)
  }

  /// Format just modifiers for push-to-talk display.
  /// When a keyCode is provided the label distinguishes left vs. right physical keys.
  public static func formatModifierOnly(_ flags: NSEvent.ModifierFlags, keyCode: UInt16? = nil)
    -> String
  {
    if let kc = keyCode {
      switch kc {
      case 55:
        return String(
          localized: "keyName.leftCommand", defaultValue: "Left ⌘",
          comment:
            "Keyboard key name shown in keybind labels. The left Command key; keep the symbol.")
      case 54:
        return String(
          localized: "keyName.rightCommand", defaultValue: "Right ⌘",
          comment:
            "Keyboard key name shown in keybind labels. The right Command key; keep the symbol.")
      case 58:
        return String(
          localized: "keyName.leftOption", defaultValue: "Left ⌥",
          comment:
            "Keyboard key name shown in keybind labels. The left Option key; keep the symbol.")
      case 61:
        return String(
          localized: "keyName.rightOption", defaultValue: "Right ⌥",
          comment:
            "Keyboard key name shown in keybind labels. The right Option key; keep the symbol.")
      case 56:
        return String(
          localized: "keyName.leftShift", defaultValue: "Left ⇧",
          comment: "Keyboard key name shown in keybind labels. The left Shift key; keep the symbol."
        )
      case 60:
        return String(
          localized: "keyName.rightShift", defaultValue: "Right ⇧",
          comment:
            "Keyboard key name shown in keybind labels. The right Shift key; keep the symbol.")
      case 59:
        return String(
          localized: "keyName.leftControl", defaultValue: "Left ⌃",
          comment:
            "Keyboard key name shown in keybind labels. The left Control key; keep the symbol.")
      case 62:
        return String(
          localized: "keyName.rightControl", defaultValue: "Right ⌃",
          comment:
            "Keyboard key name shown in keybind labels. The right Control key; keep the symbol.")
      // The Globe key is a single physical key, so unlike the eight above it
      // carries no Left/Right qualifier. Both names are deliberate: macOS System
      // Settings calls it the globe key and draws 🌐, which is what our setup
      // guidance tells the user to look for, while "Fn" is what is printed on the
      // keyboard and what users arrive saying from other dictation apps.
      case 63:
        return String(
          localized: "keyName.globe", defaultValue: "🌐 Globe (Fn)",
          comment:
            "Keyboard key name shown in keybind labels. The Globe key, also labelled Fn; keep the emoji and Fn."
        )
      default: break
      }
    }
    // Fall through to side-blind display
    if flags.contains(.option) && flags.rawValue == NSEvent.ModifierFlags.option.rawValue {
      return String(
        localized: "keyName.option", defaultValue: "⌥ Option",
        comment: "Keyboard key name shown in keybind labels. The Option key; keep the symbol.")
    }
    if flags.contains(.command) && flags.rawValue == NSEvent.ModifierFlags.command.rawValue {
      return String(
        localized: "keyName.command", defaultValue: "⌘ Command",
        comment: "Keyboard key name shown in keybind labels. The Command key; keep the symbol.")
    }
    if flags.contains(.control) && flags.rawValue == NSEvent.ModifierFlags.control.rawValue {
      return String(
        localized: "keyName.control", defaultValue: "⌃ Control",
        comment: "Keyboard key name shown in keybind labels. The Control key; keep the symbol.")
    }
    if flags.contains(.shift) && flags.rawValue == NSEvent.ModifierFlags.shift.rawValue {
      return String(
        localized: "keyName.shift", defaultValue: "⇧ Shift",
        comment: "Keyboard key name shown in keybind labels. The Shift key; keep the symbol.")
    }
    return symbolsForModifiers(flags)
  }
}
