import AppKit
import EnviousWisprServices

/// What a Keybinds row stores and refuses, for the screen and the dev control door alike (moved
/// out of `KeybindsSettingsView` by #3765 PR-C). The conflict policy stays in `ShortcutMatcher`;
/// what a key event MEANS stays in `HotkeyCapture`.
///
/// Nothing here claims the one-shot Globe guidance (`claimGlobeKeyGuidancePresentation`): only
/// a screen that then shows the popover may take it, so a write from anywhere else leaves it for
/// the user's own first Globe pick.
@MainActor
enum ShortcutSettings {
  /// Read `role`'s current whole binding from `settings` (#5109).
  static func binding(for role: ShortcutRole, in settings: SettingsManager) -> ShortcutBinding {
    settings.shortcutBindings[role]
  }

  /// Write `binding` to `role`'s stored settings without running validation (callers must validate
  /// via `commit` or `assign` first). Each optional record role (`allowsUnbound`) persists its whole
  /// binding atomically under one key, `.unbound` included; the five required roles persist their
  /// key code before their modifiers as before.
  static func write(
    _ binding: ShortcutBinding, to role: ShortcutRole, in settings: SettingsManager
  ) {
    switch role {
    case .recordUnpolished:
      settings.recordUnpolishedBinding = binding
      return
    case .recordTranslated:
      settings.recordTranslatedBinding = binding
      return
    case .toggleMeeting:
      settings.toggleMeetingBinding = binding
      return
    case .record, .cancel, .quickAdd, .pasteLast, .copyLast:
      break
    }
    guard case .keyboard(let keyCode, let modifiers) = binding else { return }
    switch role {
    case .record:
      settings.toggleKeyCode = keyCode
      settings.toggleModifiers = modifiers
    case .cancel:
      settings.cancelKeyCode = keyCode
      settings.cancelModifiers = modifiers
    case .quickAdd:
      settings.quickAddKeyCode = keyCode
      settings.quickAddModifiers = modifiers
    case .pasteLast:
      settings.pasteLastKeyCode = keyCode
      settings.pasteLastModifiers = modifiers
    case .copyLast:
      settings.copyLastKeyCode = keyCode
      settings.copyLastModifiers = modifiers
    case .recordUnpolished, .recordTranslated, .toggleMeeting:
      break
    }
  }

  /// A key code and modifiers given as numbers, with no key event around them (the dev control
  /// door): a modifier-only key code is a standalone modifier, anything else is a chord.
  nonisolated static func binding(keyCode: UInt16, modifiers: NSEvent.ModifierFlags)
    -> ShortcutBinding
  {
    ShortcutBinding.normalizedKeyboard(keyCode: keyCode, modifiers: modifiers)
  }

  /// Whether `candidate` may be saved as `role`'s whole binding, against the others as saved.
  static func refusal(
    assigning candidate: ShortcutBinding, to role: ShortcutRole, in settings: SettingsManager
  ) -> ShortcutRefusal? {
    ShortcutMatcher.refusal(assigning: candidate, to: role, in: settings.shortcutBindings)
  }

  /// Checks, then saves `candidate` atomically through `commit`, as a Keybinds capture does.
  @discardableResult
  static func assign(
    _ candidate: ShortcutBinding, to role: ShortcutRole, in settings: SettingsManager
  ) -> ShortcutRefusal? {
    commit(
      candidate,
      validate: { refusal(assigning: $0, to: role, in: settings) },
      write: { write($0, to: role, in: settings) })
  }

  /// The one checked save every shortcut takes: the recorder's capture, Reset/Clear, and `assign`.
  /// Returns the refusal, if any, and in that case writes nothing.
  @discardableResult
  static func commit(
    _ candidate: ShortcutBinding,
    validate: (ShortcutBinding) -> ShortcutRefusal?,
    write: (ShortcutBinding) -> Void
  ) -> ShortcutRefusal? {
    if let refused = validate(candidate) { return refused }
    write(candidate)
    return nil
  }
}
