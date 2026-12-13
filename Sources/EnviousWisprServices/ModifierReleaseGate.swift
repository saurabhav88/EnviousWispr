import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

/// Releases a Control or Option that a record chord set by itself and nothing released (#5331
/// Phase A). A helper that posts the record chord as Control-flagged key events at the HID tap,
/// with no modifier event, leaves Control set in both flag tables; the paste guard then reads it
/// as held and the take ends "Copied" (#5326, #5345).
///
/// The gate posts one marked release per family only when the keyboard listener proves the chord's
/// own key-down set that family from a known-clear state with no modifier event since
/// (`ChordModifierRecord`), the family still reads held, and nothing vetoes it (plan R2). Anything
/// it cannot answer posts nothing (R3), which leaves 2.6.3 behavior. A real or intentional hold
/// sends a modifier event first, so it earns no proof. One window remains (P10, founder accepted
/// 2026-12-13): a real press that reaches the system after the gate's last check and before its
/// release lands, a few milliseconds, is cleared by that release (1/40 loaded race tries).
///
/// A clear grants nothing to the paste guard: the live checks decide after it, unchanged.
package final class ModifierReleaseGate: Sendable {
  package typealias Family = ChordModifierRecord.Family

  /// How long a trigger waits for the listener to see the chord's key-up (L12).
  package static let upWait: TimeInterval = 0.2
  /// How long the gate waits for its own release to land (L7).
  package static let settle: TimeInterval = 0.2
  package static let pollInterval: TimeInterval = 0.002
  /// Carbon press minus listener down, and Carbon release minus listener up (plan §2.5 item 4b:
  /// measured 1.4-9.8 ms and 0.8-18.3 ms).
  package static let pairWindow: ClosedRange<TimeInterval> = 0...0.05

  /// One admitted Carbon record-chord press and its release, with the binding frozen at the
  /// press.
  package struct Press: Sendable, Hashable {
    package let role: ShortcutRole
    package let keyCode: UInt16
    package let modifiersRaw: UInt
    package let pressTime: TimeInterval
    package let releaseTime: TimeInterval
    package let installation: UInt64

    package init(
      role: ShortcutRole, keyCode: UInt16, modifiers: NSEvent.ModifierFlags,
      pressTime: TimeInterval, releaseTime: TimeInterval, installation: UInt64
    ) {
      self.role = role
      self.keyCode = keyCode
      self.modifiersRaw = modifiers.rawValue
      self.pressTime = pressTime
      self.releaseTime = releaseTime
      self.installation = installation
    }

    package var families: Set<Family> {
      Family.families(in: NSEvent.ModifierFlags(rawValue: modifiersRaw))
    }

    package var token: StopToken {
      StopToken(
        role: role, keyCode: keyCode, modifiersRaw: modifiersRaw, pressTime: pressTime,
        installation: installation)
    }
  }

  /// A Toggle press known before its release: what a stop carries to its take's paste, which may
  /// begin before the release (plan "Stop token carrier").
  package struct StopToken: Sendable, Hashable {
    package let role: ShortcutRole
    package let keyCode: UInt16
    package let modifiersRaw: UInt
    package let pressTime: TimeInterval
    package let installation: UInt64

    package init(
      role: ShortcutRole, keyCode: UInt16, modifiersRaw: UInt, pressTime: TimeInterval,
      installation: UInt64
    ) {
      self.role = role
      self.keyCode = keyCode
      self.modifiersRaw = modifiersRaw
      self.pressTime = pressTime
      self.installation = installation
    }
  }

  package enum Receipt: Sendable, Equatable {
    /// Nothing posted.
    case none
    /// Posted, seen by the listener and read clear in both tables in time.
    case confirmed(Set<Family>)
    /// Posted, not confirmed in time; the live checks decide as before.
    case unconfirmed(Set<Family>)
  }

  /// What the hotkey owner says right now, read on its actor.
  package struct Live: Sendable {
    package let ingress: KeyboardListenerIngress
    package let installation: UInt64
    package let configurationGeneration: UInt64
    /// The role still owns this chord under the same binding and Toggle mode (L10).
    package let eligible: Bool
    /// Secure Input reads off; false while on or not yet known (L9).
    package let secureInputOff: Bool

    package init(
      ingress: KeyboardListenerIngress, installation: UInt64, configurationGeneration: UInt64,
      eligible: Bool, secureInputOff: Bool
    ) {
      self.ingress = ingress
      self.installation = installation
      self.configurationGeneration = configurationGeneration
      self.eligible = eligible
      self.secureInputOff = secureInputOff
    }
  }

  package struct Environment: Sendable {
    package var live: @Sendable (Press) async -> Live?
    package var tables: @Sendable () -> (session: UInt64, hid: UInt64)
    package var stickyKeysOn: @Sendable () -> Bool
    package var post: @Sendable (_ families: Set<Family>, _ held: UInt64, _ nonce: UInt32) -> Void
    package var now: @Sendable () -> TimeInterval
    package var sleep: @Sendable (TimeInterval) async -> Void
    package var nonce: @Sendable () -> UInt32

    package init(
      live: @escaping @Sendable (Press) async -> Live?,
      tables: @escaping @Sendable () -> (session: UInt64, hid: UInt64) = {
        (
          CGEventSource.flagsState(.combinedSessionState).rawValue,
          CGEventSource.flagsState(.hidSystemState).rawValue
        )
      },
      stickyKeysOn: @escaping @Sendable () -> Bool = { StickyKeysStatus.isOn },
      post: @escaping @Sendable (Set<Family>, UInt64, UInt32) -> Void = {
        ModifierReleaseGate.postRelease(releasing: $0, held: $1, nonce: $2)
      },
      now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
      sleep: @escaping @Sendable (TimeInterval) async -> Void = {
        try? await Task.sleep(for: .seconds($0))
      },
      nonce: @escaping @Sendable () -> UInt32 = { UInt32.random(in: 1...UInt32.max) }
    ) {
      self.live = live
      self.tables = tables
      self.stickyKeysOn = stickyKeysOn
      self.post = post
      self.now = now
      self.sleep = sleep
      self.nonce = nonce
    }
  }

  /// Receipts kept for later readers that no take owns yet, newest last.
  package static let receiptLimit = 8

  private struct Claims {
    var inFlight: [Press: Task<Receipt, Never>] = [:]
    var finished: [(press: Press, receipt: Receipt)] = []
    /// L13: stops a take accepted; their receipts outlive `receiptLimit` until the take ends.
    var owed: Set<StopToken> = []
    /// L13: presses whose take ended while their clear still ran; that clear keeps no receipt.
    var retired: Set<StopToken> = []
    /// How each recent clear ended, for a delivery waiting on it (`awaitReceipt`); newest last.
    var ended: [(press: Press, timedOut: Bool, receipt: Receipt)] = []
    /// L11: at most one post per listener pair, across installations and epochs.
    var postedPairs: Set<PairKey> = []
  }

  private struct PairKey: Hashable {
    let installation: UInt64
    let epoch: UInt64
    let id: UInt64
  }

  private enum Outcome {
    case final(Receipt)
    /// L12: the chord's key-up never reached the listener in time; a later trigger may try again.
    case retry
  }

  private let environment: Environment
  private let claims = OSAllocatedUnfairLock(initialState: Claims())

  package init(environment: Environment) {
    self.environment = environment
  }

  /// The receipt a finished clear left for `press`, if any.
  package func receipt(for press: Press) -> Receipt? {
    claims.withLock { c in c.finished.last { $0.press == press }?.receipt }
  }

  /// Clear the chord modifiers of `press` if the listener proves the chord set them (R2). A second
  /// caller for the same press shares the first one's result (L11).
  @discardableResult
  package func clear(_ press: Press) async -> Receipt {
    let task = claims.withLock { c -> Task<Receipt, Never> in
      if let running = c.inFlight[press] { return running }
      if let done = c.finished.last(where: { $0.press == press }) {
        let receipt = done.receipt
        return Task.detached { receipt }
      }
      let task = Task.detached { [self] in
        let outcome = await run(press)
        return claims.withLock { c -> Receipt in
          c.inFlight[press] = nil
          let wasRetired = c.retired.remove(press.token) != nil
          let timedOut: Bool
          if case .retry = outcome { timedOut = true } else { timedOut = false }
          let result: Receipt
          if case .final(let receipt) = outcome { result = receipt } else { result = .none }
          if !wasRetired {
            c.ended.append((press, timedOut, result))
            if c.ended.count > Self.receiptLimit {
              c.ended.removeFirst(c.ended.count - Self.receiptLimit)
            }
          }
          guard case .final(let receipt) = outcome else { return .none }
          if !wasRetired {
            c.finished.append((press, receipt))
            Self.evict(&c)
          }
          return receipt
        }
      }
      c.inFlight[press] = task
      return task
    }
    return await task.value
  }

  // MARK: - Takes (L13)

  /// The kernel accepted this press as a take's stop: keep its receipt until the take ends.
  package func bind(_ token: StopToken) {
    claims.withLock { _ = $0.owed.insert(token) }
  }

  /// The take that owned `token` ended (or none did): forget its receipt and every receipt no
  /// take owns, including the ones a clear still running would leave (that clear still finishes).
  package func finishTake(_ token: StopToken?) {
    claims.withLock { c in
      if let token { c.owed.remove(token) }
      let owed = c.owed
      c.finished.removeAll { !owed.contains($0.press.token) }
      c.ended.removeAll { !owed.contains($0.press.token) }
      for press in c.inFlight.keys where !owed.contains(press.token) {
        c.retired.insert(press.token)
      }
    }
  }

  /// The receipt of the clear for the stop `token`, read by its take's delivery within one
  /// `upWait` from the call, across finding the clear, waiting for it and any retry: an existing
  /// receipt, the in-flight clear's once it ends, or the one its Carbon release starts. With
  /// `mayRetry` (the dictation paste only), a clear that ended at L12 is started once more, since
  /// the listener may have seen the up by now. Nil when no receipt is ready by then (the clear may
  /// still finish on its own); the live checks decide as before.
  package func awaitReceipt(for token: StopToken, mayRetry: Bool) async -> Receipt? {
    enum State {
      case done(Receipt)
      case timedOut(Press)
      case waiting
    }
    let started = environment.now()
    var retried = false
    while environment.now() - started <= Self.upWait {
      let state = claims.withLock { c -> State in
        if let done = c.finished.last(where: { $0.press.token == token }) {
          return .done(done.receipt)
        }
        if c.inFlight.keys.contains(where: { $0.token == token }) { return .waiting }
        if let end = c.ended.last(where: { $0.press.token == token }) {
          return end.timedOut ? .timedOut(end.press) : .done(end.receipt)
        }
        return .waiting
      }
      switch state {
      case .done(let receipt):
        return receipt
      case .timedOut(let press):
        guard mayRetry, !retried else { return nil }
        retried = true
        claims.withLock { $0.ended.removeAll { $0.press == press } }
        Task.detached { [self] in await clear(press) }
      case .waiting:
        break
      }
      await environment.sleep(Self.pollInterval)
    }
    return nil
  }

  private static func evict(_ c: inout Claims) {
    var unowed = c.finished.indices.filter { !c.owed.contains(c.finished[$0].press.token) }
    while unowed.count > receiptLimit {
      c.finished.remove(at: unowed.removeFirst())
      unowed = unowed.map { $0 - 1 }
    }
  }

  // MARK: - Decision

  package enum Match: Equatable {
    /// The listener has not processed the key-up that matches the Carbon release yet.
    case waiting
    /// The search closed without exactly one matching pair.
    case none
    case pair(ChordModifierRecord.Pair)
  }

  /// R2 condition 2. The search closes once the listener processed the up that matches the Carbon
  /// release: the stream is ordered, so the pair's down and every earlier candidate came before
  /// it. The up is never ordered against the Carbon press (a helper's back-to-back up comes
  /// 1.0-5.9 ms before it).
  package static func match(_ press: Press, in record: ChordModifierRecord) -> Match {
    let same = record.pairs.filter {
      $0.epoch == record.epoch && $0.keyCode == press.keyCode && $0.families == press.families
    }
    let closing = same.filter { pair in
      pair.upTime.map { pairWindow.contains(press.releaseTime - $0) } ?? false
    }
    guard !closing.isEmpty else { return .waiting }
    let candidates = same.filter { pair in
      pair.downTime.map { pairWindow.contains(press.pressTime - $0) } ?? false
    }
    guard candidates.count == 1, closing.count == 1, let pair = candidates.first,
      pair.id == closing[0].id
    else { return .none }
    return .pair(pair)
  }

  private func run(_ press: Press) async -> Outcome {
    let started = environment.now()
    var found: (pair: ChordModifierRecord.Pair, live: Live)?
    while found == nil {
      // L12: nothing seen after the deadline counts, however late a suspension woke.
      if environment.now() - started > Self.upWait { return .retry }
      guard let live = await currentLive(press) else { return .final(.none) }
      if environment.now() - started > Self.upWait { return .retry }
      let record = live.ingress.chordModifierRecord
      guard record.epochOpen else { return .final(.none) }
      switch Self.match(press, in: record) {
      case .none:
        return .final(.none)
      case .pair(let pair):
        found = (pair, live)
      case .waiting:
        if environment.now() - started >= Self.upWait { return .retry }
        await environment.sleep(Self.pollInterval)
      }
    }
    guard let (pair, live) = found,
      pair.generation == live.configurationGeneration, live.secureInputOff
    else { return .final(.none) }

    let serialAtRead = live.ingress.chordModifierRecord.serial
    let held = Self.held(environment.tables())
    // A family the chord set but that already reads clear in both tables needs no release; that
    // read is the same evidence an epoch start seeds from.
    let clearNow = press.families.filter { held & $0.flag.rawValue == 0 }
    if !clearNow.isEmpty {
      live.ingress.seedChordBaseline(clearNow: clearNow, serialAtRead: serialAtRead)
    }
    var families = press.families.intersection(pair.proof).subtracting(clearNow)
    if environment.stickyKeysOn() {
      families.subtract(live.ingress.chordModifierRecord.edgeSinceClear)
    }
    guard !families.isEmpty else { return .final(.none) }
    let pairKey = PairKey(installation: live.installation, epoch: pair.epoch, id: pair.id)
    guard claims.withLock({ $0.postedPairs.insert(pairKey).inserted }) else {
      return .final(.none)
    }

    // Everything re-read immediately before the post (R2 conditions 3-5).
    guard let again = await currentLive(press), again.ingress === live.ingress,
      again.configurationGeneration == pair.generation, again.secureInputOff
    else { return .final(.none) }
    let nonce = environment.nonce()
    let granted = live.ingress.beginChordRelease(
      pairID: pair.id, epoch: pair.epoch, families: families, nonce: nonce)
    let heldNow = Self.held(environment.tables())
    var post = granted.filter { heldNow & $0.flag.rawValue != 0 }
    if environment.stickyKeysOn() {
      post.subtract(live.ingress.chordModifierRecord.edgeSinceClear)
    }
    // Last check after the final reads: an event the listener processed meanwhile (a real press
    // included) cancelled the claim for its family.
    let stillClaimed = live.ingress.chordModifierRecord.pendingRelease
    post = post.filter { stillClaimed[$0] == nonce }
    guard !post.isEmpty else {
      live.ingress.abandonChordRelease(nonce: nonce)
      return .final(.none)
    }
    environment.post(post, heldNow, nonce)

    // L7: the listener saw this release, both tables read clear, nothing intervened.
    let posted = environment.now()
    var confirmed: Set<Family> = []
    while environment.now() - posted < Self.settle {
      await environment.sleep(Self.pollInterval)
      // L7: a release seen after the deadline confirms nothing.
      guard environment.now() - posted <= Self.settle else { break }
      let serial = live.ingress.chordModifierRecord.serial
      let clear = post.filter { Self.held(environment.tables()) & $0.flag.rawValue == 0 }
      confirmed.formUnion(
        live.ingress.confirmChordRelease(
          nonce: nonce, families: clear.subtracting(confirmed), serialAtRead: serial))
      if confirmed == post { return .final(.confirmed(post)) }
    }
    live.ingress.abandonChordRelease(nonce: nonce)
    return .final(.unconfirmed(post))
  }

  private func currentLive(_ press: Press) async -> Live? {
    guard let live = await environment.live(press), live.eligible,
      live.installation == press.installation
    else { return nil }
    return live
  }

  private static func held(_ tables: (session: UInt64, hid: UInt64)) -> UInt64 {
    tables.session | tables.hid
  }

  // MARK: - Release events

  /// Left virtual key and both side bits for each family.
  private static func keyAndSideBits(_ family: Family) -> (key: CGKeyCode, side: UInt64) {
    switch family {
    case .control: return (CGKeyCode(kVK_Control), 0x0000_0001 | 0x0000_2000)
    case .option: return (CGKeyCode(kVK_Option), 0x0000_0020 | 0x0000_0040)
    }
  }

  /// One marked `flagsChanged` release per family, each carrying the flags that remain after it,
  /// so every other modifier keeps its state. Ported from the reporter's
  /// `staleModifierReleaseEvents` (clockworksquirrel, 40a73d0c4); the marker now also carries the
  /// gate's nonce.
  package static func releaseEvents(
    releasing families: Set<Family>, held: UInt64, nonce: UInt32, source: CGEventSource?
  ) -> [CGEvent] {
    var remaining = held
    var events: [CGEvent] = []
    for family in Family.allCases where families.contains(family) {
      let (key, side) = keyAndSideBits(family)
      guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
      else { continue }
      remaining &= ~family.flag.rawValue
      remaining &= ~side
      event.type = .flagsChanged
      event.flags = CGEventFlags(rawValue: remaining)
      event.setIntegerValueField(
        .eventSourceUserData, value: SyntheticKeyboardEventMarker.releaseUserData(nonce: nonce))
      events.append(event)
    }
    return events
  }

  /// Posts the releases at the HID tap, where the helper's flagged chord set the tables (P3:
  /// seen marked 30/30, settled in 2-5 ms).
  package static func postRelease(releasing families: Set<Family>, held: UInt64, nonce: UInt32) {
    for event in releaseEvents(
      releasing: families, held: held, nonce: nonce,
      source: CGEventSource(stateID: .privateState))
    {
      event.post(tap: .cghidEventTap)
    }
  }
}

/// The app's one release gate, handed to both dictation engines before the hotkey owner that
/// creates it exists (#5331). Nil until the bootstrapper sets it, and in tests that never do.
@MainActor
package final class ChordModifierClearRelay {
  package var gate: ModifierReleaseGate?

  package init(gate: ModifierReleaseGate? = nil) {
    self.gate = gate
  }
}
