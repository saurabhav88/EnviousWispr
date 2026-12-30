import AppKit
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// A refused shortcut is never saved, not even half of it (#3106).
///
/// When one of these fails, a Keybinds row saves a shortcut that clashes with Record or with a
/// standard Mac shortcut, and it starts registering before anything can object; or a refused
/// capture saves the new key with the old modifiers, a shortcut the user never pressed.
@MainActor
@Suite("Keybinds recorder: refuse before saving (#3106)", .tags(.productOutcome))
struct HotkeyRecorderValidationTests {

  private final class Box {
    var binding: ShortcutBinding = ShortcutRole.pasteLast.defaultBinding
    var writes = 0
    var accepted = 0
    var validated: [ShortcutBinding] = []
  }

  private func recorder(_ box: Box, refusing refusal: ShortcutRefusal?) -> HotkeyRecorderView {
    HotkeyRecorderView(
      binding: Binding(
        get: { box.binding },
        set: {
          box.binding = $0
          box.writes += 1
        }),
      defaultBinding: ShortcutRole.pasteLast.defaultBinding,
      label: "Paste last dictation keybind",
      onBindingAccepted: { _, _ in box.accepted += 1 },
      validate: { proposed in
        box.validated.append(proposed)
        return refusal
      })
  }

  private func keyDown(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
      context: nil, characters: "v", charactersIgnoringModifiers: "v", isARepeat: false,
      keyCode: keyCode)!
  }

  @Test("A refused capture writes neither half and notifies no one")
  func refusedCaptureSavesNothing() {
    let box = Box()
    let refusal = recorder(box, refusing: .systemShortcut).acceptBinding(
      from: keyDown(9, [.command]))
    #expect(refusal == .systemShortcut)
    #expect(box.writes == 0)
    #expect(box.accepted == 0)
    #expect(box.binding == .keyboard(keyCode: 9, modifiers: [.control, .command]), "unchanged")
    #expect(box.validated == [.keyboard(keyCode: 9, modifiers: [.command])], "asked once, first")
  }

  @Test("An allowed capture saves both halves and notifies once")
  func allowedCaptureSaves() {
    let box = Box()
    let refusal = recorder(box, refusing: nil).acceptBinding(
      from: keyDown(2, [.command, .shift]))
    #expect(refusal == nil)
    #expect(box.binding == .keyboard(keyCode: 2, modifiers: [.command, .shift]))
    #expect(box.accepted == 1)
  }

  @Test("Reset is checked too: a refused default leaves both halves as they were")
  func refusedResetSavesNothing() {
    let box = Box()
    box.binding = .keyboard(keyCode: 2, modifiers: [.command, .shift])
    let refusal = recorder(box, refusing: .sameAs(.quickAdd)).applyDefault()
    #expect(refusal == .sameAs(.quickAdd))
    #expect(box.writes == 0)
    #expect(box.binding == .keyboard(keyCode: 2, modifiers: [.command, .shift]))

    #expect(recorder(box, refusing: nil).applyDefault() == nil)
    #expect(box.binding == .keyboard(keyCode: 9, modifiers: [.control, .command]))
  }

  /// Every refusal is its own whole sentence (#3142), so each is pinned in full, typed out rather
  /// than rebuilt from a name table the code no longer has.
  @Test("Every refusal has a sentence that names the other shortcut")
  func refusalMessages() {
    #expect(
      HotkeyRecorderView.message(for: .systemShortcut)
        == "That is a standard Mac shortcut. Choose another.")
    #expect(
      HotkeyRecorderView.message(for: .requiredShortcut)
        == "This keybind is required and cannot be cleared.")
    let sameAs: [ShortcutRole: String] = [
      .record: "Already used by the recording keybind. Choose another.",
      .cancel: "Already used by the cancel keybind. Choose another.",
      .recordUnpolished: "Already used by Record without AI Polish. Choose another.",
      .recordTranslated: "Already used by Record and translate. Choose another.",
      .quickAdd: "Already used by the add-a-word keybind. Choose another.",
      .pasteLast: "Already used by Paste last dictation. Choose another.",
      .copyLast: "Already used by Copy last dictation. Choose another.",
      .toggleMeeting: "Already used by Start / stop meeting. Choose another.",
    ]
    let clash: [ShortcutRole: String] = [
      .record:
        "Clashes with the recording keybind: one needs a key the other uses on its own.",
      .cancel: "Clashes with the cancel keybind: one needs a key the other uses on its own.",
      .recordUnpolished:
        "Clashes with Record without AI Polish: one needs a key the other uses on its own.",
      .recordTranslated:
        "Clashes with Record and translate: one needs a key the other uses on its own.",
      .quickAdd:
        "Clashes with the add-a-word keybind: one needs a key the other uses on its own.",
      .pasteLast:
        "Clashes with Paste last dictation: one needs a key the other uses on its own.",
      .copyLast: "Clashes with Copy last dictation: one needs a key the other uses on its own.",
      .toggleMeeting:
        "Clashes with Start / stop meeting: one needs a key the other uses on its own.",
    ]
    #expect(Set(sameAs.keys) == Set(ShortcutRole.allCases))
    #expect(Set(clash.keys) == Set(ShortcutRole.allCases))
    for role in ShortcutRole.allCases {
      #expect(HotkeyRecorderView.message(for: .sameAs(role)) == sameAs[role], "\(role)")
      #expect(HotkeyRecorderView.message(for: .modifierConflict(role)) == clash[role], "\(role)")
    }
  }

  @Test("VoiceOver hears a refusal as a failure, then the same sentence")
  func spokenRefusal() {
    #expect(
      HotkeyRecorderView.spokenRefusal(for: .systemShortcut)
        == "Not saved. That is a standard Mac shortcut. Choose another.")
    #expect(
      HotkeyRecorderView.spokenRefusal(for: .requiredShortcut)
        == "Not saved. This keybind is required and cannot be cleared.")
    #expect(
      HotkeyRecorderView.spokenRefusal(for: .sameAs(.pasteLast))
        == "Not saved. Already used by Paste last dictation. Choose another.")
    #expect(
      HotkeyRecorderView.spokenRefusal(for: .modifierConflict(.record))
        == "Not saved. Clashes with the recording keybind: one needs a key the other uses on its own."
    )
  }

  @Test(
    "Optional unbound recorder shows Not set and Set, switches to Change and Clear when bound, and clears through validate"
  )
  func optionalUnboundStatesAndClear() {
    let box = Box()
    box.binding = .unbound
    func makeOptional(refusing refusal: ShortcutRefusal? = nil) -> HotkeyRecorderView {
      HotkeyRecorderView(
        binding: Binding(
          get: { box.binding },
          set: {
            box.binding = $0
            box.writes += 1
          }),
        defaultBinding: .unbound,
        label: "Record without AI Polish keybind",
        style: .prominent,
        onBindingAccepted: { _, _ in box.accepted += 1 },
        validate: { proposed in
          box.validated.append(proposed)
          return refusal
        })
    }

    let unset = makeOptional()
    #expect(unset.formattedBinding == "Not set")
    #expect(unset.spokenBinding == "Not set")
    #expect(unset.chipTitle == "Set")
    #expect(!unset.showsClearAction)

    #expect(unset.acceptBinding(from: keyDown(2, [.command, .shift])) == nil)
    let bound = makeOptional()
    #expect(bound.chipTitle == "Change")
    #expect(bound.showsClearAction)
    #expect(
      !HotkeyRecorderView.showsClearAction(
        defaultBinding: .unbound, binding: box.binding, isRecording: true))
    #expect(bound.formattedBinding != "Not set")

    // Refused clear leaves binding intact; allowed clear restores .unbound via validate.
    #expect(makeOptional(refusing: .requiredShortcut).applyDefault() == .requiredShortcut)
    #expect(box.binding.isBound)
    #expect(makeOptional().applyDefault() == nil)
    #expect(box.binding == .unbound)
    #expect(box.validated.last == .unbound)
    let cleared = makeOptional()
    #expect(cleared.formattedBinding == "Not set" && cleared.chipTitle == "Set")
    #expect(!cleared.showsClearAction)
  }
}
