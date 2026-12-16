import AppKit
import CoreGraphics
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing
import os

@testable import EnviousWisprPipeline

/// #5331 Phase A: the release gate posts one release for a Control or Option the record chord set
/// by itself (a helper's Control-flagged chord with no modifier event), and nothing else.
///
/// Product Outcome: when this fails, a take started or stopped by such a helper ends "Copied"
/// instead of pasting, or the app releases a Control or Option a person, Voice Control or Sticky
/// Keys is holding.
///
/// Time is a fake clock that the gate's own `sleep` advances, so no test waits on a wall clock. A
/// test where a paste waits while a clear runs counts both tasks (`Rig.join`), and fake time moves
/// only while both sleep (#5362).
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct ModifierReleaseGateTests {

  private typealias Family = ChordModifierRecord.Family
  private typealias Press = ModifierReleaseGate.Press
  nonisolated private static let space: UInt16 = 49
  nonisolated private static let control = CGEventFlags.maskControl.rawValue
  nonisolated private static let shift = CGEventFlags.maskShift.rawValue
  nonisolated private static let option = CGEventFlags.maskAlternate.rawValue
  nonisolated private static let controlSide: UInt64 = 0x1

  /// A real listener ingress, fake flag tables, and a fake post that can land the release.
  private final class Rig: Sendable {
    enum Landing: Sendable {
      /// The release reaches the listener with its nonce and both tables clear.
      case lands
      /// Nothing reaches the listener and the tables stay as they are.
      case lost
      /// Our paste chord's marked Control up (no nonce) arrives and the tables clear.
      case foreignMarked
      /// The release lands, then a real Control press arrives before the gate reads the tables.
      case realPressAfter
      /// Only the Option release reaches the listener; both families read clear.
      case optionOnly
    }

    struct Knobs: Sendable {
      var eligible = true
      var secureInputOff = true
      var stickyOn = false
      var landing = Landing.lands
      /// Called from the gate's sleep at this poll number (1-based).
      var atPoll: Int?
    }

    let clock = HotkeyTestClock(500)
    let timers: HotkeyTestScheduler
    let engine: RecordGestureEngine
    let tables = OSAllocatedUnfairLock<(session: UInt64, hid: UInt64)>(initialState: (0, 0))
    let knobs = OSAllocatedUnfairLock(initialState: Knobs())
    let posts = OSAllocatedUnfairLock<[(Set<Family>, UInt64, UInt32)]>(initialState: [])
    let polls = OSAllocatedUnfairLock(initialState: 0)
    let fakeNow = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    let onPoll = OSAllocatedUnfairLock<(@Sendable (Int) -> Void)?>(initialState: nil)
    /// Called on each live-state lookup the gate makes (1-based).
    let onLive = OSAllocatedUnfairLock<(@Sendable (Int) -> Void)?>(initialState: nil)
    let liveReads = OSAllocatedUnfairLock(initialState: 0)
    /// Called on each flag-table read the gate makes (1-based).
    let onTablesRead = OSAllocatedUnfairLock<(@Sendable (Int) -> Void)?>(initialState: nil)
    let tableReads = OSAllocatedUnfairLock(initialState: 0)
    /// The current installation's ingress; `reinstall()` replaces it.
    let installed: OSAllocatedUnfairLock<(ingress: KeyboardListenerIngress, installation: UInt64)>
    var ingress: KeyboardListenerIngress { installed.withLock { $0.ingress } }
    var installation: UInt64 { installed.withLock { $0.installation } }
    /// The tasks that share fake time, and the sleeping ones with their wake times.
    struct Sleepers: Sendable {
      var tasks = 1
      var asleep: [(wake: TimeInterval, sleeper: CheckedContinuation<Void, Never>)] = []
    }
    let sleepers = OSAllocatedUnfairLock(initialState: Sleepers())
    let gate: ModifierReleaseGate

    @MainActor init(modifiers: NSEvent.ModifierFlags = [.control]) {
      timers = HotkeyTestScheduler(clock: clock)
      var bindings = ShortcutBindings.shipped
      bindings.record = .keyboard(keyCode: ModifierReleaseGateTests.space, modifiers: modifiers)
      engine = RecordGestureEngine(
        binding: bindings.record, mode: .toggle, clock: clock.uptime, scheduler: timers.scheduler)
      engine.configure(bindings: bindings, mode: .toggle)
      let tables = self.tables
      let first = KeyboardListenerIngress(
        installation: 1, engine: engine, reader: { _ in [:] }, clock: clock.uptime,
        scheduler: timers.scheduler, toMain: { _ in },
        modifierTables: { tables.withLock { $0 } })
      engine.openListenerAdmission(installation: 1)
      first.start()
      installed = OSAllocatedUnfairLock(initialState: (first, 1))
      let installed = self.installed
      let onTablesRead = self.onTablesRead
      let onLive = self.onLive
      let liveReads = self.liveReads
      let tableReads = self.tableReads
      let engine = self.engine
      let knobs = self.knobs
      let posts = self.posts
      let polls = self.polls
      let fakeNow = self.fakeNow
      let onPoll = self.onPoll
      let sleepers = self.sleepers
      gate = ModifierReleaseGate(
        environment: ModifierReleaseGate.Environment(
          live: { _ in
            let read = liveReads.withLock { r -> Int in
              r += 1
              return r
            }
            onLive.withLock { $0 }?(read)
            let k = knobs.withLock { $0 }
            let (ingress, installation) = installed.withLock { $0 }
            return ModifierReleaseGate.Live(
              ingress: ingress, installation: installation,
              configurationGeneration: engine.listenerConfigurationGeneration,
              eligible: k.eligible, secureInputOff: k.secureInputOff)
          },
          tables: {
            let read = tableReads.withLock { r -> Int in
              r += 1
              return r
            }
            onTablesRead.withLock { $0 }?(read)
            return tables.withLock { $0 }
          },
          stickyKeysOn: { knobs.withLock { $0.stickyOn } },
          post: { families, held, nonce in
            posts.withLock { $0.append((families, held, nonce)) }
            let ingress = installed.withLock { $0.ingress }
            let remaining = held & ~ModifierReleaseGateTests.control & ~0x2001
            switch knobs.withLock({ $0.landing }) {
            case .lands, .realPressAfter:
              _ = ingress.receive(
                KeyEventValue(
                  kind: .flagsChanged, keyCode: 59, rawFlags: remaining, timestamp: nil,
                  isOurs: true, isHardwareHID: false, releaseNonce: nonce))
              tables.withLock { $0 = (remaining, remaining) }
              if knobs.withLock({ $0.landing }) == .realPressAfter {
                _ = ingress.receive(
                  KeyEventValue(
                    kind: .flagsChanged, keyCode: 59, rawFlags: ModifierReleaseGateTests.control,
                    timestamp: nil))
              }
            case .lost:
              break
            case .optionOnly:
              let neither = remaining & ~ModifierReleaseGateTests.option & ~0x60
              _ = ingress.receive(
                KeyEventValue(
                  kind: .flagsChanged, keyCode: 58, rawFlags: neither, timestamp: nil,
                  isOurs: true, isHardwareHID: false, releaseNonce: nonce))
              tables.withLock { $0 = (neither, neither) }
            case .foreignMarked:
              _ = ingress.receive(
                KeyEventValue(
                  kind: .flagsChanged, keyCode: 59, rawFlags: remaining, timestamp: nil,
                  isOurs: true, isHardwareHID: false))
              tables.withLock { $0 = (remaining, remaining) }
            }
          },
          now: { fakeNow.withLock { $0 } },
          sleep: { interval in
            await withCheckedContinuation { sleeper in
              let wake = fakeNow.withLock { $0 } + interval
              sleepers.withLock { $0.asleep.append((wake, sleeper)) }
              Self.wakeNext(sleepers, fakeNow)
            }
            let poll = polls.withLock { p -> Int in
              p += 1
              return p
            }
            onPoll.withLock { $0 }?(poll)
          },
          nonce: { 7 }))
    }

    /// Once every counted task sleeps, moves fake time to the earliest wake and wakes that one
    /// task. Before #5362 each sleep moved time by itself, so on a loaded Mac the paste's polls
    /// could use up its whole wait before the clear had run.
    private static func wakeNext(
      _ sleepers: OSAllocatedUnfairLock<Sleepers>, _ fakeNow: OSAllocatedUnfairLock<TimeInterval>
    ) {
      let next = sleepers.withLock { s -> CheckedContinuation<Void, Never>? in
        guard s.asleep.count >= s.tasks,
          let first = s.asleep.indices.min(by: { s.asleep[$0].wake < s.asleep[$1].wake })
        else { return nil }
        let (wake, sleeper) = s.asleep.remove(at: first)
        fakeNow.withLock { $0 = max($0, wake) }
        return sleeper
      }
      next?.resume()
    }

    /// One more task shares fake time. Call it before that task starts.
    func join() {
      sleepers.withLock { $0.tasks += 1 }
      Task { [weak self] in
        // deadline-fallback: a counted task that ended without `leave` would hang the suite.
        try? await Task.sleep(for: .seconds(30))
        guard let self else { return }
        let stuck = sleepers.withLock { s -> Bool in
          if s.asleep.isEmpty { return false }
          s.tasks = 0
          return true
        }
        guard stuck else { return }
        Issue.record("Rig.join: fake time stood still for 30 s; a counted task never left")
        Self.wakeNext(sleepers, fakeNow)
      }
    }

    /// A counted task is done with fake time.
    func leave() {
      sleepers.withLock { $0.tasks -= 1 }
      Self.wakeNext(sleepers, fakeNow)
    }

    /// Runs one counted task and leaves when it ends.
    func counted<T: Sendable>(_ body: @Sendable () async -> T) async -> T {
      defer { leave() }
      return await body()
    }

    /// A helper's chord: Control-flagged down and up with no modifier event; it sets Control in
    /// both tables.
    func helperChord(down: TimeInterval, up: TimeInterval?) {
      tables.withLock { $0 = (ModifierReleaseGateTests.control, ModifierReleaseGateTests.control) }
      key(true, at: down)
      if let up { key(false, at: up) }
    }

    func key(_ down: Bool, at t: TimeInterval, flags: UInt64 = ModifierReleaseGateTests.control) {
      _ = ingress.receive(
        KeyEventValue(
          kind: down ? .keyDown : .keyUp, keyCode: ModifierReleaseGateTests.space,
          rawFlags: flags, timestamp: t, isHardwareHID: false))
    }

    func modifier(_ flags: UInt64) {
      _ = ingress.receive(
        KeyEventValue(kind: .flagsChanged, keyCode: 59, rawFlags: flags, timestamp: nil))
    }

    func press(
      at pressTime: TimeInterval, released releaseTime: TimeInterval,
      modifiers: NSEvent.ModifierFlags = [.control]
    ) -> Press {
      Press(
        role: .record, keyCode: ModifierReleaseGateTests.space, modifiers: modifiers,
        pressTime: pressTime, releaseTime: releaseTime, installation: installation)
    }

    /// The listener is replaced: a fresh ingress under the next installation.
    func reinstall() {
      let (old, installation) = installed.withLock { $0 }
      old.close()
      let tables = self.tables
      let next = KeyboardListenerIngress(
        installation: installation + 1, engine: engine, reader: { _ in [:] },
        clock: clock.uptime, scheduler: timers.scheduler, toMain: { _ in },
        modifierTables: { tables.withLock { $0 } })
      engine.openListenerAdmission(installation: installation + 1)
      next.start()
      installed.withLock { $0 = (next, installation + 1) }
    }

    var postCount: Int { posts.withLock { $0.count } }
    var record: ChordModifierRecord { ingress.chordModifierRecord }
  }

  /// Carbon press 3 ms after the down, release 7 ms after the up (inside the measured offsets).
  private static func ordinaryPress(_ rig: Rig, down: TimeInterval = 10) -> Press {
    rig.press(at: down + 0.003, released: down + 0.012)
  }

  // MARK: - The reporter's case

  @MainActor @Test func aHelperChordsOwnControlIsReleasedAndConfirmed() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let receipt = await rig.gate.clear(Self.ordinaryPress(rig))
    #expect(receipt == .confirmed([.control]))
    #expect(rig.postCount == 1)
    #expect(rig.record.baselineClear.contains(.control))
  }

  @MainActor @Test func theZeroGapHelperWhoseUpPrecedesTheCarbonPressIsReleased() async {
    // Measured: the helper's up is 1.0-5.9 ms BEFORE Carbon's press time, 20/20.
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.001)
    let receipt = await rig.gate.clear(rig.press(at: 10.004, released: 10.006))
    #expect(receipt == .confirmed([.control]))
  }

  @MainActor @Test func theGateWaitsForTheListenersUpThenClears() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    rig.onPoll.withLock { $0 = { poll in if poll == 3 { rig.key(false, at: 10.005) } } }
    let receipt = await rig.gate.clear(Self.ordinaryPress(rig))
    #expect(receipt == .confirmed([.control]))
  }

  @MainActor @Test func noUpWithinTheWaitPostsNothingAndLeavesTheClaimForALaterTrigger() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    let press = Self.ordinaryPress(rig)
    #expect(await rig.gate.clear(press) == .none)
    #expect(rig.postCount == 0)
    rig.key(false, at: 10.005)
    #expect(await rig.gate.clear(press) == .confirmed([.control]))
  }

  @MainActor @Test func aStartClearThatConfirmsMakesTheStopChordClearable() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 10)) == .confirmed([.control]))
    rig.helperChord(down: 20, up: 20.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 20)) == .confirmed([.control]))
    #expect(rig.postCount == 2)
  }

  @MainActor @Test func aStartClearThatIsNotConfirmedLeavesTheStopChordAsBefore() async {
    let rig = Rig()
    rig.knobs.withLock { $0.landing = .lost }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 10)) == .unconfirmed([.control]))
    rig.knobs.withLock { $0.landing = .lands }
    rig.helperChord(down: 20, up: 20.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 20)) == .none)
    #expect(rig.postCount == 1)
  }

  @MainActor @Test func aChordWhoseControlAlreadyClearedNeedsNoReleaseAndTheNextChordStillClears()
    async
  {
    // Measured: the zero-gap helper's Control cleared by itself in 14/20 trials, with no event.
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    rig.tables.withLock { $0 = (0, 0) }
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 10)) == .none)
    #expect(rig.postCount == 0)
    rig.helperChord(down: 20, up: 20.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 20)) == .confirmed([.control]))
  }

  // MARK: - A modifier someone holds is never released

  @MainActor @Test func aRealControlPressBeforeTheChordIsNeverReleased() async {
    let rig = Rig()
    rig.modifier(Self.control | Self.controlSide)
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aControlEventAfterTheChordRetiresItsProof() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    rig.modifier(Self.control | Self.controlSide)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aControlEventDuringTheWaitForTheUpPostsNothing() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    rig.onPoll.withLock {
      $0 = { poll in
        if poll == 2 { rig.modifier(Self.control | Self.controlSide) }
        if poll == 3 { rig.key(false, at: 10.005) }
      }
    }
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aRealPressAfterTheReleaseIsNotTakenAsConfirmation() async {
    let rig = Rig()
    rig.knobs.withLock { $0.landing = .realPressAfter }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .unconfirmed([.control]))
    #expect(!rig.record.baselineClear.contains(.control))
  }

  @MainActor @Test func aRealPressTheListenerSeesDuringTheLastReadsCancelsThePost() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    // The gate's second table read is its last before the post.
    rig.onTablesRead.withLock {
      $0 = { read in if read == 2 { rig.modifier(Self.control | Self.controlSide) } }
    }
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aReplacedListenersFirstChordIsStillCleared() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 10)) == .confirmed([.control]))
    rig.reinstall()
    rig.helperChord(down: 20, up: 20.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig, down: 20)) == .confirmed([.control]))
    #expect(rig.postCount == 2)
  }

  @MainActor @Test func anOptionReleaseDoesNotConfirmControl() async {
    let rig = Rig(modifiers: [.control, .option])
    let both = Self.control | Self.option
    rig.knobs.withLock { $0.landing = .optionOnly }
    rig.tables.withLock { $0 = (both, both) }
    rig.key(true, at: 10, flags: both)
    rig.key(false, at: 10.005, flags: both)
    let press = rig.press(at: 10.003, released: 10.012, modifiers: [.control, .option])
    #expect(await rig.gate.clear(press) == .unconfirmed([.control, .option]))
    #expect(!rig.record.baselineClear.contains(.control))
  }

  @MainActor @Test func aChordUpSeenAfterTheWaitDeadlinePostsNothingAndKeepsTheClaim() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    // The poll wakes far past the deadline, and the up arrives in that same wake.
    rig.onPoll.withLock {
      $0 = { poll in
        if poll == 1 {
          rig.fakeNow.withLock { $0 += 1 }
          rig.key(false, at: 10.005)
        }
      }
    }
    let press = Self.ordinaryPress(rig)
    #expect(await rig.gate.clear(press) == .none)
    #expect(rig.postCount == 0)
    rig.onPoll.withLock { $0 = nil }
    #expect(await rig.gate.clear(press) == .confirmed([.control]))
  }

  @MainActor @Test func aChordUpSeenDuringALateLiveLookupPostsNothingAndKeepsTheClaim() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    // The first lookup finishes far past the deadline, and the up arrives during it.
    rig.onLive.withLock {
      $0 = { read in
        if read == 1 {
          rig.fakeNow.withLock { $0 += 1 }
          rig.key(false, at: 10.005)
        }
      }
    }
    let press = Self.ordinaryPress(rig)
    #expect(await rig.gate.clear(press) == .none)
    #expect(rig.postCount == 0)
    rig.onLive.withLock { $0 = nil }
    #expect(await rig.gate.clear(press) == .confirmed([.control]))
  }

  @MainActor @Test func aReleaseSeenAfterTheSettleDeadlineConfirmsNothing() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    // The first settle poll wakes far past the deadline; the release had already landed.
    rig.onPoll.withLock { $0 = { poll in if poll == 1 { rig.fakeNow.withLock { $0 += 1 } } } }
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .unconfirmed([.control]))
    #expect(!rig.record.baselineClear.contains(.control))
  }

  // MARK: - The take's stop (L13)

  @MainActor @Test func thePasteJoinsTheKeyUpClearAndPostsOnce() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let press = Self.ordinaryPress(rig)
    rig.join()
    async let keyUp = rig.counted { await rig.gate.clear(press) }
    async let paste = rig.counted {
      await rig.gate.awaitReceipt(for: press.token, mayRetry: true)
    }
    let (fromKeyUp, fromPaste) = await (keyUp, paste)
    #expect(fromKeyUp == .confirmed([.control]))
    #expect(fromPaste == .confirmed([.control]))
    #expect(rig.postCount == 1)
  }

  @MainActor @Test func theKeyUpAndTheCascadeShareOneReleaseAndOneInsertion() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let press = Self.ordinaryPress(rig)
    let board = NSPasteboard.withUniqueName()
    let cascade = PasteCascadeExecutor(
      pasteboard: board, policy: .baseline, revealPatience: nil,
      chordModifierClear: { token in
        await rig.counted { await rig.gate.awaitReceipt(for: token, mayRetry: true) }
      })
    var request = PasteDeliveryRequest(
      legacyText: "Sarah ", repairedText: nil, caretContext: nil,
      candidateDeletesDictatedText: false, targetApp: nil, targetElement: nil,
      targetElementIsRetried: false, restoreClipboardAfterPaste: false,
      keepDictationsOutOfClipboardHistory: false, terminalBudget: nil)
    request.stopToken = press.token
    rig.join()
    async let keyUp = rig.counted { await rig.gate.clear(press) }
    async let delivered = cascade.deliver(request)
    let (fromKeyUp, result) = await (keyUp, delivered)
    #expect(fromKeyUp == .confirmed([.control]))
    #expect(result.chordModifierClear == .confirmed([.control]))
    #expect(rig.postCount == 1)
    #expect(board.pasteboardItems?.count == 1)
    #expect(board.string(forType: .string) == "Sarah ")
  }

  @MainActor @Test func aPasteBeforeTheReleaseWaitsForItsClear() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let press = Self.ordinaryPress(rig)
    // The Carbon release arrives while the paste waits.
    rig.onPoll.withLock {
      $0 = { poll in
        if poll == 3 {
          rig.join()
          Task.detached { await rig.counted { await rig.gate.clear(press) } }
        }
      }
    }
    #expect(await rig.gate.awaitReceipt(for: press.token, mayRetry: true) == .confirmed([.control]))
    #expect(rig.postCount == 1)
  }

  @MainActor @Test func aPasteWhoseReleaseNeverComesPostsNothing() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.awaitReceipt(for: Self.ordinaryPress(rig).token, mayRetry: true) == nil)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aClearThatStartsAfterThePasteDeadlineIsNotJoined() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let press = Self.ordinaryPress(rig)
    // The paste's first poll wakes past its deadline, just as the key-up clear starts.
    rig.onPoll.withLock {
      $0 = { poll in
        if poll == 1 {
          rig.onPoll.withLock { $0 = nil }
          rig.fakeNow.withLock { $0 += 1 }
          Task.detached { await rig.gate.clear(press) }
        }
      }
    }
    #expect(await rig.gate.awaitReceipt(for: press.token, mayRetry: true) == nil)
  }

  @MainActor @Test func theDeliveryStopsWaitingAtItsDeadlineWhileTheClearRunsOn() async {
    let rig = Rig()
    rig.knobs.withLock { $0.landing = .lost }
    rig.helperChord(down: 10, up: nil)
    let press = Self.ordinaryPress(rig)
    let upSent = OSAllocatedUnfairLock(initialState: false)
    // The up comes late in the key-up clear's wait, so its settle runs past the delivery's bound.
    rig.onPoll.withLock {
      $0 = { _ in
        if rig.fakeNow.withLock({ $0 }) >= 0.15, !upSent.withLock({ $0 }) {
          upSent.withLock { $0 = true }
          rig.key(false, at: 10.005)
        }
      }
    }
    rig.join()
    async let keyUp = rig.counted { await rig.gate.clear(press) }
    let joined = await rig.gate.awaitReceipt(for: press.token, mayRetry: true)
    #expect(joined == nil)
    #expect(rig.gate.receipt(for: press) == nil, "the clear was still running")
    rig.leave()
    #expect(await keyUp == .unconfirmed([.control]))
    #expect(rig.postCount == 1)
  }

  @MainActor @Test func onlyThePasteRetriesAKeyUpClearThatTimedOut() async {
    for mayRetry in [false, true] {
      let rig = Rig()
      rig.helperChord(down: 10, up: nil)
      let press = Self.ordinaryPress(rig)
      let join = OSAllocatedUnfairLock<Task<ModifierReleaseGate.Receipt?, Never>?>(
        initialState: nil)
      let upSent = OSAllocatedUnfairLock(initialState: false)
      let retryIsNext = OSAllocatedUnfairLock(initialState: false)
      let retryPosted = OSAllocatedUnfairLock(initialState: false)
      // The paste joins halfway through the key-up clear's wait; the listener's up arrives only
      // after that wait ran out (L12).
      rig.onPoll.withLock {
        $0 = { _ in
          let now = rig.fakeNow.withLock { $0 }
          if now >= 0.1, join.withLock({ $0 }) == nil {
            rig.join()
            join.withLock {
              $0 = Task.detached {
                await rig.gate.awaitReceipt(for: press.token, mayRetry: mayRetry)
              }
            }
          }
          if now >= 0.21, !upSent.withLock({ $0 }) {
            upSent.withLock { $0 = true }
            rig.key(false, at: 10.005)
          }
          // This wake is the paste's, about to start the retry: count the retry before it runs,
          // and let it leave once its receipt is in.
          if retryIsNext.withLock({ $0 }) {
            retryIsNext.withLock { $0 = false }
            rig.join()
          }
          if rig.postCount == 1, !retryPosted.withLock({ $0 }) {
            retryPosted.withLock { $0 = true }
            Task.detached { await rig.counted { await rig.gate.clear(press) } }
          }
        }
      }
      #expect(await rig.gate.clear(press) == .none)
      retryIsNext.withLock { $0 = mayRetry }
      rig.leave()
      let joined = await join.withLock { $0 }?.value
      #expect(joined == (mayRetry ? .confirmed([.control]) : nil))
      #expect(rig.postCount == (mayRetry ? 1 : 0))
    }
  }

  @MainActor @Test func aClearFinishingAfterItsTakeEndedKeepsNoReceipt() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: nil)
    let press = Self.ordinaryPress(rig)
    rig.onPoll.withLock {
      $0 = { poll in
        if poll == 3 {
          rig.gate.finishTake(press.token)
          rig.key(false, at: 10.005)
        }
      }
    }
    #expect(await rig.gate.clear(press) == .confirmed([.control]), "the clear itself still runs")
    #expect(rig.gate.receipt(for: press) == nil)
  }

  @MainActor @Test func aTakesReceiptOutlivesNewerOnesUntilTheTakeEnds() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let stop = Self.ordinaryPress(rig)
    rig.gate.bind(stop.token)
    #expect(await rig.gate.clear(stop) == .confirmed([.control]))
    for n in 1...(ModifierReleaseGate.receiptLimit + 1) {
      let down = 10 + TimeInterval(n)
      rig.helperChord(down: down, up: down + 0.005)
      _ = await rig.gate.clear(Self.ordinaryPress(rig, down: down))
    }
    #expect(rig.gate.receipt(for: stop) == .confirmed([.control]))
    rig.gate.finishTake(stop.token)
    #expect(rig.gate.receipt(for: stop) == nil)
    #expect(rig.gate.receipt(for: Self.ordinaryPress(rig, down: 11)) == nil)
  }

  // MARK: - Vetoes and unknowns

  @MainActor @Test(arguments: [false, true])
  func secureInputOnOrUnknownPostsNothing(_ eligible: Bool) async {
    let rig = Rig()
    rig.knobs.withLock {
      $0.secureInputOff = false
      $0.eligible = eligible
    }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aRoleThatLostItsChordPostsNothing() async {
    let rig = Rig()
    rig.knobs.withLock { $0.eligible = false }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func aRebindAfterThePressPostsNothing() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    var bindings = ShortcutBindings.shipped
    bindings.record = .keyboard(keyCode: 38, modifiers: [.control])
    rig.engine.configure(bindings: bindings, mode: .toggle)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func stickyKeysOnWithAControlEventSinceClearVetoes() async {
    let rig = Rig()
    rig.knobs.withLock { $0.stickyOn = true }
    // A latch: Control down and up edges, Control still set in the tables (Sticky holds it).
    rig.tables.withLock { $0 = (Self.control, Self.control) }
    rig.modifier(Self.control | Self.controlSide)
    rig.modifier(0)
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .none)
    #expect(rig.postCount == 0)
  }

  @MainActor @Test func stickyKeysOnWithOnlyTheHelpersChordStillClears() async {
    let rig = Rig()
    rig.knobs.withLock { $0.stickyOn = true }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .confirmed([.control]))
  }

  @Test func anOlderPairOrTwoPairsInTheWindowNeverMatch() {
    var record = ChordModifierRecord()
    record.startEpoch(clearNow: [.control, .option])
    let key = ChordModifierRecord.RecordKey(keyCode: Self.space, modifiers: [.control])
    func chord(_ down: TimeInterval, _ up: TimeInterval) {
      record.observeKey(
        isDown: true, keyCode: Self.space, rawFlags: Self.control, timestamp: down,
        isAutorepeat: false, recordKeys: [key], generation: 0)
      record.observeKey(
        isDown: false, keyCode: Self.space, rawFlags: Self.control, timestamp: up,
        isAutorepeat: false, recordKeys: [key], generation: 0)
    }
    chord(10, 10.005)
    let press = Press(
      role: .record, keyCode: Self.space, modifiers: [.control], pressTime: 20.003,
      releaseTime: 20.012, installation: 1)
    // Only the older pair exists: the search stays open, it is never chosen.
    #expect(ModifierReleaseGate.match(press, in: record) == .waiting)
    chord(19.99, 19.995)
    chord(20.0, 20.005)
    #expect(ModifierReleaseGate.match(press, in: record) == .none)
  }

  // MARK: - One release per press

  @MainActor @Test func twoCallersForOnePressShareOneRelease() async {
    let rig = Rig()
    rig.helperChord(down: 10, up: 10.005)
    let press = Self.ordinaryPress(rig)
    async let first = rig.gate.clear(press)
    async let second = rig.gate.clear(press)
    let receipts = await [first, second]
    #expect(receipts == [.confirmed([.control]), .confirmed([.control])])
    #expect(rig.postCount == 1)
    #expect(rig.gate.receipt(for: press) == .confirmed([.control]))
  }

  @MainActor @Test func ourPasteChordsMarkedControlUpDoesNotConfirm() async {
    let rig = Rig()
    rig.knobs.withLock { $0.landing = .foreignMarked }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .unconfirmed([.control]))
    #expect(!rig.record.baselineClear.contains(.control))
  }

  @MainActor @Test func aLateReleaseAfterTheDeadlineChangesNothing() async {
    let rig = Rig()
    rig.knobs.withLock { $0.landing = .lost }
    rig.helperChord(down: 10, up: 10.005)
    #expect(await rig.gate.clear(Self.ordinaryPress(rig)) == .unconfirmed([.control]))
    _ = rig.ingress.receive(
      KeyEventValue(
        kind: .flagsChanged, keyCode: 59, rawFlags: 0, timestamp: nil, isOurs: true,
        isHardwareHID: false, releaseNonce: 7))
    #expect(rig.record.releaseSeen.isEmpty)
    #expect(!rig.record.baselineClear.contains(.control))
  }

  // MARK: - The release event (ported from the reporter's tests, 40a73d0c4)

  @MainActor @Test func commandAndShiftAreNeverReleased() async throws {
    let rig = Rig(modifiers: [.control, .shift])
    rig.tables.withLock { $0 = (Self.control | Self.shift, Self.control | Self.shift) }
    rig.key(true, at: 10, flags: Self.control | Self.shift)
    rig.key(false, at: 10.005, flags: Self.control | Self.shift)
    let press = Press(
      role: .record, keyCode: Self.space, modifiers: [.control, .shift], pressTime: 10.003,
      releaseTime: 10.012, installation: 1)
    #expect(await rig.gate.clear(press) == .confirmed([.control]))
    let posted = try #require(rig.posts.withLock { $0.first })
    #expect(posted.0 == [.control])
    #expect(posted.1 & Self.shift != 0)
  }

  @Test func theReleaseIsAMarkedControlKeyUpThatKeepsEveryOtherModifier() throws {
    let held = Self.control | Self.shift | Self.controlSide
    let events = ModifierReleaseGate.releaseEvents(
      releasing: [.control], held: held, nonce: 7, source: CGEventSource(stateID: .privateState))
    #expect(events.count == 1)
    let release = try #require(events.first)
    #expect(release.type == .flagsChanged)
    #expect(release.getIntegerValueField(.keyboardEventKeycode) == 59)
    #expect(!release.flags.contains(.maskControl))
    #expect(release.flags.rawValue & Self.controlSide == 0)
    #expect(release.flags.contains(.maskShift))
    let userData = release.getIntegerValueField(.eventSourceUserData)
    #expect(SyntheticKeyboardEventMarker.isOurs(userData))
    #expect(SyntheticKeyboardEventMarker.releaseNonce(userData) == 7)
    #expect(SyntheticKeyboardEventMarker.releaseNonce(SyntheticKeyboardEventMarker.userData) == nil)
  }
}
