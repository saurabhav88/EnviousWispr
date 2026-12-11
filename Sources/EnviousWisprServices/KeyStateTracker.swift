import AppKit

/// Which standalone modifier keys are physically held, read from the keyboard listener's
/// `flagsChanged` stream (#3544 P2, plan §3.1).
///
/// **Observed state only.** It knows which keys are down and which role each one would match under
/// the configuration it is handed. It does not own press ownership, the consumed-cancel tail,
/// actions or recording: those stay with the policy driver (plan §3c), so this type never decides
/// that anything happens.
///
/// **One edge per real change.** A modifier key event carries the aggregate flag for its family
/// (any Option held) and, from real keyboards, device-dependent side bits (which Option). The
/// changed key's own side bit decides whether IT is down. Synthetic HID posts carry the aggregate
/// flag and no side bits (#3544 P0), so with no side bits the event is aggregate-only evidence:
/// enough to start a hold for an unheld key, never enough to release a held key while the family
/// is still on. Such a key is reported ambiguous until definite side evidence returns, the family
/// clears, or a reconciliation answers. Nothing here invents a release, or a press for a key other than the one that changed.
///
/// **Globe.** Key code 63 only, read from `.function`. The function flag also rides on arrows and
/// F-row keys; those are not Globe presses. Caps Lock is not a standalone modifier here, as in
/// `ModifierKeyCodes`.
package struct KeyStateTracker: Equatable, Sendable {

  /// The bindings and armed roles every role answer is computed under. One value per operation,
  /// so an edge's role always matches one coherent configuration.
  package struct Configuration: Equatable, Sendable {
    package var bindings: ShortcutBindings
    package var armed: Set<ShortcutRole>
    package init(bindings: ShortcutBindings, armed: Set<ShortcutRole>) {
      self.bindings = bindings
      self.armed = armed
    }
  }

  /// What justified an edge.
  package enum Evidence: Equatable, Sendable {
    /// The changed key's own side bit.
    case sideBit
    /// Aggregate flag on and no side bits (synthetic HID shape): press only.
    case aggregateOnly
    /// The family's aggregate flag went off, which releases every held member.
    case aggregateCleared
    /// Globe's `.function` flag on key code 63.
    case functionFlag
    /// A key-state reader confirmed the key is up.
    case reconciled
  }

  package enum Phase: Equatable, Sendable {
    case press
    case release
  }

  /// One observed press or release of a physical key. `role` is a candidate under the supplied
  /// configuration, not an action: the policy driver pairs releases with the press it admitted.
  package struct Edge: Equatable, Sendable {
    package let phase: Phase
    package let keyCode: UInt16
    /// The event's own time (seconds since startup), nil when unknown. Not invented here.
    package let occurred: TimeInterval?
    package let handled: TimeInterval
    package let evidence: Evidence
    package let role: ShortcutRole?
  }

  /// The result of one input: its edges. A release of a key never seen down makes none.
  package struct Update: Equatable, Sendable {
    package var edges: [Edge] = []
  }

  /// One held key: when it was first seen down and on what evidence. Duplicates never refresh it.
  package struct Hold: Equatable, Sendable {
    package let firstOccurred: TimeInterval?
    package let firstHandled: TimeInterval
    package let evidence: Evidence
  }

  /// A key-state reader's answer for one key.
  package enum Reading: Equatable, Sendable {
    case down
    case up
    case unknown
  }

  package private(set) var held: [UInt16: Hold] = [:]
  /// Held keys whose release could not be proven from aggregate-only evidence.
  package private(set) var ambiguous: Set<UInt16> = []
  /// Ordinary (non-modifier) keys seen down and not yet up (#3544 P4), each with when its latest
  /// keyDown (a press or an autorepeat) happened. Local state only: never logged, never sent. Only
  /// an event adds a key (#5234): macOS's key-state reading can keep reporting a key that another
  /// program posted down without a keyUp (seen for F20), so a reading may remove a key but never
  /// add one. Age never removes a key; it only stops the key refusing a start
  /// (`isOrdinaryKeyHeld`).
  package private(set) var ordinaryDown: [UInt16: TimeInterval] = [:]
  /// Timestamps for a key removed by a reading. `isOrdinaryKeyHeld` owns when this history counts.
  private struct ReadUp: Equatable, Sendable {
    let readAt: TimeInterval
    let lastDown: TimeInterval
  }
  private var ordinaryReadUpAt: [UInt16: ReadUp] = [:]
  /// Held keys a reading read up but kept under `ordinaryReadUpGuard`, each with when that guard
  /// ends (`guardEnd(after:)` of its latest keyDown time) (#5234). An applied reading that asks about the
  /// key at or after that time settles it, and removes the key if it reads up; the key's own
  /// keyDown or keyUp clears it. Only held-map keys have one. The ingress reads the held keys
  /// again at the earliest (`OrdinaryResync.guardEndsAt`, `KeyboardListenerIngress.armGuardRetry`).
  package private(set) var ordinaryGuardEnds: [UInt16: TimeInterval] = [:]
  /// How long `isOrdinaryKeyHeld` keeps a removed key's read-up history.
  package static let ordinaryReadUpMemory: TimeInterval = 2
  /// The freshness window `isOrdinaryKeyHeld` applies (#5234): a key whose latest keyDown is more
  /// than this before a record press does not count as held for it. A key held with key repeat on
  /// refreshes its keyDown time at every autorepeat; a key whose keyUp was lost stops blocking
  /// within this window. Wispr Flow re-confirms an extra key quiet for over 2500 ms before
  /// honoring it.
  package static let ordinaryHoldWindow: TimeInterval = 2.5
  /// A reading never removes a key whose latest keyDown was this recent (#5234; Wispr Flow's helper
  /// uses the same 0.25 s cutoff before it calls a key stale).
  package static let ordinaryReadUpGuard: TimeInterval = 0.25

  package init() {}

  // MARK: - Side bits

  /// Device-dependent left and right masks per family, from `IOLLEvent.h`
  /// (`NX_DEVICEL*KEYMASK` / `NX_DEVICER*KEYMASK`), mirrored as primitives so this file needs no
  /// IOKit import.
  /// What the system's current modifier flags (`CGEventSource.flagsState(.hidSystemState)`) say
  /// about `key`. The family flag off proves it up; its own side bit proves it down; another side's
  /// bit with its own clear proves it up. The family on with no side bits at all (synthetic input)
  /// proves nothing, so it is `.unknown` and a reconciliation changes nothing. Globe reads its
  /// function flag. `CGEventSource.keyState` is not used: it read a held modifier as up (#3544 P3
  /// hotfix), which ended push-to-talk holds at the first five-second sweep.
  package static func reading(forKey key: UInt16, flags: UInt64) -> Reading {
    guard let flag = ModifierKeyCodes.flag(for: key) else { return .unknown }
    guard flags & UInt64(flag.rawValue) != 0 else { return .up }
    guard let masks = sideMasks[key] else { return .down }
    if flags & masks.own != 0 { return .down }
    if flags & masks.family != 0 { return .up }
    return .unknown
  }

  /// Both device-dependent side masks (`left | right`) for `key`'s modifier family, or 0 for keys
  /// without left/right device masks (#5060).
  package static func familySideBits(forKey key: UInt16) -> UInt64 {
    sideMasks[key]?.family ?? 0
  }

  package static func sideBit(forKey key: UInt16) -> UInt64 {
    sideMasks[key]?.own ?? 0
  }

  /// Clear any tracked physical holds or ambiguity for `flag`'s modifier family when Sticky Keys
  /// Toggle tap takes over that family (#5060).
  package mutating func forgetModifierFamily(_ flag: NSEvent.ModifierFlags) {
    for key in Array(held.keys) where ModifierKeyCodes.flag(for: key) == flag {
      held.removeValue(forKey: key)
      ambiguous.remove(key)
    }
  }

  private static let sideMasks: [UInt16: (own: UInt64, family: UInt64)] = {
    let control: (left: UInt64, right: UInt64) = (0x0000_0001, 0x0000_2000)
    let shift: (left: UInt64, right: UInt64) = (0x0000_0002, 0x0000_0004)
    let command: (left: UInt64, right: UInt64) = (0x0000_0008, 0x0000_0010)
    let option: (left: UInt64, right: UInt64) = (0x0000_0020, 0x0000_0040)
    func pair(_ m: (left: UInt64, right: UInt64)) -> UInt64 { m.left | m.right }
    return [
      ModifierKeyCodes.leftControl: (control.left, pair(control)),
      ModifierKeyCodes.rightControl: (control.right, pair(control)),
      ModifierKeyCodes.leftShift: (shift.left, pair(shift)),
      ModifierKeyCodes.rightShift: (shift.right, pair(shift)),
      ModifierKeyCodes.leftCommand: (command.left, pair(command)),
      ModifierKeyCodes.rightCommand: (command.right, pair(command)),
      ModifierKeyCodes.leftOption: (option.left, pair(option)),
      ModifierKeyCodes.rightOption: (option.right, pair(option)),
    ]
  }()

  // MARK: - Input

  /// Apply one ordinary keyDown or keyUp handled at `handled` (#3544 P4) and return whether it is a
  /// non-autorepeat keyDown. Only an unmarked event for an eligible key is admitted. An admitted
  /// keyDown, autorepeat included, stores its accepted event time
  /// (`RecordGesture.InputTime.accepting`) or else `handled` (#5234); any admitted event clears
  /// that key's read-up history.
  package mutating func ingestOrdinary(_ event: KeyEventValue, handled: TimeInterval) -> Bool {
    guard !event.isOurs, ModifierKeyCodes.isHeldOrdinaryKey(event.keyCode) else { return false }
    switch event.kind {
    case .keyDown:
      ordinaryDown[event.keyCode] =
        RecordGesture.InputTime.accepting(stamp: event.timestamp, handled: handled).occurred
        ?? handled
      ordinaryReadUpAt[event.keyCode] = nil
      ordinaryGuardEnds[event.keyCode] = nil
      return !event.isAutorepeat
    case .keyUp:
      ordinaryDown[event.keyCode] = nil
      ordinaryReadUpAt[event.keyCode] = nil
      ordinaryGuardEnds[event.keyCode] = nil
      return false
    case .flagsChanged, .mouseClick, .tapReenabled, .secureInputChanged, .stormStopped,
      .accessRevoked:
      return false
    }
  }

  /// Whether an ordinary key counts as held for a record press that occurred at `occurred` (handled
  /// at `handled`): one the events say is down, or one a reading removed after that moment, and in
  /// either case with its latest keyDown at most `ordinaryHoldWindow` before the press, or after it
  /// (#5234). Read-up history at least `ordinaryReadUpMemory` old by `handled` is dropped first.
  /// The window uses the press's plausible occurrence time, else `handled`. The read-up comparison
  /// treats a press with no occurrence time as `ordinaryReadUpMemory` / 2 before it was handled.
  package mutating func isOrdinaryKeyHeld(occurred: TimeInterval?, handled: TimeInterval) -> Bool {
    ordinaryReadUpAt = ordinaryReadUpAt.filter {
      handled - $0.value.readAt < Self.ordinaryReadUpMemory
    }
    let pressAt =
      RecordGesture.InputTime.accepting(stamp: occurred, handled: handled).occurred ?? handled
    func recent(_ lastDown: TimeInterval) -> Bool { pressAt - lastDown <= Self.ordinaryHoldWindow }
    if ordinaryDown.values.contains(where: recent) { return true }
    let moment = occurred ?? handled - Self.ordinaryReadUpMemory / 2
    return ordinaryReadUpAt.values.contains { $0.readAt > moment && recent($0.lastDown) }
  }

  /// What one reading did (#5234).
  package struct OrdinaryResync: Equatable, Sendable {
    /// Held keys the reading removed.
    package var removed = 0
    /// Eligible keys read down while absent from the held map, excluding `except`: never added.
    package var unseen = 0
    /// After the reading, the earliest `ordinaryGuardEnds` time still waiting for a reading; nil
    /// when none is. The ingress reads the held keys again then
    /// (`KeyboardListenerIngress.armGuardRetry`).
    package var guardEndsAt: TimeInterval?
  }

  /// Apply the answers supplied by the ingress's recovery scan or sweep at `readAt` for the keys
  /// it `asked` about. `isOrdinaryKeyHeld` decides when a removed key's history counts. A key read
  /// up before its guard end (`guardEnd(after:)`) is kept and waits in `ordinaryGuardEnds`; a reading asking about a waiting key at or after its guard end settles it
  /// whatever the answer. A key read down is never added (#5234): if it is not in the held map it
  /// is counted as unseen. `except` keeps the key of the event being handled, which its own event
  /// then applies. Unknown changes nothing else.
  @discardableResult
  package mutating func resyncOrdinary(
    _ answers: [UInt16: Reading], asked: Set<UInt16>, at readAt: TimeInterval,
    except: UInt16? = nil
  ) -> OrdinaryResync {
    var result = OrdinaryResync()
    for key in asked where key != except {
      if let ends = ordinaryGuardEnds[key], readAt >= ends { ordinaryGuardEnds[key] = nil }
    }
    // The event applies its own key after this resync. Dismissal freshness comes
    // from isAutorepeat, not ordinaryDown insertion, so excluding the key does not
    // independently protect fresh-key dismissal. Keep the exclusion to avoid counting
    // the event's own key as a reading-driven recovery.
    for (key, answer) in answers where key != except && ModifierKeyCodes.isHeldOrdinaryKey(key) {
      switch answer {
      case .down:
        if ordinaryDown[key] == nil { result.unseen += 1 }
      case .up:
        guard let lastDown = ordinaryDown[key] else { continue }
        let ends = Self.guardEnd(after: lastDown)
        guard readAt >= ends else {
          ordinaryGuardEnds[key] = ends
          continue
        }
        ordinaryDown[key] = nil
        ordinaryReadUpAt[key] = ReadUp(readAt: readAt, lastDown: lastDown)
        ordinaryGuardEnds[key] = nil
        result.removed += 1
      case .unknown: break
      }
    }
    result.guardEndsAt = ordinaryGuardEnds.values.min()
    return result
  }

  /// When the guard for a key whose latest keyDown was at `lastDown` ends: the sum, moved up one
  /// step if rounding put it less than `ordinaryReadUpGuard` after `lastDown` (#5234). The keep
  /// decision, the settlement and the ingress's retry deadline all compare against this one value,
  /// so a reading at that deadline always settles the key and never keeps it again.
  private static func guardEnd(after lastDown: TimeInterval) -> TimeInterval {
    let ends = lastDown + ordinaryReadUpGuard
    return ends - lastDown < ordinaryReadUpGuard ? ends.nextUp : ends
  }

  /// Apply one listener event. Ignores everything but an unmarked `flagsChanged` from a standalone
  /// modifier key.
  package mutating func ingest(
    _ event: KeyEventValue, handled: TimeInterval, configuration: Configuration
  ) -> Update {
    guard event.kind == .flagsChanged, !event.isOurs,
      let flag = ModifierKeyCodes.flag(for: event.keyCode)
    else { return Update() }
    let key = event.keyCode
    let familyOn = event.rawFlags & UInt64(flag.rawValue) != 0
    var update = Update()

    func edge(_ phase: Phase, _ code: UInt16, _ evidence: Evidence) -> Edge {
      Edge(
        phase: phase, keyCode: code, occurred: event.timestamp, handled: handled,
        evidence: evidence,
        role: ShortcutMatcher.role(
          forBareModifierKeyCode: code, bindings: configuration.bindings,
          armed: configuration.armed))
    }
    func press(_ evidence: Evidence) {
      // Definite evidence that the key is down ends any ambiguity, even for a key already held.
      ambiguous.remove(key)
      guard held[key] == nil else { return }
      held[key] = Hold(firstOccurred: event.timestamp, firstHandled: handled, evidence: evidence)
      update.edges.append(edge(.press, key, evidence))
    }
    func release(_ code: UInt16, _ evidence: Evidence) {
      guard held.removeValue(forKey: code) != nil else { return }
      ambiguous.remove(code)
      update.edges.append(edge(.release, code, evidence))
    }

    /// The changed key going up: a release edge if a hold was observed, else nothing.
    func releaseChanged(_ evidence: Evidence) {
      release(key, evidence)
    }

    guard let masks = Self.sideMasks[key] else {
      // Globe: no side bits, its own flag is its state.
      if familyOn { press(.functionFlag) } else { releaseChanged(.functionFlag) }
      return update
    }
    if !familyOn {
      // The family is off: every member that was held is released, in key-code order.
      let members = held.keys.filter { Self.sideMasks[$0]?.family == masks.family }.sorted()
      for member in members { release(member, .aggregateCleared) }
      return update
    }
    if event.rawFlags & masks.family != 0 {
      if event.rawFlags & masks.own != 0 { press(.sideBit) } else { releaseChanged(.sideBit) }
      return update
    }
    // Aggregate on, no side bits: a press for an unheld key; for a held key, not proof of anything.
    if held[key] == nil {
      press(.aggregateOnly)
    } else {
      ambiguous.insert(key)
    }
    return update
  }

  // MARK: - Reconciliation

  /// Ask `reader` about every held key, then apply its answers: up releases (`reconciled`), down
  /// keeps and clears any ambiguity, unknown changes nothing. The reader is called once, before
  /// any state changes, and never asked about keys that are not held; nothing here can start a hold.
  /// A hold whose press was aggregate-only evidence is never released by an up answer (#3544 P4
  /// C2): the reader cannot see such input, so only observed events end it.
  package mutating func reconcile(
    handled: TimeInterval, configuration: Configuration,
    reader: (Set<UInt16>) -> [UInt16: Reading]
  ) -> [Edge] {
    let keys = Set(held.keys)
    guard !keys.isEmpty else { return [] }
    let answers = reader(keys)
    var edges: [Edge] = []
    for key in keys.sorted() {
      switch answers[key] ?? .unknown {
      case .up where held[key]?.evidence == .aggregateOnly:
        continue
      case .up:
        held.removeValue(forKey: key)
        ambiguous.remove(key)
        edges.append(
          Edge(
            phase: .release, keyCode: key, occurred: nil, handled: handled, evidence: .reconciled,
            role: ShortcutMatcher.role(
              forBareModifierKeyCode: key, bindings: configuration.bindings,
              armed: configuration.armed)))
      case .down:
        ambiguous.remove(key)
      case .unknown:
        break
      }
    }
    return edges
  }
}
