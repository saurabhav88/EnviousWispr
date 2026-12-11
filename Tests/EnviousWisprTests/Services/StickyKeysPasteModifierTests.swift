import AppKit
import CoreGraphics
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprServices

/// #5060: Sticky Keys Toggle paste modifier gate, post-read revalidation, and bindings parity.
///
/// Product Outcome: when this fails, Tier-2 Cmd+V paste aborts to clipboard-only after Tap 1 or
/// Tap 2 under macOS Sticky Keys, or paste fires while an independent modifier is held or after
/// Sticky Keys was turned off, cleared, or torn down.
@MainActor
@Suite(.tags(.productOutcome, .localParallel), .timeLimit(.minutes(1)))
struct StickyKeysPasteModifierTests {

  @Test("userModifiersHeld ignores only Option/Control and samples session flags after provider")
  func pasteGateClampsIgnoredFlagsAndSamplesAfterProvider() {
    #expect(!PasteService.userModifiersHeld(in: [], ignoring: []))
    #expect(PasteService.userModifiersHeld(in: .maskAlternate, ignoring: []))
    #expect(!PasteService.userModifiersHeld(in: .maskAlternate, ignoring: .maskAlternate))
    #expect(!PasteService.userModifiersHeld(in: .maskControl, ignoring: .maskControl))
    // Command and Shift are never ignorable, and independent held modifiers still block paste.
    #expect(PasteService.userModifiersHeld(in: .maskCommand, ignoring: .maskCommand))
    #expect(PasteService.userModifiersHeld(in: .maskShift, ignoring: .maskShift))
    #expect(
      PasteService.userModifiersHeld(
        in: [.maskAlternate, .maskShift], ignoring: .maskAlternate))
    #expect(
      PasteService.userModifiersHeld(
        in: [.maskAlternate, .maskControl], ignoring: .maskAlternate))

    var callOrder: [String] = []
    let held = PasteService.evaluateUserModifiersHeld(
      ignoredFlagsProvider: {
        callOrder.append("provider")
        return .maskAlternate
      },
      sampleFlags: {
        callOrder.append("sampleFlags")
        return .maskAlternate
      })
    #expect(!held)
    #expect(callOrder == ["provider", "sampleFlags"])
  }

  @Test(
    "StickyPasteAllowanceBox revalidates after off-lock Sticky Keys read across lifecycle edges")
  func stickyPasteAllowancePostReadRevalidationAndLifecycle() throws {
    let stickyOS = OSAllocatedUnfairLock(initialState: true)
    let duringStickyRead = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let (service, effects) = makeHotkeyService(stickyKeysReader: {
      duringStickyRead.withLock { hook -> (@Sendable () -> Void)? in
        defer { hook = nil }
        return hook
      }?()
      return stickyOS.withLock { $0 }
    })
    let leftOpt = ModifierKeyCodes.leftOption
    let rightOpt = ModifierKeyCodes.rightOption
    let leftCtrl = ModifierKeyCodes.leftControl
    let rightCtrl = ModifierKeyCodes.rightControl
    effects.keyStates.withLock {
      $0 = [leftOpt: .up, rightOpt: .up, leftCtrl: .up, rightCtrl: .up]
    }
    service.recordingMode = .toggle
    service.stickyKeysModifierTap = true
    service.start()

    let box = service.stickyPasteAllowanceBox
    let sink = try #require(effects.keyboardListenerDispositionSink)
    let leftOptFlags = ListenerKeyboard.rawFlags([leftOpt])
    #expect(box.ignoredFlags().isEmpty)

    // Latched and locked grant .maskAlternate only while Sticky Keys is on; independent Shift still blocks.
    _ = sink(
      KeyEventValue(kind: .flagsChanged, keyCode: leftOpt, rawFlags: leftOptFlags, timestamp: 1))
    #expect(box.ignoredFlags() == .maskAlternate)
    #expect(
      !PasteService.evaluateUserModifiersHeld(
        ignoredFlagsProvider: box.ignoredFlags, sampleFlags: { .maskAlternate }))
    #expect(
      PasteService.evaluateUserModifiersHeld(
        ignoredFlagsProvider: box.ignoredFlags, sampleFlags: { [.maskAlternate, .maskShift] }))

    // OS Sticky Keys off denies bypass immediately.
    stickyOS.withLock { $0 = false }
    #expect(box.ignoredFlags().isEmpty)
    stickyOS.withLock { $0 = true }
    _ = sink(
      KeyEventValue(kind: .flagsChanged, keyCode: leftOpt, rawFlags: leftOptFlags, timestamp: 2))
    #expect(box.ignoredFlags() == .maskAlternate)

    // Mid-read clear click invalidates phaseGeneration before revalidation returns.
    duringStickyRead.withLock {
      $0 = { _ = sink(KeyEventValue(kind: .mouseClick, keyCode: 0, rawFlags: 0, timestamp: 2.1)) }
    }
    #expect(box.ignoredFlags().isEmpty)

    // Gap (.tapReenabled -> .unknown) revokes allowance.
    _ = sink(
      KeyEventValue(kind: .flagsChanged, keyCode: leftOpt, rawFlags: leftOptFlags, timestamp: 3))
    #expect(box.ignoredFlags() == .maskAlternate)
    _ = sink(KeyEventValue(kind: .tapReenabled, keyCode: 0, rawFlags: 0, timestamp: nil))
    #expect(box.ignoredFlags().isEmpty)
    _ = sink(KeyEventValue(kind: .mouseClick, keyCode: 0, rawFlags: 0, timestamp: 3.1))

    // Control family grants .maskControl and marked synthetic remote Ctrl+V passes untouched.
    service.toggleKeyCode = rightCtrl
    let leftCtrlFlags = ListenerKeyboard.rawFlags([leftCtrl])
    _ = sink(
      KeyEventValue(kind: .flagsChanged, keyCode: leftCtrl, rawFlags: leftCtrlFlags, timestamp: 4))
    #expect(box.ignoredFlags() == .maskControl)
    #expect(
      sink(
        KeyEventValue(
          kind: .keyDown, keyCode: 9, rawFlags: leftCtrlFlags, timestamp: 4.1, isOurs: true))
        == .pass)
    #expect(box.ignoredFlags() == .maskControl)

    // Mid-read active-slot clear while old ingress stays open and latched proves active-slot
    // revalidation independently of phaseGeneration or ingress.close().
    duringStickyRead.withLock { $0 = { box.setActiveIngress(nil) } }
    #expect(box.ignoredFlags().isEmpty)
    service.stop()
    service.start()
    let reinstalledSink = try #require(effects.keyboardListenerDispositionSink)
    _ = reinstalledSink(
      KeyEventValue(kind: .flagsChanged, keyCode: leftCtrl, rawFlags: leftCtrlFlags, timestamp: 4.5)
    )
    #expect(box.ignoredFlags() == .maskControl)

    // Direct reinstall (`accessibilityLimitCleared`) with refused removal or failed install clears box.
    effects.refuseRemovals = true
    service.accessibilityLimitCleared()
    #expect(box.ignoredFlags().isEmpty)
    effects.refuseRemovals = false
    effects.failKeyboardListenerInstall = true
    service.stop()
    service.start()
    #expect(box.ignoredFlags().isEmpty)
  }

  @Test("SettingsManager and HotkeyService bindings producers agree without polling macOS")
  func bindingsProducersAgree() {
    let name = "ew.tests.5060.sync.\(UUID().uuidString)"
    let suite = TestDefaults.suite(name)!
    defer { suite.removePersistentDomain(forName: name) }
    let settings = SettingsManager(defaults: suite)
    let (service, _) = makeHotkeyService(stickyKeysReader: { false })

    settings.recordingMode = .toggle
    settings.stickyKeysModifierTap = true
    #expect(settings.shortcutBindings.stickyRecordTapEnabled)
    settings.recordingMode = .pushToTalk
    #expect(!settings.shortcutBindings.stickyRecordTapEnabled)

    service.recordingMode = .toggle
    service.stickyKeysModifierTap = true
    #expect(service.bindings.stickyRecordTapEnabled)
    service.recordingMode = .pushToTalk
    #expect(!service.bindings.stickyRecordTapEnabled)
  }
}
