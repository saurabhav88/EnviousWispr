import AppKit
import CoreGraphics
import Foundation
import os

/// The keyboard listener's production ingress for one installation (#3544 P3): the only reader of
/// standalone modifier keys (`flagsChanged`) for every bare-modifier shortcut.
///
/// **Ownership.** One `KeyStateTracker` under one lock owns which keys are physically held for this
/// installation. Each press is classified under one coherent configuration read from the record
/// gesture engine together with the generation that identifies it, and its ROUTE is remembered by
/// key, so its release goes where the press went whatever the configuration is by then:
/// - the bare push-to-talk record key to `RecordGestureEngine.ingestFromListener`, on this thread,
///   so a busy main thread can never delay or reorder the gesture (#3534);
/// - the bare cancel key to `RecordGestureEngine.cancelFromListener`, in the same order as record
///   input (its release is the consumed tail of the cancel, and goes nowhere);
/// - Quick Add, Paste Last, Copy Last and toggle-mode record to main, through `toMain`, carrying the
///   installation and generation they were classified under.
///
/// **Why releases follow routes, not the matcher.** The deleted `NSEvent` path read aggregate,
/// device-independent flags, so with the other side's modifier held a key's release looked like a
/// press, and once cancel had disarmed itself the matcher handed that "press" to the next role that
/// claimed the key: one cancel gesture discarded the recording AND opened the Quick Add panel
/// (#2381). The tracker reads side bits, so a release is a release; and remembering the route at
/// the press means a release can never be reinterpreted as another role.
///
/// **Reconciliation** (plan §3.5, B3/B4, A2; #3544 P3 hotfix). A dictation is part of the heart
/// path and may run 60 minutes, so a READ of key state never ends one on a single answer. Held
/// state is checked against the injected key-state reader every 5 s while any key is held or the
/// engine still owns a record press, and a key is released only when two consecutive sweeps read it
/// up with no input between them. Evidence that events may have been missed (a confirmed tap
/// re-enable, Secure Input clearing, an event the tracker could not place) does not release
/// anything: it restarts that count, so the next two sweeps decide. The reader runs outside every
/// lock; its answers apply only if the installation, the configuration generation and the input
/// sequence are unchanged since it was asked. Down keeps, unknown changes nothing; age alone never
/// releases a key. Nothing here can start a recording, make a second press or lock a take.
///
/// **Held-record watchdog.** The sweep also asks about the key of the press the engine owns, even
/// when this installation never saw it (a listener replaced mid-hold), and releases it on the same
/// two consecutive up readings, so a lost key-up cannot leave push-to-talk recording forever.
///
/// **Which holds a reading may end** (#3544 P4 C2). Only a hold whose press carried its own side
/// bit (or Globe's function flag): the modifier-flags reader cannot see input without side bits,
/// and can read such a key up while it is still held. That evidence travels with the engine's
/// owned press (`ListenerPressRecovery`), so it survives listener replacement and absence, and a
/// release decided from a reading names its attempt, so it can never end a newer press. An
/// aggregate-only hold ends only on observed input, an explicit stop or cancel, or the recording
/// cap.
///
/// Our own synthetic events (`isOurs`) and key code 179 (a second Globe code some keyboards send,
/// Wispr Flow ignores it too) change nothing. Every event passes through to the system, with one
/// exception (#3517): a Space press that locks a held push-to-talk take is consumed, together with
/// the repeats and key-up of that same physical press (see `receive`).
package final class KeyboardListenerIngress: Sendable {

  /// A shortcut edge that executes on main.
  package struct MainEdge: Sendable, Equatable {
    package let role: ShortcutRole
    package let keyCode: UInt16
    package let isPress: Bool
    package let installation: UInt64
    /// The listener configuration generation the press was classified under.
    package let generation: UInt64
    /// The Record and translate eligibility revision the press was classified under (#5005 §3.9
    /// R3-3): a Translate press is stale once eligibility has changed, even if it is back on.
    package var translateEligibilityRevision: UInt64 = 0
    /// True when this Toggle press is the Sticky Keys unlock tap (#5060): main drops it if Sticky
    /// Keys is already off, because turning Sticky Keys off also releases a locked modifier.
    package var isStickyUnlockToggle = false
  }

  /// macOS Sticky Keys state of the dedicated record family, as macOS's own transitions report it
  /// (#5060). `.latched` and `.locked` strip the family's flags and allow the paste exception.
  private enum StickyPhase: Sendable, Equatable {
    case clear
    case latched
    case locked
  }

  /// A decision already committed on the listener's side that field health reports (#3544 P6).
  /// Telemetry only: an observation never executes a shortcut, and it describes the moment it was
  /// made, so it is reported even after a rebind or a newer installation.
  package enum Observation: Sendable, Equatable {
    /// A push-to-talk press of a bare-modifier record key (`role`, `keyCode`) was refused because
    /// an ordinary key was held (`RecordGestureEngine.ListenerRefusal.ordinaryKeyHeld`).
    case startRefusedKeyHeld(role: ShortcutRole, keyCode: UInt16)
    /// A key-state reading removed a key the events still held, the first time this installation
    /// for that kind.
    case staleKeyCleared(StaleKind)
    /// macOS disabled this installation's tap and it was re-enabled, the first time this
    /// installation. Sent when it happens: the teardown row that totals disable episodes is often
    /// produced only at quit, when its capture is not guaranteed to leave.
    case tapReenabled
    /// The first recovery boundary this installation whose reading had a positive
    /// `KeyStateTracker.OrdinaryResync.unseen` count (#5234). Carries no key identity.
    case unseenKeyIgnored
  }

  /// Which kind of held key a reading removed. Raw values are the telemetry strings.
  package enum StaleKind: String, Sendable, Equatable {
    case modifier, ordinary
  }

  /// How often held state is verified while anything is held.
  package static let sweepInterval: TimeInterval = 5
  /// Key code 179: a second code some keyboards send for Globe; never a shortcut.
  package static let ignoredGlobeKeyCode: UInt16 = 179

  private enum Route: Sendable, Equatable {
    case engine(ShortcutRole)
    case cancel
    case main(ShortcutRole)
  }

  private enum Action: Sendable {
    /// `recovery`: for a press, whether a key-state reading may end it. `onlyAttempt`: for the
    /// watchdog's release, the attempt its reading was about.
    case engine(
      role: ShortcutRole, keyCode: UInt16, isPress: Bool, input: RecordGesture.InputTime,
      generation: UInt64, recovery: RecordGestureEngine.ListenerPressRecovery = .notReadable,
      onlyAttempt: UInt64? = nil, ordinaryKeyHeld: Bool = false,
      translateEligibilityRevision: UInt64? = nil)
    case cancel(keyCode: UInt16, generation: UInt64)
    case main(MainEdge)
    /// A fresh ordinary key press, for the engine's other-key dismissal (#3544 P4, D2). Carries
    /// no key identity: the engine needs only when it happened.
    case otherKey(input: RecordGesture.InputTime)
    /// A Space press that may lock a held push-to-talk take (#3517, #5109): the engine resolves
    /// ownership in input order against the admitted bare-key hold; if refused, the key falls
    /// through as any other ordinary key (`otherKey`). `token` names this decision so the
    /// invocation that queued it can learn its own answer (`drain(receiptFor:)`).
    case heldLock(
      input: RecordGesture.InputTime, heldModifierFlags: NSEvent.ModifierFlags,
      otherBareRecordFlagsDown: NSEvent.ModifierFlags, generation: UInt64, token: UInt64)
  }

  /// What running one queued action produced: for a `heldLock`, whether the engine accepted it.
  private struct Receipt {
    let token: UInt64
    let accepted: Bool
  }

  /// Space (`kVK_Space`).
  private static let spaceKeyCode: UInt16 = 49

  private struct State: Sendable {
    var tracker = KeyStateTracker()
    var routes: [UInt16: Route] = [:]
    var inputSequence: UInt64 = 0
    var closed = false
    /// The pending sweep's token (set when armed, cleared when it fires) and its handle.
    /// `nextSweepToken` also names guard retries.
    var sweepPending: UInt64?
    var sweepHandle: RecordGestureEngine.TimerHandle?
    var nextSweepToken: UInt64 = 0
    /// Actions committed in the critical section that produced them, run oldest first by one
    /// drainer at a time outside the lock. Raw input and reconciliation run on different threads
    /// (the tap's and the sweep's); without one queue, a reconciled release committed before a
    /// newer press could still reach the engine after it, and the press would read as a duplicate.
    var pending: [Action] = []
    var draining = false
    /// Keys the previous sweep read up, and the input sequence it read them at. A sweep releases a
    /// key only when two consecutive sweeps read it up with no input between them, so a single wrong
    /// reading can never end a dictation (#3544 P3 hotfix). Cleared by any sign of missed events.
    var sweepReadUp: (sequence: UInt64, keys: Set<UInt16>) = (0, [])
    /// Ordinary-key state must be read before the next event acts (#3544 P4): set for a new
    /// installation, and requested at a tap re-enable and Secure Input changing (keyDown and keyUp
    /// may have been lost), where the read runs at once. What a reading changes is
    /// `KeyStateTracker.resyncOrdinary`'s (#5234); a key held across a replacement enters the new
    /// held map only at its next keyDown. `resyncEpoch` advances with each request, so a resync
    /// that raced a newer one leaves it pending.
    var ordinaryResyncNeeded = true
    var resyncEpoch: UInt64 = 0
    /// Advanced by every ordinary key event. A reading of ordinary keys applies only if no ordinary
    /// event was handled while it was out: otherwise it could undo a newer keyDown.
    var ordinarySequence: UInt64 = 0
    /// Stale-key kinds this installation already reported (#3544 P6): one observation per kind.
    var staleReported: Set<StaleKind> = []
    /// Whether this installation already reported a tap re-enable (#3544 P6): one per installation.
    var reenableReported = false
    /// Whether this installation already reported an unseen key (#5234): one per installation.
    var unseenReported = false
    /// The scheduled guard retry's token, deadline and handle (`armGuardRetry`, #5234): one at a
    /// time, the earliest.
    var guardRetry: (token: UInt64, deadline: TimeInterval)?
    var guardRetryHandle: RecordGestureEngine.TimerHandle?
    /// #3517: the physical Space press now down, named by a fresh token at every non-autorepeat
    /// keyDown (even when the previous press's keyUp was missed). Nil while Space is up.
    var spacePress: UInt64?
    var nextSpaceToken: UInt64 = 0
    /// The physical Space press whose events are being consumed because it locked a held take.
    /// Always equal to `spacePress` or nil: a newer press, its keyUp, any recovery boundary and a
    /// reading that proves Space up all end it.
    var suppressedSpace: UInt64?
    var nextActionToken: UInt64 = 0
    var stickyTapEnabled = false
    /// The record family this installation dedicated, captured when the tap was configured.
    var stickyFamily: StickyKeysModifierPolicy.FamilyInfo?
    /// Whether macOS Sticky Keys is on: seeded from main's preference read, then kept current by
    /// macOS's own transitions (any `NX_SUBTYPE_STICKYKEYS_*` proves on; `OFF` says off). While on,
    /// hardware record-family `flagsChanged` only echo transitions and never toggle. A hardware
    /// press with no transition before it proves Sticky Keys went off while its `OFF` was missed.
    var osStickyKeysOn = false
    /// A latch or release transition was seen and its echo `flagsChanged` has not arrived yet
    /// (macOS posts the transition first; the lock has no echo).
    var awaitingStickyEcho = false
    var stickyPhase: StickyPhase = .clear
    /// False from install until a transition from a certain state (a latch from clear, a release,
    /// `ON`/`OFF`, or a HID key without the flag) proves the phase. Until then a
    /// lock or release clears a latch or lock made unseen, as the Keybinds help says, and never
    /// toggles.
    var stickyPhaseKnown = false
    /// A record-family key held down without Sticky Keys, per input path: HID input carries the
    /// merged hardware state, a posted event (Voice Control) only its poster's flags.
    var hardwareFamilyDown = false
    var postedFamilyDown = false
    /// Advanced on every Sticky Keys phase change so a paste candidate read outside the lock can be
    /// revalidated.
    var phaseGeneration: UInt64 = 0
    /// Record-chord modifier proof for the release gate (#5331).
    var chord = ChordModifierRecord()
  }

  package let installation: UInt64
  /// Test seam: runs after a reconciliation commits its actions and before it drains them, so a
  /// test can deliver newer input in exactly that window. Production never sets it.
  package let afterReconcileCommitForTesting: (@Sendable () -> Void)?
  /// Test seam: runs after the engine accepted a held-Space lock and before this invocation
  /// finalizes its suppression, outside every lock, so a test can deliver a reading, a boundary or
  /// a newer press in exactly that window. Production never sets it.
  package let afterHeldLockAcceptedForTesting: (@Sendable () -> Void)?
  package var pendingRecordEdgesForTesting: [Bool] {
    state.withLock { s in
      s.pending.compactMap { action in
        if case .engine(_, _, let press, _, _, _, _, _, _) = action { return press }
        return nil
      }
    }
  }
  private let engine: RecordGestureEngine
  private let reader: @Sendable (Set<UInt16>) -> [UInt16: KeyStateTracker.Reading]
  private let clock: RecordGestureEngine.Clock
  private let scheduler: RecordGestureEngine.Scheduler
  private let toMain: @Sendable (MainEdge) -> Void
  private let observe: @Sendable (Observation) -> Void
  /// Both modifier flag tables `(session, hid)`, read outside every lock (#5331).
  private let modifierTables: @Sendable () -> (session: UInt64, hid: UInt64)
  private let state = OSAllocatedUnfairLock(initialState: State())

  package init(
    installation: UInt64, engine: RecordGestureEngine,
    reader: @escaping @Sendable (Set<UInt16>) -> [UInt16: KeyStateTracker.Reading],
    clock: @escaping RecordGestureEngine.Clock, scheduler: @escaping RecordGestureEngine.Scheduler,
    toMain: @escaping @Sendable (MainEdge) -> Void,
    observe: @escaping @Sendable (Observation) -> Void = { _ in },
    modifierTables: @escaping @Sendable () -> (session: UInt64, hid: UInt64) = {
      (
        CGEventSource.flagsState(.combinedSessionState).rawValue,
        CGEventSource.flagsState(.hidSystemState).rawValue
      )
    },
    afterReconcileCommitForTesting: (@Sendable () -> Void)? = nil,
    afterHeldLockAcceptedForTesting: (@Sendable () -> Void)? = nil
  ) {
    self.installation = installation
    self.afterReconcileCommitForTesting = afterReconcileCommitForTesting
    self.afterHeldLockAcceptedForTesting = afterHeldLockAcceptedForTesting
    self.engine = engine
    self.reader = reader
    self.clock = clock
    self.scheduler = scheduler
    self.toMain = toMain
    self.observe = observe
    self.modifierTables = modifierTables
  }

  // MARK: - Lifecycle

  /// The installation is live: start the watchdog if the engine already owns a record press (a
  /// hold that began under an earlier installation).
  package func start() {
    startChordEpoch()
    armSweepIfNeeded()
  }

  // MARK: - Record-chord modifier proof (#5331)

  /// What the listener saw around record-chord presses, for the release gate.
  package var chordModifierRecord: ChordModifierRecord {
    state.withLock { $0.chord }
  }

  /// Families both flag tables read clear right now.
  package func tablesClearFamilies() -> Set<ChordModifierRecord.Family> {
    let tables = modifierTables()
    return Set(
      ChordModifierRecord.Family.allCases.filter {
        (tables.session | tables.hid) & $0.flag.rawValue == 0
      })
  }

  /// Seed families from a table read the caller took outside the lock after reading `serial`.
  package func seedChordBaseline(clearNow: Set<ChordModifierRecord.Family>, serialAtRead: UInt64) {
    state.withLock { s in
      guard !s.closed else { return }
      s.chord.seedBaseline(clearNow: clearNow, serialAtRead: serialAtRead)
    }
  }

  /// L11: the gate claims families of `pairID` for a release it is about to post.
  package func beginChordRelease(
    pairID: UInt64, epoch: UInt64, families: Set<ChordModifierRecord.Family>, nonce: UInt32
  ) -> Set<ChordModifierRecord.Family> {
    state.withLock { s in
      guard !s.closed else { return [] }
      return s.chord.beginRelease(pairID: pairID, epoch: epoch, families: families, nonce: nonce)
    }
  }

  /// L7: confirm the gate's release from a table read taken after `serialAtRead`.
  package func confirmChordRelease(
    nonce: UInt32, families: Set<ChordModifierRecord.Family>, serialAtRead: UInt64
  ) -> Set<ChordModifierRecord.Family> {
    state.withLock { s in
      guard !s.closed else { return [] }
      return s.chord.confirmRelease(nonce: nonce, families: families, serialAtRead: serialAtRead)
    }
  }

  /// The gate's settle deadline passed for `nonce`.
  package func abandonChordRelease(nonce: UInt32) {
    state.withLock { $0.chord.abandonRelease(nonce: nonce) }
  }

  /// L1: start observing from both tables (install, re-enable, leaving Secure Input).
  private func startChordEpoch() {
    let clearNow = tablesClearFamilies()
    state.withLock { s in
      guard !s.closed else { return }
      s.chord.startEpoch(clearNow: clearNow)
    }
  }

  /// L0 and L9: events may be missing from here on.
  private func endChordEpoch() {
    state.withLock { $0.chord.endEpoch() }
  }

  /// L3: a clear edge seeds the family only after both tables confirm it, with nothing moved.
  private func confirmChordClear(_ candidates: Set<ChordModifierRecord.Family>, serial: UInt64) {
    guard !candidates.isEmpty else { return }
    let clearNow = tablesClearFamilies().intersection(candidates)
    seedChordBaseline(clearNow: clearNow, serialAtRead: serial)
  }

  /// Boundary scan candidates: eligible virtual key codes (`ModifierKeyCodes.isHeldOrdinaryKey`)
  /// in `0..<128`.
  private static let ordinaryKeyCodes: Set<UInt16> = Set(
    (0..<128).map(UInt16.init).filter { ModifierKeyCodes.isHeldOrdinaryKey($0) })

  /// The installation ended: no further input or sweep acts, and a pending sweep or guard retry is
  /// cancelled.
  package func close() {
    let timers = state.withLock { s -> [RecordGestureEngine.TimerHandle] in
      s.closed = true
      s.chord.endEpoch()
      Self.setStickyPhase(&s, .clear)
      s.pending.removeAll()
      Self.forgetSpace(&s)
      s.sweepPending = nil
      s.guardRetry = nil
      defer {
        s.sweepHandle = nil
        s.guardRetryHandle = nil
      }
      return [s.sweepHandle, s.guardRetryHandle].compactMap { $0 }
    }
    for timer in timers { timer.cancel() }
  }

  // MARK: - Sticky Keys Toggle tap (#5060)

  /// Enable or disable Sticky Keys Toggle tap for this installation. `osStickyKeysOn` is main's
  /// preference read at install; macOS's own transitions keep it current from then on.
  package func setStickyKeysTap(_ enabled: Bool, osStickyKeysOn: Bool = false) {
    configureStickyKeysTap(enabled: enabled, osStickyKeysOn: osStickyKeysOn)
  }

  /// Start the dedicated family over after a recording mode or record key change.
  package func resetStickyTapForConfigChange() {
    configureStickyKeysTap(enabled: nil, osStickyKeysOn: nil)
  }

  /// Snapshot the latched or locked record family before an off-lock `StickyKeysStatus.isOn`
  /// read (#5060). Nil when closed, disabled, clear, or the configuration moved on.
  package func snapshotStickyPasteCandidate() -> (cgFlag: CGEventFlags, phaseGeneration: UInt64)? {
    let stickyInfo = Self.stickyRecordKey(engine.listenerClassification())
    return state.withLock { s in
      guard !s.closed, s.stickyTapEnabled, let info = stickyInfo, s.stickyFamily == info,
        s.stickyPhase != .clear
      else { return nil }
      return (info.cgFlag, s.phaseGeneration)
    }
  }

  /// Revalidate a paste candidate after `StickyKeysStatus.isOn` returned true outside all locks
  /// (#5060): `cgFlag` iff nothing changed since `snapshotStickyPasteCandidate()`.
  package func revalidateStickyPasteIgnoredFlags(
    requiringPhaseGeneration expectedGeneration: UInt64
  ) -> CGEventFlags {
    let stickyInfo = Self.stickyRecordKey(engine.listenerClassification())
    return state.withLock { s in
      guard !s.closed, s.stickyTapEnabled, s.phaseGeneration == expectedGeneration,
        let info = stickyInfo, s.stickyFamily == info, s.stickyPhase != .clear
      else { return [] }
      return info.cgFlag
    }
  }

  private static func stickyRecordKey(
    _ classification: RecordGestureEngine.ListenerClassification
  ) -> StickyKeysModifierPolicy.FamilyInfo? {
    guard classification.mode == .toggle,
      classification.configuration.armed.contains(.record),
      classification.configuration.bindings.stickyRecordTapEnabled
    else { return nil }
    return StickyKeysModifierPolicy.familyInfo(for: classification.configuration.bindings.record)
  }

  private static func setStickyPhase(_ s: inout State, _ phase: StickyPhase) {
    s.stickyPhase = phase
    s.phaseGeneration &+= 1
  }

  private func configureStickyKeysTap(enabled: Bool?, osStickyKeysOn: Bool?) {
    let stickyInfo = Self.stickyRecordKey(engine.listenerClassification())
    state.withLock { s in
      guard !s.closed else { return }
      if let enabled { s.stickyTapEnabled = enabled }
      if let osStickyKeysOn { s.osStickyKeysOn = osStickyKeysOn }
      Self.setStickyPhase(&s, .clear)
      s.stickyPhaseKnown = false
      s.awaitingStickyEcho = false
      s.hardwareFamilyDown = false
      s.postedFamilyDown = false
      s.stickyFamily = s.stickyTapEnabled ? stickyInfo : nil
      guard let info = s.stickyFamily else { return }
      // The family is dedicated from now on: forget any hold the ordinary path was tracking.
      s.tracker.forgetModifierFamily(info.flag)
      s.routes.removeValue(forKey: info.leftKeyCode)
      s.routes.removeValue(forKey: info.rightKeyCode)
    }
  }

  /// The dedicated family's Toggle press, queued for main.
  private func queueStickyToggle(
    _ s: inout State, _ info: StickyKeysModifierPolicy.FamilyInfo,
    _ classification: RecordGestureEngine.ListenerClassification, isUnlock: Bool
  ) {
    var edge = mainEdge(.record, info.keyCode, isPress: true, classification.generation)
    edge.translateEligibilityRevision = classification.translateEligibilityRevision
    edge.isStickyUnlockToggle = isUnlock
    s.pending.append(.main(edge))
  }

  /// One macOS Sticky Keys transition (#5060). Each physical tap of the record family produces
  /// exactly one: latch, lock, then the unlock release. A release that typing caused follows a
  /// latch, not a lock, and is no tap. Never consumed.
  private func ingestStickyKeysTransition(_ event: KeyEventValue) -> KeyboardEventDisposition {
    guard !event.isOurs, let subtype = event.stickyKeysSubtype else { return .pass }
    let classification = engine.listenerClassification()
    let stickyInfo = Self.stickyRecordKey(classification)
    // L8 (#5331): every delivered latch, lock, release or on/off retires record-chord proof for
    // its own family, whichever family the bare Sticky record key uses.
    state.withLock { s in
      guard !s.closed else { return }
      for family in ChordModifierRecord.Family.allCases {
        switch StickyKeysModifierPolicy.stickyTransition(subtype: subtype, family: family.modifier)
        {
        case .reset?: s.chord.observeStickyTransition(family: nil)
        case .latched?, .locked?, .released?: s.chord.observeStickyTransition(family: family)
        case nil: break
        }
      }
    }
    state.withLock { s in
      guard !s.closed, s.stickyTapEnabled, let info = stickyInfo, s.stickyFamily == info else {
        return
      }
      let transition = StickyKeysModifierPolicy.stickyTransition(
        subtype: subtype, family: info.flag)
      s.osStickyKeysOn = subtype != StickyKeysModifierPolicy.stickyKeysOffSubtype
      switch transition {
      case .latched:
        Self.setStickyPhase(&s, .latched)
        s.stickyPhaseKnown = true
        s.awaitingStickyEcho = true
        queueStickyToggle(&s, info, classification, isUnlock: false)
      case .locked:
        Self.setStickyPhase(&s, .locked)
        s.awaitingStickyEcho = false
        if s.stickyPhaseKnown { queueStickyToggle(&s, info, classification, isUnlock: false) }
      case .released:
        let toggles = s.stickyPhase == .locked && s.stickyPhaseKnown
        Self.setStickyPhase(&s, .clear)
        s.stickyPhaseKnown = true
        s.awaitingStickyEcho = true
        if toggles { queueStickyToggle(&s, info, classification, isUnlock: true) }
      case .reset:
        Self.setStickyPhase(&s, .clear)
        s.stickyPhaseKnown = true
        s.awaitingStickyEcho = false
        s.hardwareFamilyDown = false
      case nil:
        break
      }
    }
    drain()
    return .pass
  }

  /// A dedicated record-family `flagsChanged` (#5060), always consumed. With macOS Sticky Keys on,
  /// a HID one only echoes a transition `ingestStickyKeysTransition` already handled. Otherwise a
  /// press toggles when no key of the family was down on that input path, so a Left+Right overlap
  /// or a second press while one is held never toggles twice.
  private func ingestStickyFamilyModifier(
    _ s: inout State, _ event: KeyEventValue, _ info: StickyKeysModifierPolicy.FamilyInfo,
    _ classification: RecordGestureEngine.ListenerClassification
  ) {
    let down = (event.rawFlags & UInt64(info.flag.rawValue)) != 0
    if event.isHardwareHID {
      if s.osStickyKeysOn {
        if s.awaitingStickyEcho {
          s.awaitingStickyEcho = false
          return
        }
        // A press macOS posted no transition for: Sticky Keys is off now (its OFF was missed,
        // say while the tap was disabled). Handle it as a plain press.
        guard down else { return }
        s.osStickyKeysOn = false
      }
      if down, !s.hardwareFamilyDown {
        queueStickyToggle(&s, info, classification, isUnlock: false)
      }
      s.hardwareFamilyDown = down
    } else {
      if down, !s.postedFamilyDown { queueStickyToggle(&s, info, classification, isUnlock: false) }
      s.postedFamilyDown = down
    }
  }

  /// The family bits to strip from a HID key, modifier or click while the family is latched, locked
  /// or held, or nil. A HID key without the family flag proves the family is up, which repairs a
  /// phase whose release was missed.
  private static func stickyStripBits(
    _ s: inout State, _ event: KeyEventValue, _ info: StickyKeysModifierPolicy.FamilyInfo,
    repairFromHID: Bool
  ) -> UInt64? {
    guard s.stickyTapEnabled, s.stickyFamily == info else { return nil }
    // A posted event (Voice Control, a utility's Control-click) carries only its poster's flags,
    // never the keyboard's latch (measured for keys): its modifier is the poster's own, so leave it.
    guard event.isHardwareHID else { return nil }
    let familyOn = (event.rawFlags & UInt64(info.flag.rawValue)) != 0
    if !familyOn {
      if repairFromHID {
        if s.stickyPhase != .clear { setStickyPhase(&s, .clear) }
        s.stickyPhaseKnown = true
        s.hardwareFamilyDown = false
      }
      return nil
    }
    if s.stickyPhase == .clear, !s.hardwareFamilyDown {
      // HID input carrying the family flag while Sticky Keys is on: a latch or lock made before
      // this listener saw its transition (install, tap gap). Treat it as latched, with no toggle.
      guard s.osStickyKeysOn else { return nil }
      setStickyPhase(&s, .latched)
    }
    return info.stripBits
  }

  // MARK: - Input (listener thread)

  /// One listener event, synchronously on the listener's thread. The answer says whether the event
  /// continues to the system: always `pass`, except for a Space press that locked a held
  /// push-to-talk take and the repeats and key-up of that same physical press (#3517).
  package func receive(_ event: KeyEventValue) -> KeyboardEventDisposition {
    switch event.kind {
    case .flagsChanged:
      return ingest(event)
    case .mouseClick:
      return ingestMouseClick(event)
    case .stickyKeysTransition:
      return ingestStickyKeysTransition(event)
    case .tapReenabled:
      // Keys may have moved while the tap was off: the next two sweeps decide. A consumed Space's
      // key-up may have been lost with them, so its suppression ends here (fail open).
      forgetSpaceLocked()
      handleStickyGap(eventsLost: true)
      endChordEpoch()
      startChordEpoch()
      restartConfirmation()
      requestOrdinaryResync()
      resyncOrdinaryIfNeeded(except: nil)
      let first = state.withLock { s -> Bool in
        guard !s.closed, !s.reenableReported else { return false }
        s.reenableReported = true
        return true
      }
      if first { observe(.tapReenabled) }
    case .secureInputChanged:
      // Leaving Secure Input: key-ups may have been hidden (plan A2). Entering changes nothing
      // for modifiers; for ordinary keys both edges are boundaries, read now.
      handleStickyGap(eventsLost: false)
      guard let enabled = event.secureInput?.enabled else {
        endChordEpoch()
        return .pass
      }
      if enabled { endChordEpoch() } else { startChordEpoch() }
      forgetSpaceLocked()
      if !enabled { restartConfirmation() }
      requestOrdinaryResync()
      resyncOrdinaryIfNeeded(except: nil)
    case .keyDown, .keyUp:
      return ingestOrdinary(event)
    case .tapDisabled:
      // L0 (#5331): proof ends where the gap starts, not at the re-enable.
      endChordEpoch()
    case .stormStopped, .accessRevoked:
      forgetSpaceLocked()
      endChordEpoch()
      state.withLock { s in
        Self.setStickyPhase(&s, .clear)
        s.hardwareFamilyDown = false
        s.postedFamilyDown = false
      }
    }
    return .pass
  }

  /// Family key-ups may have been missed in a gap: forget held family keys, so the next press
  /// toggles (#5060). The Sticky Keys phase stays: macOS's next transition corrects it (most gaps
  /// miss no tap, Known limit 2c). Only a disabled tap loses events: an echo due then was lost
  /// with them, while a Secure Input change mid-tap still delivers its echo.
  private func handleStickyGap(eventsLost: Bool) {
    state.withLock { s in
      if eventsLost { s.awaitingStickyEcho = false }
      s.hardwareFamilyDown = false
      s.postedFamilyDown = false
    }
  }

  /// End any Space suppression and forget the physical Space press (recovery boundaries).
  private func forgetSpaceLocked() {
    state.withLock { Self.forgetSpace(&$0) }
  }

  private static func forgetSpace(_ s: inout State) {
    s.spacePress = nil
    s.suppressedSpace = nil
  }

  /// A reading that proves Space up ends its suppression in the same critical section that updates
  /// the tracker, so a decision still in flight cannot recreate it afterwards (#3517). `readUp` is
  /// the applied reading's Space answer (false when Space is the event's own `except` key): a Space
  /// `resyncOrdinary` keeps under `ordinaryReadUpGuard` still loses its suppression, as it did
  /// before that guard (#5234).
  private static func forgetSpaceIfUp(_ s: inout State, readUp: Bool) {
    guard readUp || s.tracker.ordinaryDown[spaceKeyCode] == nil else { return }
    forgetSpace(&s)
  }

  /// One modifier event. Every admitted event advances the input sequence, which also restarts the
  /// sweep's two-reading count: an event the tracker could not place (a duplicate press, a release of
  /// a key never seen down, aggregate-only evidence for a held key) is left to the next two sweeps.
  private func ingest(_ event: KeyEventValue) -> KeyboardEventDisposition {
    if let nonce = event.releaseNonce {
      // L6 (#5331): the release gate's own release; counts toward its confirmation only.
      state.withLock { s in
        guard !s.closed else { return }
        s.chord.observeGateRelease(
          nonce: nonce, familyKey: Self.chordFamily(forKeyCode: event.keyCode),
          rawFlags: event.rawFlags)
      }
      return .pass
    }
    guard !event.isOurs, event.keyCode != Self.ignoredGlobeKeyCode else { return .pass }
    let handled = clock()
    let classification = engine.listenerClassification()
    let stickyInfo = Self.stickyRecordKey(classification)
    resyncOrdinaryIfNeeded(except: nil)
    // Raw, before any Sticky handling (#5331). Only this listener thread writes the record.
    let chordSeed = state.withLock {
      s -> (candidates: Set<ChordModifierRecord.Family>, serial: UInt64) in
      guard !s.closed else { return ([], 0) }
      let candidates = s.chord.observeModifierChange(
        familyKey: Self.chordFamily(forKeyCode: event.keyCode), rawFlags: event.rawFlags)
      return (candidates, s.chord.serial)
    }
    let disposition = state.withLock { s -> KeyboardEventDisposition in
      guard !s.closed else { return .pass }
      s.inputSequence &+= 1
      // Dedicated Sticky Keys record family (#5060): never tracked as a hold, so reconciliation
      // sweeps never fabricate releases for a latched or locked key.
      if s.stickyTapEnabled, let info = stickyInfo, s.stickyFamily == info,
        ModifierKeyCodes.flag(for: event.keyCode) == info.flag
      {
        ingestStickyFamilyModifier(&s, event, info, classification)
        return .consume
      }
      let update = s.tracker.ingest(
        event, handled: handled, configuration: classification.configuration)
      var actions: [Action] = []
      for edge in update.edges {
        route(&s, edge, classification, into: &actions)
      }
      s.pending.append(contentsOf: actions)
      // Another modifier (Shift, say) while the family is latched, locked or held carries the
      // family flag the consumed family event never showed apps; strip it there too.
      guard let info = stickyInfo,
        let bits = Self.stickyStripBits(&s, event, info, repairFromHID: false)
      else { return .pass }
      return .passStrippingFlags(bits)
    }
    confirmChordClear(chordSeed.candidates, serial: chordSeed.serial)
    drain()
    armSweepIfNeeded()
    return disposition
  }

  private static func chordFamily(forKeyCode keyCode: UInt16) -> ChordModifierRecord.Family? {
    ModifierKeyCodes.flag(for: keyCode).flatMap(chordFamily(forModifier:))
  }

  private static func chordFamily(forModifier flag: NSEvent.ModifierFlags)
    -> ChordModifierRecord.Family?
  {
    switch flag {
    case .control: return .control
    case .option: return .option
    default: return nil
    }
  }

  /// Evidence that events may have been missed: forget any up reading, so a key is released only by
  /// two sweeps that both read it up after this point.
  private func restartConfirmation() {
    state.withLock { s in
      // Advancing the sequence also voids a sweep whose reader is out right now: its answer was
      // taken before this point and must not count.
      s.inputSequence &+= 1
      s.sweepReadUp.keys.removeAll()
    }
    armSweepIfNeeded()
  }

  /// Mark a recovery boundary for ordinary keys; the next event reads them before it acts.
  private func requestOrdinaryResync() {
    state.withLock { s in
      s.ordinaryResyncNeeded = true
      s.resyncEpoch &+= 1
    }
  }

  /// At a recovery boundary, read `ordinaryKeyCodes` outside every lock and apply the answers
  /// before the event being handled acts (#3544 P4). What the reading removes or counts is
  /// `KeyStateTracker.resyncOrdinary`'s, and what still counts for an earlier event is
  /// `KeyStateTracker.isOrdinaryKeyHeld`'s. `except` is the key of an ordinary event being handled,
  /// which applies itself.
  private func resyncOrdinaryIfNeeded(except: UInt16?) {
    let captured = state.withLock { s -> (epoch: UInt64, sequence: UInt64)? in
      guard !s.closed, s.ordinaryResyncNeeded else { return nil }
      return (s.resyncEpoch, s.ordinarySequence)
    }
    guard let captured else { return }
    let answers = reader(Self.ordinaryKeyCodes)
    let readAt = clock()
    let (observations, guardEndsAt) = state.withLock {
      s -> (observations: [Observation], guardEndsAt: TimeInterval?) in
      // A stale reading leaves the resync pending: the next event asks again.
      guard !s.closed, s.ordinarySequence == captured.sequence else { return ([], nil) }
      let result = s.tracker.resyncOrdinary(
        answers, asked: Self.ordinaryKeyCodes, at: readAt, except: except)
      Self.forgetSpaceIfUp(
        &s, readUp: except != Self.spaceKeyCode && answers[Self.spaceKeyCode] == .up)
      if s.resyncEpoch == captured.epoch { s.ordinaryResyncNeeded = false }
      var observations: [Observation] = []
      if let stale = Self.firstStale(&s, .ordinary, removed: result.removed) {
        observations.append(stale)
      }
      if result.unseen > 0, !s.unseenReported {
        s.unseenReported = true
        observations.append(.unseenKeyIgnored)
      }
      return (observations, result.guardEndsAt)
    }
    for observation in observations { observe(observation) }
    armGuardRetry(at: guardEndsAt)
    armSweepIfNeeded()
  }

  /// What a Space event did in the critical section that classified it.
  private enum SpaceStep {
    case none
    /// An autorepeat or key-up of a press already being consumed.
    case tail
    /// A fresh press that may lock a held take; `token` names the queued decision, `press` the
    /// physical press it belongs to.
    case lock(token: UInt64, press: UInt64)
  }

  /// The bare record key's code, or nil when the record binding is not a bare modifier.
  private static func bareRecordKey(_ binding: ShortcutBinding) -> UInt16? {
    guard binding.isBareModifier, case .keyboard(let code, _) = binding else { return nil }
    return code
  }

  /// Masked modifier families currently reported on an ordinary key event (#3517).
  private static func heldModifierFamilies(_ event: KeyEventValue) -> NSEvent.ModifierFlags {
    // Only the modifier families a person can hold are compared. The rest of the device-independent
    // range carries bits no family owns: a posted Right Option + Space was measured carrying
    // 0x2000_0000 (#3517 live check), which `.deviceIndependentFlagsMask` would count as a second
    // modifier and refuse every lock.
    NSEvent.ModifierFlags(rawValue: UInt(truncatingIfNeeded: event.rawFlags))
      .intersection(Self.modifierFamilies)
  }

  /// Every modifier family a key event's flags can name.
  private static let modifierFamilies: NSEvent.ModifierFlags = [
    .capsLock, .shift, .control, .option, .command, .numericPad, .help, .function,
  ]

  /// One ordinary key event (#3544 P4). Updates the local ordinary-key state, and queues a fresh
  /// press for the engine's decision in input order with modifier events, unless the key and its
  /// modifiers match a configured, eligible chord shortcut (the user reaching for it, not
  /// interference). A fresh Space made while a bare record key is physically held is first offered
  /// to the engine as a hands-free lock (#3517, #5109) so the engine resolves ownership in input
  /// order against its admitted hold; only when the engine refuses is it an ordinary key, with the
  /// dismissal that implies. Nothing about the key leaves this function except the answer.
  ///
  /// The answer is `consume` only when THIS invocation's own drain ran the lock decision and the
  /// engine accepted it, and the physical Space press is still the one that was decided; a
  /// decision some other thread's drain ran (a sweep holding the queue) passes the Space through
  /// and installs nothing. Repeats and the key-up of a consumed press are consumed too, until that
  /// key-up or a recovery boundary ends it.
  private func ingestOrdinary(_ event: KeyEventValue) -> KeyboardEventDisposition {
    guard !event.isOurs else { return .pass }
    let handled = clock()
    let classification = engine.listenerClassification()
    let configuration = classification.configuration
    let stickyInfo = Self.stickyRecordKey(classification)
    let isFreshSpaceDown =
      event.kind == .keyDown && !event.isAutorepeat && event.keyCode == Self.spaceKeyCode
    // Read outside `state.withLock` (lock ordering: never acquire engine lock under ingress lock)
    // so a hold that survived listener replacement is still eligible for Space lock.
    let ownedPress = isFreshSpaceDown ? engine.ownedListenerPress : nil
    resyncOrdinaryIfNeeded(except: event.keyCode)
    let (step, strippedBits) = state.withLock { s -> (SpaceStep, UInt64?) in
      guard !s.closed else { return (.none, nil) }
      s.ordinarySequence &+= 1
      // Raw, before any Sticky stripping (#5331).
      s.chord.observeKey(
        isDown: event.kind == .keyDown, keyCode: event.keyCode, rawFlags: event.rawFlags,
        timestamp: event.timestamp, isAutorepeat: event.isAutorepeat,
        recordKeys: ChordModifierRecord.recordKeys(configuration),
        generation: classification.generation)
      // A latched, locked or held record family is stripped so typing stays plain (#5060).
      let strippedBits = stickyInfo.flatMap {
        Self.stickyStripBits(&s, event, $0, repairFromHID: true)
      }
      let effectiveRawFlags = event.rawFlags & ~(strippedBits ?? 0)
      let effectiveEvent = KeyEventValue(
        kind: event.kind, keyCode: event.keyCode, rawFlags: effectiveRawFlags,
        timestamp: event.timestamp, isAutorepeat: event.isAutorepeat, isOurs: event.isOurs,
        isHardwareHID: event.isHardwareHID)
      let isChord = configuration.bindings.matchesChord(
        keyCode: effectiveEvent.keyCode, rawFlags: effectiveRawFlags, armed: configuration.armed)
      let heldFlags = isFreshSpaceDown ? Self.heldModifierFamilies(effectiveEvent) : []
      var tail = false
      var press: UInt64?
      if effectiveEvent.keyCode == Self.spaceKeyCode {
        switch (effectiveEvent.kind, effectiveEvent.isAutorepeat) {
        case (.keyDown, true):
          tail = s.suppressedSpace != nil && s.suppressedSpace == s.spacePress
        case (.keyDown, false):
          // A new physical press, even if the previous key-up was missed.
          s.nextSpaceToken &+= 1
          s.spacePress = s.nextSpaceToken
          s.suppressedSpace = nil
          press = s.nextSpaceToken
        case (.keyUp, _):
          tail = s.suppressedSpace != nil && s.suppressedSpace == s.spacePress
          s.spacePress = nil
          s.suppressedSpace = nil
        default:
          break
        }
      }
      let fresh = s.tracker.ingestOrdinary(effectiveEvent, handled: handled)
      guard fresh, !isChord else { return (tail ? .tail : .none, strippedBits) }
      let input = RecordGesture.InputTime.accepting(
        stamp: effectiveEvent.timestamp, handled: handled)
      if isFreshSpaceDown, !heldFlags.isEmpty, let press {
        var heldBareRecordFlags: NSEvent.ModifierFlags = []
        // Armed roles only (#5005 §3.9): a greyed Record and translate key never makes Space a lock.
        for role in [ShortcutRole.record] + ShortcutRole.optionalRecordRoles
        where configuration.armed.contains(role) {
          if let code = Self.bareRecordKey(configuration.bindings[role]),
            let flag = ModifierKeyCodes.flag(for: code),
            s.tracker.held[code] != nil
              || (ownedPress?.role == role && ownedPress?.keyCode == code)
          {
            heldBareRecordFlags.insert(flag)
          }
        }
        if !heldBareRecordFlags.isEmpty, heldFlags.isSubset(of: heldBareRecordFlags) {
          s.nextActionToken &+= 1
          let token = s.nextActionToken
          s.pending.append(
            .heldLock(
              input: input, heldModifierFlags: heldFlags,
              otherBareRecordFlagsDown: heldBareRecordFlags,
              generation: classification.generation, token: token))
          return (.lock(token: token, press: press), strippedBits)
        }
      }
      s.pending.append(.otherKey(input: input))
      return (.none, strippedBits)
    }
    let passDisposition: KeyboardEventDisposition =
      strippedBits.map { .passStrippingFlags($0) } ?? .pass
    switch step {
    case .none:
      drain()
      armSweepIfNeeded()
      return passDisposition
    case .tail:
      drain()
      armSweepIfNeeded()
      return .consume
    case .lock(let token, let press):
      let accepted = drain(receiptFor: token)
      armSweepIfNeeded()
      guard accepted else { return passDisposition }
      afterHeldLockAcceptedForTesting?()
      // Finalize in one critical section: still open, still the same physical press, and the
      // tracker still holds Space (a reading may have proved it up since). Never takes the engine
      // lock.
      return state.withLock { s -> KeyboardEventDisposition in
        guard !s.closed, s.spacePress == press,
          s.tracker.ordinaryDown[Self.spaceKeyCode] != nil
        else { return passDisposition }
        s.suppressedSpace = press
        return .consume
      }
    }
  }

  /// Discrete mouse click handling (#5060): strips a latched, locked or held record family in
  /// place; never consumes clicks and never changes the Sticky Keys phase.
  private func ingestMouseClick(_ event: KeyEventValue) -> KeyboardEventDisposition {
    guard !event.isOurs else { return .pass }
    let stickyInfo = Self.stickyRecordKey(engine.listenerClassification())
    return state.withLock { s -> KeyboardEventDisposition in
      guard !s.closed, let info = stickyInfo,
        let bits = Self.stickyStripBits(&s, event, info, repairFromHID: false)
      else { return .pass }
      return .passStrippingFlags(bits)
    }
  }

  /// Turn one tracker edge into an action, remembering a press's route for its release.
  private func route(
    _ s: inout State, _ edge: KeyStateTracker.Edge,
    _ classification: RecordGestureEngine.ListenerClassification, into actions: inout [Action]
  ) {
    let input = RecordGesture.InputTime.accepting(stamp: edge.occurred, handled: edge.handled)
    let generation = classification.generation
    switch edge.phase {
    case .press:
      let route: Route?
      switch edge.role {
      case .record?, .recordUnpolished?, .recordTranslated?:
        if let role = edge.role {
          route = classification.mode == .pushToTalk ? .engine(role) : .main(role)
        } else {
          route = nil
        }
      case .cancel?:
        route = .cancel
      case .quickAdd?:
        route = .main(.quickAdd)
      case .pasteLast?:
        route = .main(.pasteLast)
      case .copyLast?:
        route = .main(.copyLast)
      case .toggleMeeting?:
        route = .main(.toggleMeeting)
      case nil:
        route = nil
      }
      s.routes[edge.keyCode] = route
      switch route {
      case .engine(let role)?:
        // Only a press with its own side bit (or Globe's function flag) can be vouched for by the
        // modifier-flags reader later (#3544 P4 C2).
        let recovery: RecordGestureEngine.ListenerPressRecovery =
          edge.evidence == .aggregateOnly ? .notReadable : .readable
        // Exact-set start (#3544 P4): the engine refuses a press that would START a dictation while
        // an ordinary key is held; a stop, lock or second tap of a live take is never refused.
        actions.append(
          .engine(
            role: role, keyCode: edge.keyCode, isPress: true, input: input, generation: generation,
            recovery: recovery,
            ordinaryKeyHeld: s.tracker.isOrdinaryKeyHeld(
              occurred: edge.occurred, handled: edge.handled),
            translateEligibilityRevision: classification.translateEligibilityRevision))
      case .cancel?:
        actions.append(.cancel(keyCode: edge.keyCode, generation: generation))
      case .main(let role)?:
        var main = mainEdge(role, edge.keyCode, isPress: true, generation)
        main.translateEligibilityRevision = classification.translateEligibilityRevision
        actions.append(.main(main))
      case nil:
        break
      }
    case .release:
      switch s.routes.removeValue(forKey: edge.keyCode) {
      case .engine(let role)?:
        actions.append(
          .engine(
            role: role, keyCode: edge.keyCode, isPress: false, input: input, generation: generation)
        )
      case .main(let role)?:
        actions.append(.main(mainEdge(role, edge.keyCode, isPress: false, generation)))
      case .cancel?, nil:
        // A cancel's release is the tail of the gesture it already ended; an unrouted key's
        // release has nothing to end.
        break
      }
    }
  }

  private func mainEdge(
    _ role: ShortcutRole, _ keyCode: UInt16, isPress: Bool, _ generation: UInt64
  ) -> MainEdge {
    MainEdge(
      role: role, keyCode: keyCode, isPress: isPress, installation: installation,
      generation: generation)
  }

  /// Run committed actions oldest first, outside every lock, one drainer at a time; an action
  /// committed while another thread drains is run by that drainer, in order.
  ///
  /// `receiptFor`: the token of a `heldLock` this invocation queued. Returns whether THIS
  /// invocation ran that action and the engine accepted it; false when another drainer owns the
  /// queue (it runs the action in order, but this caller cannot know the answer in time) or the
  /// engine refused. The answer is collected locally, never from a shared box.
  @discardableResult
  private func drain(receiptFor token: UInt64? = nil) -> Bool {
    let start = state.withLock { s -> Bool in
      guard !s.draining else { return false }
      s.draining = true
      return true
    }
    guard start else { return false }
    var accepted = false
    while true {
      let next = state.withLock { s -> Action? in
        guard !s.closed, !s.pending.isEmpty else {
          s.pending.removeAll()
          s.draining = false
          return nil
        }
        return s.pending.removeFirst()
      }
      guard let next else { return accepted }
      if let receipt = perform(next), receipt.token == token { accepted = receipt.accepted }
    }
  }

  @discardableResult
  private func perform(_ action: Action) -> Receipt? {
    switch action {
    case .engine(
      let role, let keyCode, let isPress, let input, let generation, let recovery, let onlyAttempt,
      let ordinaryKeyHeld, let translateEligibilityRevision):
      let refusal = engine.ingestFromListener(
        role: role, keyCode: keyCode, isPress: isPress, input: input, generation: generation,
        installation: installation, recovery: recovery, onlyAttempt: onlyAttempt,
        ordinaryKeyHeld: ordinaryKeyHeld, translateEligibilityRevision: translateEligibilityRevision
      )
      if isPress, refusal == .ordinaryKeyHeld {
        observe(.startRefusedKeyHeld(role: role, keyCode: keyCode))
      }
    case .cancel(let keyCode, let generation):
      engine.cancelFromListener(
        keyCode: keyCode, generation: generation, installation: installation)
    case .main(let edge):
      toMain(edge)
    case .otherKey(let input):
      engine.otherKeyFromListener(input: input, installation: installation)
    case .heldLock(
      let input, let heldModifierFlags, let otherBareRecordFlagsDown, let generation, let token):
      if engine.lockHeldFromListener(
        input: input, heldModifierFlags: heldModifierFlags,
        otherBareRecordFlagsDown: otherBareRecordFlagsDown,
        installation: installation, generation: generation)
      {
        return Receipt(token: token, accepted: true)
      }
      // Not a lock: this Space is any other ordinary key, with today's dismissal.
      engine.otherKeyFromListener(input: input, installation: installation)
      return Receipt(token: token, accepted: false)
    }
    return nil
  }

  // MARK: - Reconciliation

  /// One sweep: verify held state against the reader. An up answer releases a key only when the
  /// previous sweep read it up too, with no input and no sign of missed events between them.
  private func reconcile() {
    reconcileOrdinary()
    let classification = engine.listenerClassification()
    // The watchdog asks only about an owned press a reading may end (#3544 P4 C2).
    let owned = engine.ownedListenerPress.flatMap { $0.recovery == .readable ? $0 : nil }
    guard
      let captured = state.withLock({ s -> (sequence: UInt64, held: Set<UInt16>)? in
        s.closed ? nil : (s.inputSequence, Set(s.tracker.held.keys))
      })
    else { return }
    var keys = captured.held
    if let owned { keys.insert(owned.keyCode) }
    guard !keys.isEmpty else { return }
    // Outside every lock: the reader is an OS call in production.
    let answers = reader(keys)
    let handled = clock()
    let stale = state.withLock { s -> Observation? in
      // Stale answers are dropped, never applied: the next sweep asks again.
      guard !s.closed, s.inputSequence == captured.sequence,
        engine.listenerConfigurationGeneration == classification.generation
      else {
        // A rejected sweep breaks the run of consecutive readings too.
        s.sweepReadUp.keys.removeAll()
        return nil
      }
      var answers = answers
      let previous =
        s.sweepReadUp.sequence == captured.sequence ? s.sweepReadUp.keys : Set<UInt16>()
      var readUp = Set<UInt16>()
      for (key, answer) in answers where answer == .up {
        readUp.insert(key)
        if !previous.contains(key) { answers[key] = .unknown }
      }
      // A key released now starts no count of its own.
      s.sweepReadUp = (captured.sequence, readUp.subtracting(previous))
      var actions: [Action] = []
      let edges = s.tracker.reconcile(
        handled: handled, configuration: classification.configuration
      ) { _ in answers }
      for edge in edges { route(&s, edge, classification, into: &actions) }
      // The watchdog: a record press the engine owns that this installation never saw down.
      if let owned, !captured.held.contains(owned.keyCode), answers[owned.keyCode] == .up {
        actions.append(
          .engine(
            role: owned.role, keyCode: owned.keyCode, isPress: false,
            input: RecordGesture.InputTime(handled: handled, occurred: nil),
            generation: classification.generation, onlyAttempt: owned.attemptID))
      }
      s.pending.append(contentsOf: actions)
      // Every tracker edge here is a held modifier a reading removed (`.reconciled`); the
      // watchdog's release above is an engine hold the tracker never had, so it does not count.
      return Self.firstStale(&s, .modifier, removed: edges.count)
    }
    if let stale { observe(stale) }
    afterReconcileCommitForTesting?()
    drain()
  }

  /// The sweep's ordinary-key part (#3544 P4): a key the events still say is down but that reads
  /// up may have lost its keyUp (Secure Input that came and went between samples, a tap that was
  /// off). `KeyStateTracker.resyncOrdinary` owns removal and read-up history; `forgetSpaceIfUp`
  /// handles Space suppression in the same critical section (#5234). `guardRetry` marks the read
  /// `armGuardRetry` schedules.
  private func reconcileOrdinary(guardRetry: Bool = false) {
    let captured = state.withLock { s -> (keys: Set<UInt16>, sequence: UInt64) in
      (s.closed ? [] : Set(s.tracker.ordinaryDown.keys), s.ordinarySequence)
    }
    guard !captured.keys.isEmpty else { return }
    let answers = reader(captured.keys)
    let readAt = clock()
    let (stale, retryAt) = state.withLock {
      s -> (stale: Observation?, retryAt: TimeInterval?) in
      guard !s.closed else { return (nil, nil) }
      // A stale reading is dropped, never applied: the next sweep asks again, and a guard retry
      // reads again after `guardRetryAfterStale` while a kept key still waits for a reading.
      guard s.ordinarySequence == captured.sequence else {
        guard guardRetry, let next = s.tracker.ordinaryGuardEnds.values.min() else {
          return (nil, nil)
        }
        return (nil, max(next, readAt + Self.guardRetryAfterStale))
      }
      let result = s.tracker.resyncOrdinary(
        answers.filter { $0.value == .up }, asked: captured.keys, at: readAt)
      Self.forgetSpaceIfUp(&s, readUp: answers[Self.spaceKeyCode] == .up)
      return (Self.firstStale(&s, .ordinary, removed: result.removed), result.guardEndsAt)
    }
    if let stale { observe(stale) }
    armGuardRetry(at: retryAt)
  }

  /// How long a guard retry whose reading an ordinary key event made stale waits before it reads
  /// again (#5234): long enough for that input to be handled, far inside the hold window.
  private static let guardRetryAfterStale: TimeInterval = 0.05

  /// Read the held keys again (`reconcileOrdinary`) at the earliest guard end still waiting in
  /// `KeyStateTracker.ordinaryGuardEnds` (#5234). Without it, a keyUp hidden just after its keyDown
  /// (a tap that was off for a moment) would keep refusing starts until the next sweep or the hold
  /// window, although the boundary read the key up. One retry is pending at a time, at the earliest
  /// deadline asked for: an earlier deadline replaces a later pending one. Every applied reading
  /// asks for the next waiting guard end, and a retry whose reading went stale asks again while one
  /// waits. `close` cancels it.
  private func armGuardRetry(at deadline: TimeInterval?) {
    guard let deadline else { return }
    let (token, replaced) = state.withLock {
      s -> (token: UInt64?, replaced: RecordGestureEngine.TimerHandle?) in
      guard !s.closed else { return (nil, nil) }
      if let pending = s.guardRetry, pending.deadline <= deadline { return (nil, nil) }
      defer { s.guardRetryHandle = nil }
      s.nextSweepToken &+= 1
      s.guardRetry = (s.nextSweepToken, deadline)
      return (s.nextSweepToken, s.guardRetryHandle)
    }
    // A replaced retry that fires anyway finds its token gone and does nothing.
    replaced?.cancel()
    guard let token else { return }
    let handle = scheduler(max(0, deadline - clock())) { [weak self] in
      self?.guardRetryFired(token)
    }
    // Kept only while this retry is still the pending one, as for the sweep.
    let stale = state.withLock { s -> Bool in
      guard s.guardRetry?.token == token else { return true }
      s.guardRetryHandle = handle
      return false
    }
    if stale { handle.cancel() }
  }

  private func guardRetryFired(_ token: UInt64) {
    let current = state.withLock { s -> Bool in
      guard !s.closed, s.guardRetry?.token == token else { return false }
      s.guardRetry = nil
      s.guardRetryHandle = nil
      return true
    }
    guard current else { return }
    reconcileOrdinary(guardRetry: true)
  }

  /// The observation for the first `removed` > 0 of `kind` in this installation, marking it
  /// reported; nil otherwise.
  private static func firstStale(_ s: inout State, _ kind: StaleKind, removed: Int) -> Observation?
  {
    guard removed > 0, s.staleReported.insert(kind).inserted else { return nil }
    return .staleKeyCleared(kind)
  }

  // MARK: - Sweep

  /// Schedule the next sweep when something is held and none is pending.
  private func armSweepIfNeeded() {
    let ownedByEngine = engine.ownedListenerKey != nil
    let token = state.withLock { s -> UInt64? in
      guard !s.closed, s.sweepPending == nil,
        !s.tracker.held.isEmpty || ownedByEngine || !s.tracker.ordinaryDown.isEmpty
      else {
        return nil
      }
      s.nextSweepToken &+= 1
      s.sweepPending = s.nextSweepToken
      return s.nextSweepToken
    }
    guard let token else { return }
    let handle = scheduler(Self.sweepInterval) { [weak self] in self?.sweepFired(token) }
    // Kept only while this sweep is still the pending one; one that already fired or was closed
    // needs no cancel handle.
    let stale = state.withLock { s -> Bool in
      guard s.sweepPending == token else { return true }
      s.sweepHandle = handle
      return false
    }
    if stale { handle.cancel() }
  }

  private func sweepFired(_ token: UInt64) {
    let current = state.withLock { s -> Bool in
      guard !s.closed, s.sweepPending == token else { return false }
      s.sweepPending = nil
      s.sweepHandle = nil
      return true
    }
    guard current else { return }
    reconcile()
    armSweepIfNeeded()
  }

  // MARK: - Tests

  /// Test seam: the keys this installation sees held.
  package var heldKeysForTesting: Set<UInt16> {
    state.withLock { Set($0.tracker.held.keys) }
  }
}
