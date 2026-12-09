import AppKit
import EnviousWisprCore
import Foundation
import Observation
import Testing

@testable import EnviousWisprServices

/// #3273 (issue #3266): Carbon returned `eventHotKeyExistsErr` (OSStatus -9878) for a
/// registration attempt. The underlying cause is unknown. The refusal is surfaced as
/// `HotkeyService.isCurrentBindingConflicted(_:)`, read by the Keybinds row.
///
/// Drives `HotkeyService.registerCancelHotkey()` against `RecordingDesktopHotkeyEffects`'
/// programmable `nextResults` queue — the one seam the suite already uses for "the service's
/// reaction to a Carbon refusal it did not choose," per that fake's own header comment.
@MainActor
@Suite(.tags(.productOutcome))
struct HotkeyExternalConflictTests {

  private static let hotKeyExistsStatus: Int32 = -9878

  @Test("A Carbon eventHotKeyExistsErr refusal marks the role's current binding conflicted")
  func refusalMarksConflicted() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))
  }

  @Test(
    "A role whose removal Carbon refused is excluded from the external-conflict claim on its next refusal"
  )
  func retainedOwnRegistrationIsNotShownAsExternal() {
    // Cloud review finding (PR #3277): `forgetHotkey` drops the local token even when Carbon
    // refuses the removal (#3108's known, pre-existing gap), so a later `eventHotKeyExistsErr`
    // for the same role can mean "I am still holding my own old chord," not "something else is."
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.registered(DesktopEffectToken())]
    service.registerCancelHotkey()

    effects.refuseRemovals = true
    service.unregisterCancelHotkey()  // forgetHotkey's removal is refused
    effects.refuseRemovals = false

    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(
      !service.isCurrentBindingConflicted(.cancel),
      "a role that may still hold its own old chord must not be shown as externally conflicted")
  }

  @Test("A chord retained after a refused removal stays excluded after another chord is removed")
  func retainedChordSurvivesAnotherChordsSuccessfulRemoval() {
    let (service, effects) = makeHotkeyService()
    service.registerCancelHotkey()  // chord A (Escape) registered
    effects.refuseRemovals = true
    service.unregisterCancelHotkey()  // A's removal refused: A may still be ours
    effects.refuseRemovals = false

    service.cancelKeyCode = 1  // chord B
    service.registerCancelHotkey()
    service.unregisterCancelHotkey()  // B removed cleanly; says nothing about A

    service.cancelKeyCode = ShortcutRole.cancel.defaultKeyCode  // back to A
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(
      !service.isCurrentBindingConflicted(.cancel),
      "chord A is still possibly held by this app, so -9878 for it is not another app's")
  }

  @Test("A chord another role of this app already holds is not shown as external")
  func chordHeldByAnotherRoleIsNotShownAsExternal() {
    let (service, effects) = makeHotkeyService()
    let mods: NSEvent.ModifierFlags = [.control, .option]
    service.toggleKeyCode = 49
    service.toggleModifiers = mods
    service.start()  // Record registers chord 49+control+option

    service.cancelKeyCode = 49
    service.cancelModifiers = mods
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()

    // Carbon id 3 is Cancel (`HotkeyID.cancel`, private to the service).
    #expect(effects.registrations.last?.id == 3, "the scripted refusal must reach Cancel")
    #expect(
      !service.isCurrentBindingConflicted(.cancel),
      "Record holds this chord in this process, so it is not another app's")
  }

  @Test("A chord accepted without a token is excluded from a later external claim")
  func acceptedWithoutTokenChordIsNotShownAsExternalLater() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.acceptedWithoutToken]
    service.registerCancelHotkey()  // registered with nothing to release it

    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()  // token still nil, so it asks Carbon again
    #expect(!service.isCurrentBindingConflicted(.cancel))
  }

  @Test("A successful registration clears a prior conflict")
  func successClearsConflict() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))

    service.unregisterCancelHotkey()
    effects.nextResults = [.registered(DesktopEffectToken())]
    service.registerCancelHotkey()
    #expect(!service.isCurrentBindingConflicted(.cancel))
  }

  @Test("A DIFFERENT refusal status does not trigger the conflict and clears a stale one")
  func differentStatusClearsStaleConflict() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))

    service.unregisterCancelHotkey()
    effects.nextResults = [.refused(status: -9879)]  // eventHotKeyInvalidErr, a different cause
    service.registerCancelHotkey()
    #expect(!service.isCurrentBindingConflicted(.cancel))
  }

  @Test("acceptedWithoutToken clears a stale conflict")
  func acceptedWithoutTokenClearsStaleConflict() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))

    service.unregisterCancelHotkey()
    effects.nextResults = [.acceptedWithoutToken]
    service.registerCancelHotkey()
    #expect(!service.isCurrentBindingConflicted(.cancel))
  }

  @Test("A conflict on the OLD binding does not survive a change to a different combo")
  func staleBindingDoesNotSurviveChange() {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))

    // Change Cancel's binding without ever re-attempting registration (Cancel while idle is
    // exactly this: the next real attempt is deferred until the next recording, #3273 §1).
    service.cancelKeyCode = 1
    #expect(!service.isCurrentBindingConflicted(.cancel))
  }

  @Test("An identical repeated refusal does not re-notify observers")
  func repeatedIdenticalRefusalDoesNotRenotify() async {
    let (service, effects) = makeHotkeyService()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.registerCancelHotkey()
    #expect(service.isCurrentBindingConflicted(.cancel))

    let fired = ObservationFlag(false)
    withObservationTracking {
      _ = service.conflictedBindings
    } onChange: {
      fired.value = true
    }

    service.unregisterCancelHotkey()
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]  // identical binding, identical status
    service.registerCancelHotkey()
    await Task.yield()

    #expect(!fired.value, "an identical refusal must not write, and so must not notify")
  }

  @Test("A registration success with no prior conflict does not notify observers")
  func successWithNoPriorConflictDoesNotNotify() async {
    let (service, effects) = makeHotkeyService()

    let fired = ObservationFlag(false)
    withObservationTracking {
      _ = service.conflictedBindings
    } onChange: {
      fired.value = true
    }

    effects.nextResults = [.registered(DesktopEffectToken())]
    service.registerCancelHotkey()
    await Task.yield()

    #expect(
      !fired.value, "clearing an already-empty conflict set must not write, and so must not notify")
  }

  @Test(
    "recordUnpolished reports and clears Carbon conflict, reconciles with Cancel, drops stale Toggle, and settles PTT on mode switch"
  )
  func recordUnpolishedCarbonLifecycleAndConflicts() async throws {
    let (service, effects) = makeHotkeyService()
    // Control-Shift-F6 does not clash with default bare Right Option (.record) or Quick Add (Ctrl+Shift+W).
    let chord = ShortcutBinding.keyboard(keyCode: 97, modifiers: [.control, .shift])
    service.recordingMode = .pushToTalk
    service.recordUnpolishedBinding = chord
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.start()
    #expect(service.isCurrentBindingConflicted(.recordUnpolished))

    // Successful reapply clears the conflict and assigns a dynamic ID >= 7.
    effects.nextResults = [.registered(DesktopEffectToken())]
    service.reapplyAppShortcutBinding(.recordUnpolished)
    #expect(!service.isCurrentBindingConflicted(.recordUnpolished))
    let regID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(regID >= 7)

    // Leaving Push-to-Talk settles an owned Carbon optional PTT hold once.
    var starts: [DictationPolishIntent] = []
    var stops = 0
    let stopped = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onStartRecording = { intent in
      starts.append(intent)
      return .recording("opt-ptt")
    }
    service.onStopRecording = {
      stops += 1
      stopped.note()
    }
    service.handleCarbonHotkey(id: regID, isRelease: false, timestamp: 100)
    await service.awaitInFlightStartForTesting()
    #expect(starts == [.skipPolish])
    service.recordingMode = .toggle
    await stopped.wait(until: 1)
    #expect(stops == 1)

    // Cancel arming on the same chord releases recordUnpolished before registering Cancel, then restores it.
    service.cancelKeyCode = 97
    service.cancelModifiers = [.control, .shift]
    service.registerCancelHotkey()
    #expect(effects.registrations.last?.id == 3)
    service.unregisterCancelHotkey()
    let restoredID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(restoredID > regID)

    // C2-1: refused removal during suspend retains an inactive token; resume retries removal and
    // registers a fresh ID while the old ID stays inert.
    var toggles: [DictationPolishIntent] = []
    let toggled = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onToggleRecording = { intent in
      toggles.append(intent)
      toggled.note()
    }
    effects.refuseRemovals = true
    service.suspend()
    effects.refuseRemovals = false
    service.resume()
    let resumedID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(resumedID > restoredID)
    service.handleCarbonHotkey(id: restoredID, isRelease: false)  // old ID stays inert
    await Task.yield()
    #expect(toggles.isEmpty)
    service.handleCarbonHotkey(id: resumedID, isRelease: false)  // fresh ID works
    await toggled.wait(until: 1)
    #expect(toggles == [.skipPolish])
    toggles.removeAll()

    let toggleSettled = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onQueuedToggleSettledForTesting = { toggleSettled.note() }

    // C2-3 (direct branch): a valid Carbon press queued before clear is dropped on dispatch.
    service.handleCarbonHotkey(id: resumedID, isRelease: false)
    service.recordUnpolishedBinding = .unbound
    service.reapplyAppShortcutBinding(.recordUnpolished)
    await toggleSettled.wait(until: 1)
    #expect(toggles.isEmpty, "direct-branch Carbon press must drop after clear before dispatch")

    // C2-3 (waiting branch): bare Cancel parks `listenerCancellationTask`; both a queued Carbon
    // press and a queued bare optional-key press drop if recordUnpolished is rebound/cleared first.
    service.cancelKeyCode = ModifierKeyCodes.rightCommand
    service.cancelModifiers = []
    service.recordUnpolishedBinding = chord
    service.reapplyAppShortcutBinding(.recordUnpolished)
    let waitingCarbonID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    let keys = ListenerKeyboard(effects)

    var cancelGate: CheckedContinuation<Void, Never>?
    let cancelEntered = HotkeyGlobeKeyTests.CallbackWaiter()
    let waitEntered = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onCancelRecording = {
      cancelEntered.note()
      await withCheckedContinuation { cancelGate = $0 }
    }
    service.onListenerCancellationWaitForTesting = { waitEntered.note() }

    service.registerCancelHotkey()
    await keys.press(ModifierKeyCodes.rightCommand)
    await cancelEntered.wait(until: 1)
    service.handleCarbonHotkey(id: waitingCarbonID, isRelease: false)  // valid queued Carbon press
    await waitEntered.wait(until: 1)
    service.recordUnpolishedBinding = .unbound
    service.reapplyAppShortcutBinding(.recordUnpolished)
    cancelGate?.resume()
    await keys.release(ModifierKeyCodes.rightCommand)
    await toggleSettled.wait(until: 2)
    #expect(toggles.isEmpty, "waiting-branch Carbon press must drop after clear")

    // Bare optional key queued on the waiting branch also drops when rebound before dispatch.
    cancelGate = nil
    let bareOpt = ModifierKeyCodes.rightShift
    service.recordUnpolishedBinding = .keyboard(keyCode: bareOpt, modifiers: [])
    service.reapplyAppShortcutBinding(.recordUnpolished)
    service.registerCancelHotkey()
    await keys.press(ModifierKeyCodes.rightCommand)
    await cancelEntered.wait(until: 2)
    await keys.press(bareOpt)
    await waitEntered.wait(until: 2)
    service.recordUnpolishedBinding = .unbound
    service.reapplyAppShortcutBinding(.recordUnpolished)
    cancelGate?.resume()
    await keys.release(bareOpt)
    await keys.release(ModifierKeyCodes.rightCommand)
    await toggleSettled.wait(until: 3)
    #expect(toggles.isEmpty, "waiting-branch bare optional press must drop after rebind/clear")
  }

  @Test(
    "Optional record IDs are never reused: a refused or tokenless attempt consumes its ID, is attributed to its role, and unknown IDs never dispatch (#5005)"
  )
  func optionalRecordCarbonIDsAreNeverReused() async throws {
    // `pressed` is emitted synchronously when a Carbon toggle press is admitted, so an empty count
    // right after an inert ID is proof it was refused, not merely not yet run.
    let admitted = PressCount()
    let sink = HotkeyTelemetrySink(
      registrationFailed: { _, _, _, _, _ in },
      pressed: { _, _, _, _, _, _, _ in admitted.value += 1 })
    let (service, effects) = makeHotkeyService(telemetry: sink)
    let chord = ShortcutBinding.keyboard(keyCode: 97, modifiers: [.control, .shift])
    service.recordingMode = .toggle
    var toggles: [DictationPolishIntent] = []
    let settled = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onToggleRecording = { toggles.append($0) }
    service.onQueuedToggleSettledForTesting = { settled.note() }
    service.recordUnpolishedBinding = chord

    // A refused attempt takes an ID and reports the conflict on the optional role, not on Record.
    effects.nextResults = [.refused(status: Self.hotKeyExistsStatus)]
    service.start()
    let refusedID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(service.isCurrentBindingConflicted(.recordUnpolished))
    #expect(!service.isCurrentBindingConflicted(.record))

    // Accepted without a token: no conflict, and the ID is still consumed.
    effects.nextResults = [.acceptedWithoutToken]
    service.reapplyAppShortcutBinding(.recordUnpolished)
    let tokenlessID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(tokenlessID > refusedID)
    #expect(!service.isCurrentBindingConflicted(.recordUnpolished))

    // A later success gets a fresh ID; the refused, tokenless and never-allocated IDs stay inert.
    effects.nextResults = [.registered(DesktopEffectToken())]
    service.reapplyAppShortcutBinding(.recordUnpolished)
    let liveID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
    #expect(liveID > tokenlessID)
    for inert in [refusedID, tokenlessID, liveID + 1_000, 2] {
      service.handleCarbonHotkey(id: inert, isRelease: false)
      #expect(admitted.value == 0, "Carbon ID \(inert) must not be admitted")
    }

    service.handleCarbonHotkey(id: liveID, isRelease: false)
    #expect(admitted.value == 1)
    await settled.wait(until: 1)
    #expect(toggles == [.skipPolish])
  }

  @Test(
    "Both optional record keys hold distinct Carbon IDs and start their own intent; an ineligible Translate chord is not registered, and re-enabling restores it (#5005)"
  )
  func translateCarbonIDFollowsEligibility() async throws {
    let admitted = PressCount()
    let sink = HotkeyTelemetrySink(
      registrationFailed: { _, _, _, _, _ in },
      pressed: { _, _, _, _, _, _, _ in admitted.value += 1 })
    let (service, effects) = makeHotkeyService(telemetry: sink)
    // Control-Shift-F6 and Control-Shift-F7: neither clashes with Record or Quick Add defaults.
    let unpolishedKey: UInt16 = 97
    let translatedKey: UInt16 = 98
    service.recordingMode = .toggle
    var toggles: [DictationPolishIntent] = []
    let settled = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onToggleRecording = { toggles.append($0) }
    service.onQueuedToggleSettledForTesting = { settled.note() }
    service.recordUnpolishedBinding = .keyboard(keyCode: unpolishedKey, modifiers: [.control, .shift])
    service.recordTranslatedBinding = .keyboard(keyCode: translatedKey, modifiers: [.control, .shift])

    // Greyed from the start: the saved Translate chord is never offered to Carbon.
    service.start()
    #expect(!effects.registrations.contains { $0.keyCode == translatedKey })
    let unpolishedID = try #require(
      effects.registrations.last(where: { $0.keyCode == unpolishedKey })?.id)
    #expect(unpolishedID >= 7)

    service.recordTranslatedEligible = true
    let translatedID = try #require(
      effects.registrations.last(where: { $0.keyCode == translatedKey })?.id)
    #expect(translatedID >= 7)
    #expect(translatedID != unpolishedID)

    service.handleCarbonHotkey(id: unpolishedID, isRelease: false)
    await settled.wait(until: 1)
    service.handleCarbonHotkey(id: translatedID, isRelease: false)
    await settled.wait(until: 2)
    #expect(toggles == [.skipPolish, .translate])
    #expect(admitted.value == 2)

    // Losing eligibility gives the chord back to macOS and leaves its old ID inert.
    let removedBefore = effects.removed.count
    service.recordTranslatedEligible = false
    #expect(effects.removed.count == removedBefore + 1)
    service.handleCarbonHotkey(id: translatedID, isRelease: false)
    #expect(admitted.value == 2, "an unarmed Translate chord must not be admitted")
    // Unpolished is untouched by Translate's eligibility.
    service.handleCarbonHotkey(id: unpolishedID, isRelease: false)
    #expect(admitted.value == 3)
    await settled.wait(until: 3)

    // Re-enabling registers a fresh ID that dispatches Translate again.
    service.recordTranslatedEligible = true
    let restoredID = try #require(
      effects.registrations.last(where: { $0.keyCode == translatedKey })?.id)
    #expect(restoredID > translatedID)
    service.handleCarbonHotkey(id: restoredID, isRelease: false)
    await settled.wait(until: 4)
    #expect(toggles == [.skipPolish, .translate, .skipPolish, .translate])
  }

  @Test(
    "A bare Translate press queued across eligibility off then on does nothing; a Record press queued across the same change still acts (#5005)"
  )
  func queuedTranslatePressDoesNotSurviveEligibilityOffThenOn() async {
    let (service, effects) = makeHotkeyService()
    let cancelKey = ModifierKeyCodes.rightCommand
    let translateKey = ModifierKeyCodes.rightShift
    let recordKey = ModifierKeyCodes.rightOption  // the shipped bare Record key
    service.recordingMode = .toggle
    service.cancelKeyCode = cancelKey
    service.cancelModifiers = []
    service.recordTranslatedBinding = .keyboard(keyCode: translateKey, modifiers: [])
    service.recordTranslatedEligible = true
    service.start()
    let keys = ListenerKeyboard(effects)

    var toggles: [DictationPolishIntent] = []
    let settled = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onToggleRecording = { toggles.append($0) }
    service.onQueuedToggleSettledForTesting = { settled.note() }
    // A bare Cancel parks `listenerCancellationTask`, so the next record press is queued behind it.
    var cancelGate: CheckedContinuation<Void, Never>?
    let cancelEntered = HotkeyGlobeKeyTests.CallbackWaiter()
    let waitEntered = HotkeyGlobeKeyTests.CallbackWaiter()
    service.onCancelRecording = {
      cancelEntered.note()
      await withCheckedContinuation { cancelGate = $0 }
    }
    service.onListenerCancellationWaitForTesting = { waitEntered.note() }

    // Translate pressed while eligible, queued; eligibility goes off and back on before it runs.
    service.registerCancelHotkey()
    await keys.press(cancelKey)
    await cancelEntered.wait(until: 1)
    await keys.press(translateKey)
    await waitEntered.wait(until: 1)
    service.recordTranslatedEligible = false
    service.recordTranslatedEligible = true
    cancelGate?.resume()
    await keys.release(translateKey)
    await keys.release(cancelKey)
    await settled.wait(until: 1)
    #expect(toggles.isEmpty, "a Translate press queued before off-then-on must not act")

    // Control: the Record key queued across the same eligibility change still acts.
    cancelGate = nil
    service.registerCancelHotkey()
    await keys.press(cancelKey)
    await cancelEntered.wait(until: 2)
    await keys.press(recordKey)
    await waitEntered.wait(until: 2)
    service.recordTranslatedEligible = false
    service.recordTranslatedEligible = true
    cancelGate?.resume()
    await keys.release(recordKey)
    await keys.release(cancelKey)
    await settled.wait(until: 2)
    #expect(toggles == [.configured], "an eligibility change must not refuse an unrelated key")

    // A Translate press made after eligibility came back acts as usual.
    await keys.press(translateKey)
    await keys.release(translateKey)
    await settled.wait(until: 3)
    #expect(toggles == [.configured, .translate])
  }
}

/// Count of admitted presses, written by the telemetry spy on the main actor.
@MainActor private final class PressCount {
  var value = 0
}

/// Reference box so the `withObservationTracking` `onChange` callback (`@Sendable`, not
/// `@MainActor`) can flip a flag the test reads afterward. Same shape as `LiveRecordingStateTests`'
/// private `LockBox`, kept local to this file rather than shared, since both are single-test
/// fixtures with no shared owner.
private final class ObservationFlag: @unchecked Sendable {
  nonisolated(unsafe) var value: Bool
  init(_ initial: Bool) { self.value = initial }
}
