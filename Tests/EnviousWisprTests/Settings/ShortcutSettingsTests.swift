import AppKit
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #3765 PR-C: what a Keybinds row saves and refuses, which the dev control door now calls too.
///
/// When this fails, a Keybinds row saves a shortcut into another row's fields, saves half of a
/// refused shortcut, lets two rows share one key, or a shortcut written from outside the screen
/// uses up the one-time Globe key explanation the user never saw.
@MainActor
@Suite(.tags(.productOutcome))
struct ShortcutSettingsTests {
  private static func settings() -> SettingsManager {
    SettingsManager(defaults: TestDefaults.suite("ew.tests.3765.shortcut.\(UUID().uuidString)")!)
  }

  private func flagsChanged(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(
      with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
      keyCode: keyCode)!
  }

  private func keyDown(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false,
      keyCode: keyCode)!
  }

  private func binding(_ event: NSEvent) -> ShortcutBinding {
    let captured = HotkeyCapture.binding(for: event)
    return .keyboard(keyCode: captured.keyCode, modifiers: captured.modifiers)
  }

  @Test("each row saves into its own setting, recording into the toggle pair")
  func eachRoleWritesItsOwnPair() {
    let s = Self.settings()
    // F1 to F7 with Control-Option: no default and no Mac shortcut uses them.
    let codes: [ShortcutRole: UInt16] = [
      .record: 122, .cancel: 120, .recordUnpolished: 97, .recordTranslated: 98, .quickAdd: 99,
      .pasteLast: 118, .copyLast: 96, .toggleMeeting: 101,
    ]
    for role in ShortcutRole.allCases {
      let code = codes[role]!
      #expect(
        ShortcutSettings.assign(
          .keyboard(keyCode: code, modifiers: [.control, .option]), to: role, in: s) == nil,
        "\(role)")
    }
    #expect(s.toggleKeyCode == 122 && s.toggleModifiers == [.control, .option])
    #expect(s.cancelKeyCode == 120 && s.cancelModifiers == [.control, .option])
    #expect(s.recordUnpolishedBinding == .keyboard(keyCode: 97, modifiers: [.control, .option]))
    #expect(s.recordTranslatedBinding == .keyboard(keyCode: 98, modifiers: [.control, .option]))
    #expect(s.quickAddKeyCode == 99 && s.quickAddModifiers == [.control, .option])
    #expect(s.pasteLastKeyCode == 118 && s.pasteLastModifiers == [.control, .option])
    #expect(s.copyLastKeyCode == 96 && s.copyLastModifiers == [.control, .option])
    for role in ShortcutRole.allCases {
      #expect(
        s.shortcutBindings[role]
          == .keyboard(keyCode: codes[role]!, modifiers: [.control, .option]))
    }
  }

  @Test("an allowed shortcut saves the key code, then the modifiers")
  func writeOrder() {
    let s = Self.settings()
    var changed: [SettingsManager.SettingKey] = []
    s.onChange = { changed.append($0) }
    #expect(
      ShortcutSettings.assign(
        .keyboard(keyCode: 2, modifiers: [.command, .shift]), to: .copyLast, in: s)
        == nil)
    #expect(changed == [.copyLastKeyCode, .copyLastModifiers])
  }

  @Test("a standard Mac shortcut is refused for every row and saves nothing")
  func systemShortcutRefused() {
    for role in ShortcutRole.allCases {
      let s = Self.settings()
      let before = s.shortcutBindings
      var changes = 0
      s.onChange = { _ in changes += 1 }
      #expect(
        ShortcutSettings.assign(.keyboard(keyCode: 8, modifiers: [.command]), to: role, in: s)
          == .systemShortcut, "\(role)")
      #expect(changes == 0)
      #expect(s.shortcutBindings == before)
    }
  }

  @Test("another row's exact shortcut is refused, naming that row")
  func duplicateRefused() {
    let s = Self.settings()
    let pasteLast = s.shortcutBindings.pasteLast
    #expect(
      ShortcutSettings.refusal(assigning: pasteLast, to: .quickAdd, in: s) == .sameAs(.pasteLast))
    #expect(ShortcutSettings.assign(pasteLast, to: .quickAdd, in: s) == .sameAs(.pasteLast))
    #expect(s.quickAddKeyCode == ShortcutRole.quickAdd.defaultKeyCode)
    #expect(s.quickAddModifiers == ShortcutRole.quickAdd.defaultModifiers)
    #expect(
      ShortcutSettings.refusal(assigning: s.shortcutBindings.quickAdd, to: .quickAdd, in: s) == nil,
      "a row's own shortcut is not a clash with itself")
  }

  @Test("a clash with a more important row is refused; with a less important one it is allowed")
  func modifierConflictIsDirectional() {
    let s = Self.settings()
    // Recording is bare Right Option by default: Option-K under Add a word could never fire.
    #expect(
      ShortcutSettings.assign(.keyboard(keyCode: 40, modifiers: [.option]), to: .quickAdd, in: s)
        == .modifierConflict(.record))
    #expect(s.quickAddKeyCode == ShortcutRole.quickAdd.defaultKeyCode)
    // Recording on bare Right Control is allowed although Paste Last needs Control: higher wins.
    #expect(
      ShortcutSettings.assign(
        .keyboard(keyCode: ModifierKeyCodes.rightControl, modifiers: []), to: .record, in: s) == nil
    )
    #expect(s.toggleKeyCode == ModifierKeyCodes.rightControl && s.toggleModifiers == [])
  }

  @Test("a captured lone modifier saves no modifiers; a captured chord keeps only the four")
  func capturedEventsNormalize() {
    let s = Self.settings()
    // A press reports the key's own flag; storing it would need the key held to press it.
    let lone = binding(flagsChanged(ModifierKeyCodes.rightCommand, [.command]))
    #expect(lone == .keyboard(keyCode: ModifierKeyCodes.rightCommand, modifiers: []))
    #expect(ShortcutSettings.assign(lone, to: .record, in: s) == nil)
    #expect(s.toggleKeyCode == ModifierKeyCodes.rightCommand && s.toggleModifiers == [])

    let chord = binding(keyDown(40, [.control, .shift, .capsLock, .function]))
    #expect(chord == .keyboard(keyCode: 40, modifiers: [.control, .shift]))
    #expect(ShortcutSettings.assign(chord, to: .quickAdd, in: s) == nil)
    #expect(s.quickAddKeyCode == 40 && s.quickAddModifiers == [.control, .shift])
  }

  @Test("saving Globe to recording leaves the one-time Globe explanation for the screen")
  func assignLeavesGlobeClaim() {
    let s = Self.settings()
    #expect(
      ShortcutSettings.assign(
        .keyboard(keyCode: ModifierKeyCodes.globe, modifiers: []), to: .record, in: s)
        == nil)
    #expect(s.toggleKeyCode == ModifierKeyCodes.globe)
    #expect(s.claimGlobeKeyGuidancePresentation(for: ModifierKeyCodes.globe), "still unclaimed")
    #expect(!s.claimGlobeKeyGuidancePresentation(for: ModifierKeyCodes.globe), "claimed once")
  }

  @Test("the whole-binding reader returns what the row shows")
  func fieldsReadTheSavedPair() {
    let s = Self.settings()
    for role in ShortcutRole.allCases {
      #expect(ShortcutSettings.binding(for: role, in: s) == s.shortcutBindings[role], "\(role)")
    }
  }

  @Test("the shared save asks first, then writes the whole binding once")
  func commitOrder() {
    var events: [String] = []
    let candidate = ShortcutBinding.keyboard(keyCode: 2, modifiers: [.command, .shift])
    let refused = ShortcutSettings.commit(
      candidate,
      validate: {
        events.append("validate \($0 == candidate)")
        return .sameAs(.record)
      },
      write: { _ in events.append("write") })
    #expect(refused == .sameAs(.record))
    #expect(events == ["validate true"], "a refusal writes nothing")

    events = []
    let allowed = ShortcutSettings.commit(
      candidate,
      validate: { _ in
        events.append("validate")
        return nil
      },
      write: { events.append("write \($0 == candidate)") })
    #expect(allowed == nil)
    #expect(events == ["validate", "write true"])
  }

  @Test("recordUnpolishedBinding persists atomically, handles ANSI A and corrupt data, and clears")
  func unpolishedBindingPersistenceAndClear() {
    let suiteName = "ew.tests.5109.unpolished.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(suiteName)!
    let s = SettingsManager(defaults: defaults)
    #expect(s.recordUnpolishedBinding == .unbound)

    var changed: [SettingsManager.SettingKey] = []
    s.onChange = { changed.append($0) }

    // ANSI A (keyCode == 0) with Control-Shift (no Option, since primary Record defaults to bare Right Option).
    let ansiAChord = ShortcutBinding.keyboard(keyCode: 0, modifiers: [.control, .shift])
    #expect(ShortcutSettings.assign(ansiAChord, to: .recordUnpolished, in: s) == nil)
    #expect(changed == [.recordUnpolishedBinding])
    #expect(SettingsManager(defaults: defaults).recordUnpolishedBinding == ansiAChord)

    // Required shortcut refuses Clear; optional shortcut clears and restores displaced lower role.
    #expect(ShortcutSettings.assign(.unbound, to: .record, in: s) == .requiredShortcut)
    #expect(s.toggleKeyCode == ShortcutRole.record.defaultKeyCode)

    let rightCmd = ShortcutBinding.keyboard(keyCode: ModifierKeyCodes.rightCommand, modifiers: [])
    #expect(ShortcutSettings.assign(rightCmd, to: .recordUnpolished, in: s) == nil)
    #expect(!ShortcutMatcher.ownsItsBinding(.pasteLast, in: s.shortcutBindings))
    #expect(ShortcutSettings.assign(.unbound, to: .recordUnpolished, in: s) == nil)
    #expect(s.recordUnpolishedBinding == .unbound)
    #expect(ShortcutMatcher.ownsItsBinding(.pasteLast, in: s.shortcutBindings))
    #expect(SettingsManager(defaults: defaults).recordUnpolishedBinding == .unbound)

    // Corrupt / modifiers-only / Bool-typed / 2^64-overflow defaults values load cleanly as .unbound.
    for bad in [
      ["modifiers": 123] as Any,
      ["keyCode": true, "modifiers": 0] as Any,
      ["keyCode": -1, "modifiers": 0] as Any,
      ["keyCode": pow(2.0, 64.0), "modifiers": 0] as Any,
      ["keyCode": 0, "modifiers": pow(2.0, 64.0)] as Any,
      "not-a-dict" as Any,
    ] {
      defaults.set(bad, forKey: "recordUnpolishedBinding")
      #expect(SettingsManager(defaults: defaults).recordUnpolishedBinding == .unbound)
    }
  }

  @Test(
    "recordTranslatedBinding persists on its own key, clears, and loads corrupt data as unset (#5005)"
  )
  func translatedBindingPersistenceAndClear() {
    let suiteName = "ew.tests.5005.translated.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(suiteName)!
    let s = SettingsManager(defaults: defaults)
    #expect(s.recordTranslatedBinding == .unbound)
    var changed: [SettingsManager.SettingKey] = []
    s.onChange = { changed.append($0) }

    let chord = ShortcutBinding.keyboard(keyCode: 0, modifiers: [.control, .shift])
    #expect(ShortcutSettings.assign(chord, to: .recordTranslated, in: s) == nil)
    #expect(changed == [.recordTranslatedBinding])
    #expect(SettingsManager(defaults: defaults).recordTranslatedBinding == chord)
    #expect(SettingsManager(defaults: defaults).recordUnpolishedBinding == .unbound)

    #expect(ShortcutSettings.assign(.unbound, to: .recordTranslated, in: s) == nil)
    #expect(s.recordTranslatedBinding == .unbound)
    #expect(SettingsManager(defaults: defaults).recordTranslatedBinding == .unbound)

    defaults.set("not-a-dict", forKey: "recordTranslatedBinding")
    #expect(SettingsManager(defaults: defaults).recordTranslatedBinding == .unbound)
  }
}
