import AppKit
import CoreGraphics
import Foundation

/// What the keyboard listener saw around each record-chord press (#5331 Phase A): whether the
/// chord's own key-down set Control or Option from a known-clear state, with no modifier event of
/// that family since. The release gate reads this to decide whether the app may post one release
/// for a modifier a helper left set (a helper that posts a Control-flagged chord at the HID tap
/// and never posts a Control release leaves Control set in both flag tables).
///
/// A person or a program that holds the modifier on purpose sends a modifier event for it before
/// the chord (measured: real Control and Option, and Sticky Keys latch and lock, every time), so
/// that family's proof is never valid for that chord.
///
/// Value type, mutated only under `KeyboardListenerIngress`'s lock on the listener thread. Every
/// event that creates, invalidates or consumes proof is one of the plan's L0-L5a rows; the gate's
/// rows (L6-L13) live with the gate.
package struct ChordModifierRecord: Sendable, Equatable {

  /// A record-chord modifier family the app may release. Command and Shift never are (#5060).
  package enum Family: CaseIterable, Sendable, Hashable {
    case control
    case option

    package var flag: CGEventFlags {
      switch self {
      case .control: return .maskControl
      case .option: return .maskAlternate
      }
    }

    package var modifier: NSEvent.ModifierFlags {
      switch self {
      case .control: return .control
      case .option: return .option
      }
    }

    package static func families(in modifiers: NSEvent.ModifierFlags) -> Set<Family> {
      Set(allCases.filter { modifiers.contains($0.modifier) })
    }

    package static func families(inRaw raw: UInt64) -> Set<Family> {
      Set(allCases.filter { raw & $0.flag.rawValue != 0 })
    }
  }

  /// One raw down/up pair of a record binding's key.
  package struct Pair: Sendable, Equatable {
    package let id: UInt64
    package let epoch: UInt64
    package let keyCode: UInt16
    /// The binding's Control/Option families at the press.
    package let families: Set<Family>
    /// The listener configuration generation the press was seen under.
    package let generation: UInt64
    package let downTime: TimeInterval?
    package let downFlags: UInt64
    package var upTime: TimeInterval?
    package var upFlags: UInt64?
    /// Families whose proof is still valid: the down carried the family from a known-clear
    /// baseline, and nothing has invalidated it since.
    package var proof: Set<Family>

    package var isComplete: Bool { upFlags != nil }
  }

  /// A record binding key the listener should pair, with its Control/Option families.
  package struct RecordKey: Sendable, Equatable {
    package let keyCode: UInt16
    /// The binding's Control, Option, Command and Shift, as a key-down must carry them.
    package let modifiers: NSEvent.ModifierFlags
    package var families: Set<Family> { Family.families(in: modifiers) }

    package init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
      self.keyCode = keyCode
      self.modifiers = modifiers.intersection(RecordKey.chordModifiers)
    }

    static let chordModifiers: NSEvent.ModifierFlags = [.control, .option, .command, .shift]

    /// Two record shortcuts can share a key (Control+J and Option+J): the down's own modifiers
    /// pick the binding.
    func matches(keyCode: UInt16, rawFlags: UInt64) -> Bool {
      let held = NSEvent.ModifierFlags(rawValue: UInt(truncatingIfNeeded: rawFlags))
        .intersection(Self.chordModifiers)
      return self.keyCode == keyCode && held == modifiers
    }
  }

  /// How many pairs are kept (start and stop chords plus slack).
  package static let pairLimit = 4

  package private(set) var epoch: UInt64 = 0
  /// False until the first epoch starts and after every epoch end.
  package private(set) var epochOpen = false
  /// Families known clear with no family-bearing event since.
  package private(set) var baselineClear: Set<Family> = []
  package private(set) var pairs: [Pair] = []
  /// Advances on every event that can change a family's state, so a table read taken outside the
  /// lock applies only if nothing moved meanwhile.
  package private(set) var serial: UInt64 = 0
  /// L8: families with an unmarked modifier event since both tables last read them clear. With
  /// Sticky Keys on, a latch or lock always starts with such an event, and the lock tap after it
  /// sends none, so the gate vetoes these families until both tables read clear again.
  package private(set) var edgeSinceClear: Set<Family> = []
  /// L6/L7: the gate's release in flight, per family, by its nonce.
  package private(set) var pendingRelease: [Family: UInt32] = [:]
  /// L6: families whose in-flight release the listener saw (the nonce matched and the event left
  /// the family clear).
  package private(set) var releaseSeen: Set<Family> = []
  private var nextPairID: UInt64 = 0

  package init() {}

  // MARK: - Epochs (L0, L1)

  /// L1: a listener installation, re-enable or reinstall started observing. `clearNow` are the
  /// families both flag tables read clear.
  package mutating func startEpoch(clearNow: Set<Family>) {
    epoch &+= 1
    epochOpen = true
    serial &+= 1
    pairs.removeAll()
    baselineClear = clearNow
    edgeSinceClear = Set(Family.allCases).subtracting(clearNow)
    pendingRelease.removeAll()
    releaseSeen.removeAll()
  }

  /// L0 (and L9): observation stopped or events may have been hidden. Nothing proves anything
  /// until the next epoch starts.
  package mutating func endEpoch() {
    epoch &+= 1
    epochOpen = false
    serial &+= 1
    pairs.removeAll()
    baselineClear = []
    edgeSinceClear = Set(Family.allCases)
    pendingRelease.removeAll()
    releaseSeen.removeAll()
  }

  /// Seed families from a table read taken outside the lock (L3's seeding, and the gate's settle
  /// reads): applies only if nothing changed since `serialAtRead`.
  package mutating func seedBaseline(clearNow: Set<Family>, serialAtRead: UInt64) {
    guard epochOpen, serial == serialAtRead else { return }
    baselineClear.formUnion(clearNow)
    edgeSinceClear.subtract(clearNow)
  }

  // MARK: - Events (L3, L4, L5, L5a)

  /// An unmarked `flagsChanged`. `familyKey` is the family whose own key changed (nil for
  /// Command, Shift, Fn or an unknown key). Returns the families whose clear state should be
  /// confirmed against both tables before seeding (L3).
  package mutating func observeModifierChange(familyKey: Family?, rawFlags: UInt64) -> Set<Family> {
    serial &+= 1
    guard epochOpen else { return [] }
    let carried = Family.families(inRaw: rawFlags)
    var seedCandidates: Set<Family> = []
    if let family = familyKey {
      invalidate(family)
      edgeSinceClear.insert(family)
      if carried.contains(family) {
        // L4: the family is now set by an edge.
        baselineClear.remove(family)
      } else {
        // L3: a clear edge; seed only after both tables confirm.
        baselineClear.remove(family)
        seedCandidates.insert(family)
      }
    }
    // L5: another modifier's event that carries a family.
    for family in carried where family != familyKey {
      invalidate(family)
      baselineClear.remove(family)
      edgeSinceClear.insert(family)
    }
    return seedCandidates
  }

  /// An unmarked key down or up (raw flags, before any Sticky stripping). `recordKeys` are the
  /// armed record bindings' keys with Control or Option.
  package mutating func observeKey(
    isDown: Bool, keyCode: UInt16, rawFlags: UInt64, timestamp: TimeInterval?,
    isAutorepeat: Bool, recordKeys: [RecordKey], generation: UInt64
  ) {
    serial &+= 1
    guard epochOpen else { return }
    let carried = Family.families(inRaw: rawFlags)
    let recordKey = recordKeys.first { $0.matches(keyCode: keyCode, rawFlags: rawFlags) }

    if isDown, !isAutorepeat, let recordKey {
      // L5a: a replacement down retires an incomplete pair of the same key.
      pairs.removeAll { $0.keyCode == keyCode && !$0.isComplete }
      // Any other pending pair loses the families this down carries (L5).
      for family in carried { invalidate(family) }
      let proof = recordKey.families.intersection(carried).intersection(baselineClear)
      nextPairID &+= 1
      pairs.append(
        Pair(
          id: nextPairID, epoch: epoch, keyCode: keyCode, families: recordKey.families,
          generation: generation, downTime: timestamp, downFlags: rawFlags, upTime: nil,
          upFlags: nil, proof: proof))
      if pairs.count > Self.pairLimit { pairs.removeFirst(pairs.count - Self.pairLimit) }
      // L5a: the chord down spends the baseline of every family it carries.
      baselineClear.subtract(carried)
      return
    }

    if !isDown, let index = pairs.lastIndex(where: { $0.keyCode == keyCode && !$0.isComplete }) {
      // The pair's own up closes it; it may carry the family (the helper's up does).
      pairs[index].upTime = timestamp
      pairs[index].upFlags = rawFlags
      for family in carried {
        for other in pairs.indices where other != index { pairs[other].proof.remove(family) }
        baselineClear.remove(family)
        cancelRelease(family)
      }
      return
    }

    // L5: any other key event carrying a family (a repeat included).
    for family in carried {
      invalidate(family)
      baselineClear.remove(family)
    }
  }

  /// L8: a delivered Sticky Keys transition (only while the bare-key Sticky tap is on). `family`
  /// nil means Sticky Keys itself turned on or off: every family.
  package mutating func observeStickyTransition(family: Family?) {
    serial &+= 1
    for affected in family.map({ [$0] }) ?? Family.allCases {
      invalidate(affected)
      baselineClear.remove(affected)
    }
  }

  /// L4 for every pending pair: the family's proof is gone, and a release in flight for it can no
  /// longer confirm anything.
  package mutating func invalidate(_ family: Family) {
    for index in pairs.indices { pairs[index].proof.remove(family) }
    cancelRelease(family)
  }

  private mutating func cancelRelease(_ family: Family) {
    pendingRelease[family] = nil
    releaseSeen.remove(family)
  }

  // MARK: - Gate (L6, L7, L11)

  /// L11: the gate is about to post a release for `families` of pair `pairID`. Re-checked under
  /// the lock: the epoch is still `epoch`, the pair still holds proof, and no release is in flight
  /// for the family. Returns the families the gate may post now.
  package mutating func beginRelease(
    pairID: UInt64, epoch expected: UInt64, families: Set<Family>, nonce: UInt32
  ) -> Set<Family> {
    guard epochOpen, epoch == expected,
      let pair = pairs.first(where: { $0.id == pairID && $0.isComplete })
    else { return [] }
    let granted = families.intersection(pair.proof).filter { pendingRelease[$0] == nil }
    for family in granted {
      pendingRelease[family] = nonce
      releaseSeen.remove(family)
    }
    return granted
  }

  /// L6: a marked `flagsChanged` carrying a gate nonce, for `familyKey`'s own key. Counts only for
  /// that family, only while its release is in flight with that nonce, and only if the event
  /// leaves it clear.
  package mutating func observeGateRelease(nonce: UInt32, familyKey: Family?, rawFlags: UInt64) {
    guard let family = familyKey, pendingRelease[family] == nonce,
      rawFlags & family.flag.rawValue == 0
    else { return }
    releaseSeen.insert(family)
  }

  /// L7: the gate read both tables clear for `families` after the listener saw its release, with
  /// `serialAtRead` taken before that read. Confirms the families still pending with `nonce`.
  package mutating func confirmRelease(
    nonce: UInt32, families: Set<Family>, serialAtRead: UInt64
  ) -> Set<Family> {
    let confirmed = families.filter { pendingRelease[$0] == nonce && releaseSeen.contains($0) }
    guard epochOpen, serial == serialAtRead, !confirmed.isEmpty else { return [] }
    for family in confirmed { cancelRelease(family) }
    baselineClear.formUnion(confirmed)
    edgeSinceClear.subtract(confirmed)
    return confirmed
  }

  /// The settle deadline passed: the release in flight with `nonce` confirms nothing.
  package mutating func abandonRelease(nonce: UInt32) {
    for (family, pending) in pendingRelease where pending == nonce { cancelRelease(family) }
  }

  /// Every armed record binding with Control or Option, as `observeKey` pairs them. Bare-modifier
  /// bindings keep the #5324 path and are not paired.
  package static func recordKeys(
    _ configuration: KeyStateTracker.Configuration
  ) -> [RecordKey] {
    ([ShortcutRole.record] + ShortcutRole.optionalRecordRoles).compactMap { role in
      guard configuration.armed.contains(role),
        case .keyboard(let keyCode, let modifiers) = configuration.bindings[role],
        !configuration.bindings[role].isBareModifier
      else { return nil }
      let families = Family.families(in: modifiers)
      return families.isEmpty ? nil : RecordKey(keyCode: keyCode, modifiers: modifiers)
    }
  }
}
