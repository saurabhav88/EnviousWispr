import AppKit
import CoreGraphics
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing
import os

/// #5331 Phase A: the keyboard listener's record of whether a record chord's own key-down set
/// Control or Option, which the release gate trusts to release a modifier a helper left stuck.
///
/// Product Outcome: when this fails, the app releases a Control or Option a person, Voice Control
/// or Sticky Keys is holding, or it keeps a helper's stuck Control and every take ends "Copied".
@Suite(.tags(.productOutcome))
struct ChordModifierRecordTests {

  private typealias Family = ChordModifierRecord.Family
  private static let space: UInt16 = 49
  private static let control = CGEventFlags.maskControl.rawValue
  private static let option = CGEventFlags.maskAlternate.rawValue
  private static let controlKey: UInt16 = 59
  private static let optionKey: UInt16 = 58
  private static let controlSpace = ChordModifierRecord.RecordKey(
    keyCode: space, modifiers: [.control])

  private static func started(clear: Set<Family> = [.control, .option]) -> ChordModifierRecord {
    var record = ChordModifierRecord()
    record.startEpoch(clearNow: clear)
    return record
  }

  private static func chord(
    _ record: inout ChordModifierRecord, flags: UInt64 = control, down: TimeInterval = 10,
    up: TimeInterval? = 10.001, keys: [ChordModifierRecord.RecordKey] = [controlSpace]
  ) {
    record.observeKey(
      isDown: true, keyCode: space, rawFlags: flags, timestamp: down, isAutorepeat: false,
      recordKeys: keys, generation: 1)
    if let up {
      record.observeKey(
        isDown: false, keyCode: space, rawFlags: flags, timestamp: up, isAutorepeat: false,
        recordKeys: keys, generation: 1)
    }
  }

  @Test func helperChordFromKnownClearGivesProofThroughItsOwnFlaggedUp() {
    var record = Self.started()
    Self.chord(&record)
    let pair = try! #require(record.pairs.last)
    #expect(pair.isComplete)
    #expect(pair.proof == [.control])
    #expect(pair.downTime == 10)
    #expect(pair.upTime == 10.001)
    #expect(record.baselineClear == [.option])
  }

  @Test func controlPressedBeforeTheChordNeverGivesProof() {
    var record = Self.started()
    _ = record.observeModifierChange(familyKey: .control, rawFlags: Self.control)
    Self.chord(&record)
    #expect(record.pairs.last?.proof == [])
  }

  @Test func controlEdgeAfterTheChordRetiresProof() {
    var record = Self.started()
    Self.chord(&record)
    let candidates = record.observeModifierChange(familyKey: .control, rawFlags: 0)
    #expect(record.pairs.last?.proof == [])
    #expect(candidates == [.control])
  }

  @Test func stickyLatchEdgeBeforeTheChordNeverGivesProof() {
    // Measured: a Sticky latch or lock always starts with a set edge; the lock tap sends none.
    var record = Self.started()
    _ = record.observeModifierChange(familyKey: .control, rawFlags: Self.control | 0x101)
    Self.chord(&record, flags: Self.control | 0x101)
    #expect(record.pairs.last?.proof == [])
  }

  @Test func clearEdgeSeedsOnlyAfterTablesConfirmWithNothingMoved() {
    var record = Self.started(clear: [])
    let candidates = record.observeModifierChange(familyKey: .control, rawFlags: 0)
    let serial = record.serial
    record.seedBaseline(clearNow: candidates, serialAtRead: serial)
    #expect(record.baselineClear == [.control])

    var moved = Self.started(clear: [])
    let movedCandidates = moved.observeModifierChange(familyKey: .control, rawFlags: 0)
    let staleSerial = moved.serial
    _ = moved.observeModifierChange(familyKey: .control, rawFlags: Self.control)
    moved.seedBaseline(clearNow: movedCandidates, serialAtRead: staleSerial)
    #expect(moved.baselineClear == [])
  }

  @Test func heldAtInstallFamilyRecoversAfterAConfirmedClearEdge() {
    var record = Self.started(clear: [.option])
    Self.chord(&record)
    #expect(record.pairs.last?.proof == [])
    let candidates = record.observeModifierChange(familyKey: .control, rawFlags: 0)
    record.seedBaseline(clearNow: candidates, serialAtRead: record.serial)
    Self.chord(&record, down: 20, up: 20.001)
    #expect(record.pairs.last?.proof == [.control])
  }

  @Test func theChordDownSpendsTheBaselineSoASecondChordNeedsANewSeed() {
    var record = Self.started()
    Self.chord(&record)
    Self.chord(&record, down: 20, up: 20.001)
    #expect(record.pairs.last?.proof == [])
    record.seedBaseline(clearNow: [.control], serialAtRead: record.serial)
    Self.chord(&record, down: 30, up: 30.001)
    #expect(record.pairs.last?.proof == [.control])
  }

  @Test func aFlaggedForeignKeyRetiresEveryPendingProof() {
    var record = Self.started()
    Self.chord(&record)
    record.observeKey(
      isDown: true, keyCode: 0, rawFlags: Self.control, timestamp: 11, isAutorepeat: false,
      recordKeys: [Self.controlSpace], generation: 1)
    #expect(record.pairs.last?.proof == [])
    #expect(record.baselineClear == [.option])
  }

  @Test func anUnflaggedForeignKeyChangesNothing() {
    var record = Self.started()
    Self.chord(&record)
    record.observeKey(
      isDown: true, keyCode: 0, rawFlags: 0, timestamp: 11, isAutorepeat: false,
      recordKeys: [Self.controlSpace], generation: 1)
    #expect(record.pairs.last?.proof == [.control])
  }

  @Test func aReplacementDownRetiresTheIncompletePair() {
    var record = Self.started()
    Self.chord(&record, up: nil)
    Self.chord(&record, down: 10.5, up: nil)
    #expect(record.pairs.count == 1)
    #expect(record.pairs.last?.downTime == 10.5)
    #expect(record.pairs.last?.proof == [])
  }

  @Test func controlAndOptionAreIndependent() {
    let both = ChordModifierRecord.RecordKey(keyCode: Self.space, modifiers: [.control, .option])
    var record = Self.started()
    Self.chord(&record, flags: Self.control | Self.option, keys: [both])
    #expect(record.pairs.last?.proof == [.control, .option])
    // An Option edge that does not carry Control leaves Control's proof alone.
    _ = record.observeModifierChange(familyKey: .option, rawFlags: 0)
    #expect(record.pairs.last?.proof == [.control])
  }

  @Test func twoRecordShortcutsOnOneKeyArePickedByTheDownsModifiers() {
    let controlJ = ChordModifierRecord.RecordKey(keyCode: 38, modifiers: [.control])
    let optionJ = ChordModifierRecord.RecordKey(keyCode: 38, modifiers: [.option])
    var record = Self.started()
    record.observeKey(
      isDown: true, keyCode: 38, rawFlags: Self.option, timestamp: 10, isAutorepeat: false,
      recordKeys: [controlJ, optionJ], generation: 1)
    #expect(record.pairs.last?.families == [.option])
    #expect(record.pairs.last?.proof == [.option])
  }

  @Test func aStickyTransitionRetiresItsFamilyAndOnOffRetiresBoth() {
    let both = ChordModifierRecord.RecordKey(keyCode: Self.space, modifiers: [.control, .option])
    var record = Self.started()
    Self.chord(&record, flags: Self.control | Self.option, keys: [both])
    record.observeStickyTransition(family: .option)
    #expect(record.pairs.last?.proof == [.control])
    record.observeStickyTransition(family: nil)
    #expect(record.pairs.last?.proof == [])
  }

  @Test func anotherModifierCarryingTheFamilyRetiresIt() {
    var record = Self.started()
    Self.chord(&record)
    // Shift pressed while Control reads set: the Shift event carries Control.
    _ = record.observeModifierChange(familyKey: nil, rawFlags: Self.control | 0x20000)
    #expect(record.pairs.last?.proof == [])
  }

  @Test func noEpochOrAnEndedEpochProvesNothing() {
    var never = ChordModifierRecord()
    Self.chord(&never)
    #expect(never.pairs.isEmpty)

    var record = Self.started()
    Self.chord(&record)
    record.endEpoch()
    #expect(record.pairs.isEmpty)
    #expect(record.baselineClear.isEmpty)
    Self.chord(&record, down: 20, up: 20.001)
    #expect(record.pairs.isEmpty)
  }

  @Test func recordKeysAreArmedChordsWithControlOrOptionOnly() {
    var bindings = ShortcutBindings.shipped
    bindings.record = .keyboard(keyCode: Self.space, modifiers: [.control])
    bindings.recordUnpolished = .keyboard(keyCode: 0, modifiers: [.command])
    bindings.recordTranslated = .keyboard(keyCode: ModifierKeyCodes.rightOption, modifiers: [])
    let configuration = KeyStateTracker.Configuration(
      bindings: bindings, armed: [.record, .recordUnpolished, .recordTranslated])
    #expect(
      ChordModifierRecord.recordKeys(configuration) == [
        .init(keyCode: Self.space, modifiers: [.control])
      ])
    let unarmed = KeyStateTracker.Configuration(bindings: bindings, armed: [])
    #expect(ChordModifierRecord.recordKeys(unarmed).isEmpty)
  }
}

/// #5331 Phase A: the production ingress feeds the record raw events and retires it at the
/// listener's lifecycle boundaries.
///
/// Product Outcome: when this fails, a stale proof survives a listener gap and the app releases a
/// modifier it could not see being pressed, or the helper's chord never earns proof.
@MainActor
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct ChordModifierIngressTests {

  nonisolated private static let space: UInt16 = 49
  nonisolated private static let control = CGEventFlags.maskControl.rawValue

  private final class Rig: Sendable {
    let clock = HotkeyTestClock(500)
    let timers: HotkeyTestScheduler
    let engine: RecordGestureEngine
    let tables = OSAllocatedUnfairLock<(session: UInt64, hid: UInt64)>(initialState: (0, 0))
    let ingress: KeyboardListenerIngress

    @MainActor init(bindings custom: ShortcutBindings? = nil) {
      timers = HotkeyTestScheduler(clock: clock)
      var bindings = ShortcutBindings.shipped
      bindings.record = .keyboard(keyCode: ChordModifierIngressTests.space, modifiers: [.control])
      if let custom { bindings = custom }
      engine = RecordGestureEngine(
        binding: bindings.record, mode: .toggle, clock: clock.uptime, scheduler: timers.scheduler)
      engine.configure(bindings: bindings, mode: .toggle)
      let tables = self.tables
      ingress = KeyboardListenerIngress(
        installation: 1, engine: engine, reader: { _ in [:] }, clock: clock.uptime,
        scheduler: timers.scheduler, toMain: { _ in },
        modifierTables: { tables.withLock { $0 } })
      engine.openListenerAdmission(installation: 1)
    }

    func key(_ down: Bool, flags: UInt64, at t: TimeInterval, ours: Bool = false) {
      _ = ingress.receive(
        KeyEventValue(
          kind: down ? .keyDown : .keyUp, keyCode: ChordModifierIngressTests.space,
          rawFlags: flags, timestamp: t, isAutorepeat: false, isOurs: ours))
    }

    func notice(_ kind: KeyEventValue.Kind) {
      _ = ingress.receive(KeyEventValue(kind: kind, keyCode: 0, rawFlags: 0, timestamp: nil))
    }
  }

  @Test func helperChordAfterInstallEarnsProof() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    rig.key(false, flags: Self.control, at: 10.0001)
    let pair = rig.ingress.chordModifierRecord.pairs.last
    #expect(pair?.isComplete == true)
    #expect(pair?.proof == [.control])
  }

  @Test func controlHeldInATableAtInstallEarnsNoProof() {
    let rig = Rig()
    rig.tables.withLock { $0 = (0, Self.control) }
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    #expect(rig.ingress.chordModifierRecord.pairs.last?.proof == [])
  }

  @Test func ourOwnMarkedEventsAreNotRecorded() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10, ours: true)
    #expect(rig.ingress.chordModifierRecord.pairs.isEmpty)
  }

  @Test(arguments: [KeyEventValue.Kind.stormStopped, .accessRevoked])
  func aTerminalNoticeRetiresProof(_ kind: KeyEventValue.Kind) {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    rig.notice(kind)
    #expect(rig.ingress.chordModifierRecord.pairs.isEmpty)
    #expect(rig.ingress.chordModifierRecord.epochOpen == false)
  }

  @Test func reenableRetiresOldProofAndReseedsFromTheTables() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    rig.notice(.tapReenabled)
    let record = rig.ingress.chordModifierRecord
    #expect(record.pairs.isEmpty)
    #expect(record.epochOpen)
    #expect(record.baselineClear == [.control, .option])
  }

  @Test func closeRetiresProof() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    rig.ingress.close()
    #expect(rig.ingress.chordModifierRecord.pairs.isEmpty)
  }

  @Test func secureInputOnRetiresAndOffReseeds() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    _ = rig.ingress.receive(
      KeyEventValue(
        kind: .secureInputChanged, keyCode: 0, rawFlags: 0, timestamp: nil,
        secureInput: SecureInputObservation(enabled: true, ownerPID: 1)))
    #expect(rig.ingress.chordModifierRecord.pairs.isEmpty)
    #expect(rig.ingress.chordModifierRecord.epochOpen == false)
    _ = rig.ingress.receive(
      KeyEventValue(
        kind: .secureInputChanged, keyCode: 0, rawFlags: 0, timestamp: nil,
        secureInput: SecureInputObservation(enabled: false, ownerPID: nil)))
    #expect(rig.ingress.chordModifierRecord.epochOpen)
  }

  @Test func aDeliveredStickyTransitionRetiresPendingChordProofForItsOwnFamily() {
    // Bare Right Option Sticky tap for Record, Control+J for Record Unpolished.
    var bindings = ShortcutBindings.shipped
    bindings.record = .keyboard(keyCode: ModifierKeyCodes.rightOption, modifiers: [])
    bindings.stickyRecordTapEnabled = true
    bindings.recordUnpolished = .keyboard(keyCode: 38, modifiers: [.control])
    let rig = Rig(bindings: bindings)
    rig.ingress.setStickyKeysTap(true, osStickyKeysOn: true)
    rig.ingress.start()
    for down in [true, false] {
      _ = rig.ingress.receive(
        KeyEventValue(
          kind: down ? .keyDown : .keyUp, keyCode: 38, rawFlags: Self.control, timestamp: 10,
          isHardwareHID: false))
    }
    #expect(rig.ingress.chordModifierRecord.pairs.last?.proof == [.control])
    // NX_SUBTYPE_STICKYKEYS_CONTROL_DOWN: a Control latch.
    _ = rig.ingress.receive(
      KeyEventValue(
        kind: .stickyKeysTransition, keyCode: 0, rawFlags: 0, timestamp: 11,
        stickyKeysSubtype: 111))
    #expect(rig.ingress.chordModifierRecord.pairs.last?.proof == [])
  }

  @Test func aDisableNoticeRetiresProofBeforeTheReenable() {
    let rig = Rig()
    rig.ingress.start()
    rig.key(true, flags: Self.control, at: 10)
    rig.key(false, flags: Self.control, at: 10.0001)
    #expect(rig.ingress.chordModifierRecord.pairs.last?.proof == [.control])
    rig.notice(.tapDisabled)
    #expect(rig.ingress.chordModifierRecord.pairs.isEmpty)
    #expect(rig.ingress.chordModifierRecord.epochOpen == false)
  }

  @Test func aRealControlPressBeforeTheChordEarnsNoProof() {
    let rig = Rig()
    rig.ingress.start()
    _ = rig.ingress.receive(
      KeyEventValue(kind: .flagsChanged, keyCode: 59, rawFlags: Self.control | 0x1, timestamp: 9))
    rig.key(true, flags: Self.control | 0x1, at: 10)
    #expect(rig.ingress.chordModifierRecord.pairs.last?.proof == [])
  }
}
