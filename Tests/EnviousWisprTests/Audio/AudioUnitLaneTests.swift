import Foundation

/// A one-shot signal with a fallback so a broken subject fails the test instead of hanging it.
/// Kept outside `#if DEBUG` so Release test suites can await async test events without referencing
/// DEBUG-only `AudioUnitLaneTests` (#4934).
final class BoundedTestSignal: Sendable {
  private let stream = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
  init() {
    let continuation = stream.continuation
    // deadline-fallback: releases a broken fixture; this is not a latency assertion.
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
      continuation.yield(false)
      continuation.finish()
    }
  }
  func fire() {
    stream.continuation.yield(true)
    stream.continuation.finish()
  }
  func wait() async -> Bool {
    for await value in stream.stream { return value }
    return false
  }
  @MainActor
  static func awaitBounded(_ work: @escaping @MainActor () async -> Void) async -> Bool {
    let ready = BoundedTestSignal()
    let task = Task { @MainActor in
      await work()
      ready.fire()
    }
    let ok = await ready.wait()
    if !ok { task.cancel() }
    return ok
  }
}

#if DEBUG
import CoreAudio
import Testing
import os

@testable import EnviousWisprAudio

/// #4601 §3.1 / #4934: the two-queue audio-unit lane. When these fail, a stuck microphone release
/// wedges subsequent starts, a healthy release overlaps a new open, unit slots leak or overflow
/// past cap 4, or app quit drops an in-transit / deferred release.
@Suite("Audio unit lane — #4601", .tags(.productOutcome))
struct AudioUnitLaneTests {

  /// Timers the test fires itself, keyed by their delay.
  final class ManualTimers: Sendable {
    private struct Entry {
      let delay: Duration
      let fire: @Sendable () -> Void
    }
    private let pending = OSAllocatedUnfairLock(initialState: [Entry]())
    private let watchers = OSAllocatedUnfairLock(initialState: [(Duration, Signal)]())

    func schedule(_ delay: Duration, _ fire: @escaping @Sendable () -> Void) {
      pending.withLock { $0.append(Entry(delay: delay, fire: fire)) }
      let ready = watchers.withLock { watchers -> [Signal] in
        let hit = watchers.filter { $0.0 == delay }.map(\.1)
        watchers.removeAll { $0.0 == delay }
        return hit
      }
      for signal in ready { signal.fire() }
    }

    /// Resolves once a timer with `delay` has been scheduled (now or later).
    func scheduled(_ delay: Duration) async -> Bool {
      let signal = Signal()
      let already = pending.withLock { pending -> Bool in
        if pending.contains(where: { $0.delay == delay }) { return true }
        watchers.withLock { $0.append((delay, signal)) }
        return false
      }
      return already ? true : await signal.wait()
    }

    /// Fires (and removes) every pending timer with `delay`.
    func fire(_ delay: Duration) {
      let due = pending.withLock { pending -> [Entry] in
        let due = pending.filter { $0.delay == delay }
        pending.removeAll { $0.delay == delay }
        return due
      }
      for entry in due { entry.fire() }
    }
  }

  typealias Signal = BoundedTestSignal

  /// Blocks a lane job until the test opens it.
  final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let expired = OSAllocatedUnfairLock(initialState: false)
    func open() { semaphore.signal() }
    func block() {
      // deadline-fallback: releases a broken fixture; this is not a latency assertion.
      if semaphore.wait(timeout: .now() + 10) == .timedOut { expired.withLock { $0 = true } }
    }
    var didExpire: Bool { expired.withLock { $0 } }
  }

  /// Hook and work recorder.
  final class Log: Sendable {
    private let state = OSAllocatedUnfairLock(
      initialState: (entries: [String](), waiters: [(String, Signal)]()))
    func add(_ entry: String) {
      let ready = state.withLock { state -> [Signal] in
        state.entries.append(entry)
        let matched = state.waiters.filter { $0.0 == entry }.map(\.1)
        state.waiters.removeAll { $0.0 == entry }
        return matched
      }
      for signal in ready { signal.fire() }
    }
    func waitFor(_ entry: String) async -> Bool {
      let signal = Signal()
      let already = state.withLock { state -> Bool in
        if state.entries.contains(entry) { return true }
        state.waiters.append((entry, signal))
        return false
      }
      return already ? true : await signal.wait()
    }
    var all: [String] { state.withLock { $0.entries } }
    func count(_ prefix: String) -> Int { all.filter { $0.hasPrefix(prefix) }.count }
  }

  static let base = ContinuousClock.now

  /// The lane's clock, which only the test moves.
  final class ManualClock: Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    var now: ContinuousClock.Instant { AudioUnitLaneTests.base + offset.withLock { $0 } }
    func advance(_ by: Duration) { offset.withLock { $0 += by } }
  }

  private func makeLane(
    _ timers: ManualTimers, _ log: Log, stalls: Log? = nil, clock: ManualClock = ManualClock()
  ) -> AudioUnitLane {
    AudioUnitLane(
      label: "test.audio.unit-lane",
      schedule: { delay, fire in timers.schedule(delay, fire) },
      now: { clock.now },
      hooks: .init(
        operationTimedOut: { id, name, _, _ in log.add("timedOut:\(name)#\(id)") },
        operationRecovered: { id, name, _, _, _, _, _ in log.add("recovered:\(name)#\(id)") },
        completed: { _, name, _ in log.add("completed:\(name)") },
        debugStallFired: { _, name, _ in log.add("stall:\(name)") }),
      stallExecutor: { _ in stalls?.add("stalled") })
  }

  /// Starts a blocking read named `name` and returns once it is running on the lane.
  private func startBlockingRead(
    _ lane: AudioUnitLane, _ name: String, gate: Gate, log: Log
  ) async -> Task<AudioUnitLane.Outcome<Int>, Never>? {
    let entered = Signal()
    let task = Task {
      await lane.run(name) { () -> Int in
        log.add("ran:\(name)")
        entered.fire()
        gate.block()
        return 1
      }
    }
    guard await entered.wait() else {
      Issue.record("\(name) never started")
      return nil
    }
    return task
  }

  @Test("a healthy open hands its value to the caller and disposes nothing")
  func healthyOpen() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)

    let outcome = await lane.open(
      "microphone_start", attempt: .init(id: 1), deadline: Self.base + .seconds(5), { _ in 7 },
      disposeLate: { _, _ in log.add("disposed") })

    guard case .value(let value) = outcome else {
      Issue.record("expected a value, got \(outcome)")
      return
    }
    #expect(value == 7)
    #expect(await lane.drainForTesting())
    #expect(log.count("disposed") == 0)
    #expect(lane.isWedged == false)
    #expect(lane.usedUnitSlotCountForTesting == 0)
  }

  @Test("ordinary contention waits its turn instead of being refused")
  func contentionWaits() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }

    let second = Task { await lane.run("warm_bind_check", deadline: Self.base + .milliseconds(500)) { 2 } }
    #expect(await timers.scheduled(.milliseconds(500)), "the second caller is waiting")
    #expect(lane.isWedged == false)
    gate.open()

    guard case .value = await first.value, case .value(let two) = await second.value else {
      Issue.record("both healthy jobs must return values")
      return
    }
    #expect(await log.waitFor("completed:probe"))
    #expect(await log.waitFor("completed:warm_bind_check"))
    #expect(two == 2)
    #expect(
      log.all.filter { $0.hasPrefix("completed:") } == [
        "completed:probe", "completed:warm_bind_check",
      ])
  }

  @Test("a read waiting behind an active job on queue is bounded by its deadline, not its limit")
  func queuedReadLimitStartsWhenItRuns() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    let opened = Signal()
    let first = Task {
      await lane.open(
        "microphone_start", attempt: .init(id: 1), deadline: Self.base + .seconds(5),
        { _ in
          opened.fire()
          gate.block()
          return 1
        }, disposeLate: { _, _ in })
    }
    #expect(await opened.wait())

    let read = Task { await lane.run("warm_bind_check", deadline: Self.base + .seconds(4)) { 2 } }
    #expect(await timers.scheduled(.seconds(4)), "the read waits within its own deadline")
    // One read limit passes while it still waits its turn: it must keep waiting.
    timers.fire(AudioUnitLane.readLimit)
    gate.open()

    _ = await first.value
    guard case .value(let two) = await read.value else {
      Issue.record("a read that waited its turn must still answer")
      return
    }
    #expect(two == 2)
    #expect(lane.isWedged == false)
  }

  @Test("callers already queued behind a job that passes its limit are answered wedged at once")
  func queuedCallersHearTheWedge() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let stuck = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }
    #expect(await timers.scheduled(AudioUnitLane.readLimit))

    let queued = Task {
      await lane.run("warm_bind_check", deadline: Self.base + .seconds(30)) { () -> Int in
        log.add("ran:warm_bind_check")
        return 2
      }
    }
    #expect(await timers.scheduled(.seconds(30)), "the second read is queued")
    lane.retire { log.add("ran:retire") }
    timers.fire(AudioUnitLane.readLimit)
    #expect(lane.isWedged)

    guard case .wedged(.openQueueWedged) = await queued.value else {
      Issue.record("a queued read must hear the openQueue wedge at once")
      return
    }
    gate.open()
    _ = await stuck.value
    #expect(await lane.drainForTesting())
    #expect(log.count("ran:warm_bind_check") == 0, "the answered read runs no native work")
    #expect(log.count("ran:retire") == 1, "a release on retireQueue still runs")
  }

  @Test(
    "a queued job whose caller left runs no native work, releases its slot, and wedges nothing",
    arguments: ["deadline", "cancel"])
  func withdrawnQueuedJobRunsNothing(how: String) async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }

    let queued = Task {
      await lane.open(
        "microphone_start", attempt: .init(id: 9), deadline: Self.base + .seconds(2),
        { _ -> Int in
          log.add("ran:open")
          return 3
        }, disposeLate: { _, _ in log.add("disposed") })
    }
    #expect(await timers.scheduled(.seconds(2)))
    #expect(lane.activeUnitSlotCountForTesting == 1)
    if how == "deadline" { timers.fire(.seconds(2)) } else { queued.cancel() }
    let outcome = await queued.value
    switch (how, outcome) {
    case ("deadline", .timedOut), ("cancel", .abandoned): break
    default: Issue.record("unexpected outcome \(outcome) for \(how)")
    }
    #expect(lane.activeUnitSlotCountForTesting == 0, "queued withdrawal releases its slot at once")
    gate.open()
    _ = await first.value
    #expect(await lane.drainForTesting())

    #expect(log.count("ran:open") == 0)
    #expect(log.count("disposed") == 0)
    #expect(log.count("timedOut:") == 0)
    #expect(log.count("recovered:") == 0)
    #expect(lane.isWedged == false)
  }

  @Test("a job past its own limit wedges open queue: new starts refused, release still runs on retireQueue")
  func wedgedLaneRefusesStartsUntilRecovery() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let stuck = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }
    #expect(await timers.scheduled(AudioUnitLane.readLimit))

    timers.fire(AudioUnitLane.readLimit)
    #expect(lane.isWedged)
    #expect(log.count("timedOut:probe") == 1)

    let refused = await lane.open(
      "microphone_start", attempt: .init(id: 2), deadline: Self.base + .seconds(5),
      { _ -> Int in
        log.add("ran:open")
        return 1
      }, disposeLate: { _, _ in })
    guard case .wedged(.openQueueWedged) = refused else {
      Issue.record("expected openQueueWedged refusal, got \(refused)")
      return
    }
    lane.retire { log.add("ran:retire") }
    #expect(await log.waitFor("ran:retire"), "retire runs independently on retireQueue")
    let available = Signal()
    lane.whenAvailable { available.fire() }

    gate.open()
    _ = await stuck.value
    #expect(await available.wait(), "availability follows queue recovery")
    #expect(log.count("ran:open") == 0)
    #expect(log.count("recovered:probe") == 1)
    #expect(log.count("timedOut:probe") == 1, "one timeout per stalled job")
    #expect(lane.isWedged == false)
  }

  @Test(
    "an open whose caller left is disposed by the lane before availability",
    arguments: ["deadline", "abandon"])
  func lateOpenIsDisposed(how: String) async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    let entered = Signal()

    let token = AudioUnitLane.Attempt(id: 4)
    let open = Task {
      await lane.open(
        "microphone_start", attempt: token, deadline: Self.base + .seconds(2),
        { _ -> Int in
          entered.fire()
          gate.block()
          return 11
        }, disposeLate: { _, value in log.add("disposed:\(value)") })
    }
    #expect(await entered.wait())
    #expect(await timers.scheduled(.seconds(2)))
    if how == "deadline" { timers.fire(.seconds(2)) } else { token.cancel() }
    let outcome = await open.value
    switch (how, outcome) {
    case ("deadline", .timedOut), ("abandon", .abandoned): break
    default: Issue.record("unexpected outcome \(outcome) for \(how)")
    }
    lane.retire { log.add("ran:retire") }
    let available = Signal()
    lane.whenAvailable { available.fire() }

    gate.open()
    #expect(await available.wait())
    #expect(log.all.contains("disposed:11"))
    #expect(log.all.contains("ran:retire"))
    #expect(log.count("recovered:") == 0, "no stall happened: the open never passed its limit")
  }

  @Test("a healthy release (< 1.0 s) finishes before a following open via the grace window")
  func releaseBeforeOpen() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    let entered = Signal()

    lane.retire {
      entered.fire()
      gate.block()
      log.add("ran:retire")
    }
    #expect(await entered.wait())
    let open = Task {
      await lane.open(
        "microphone_start", attempt: .init(id: 5), deadline: Self.base + .seconds(5),
        { _ -> Int in
          log.add("ran:open")
          return 1
        }, disposeLate: { _, _ in })
    }
    #expect(await timers.scheduled(AudioUnitLane.retireGraceWindow), "open waits in 1.0 s grace")
    gate.open()
    guard case .value = await open.value else {
      Issue.record("a healthy release must not refuse the open")
      return
    }
    #expect(log.all.filter { $0.hasPrefix("ran:") } == ["ran:retire", "ran:open"])
  }

  @Test("a release past 1.0 s grace lets a new open proceed with 0 ms wait while retire stays blocked")
  func stuckReleasePastGraceDoesNotBlockOpen() async {
    let timers = ManualTimers()
    let log = Log()
    let clock = ManualClock()
    let lane = makeLane(timers, log, clock: clock)
    let gate = Gate()
    defer { gate.open() }
    let entered = Signal()

    lane.retire {
      entered.fire()
      gate.block()
      log.add("retire_finished")
    }
    #expect(await entered.wait())
    #expect(await timers.scheduled(AudioUnitLane.retireLimit))
    // Advance clock past 1.0 s grace window (and even past 5 s retireLimit): open must proceed with 0 ms grace.
    clock.advance(.seconds(6))
    timers.fire(AudioUnitLane.retireLimit)
    #expect(log.count("timedOut:microphone_release") == 1)

    let outcome = await lane.open(
      "microphone_start", attempt: .init(id: 50), deadline: clock.now + .seconds(5),
      { _ in
        log.add("ran:open")
        return 42
      }, disposeLate: { _, _ in })

    guard case .value(let v) = outcome else {
      Issue.record("expected open to succeed while retire is stuck below cap 4, got \(outcome)")
      return
    }
    #expect(v == 42)
    #expect(log.all.contains("ran:open"))
    #expect(log.all.contains("retire_finished") == false, "retire is still blocked on retireQueue")
    gate.open()
    #expect(await lane.drainForTesting())
  }

  @Test("an open waiting in 1.0 s grace proceeds once the grace timer expires even if retire is still stuck")
  func graceExpiryUnblocksOpen() async throws {
    let (timers, log, clock) = (ManualTimers(), Log(), ManualClock())
    let lane = makeLane(timers, log, clock: clock)
    let (gate, entered, openDone) = (Gate(), Signal(), Signal())
    defer { gate.open() }
    lane.retire {
      entered.fire()
      gate.block()
      log.add("retire_finished")
    }
    #expect(await entered.wait())
    let open = Task {
      let result = await lane.open(
        "microphone_start", attempt: .init(id: 51), deadline: clock.now + .seconds(5),
        { _ in
          log.add("ran:open")
          return 9
        }, disposeLate: { _, _ in })
      openDone.fire()
      return result
    }
    #expect(await timers.scheduled(AudioUnitLane.retireGraceWindow))
    clock.advance(AudioUnitLane.retireGraceWindow)
    timers.fire(AudioUnitLane.retireGraceWindow)
    try #require(await openDone.wait())
    guard case .value(9) = await open.value else {
      Issue.record("grace expiry must admit open")
      return
    }
    #expect(log.all.contains("retire_finished") == false)
    gate.open()
    #expect(await lane.drainForTesting())
  }

  @Test(
    "consecutive retirements stay sequential within 1.0 s total grace and cap at 1.0 s when back-to-back retirements overrun",
    arguments: [false, true])
  func twoConsecutiveHealthyRetirementsStayAheadOfOpen(secondStaysStuck: Bool) async throws {
    let (timers, log, clock) = (ManualTimers(), Log(), ManualClock())
    let lane = makeLane(timers, log, clock: clock)
    let (g1, g2, e1, e2, openDone) = (Gate(), Gate(), Signal(), Signal(), Signal())
    defer {
      g1.open()
      g2.open()
    }
    lane.retire {
      e1.fire()
      g1.block()
      log.add("ran:retire1")
    }
    lane.retire {
      e2.fire()
      g2.block()
      log.add("ran:retire2")
    }
    #expect(await e1.wait())
    clock.advance(.milliseconds(400))
    let open = Task {
      let result = await lane.open(
        "microphone_start", attempt: .init(id: 511), deadline: clock.now + .seconds(5),
        { _ in
          log.add("ran:open")
          return 7
        }, disposeLate: { _, _ in })
      openDone.fire()
      return result
    }
    #expect(await timers.scheduled(.milliseconds(600)))
    clock.advance(.milliseconds(300))
    g1.open()
    #expect(await e2.wait())
    clock.advance(.milliseconds(300))
    timers.fire(.milliseconds(600))
    #expect(await timers.scheduled(.milliseconds(400)) && !log.all.contains("ran:open"))
    if secondStaysStuck {
      clock.advance(.milliseconds(400))
      timers.fire(.milliseconds(400))
    } else {
      clock.advance(.milliseconds(200))
      g2.open()
    }
    try #require(await openDone.wait())
    guard case .value(7) = await open.value else {
      Issue.record("expected open to proceed within the 1.0 s total grace cap")
      return
    }
    if secondStaysStuck {
      #expect(!log.all.contains("ran:retire2"))
      g2.open()
      #expect(await lane.drainForTesting())
    } else {
      #expect(log.all.filter { $0.hasPrefix("ran:") } == ["ran:retire1", "ran:retire2", "ran:open"])
    }
    if !secondStaysStuck {
      let (gA, eA, open2Done, bDeferred) = (Gate(), Signal(), Signal(), Signal())
      defer { gA.open() }
      let dispatchB = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
      lane.retire("slowA") {
        eA.fire()
        gA.block()
        log.add("ran:slowA")
      }
      #expect(await eA.wait())
      clock.advance(.milliseconds(100))
      lane.retire(
        deferVia: { dispatch in
          dispatchB.withLock { $0 = dispatch }
          bDeferred.fire()
        }, { log.add("ran:healthyB") })
      try #require(await bDeferred.wait())
      clock.advance(.milliseconds(1_400))
      gA.open()
      try #require(await log.waitFor("completed:slowA"))
      let open2 = Task {
        let r = await lane.open(
          "microphone_start", attempt: .init(id: 513), deadline: clock.now + .seconds(5),
          { _ in
            log.add("ran:openAfterB")
            return 11
          }, disposeLate: { _, _ in })
        open2Done.fire()
        return r
      }
      #expect(await timers.scheduled(AudioUnitLane.retireGraceWindow) && !log.all.contains("ran:openAfterB"))
      dispatchB.withLock { $0 }?()
      try #require(await open2Done.wait())
      guard case .value(11) = await open2.value else {
        Issue.record("open2 must succeed after newly unblocked healthyB finishes")
        return
      }
      #expect(
        log.all.filter { $0 == "ran:slowA" || $0 == "ran:healthyB" || $0 == "ran:openAfterB" }
          == ["ran:slowA", "ran:healthyB", "ran:openAfterB"])
    }
  }

  @Test("an open whose deadline expires at grace entry withdraws with 0 native work and 0 leaked slots")
  func deadlineExpiredAtGraceEntryWithdrawsWithoutRunningWork() async throws {
    let (timers, log, clock) = (ManualTimers(), Log(), ManualClock())
    let lane = makeLane(timers, log, clock: clock)
    let (retireGate, readGate, retireEntered, openDone) = (Gate(), Gate(), Signal(), Signal())
    defer {
      readGate.open()
      retireGate.open()
    }
    lane.retire {
      retireEntered.fire()
      retireGate.block()
    }
    #expect(await retireEntered.wait())
    guard let blocker = await startBlockingRead(lane, "blocker", gate: readGate, log: log) else { return }
    let open = Task {
      let result = await lane.open(
        "microphone_start", attempt: .init(id: 512), deadline: clock.now + .milliseconds(100),
        { _ in
          log.add("ran:expired_open")
          return 1
        }, disposeLate: { _, _ in })
      openDone.fire()
      return result
    }
    #expect(await timers.scheduled(.milliseconds(100)))
    clock.advance(.milliseconds(100))
    readGate.open()
    _ = await blocker.value
    try #require(await openDone.wait())
    guard case .timedOut = await open.value else {
      Issue.record("expected .timedOut for open expired before grace entry")
      return
    }
    #expect(log.all.contains("ran:expired_open") == false && lane.usedUnitSlotCountForTesting == 0)
    retireGate.open()
    #expect(await lane.drainForTesting())
  }

  @Test(
    "abandon or deadline during 1.0 s grace wakes immediately, releases slot, and runs 0 native work",
    arguments: ["abandon", "deadline"])
  func cancelDuringGraceWakesAndReleasesSlot(how: String) async throws {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    let entered = Signal()

    lane.retire {
      entered.fire()
      gate.block()
    }
    #expect(await entered.wait())

    let attempt = AudioUnitLane.Attempt(id: 52)
    let openDone = Signal()
    let open = Task {
      let result = await lane.open(
        "microphone_start", attempt: attempt, deadline: Self.base + .seconds(2),
        { _ in
          log.add("ran:open")
          return 1
        }, disposeLate: { _, _ in log.add("disposed") })
      openDone.fire()
      return result
    }
    #expect(await timers.scheduled(AudioUnitLane.retireGraceWindow))
    #expect(lane.activeUnitSlotCountForTesting == 1)
    if how == "abandon" {
      attempt.cancel()
    } else {
      #expect(await timers.scheduled(.seconds(2)))
      timers.fire(.seconds(2))
    }
    try #require(await openDone.wait())
    let outcome = await open.value
    switch (how, outcome) {
    case ("abandon", .abandoned), ("deadline", .timedOut): break
    default: Issue.record("unexpected outcome \(outcome)")
    }
    gate.open()
    #expect(
      await lane.drainForTesting() && log.count("ran:open") == 0
        && log.count("disposed") == 0 && lane.usedUnitSlotCountForTesting == 0)
  }

  @Test("strict 4-slot cap: 4th executes, 5th returns retireCapReached, disposed frees slot, tokenless costs 0")
  func strictFourSlotCapAcrossAllUnitStates() async {
    let (timers, log) = (ManualTimers(), Log())
    let lane = makeLane(timers, log)
    lane.retire {}
    #expect(await lane.drainForTesting() && lane.usedUnitSlotCountForTesting == 0)
    func openAndCommit(_ id: UInt64) async -> AudioUnitLane.UnitSlotToken? {
      let attempt = AudioUnitLane.Attempt(id: id)
      let outcome = await lane.open(
        "microphone_start", attempt: attempt, deadline: Self.base + .seconds(5),
        { lease in
          lane.stageOpenedUnit(lease: lease, unit: .init(retireWork: { _ in }))
          return id
        }, disposeLate: { _, _ in })
      guard case .value = outcome, let lease = attempt.lease else { return nil }
      return lane.commitOpenLease(lease)
    }
    for i in UInt64(1)...3 {
      let token = await openAndCommit(i)
      #expect(token != nil)
      let progress = AudioUnitLane.ReleaseProgress()
      lane.retire(progress: progress, slotToken: token) {
        progress.recordResult(
          detail: .init(stopStatus: 60, skippedDispose: true), unitDisposed: false)
      }
      #expect(await lane.drainForTesting())
    }
    #expect(
      lane.permanentlyUnretiredUnitCountForTesting == 3
        && lane.activeUnitSlotCountForTesting == 0 && lane.usedUnitSlotCountForTesting == 3)
    let fourthToken = await openAndCommit(4)
    #expect(fourthToken != nil && lane.usedUnitSlotCountForTesting == 4 && lane.isWedged)
    let fifth = await lane.open(
      "microphone_start", attempt: .init(id: 5), deadline: Self.base + .seconds(5),
      { _ in
        log.add("ran:fifth")
        return 5
      }, disposeLate: { _, _ in })
    guard case .wedged(.retireCapReached) = fifth else {
      Issue.record("expected .wedged(.retireCapReached), got \(fifth)")
      return
    }
    #expect(log.count("ran:fifth") == 0)
    guard case .value(let probeVal) = await lane.run("running_probe", { 99 }) else {
      Issue.record("reads consume 0 slots and must still run at cap 4")
      return
    }
    #expect(probeVal == 99)
    let fourthProgress = AudioUnitLane.ReleaseProgress()
    lane.retire(progress: fourthProgress, slotToken: fourthToken) {
      fourthProgress.recordResult(
        detail: .init(stopStatus: 0, uninitializeStatus: 0, disposeStatus: 0), unitDisposed: true)
    }
    #expect(await lane.drainForTesting() && lane.usedUnitSlotCountForTesting == 3 && !lane.isWedged)
  }

  @Test("whenAvailable waits while an in-transit lease is uncommitted, and cutoff QuitBarrier tracks it")
  func inTransitLeaseBlocksIdleAndQuitBarrier() async {
    let (timers, log) = (ManualTimers(), Log())
    let lane = makeLane(timers, log)
    let attempt = AudioUnitLane.Attempt(id: 60)
    let outcome = await lane.open(
      "microphone_start", attempt: attempt, deadline: Self.base + .seconds(5),
      { lease in
        lane.stageOpenedUnit(lease: lease, unit: .init(retireWork: { _ in log.add("retired") }))
        return 1
      }, disposeLate: { _, _ in })
    guard case .value = outcome, let lease = attempt.lease else {
      Issue.record("expected staged open")
      return
    }
    let becameAvailable = OSAllocatedUnfairLock(initialState: false)
    let (availableSignal, barrierEnrolled) = (Signal(), Signal())
    lane.whenAvailable {
      becameAvailable.withLock { $0 = true }
      availableSignal.fire()
    }
    #expect(
      await lane.drainForTesting(timeout: .milliseconds(20)) == false
        && becameAvailable.withLock { $0 } == false)
    let barrierCompleted = OSAllocatedUnfairLock(initialState: false)
    lane.setOnQuitBarrierEnrolledForTesting { barrierEnrolled.fire() }
    defer { lane.setOnQuitBarrierEnrolledForTesting(nil) }
    let quitDone = Task.detached {
      let ok = lane.retireAndWait(deadline: AudioUnitLaneTests.base + .seconds(5))
      barrierCompleted.withLock { $0 = true }
      return ok
    }
    #expect(await barrierEnrolled.wait() && barrierCompleted.withLock { $0 } == false)
    lane.transitionOpenToRetire(lease: lease, progress: AudioUnitLane.ReleaseProgress())
    #expect(await quitDone.value)
    #expect(await availableSignal.wait() && log.all.contains("retired"))
  }

  @Test("cutoff QuitBarrier finishes cleanly with a plain probe, a withdrawn queued open, and a deferred retire")
  func quitBarrierCoversProbesWithdrawnOpensAndDeferredRetires() async {
    let lane = AudioUnitLane(label: "test.audio.unit-lane.cutoff")
    let (probeEntered, probeGate, openAdmitted, barrierEnrolled) = (Signal(), Gate(), Signal(), Signal())
    defer { probeGate.open() }
    let probe = Task {
      await lane.run("running_probe") { () -> Int in
        probeEntered.fire()
        probeGate.block()
        return 1
      }
    }
    #expect(await probeEntered.wait())
    lane.setOnQueuedOpenAdmittedForTesting { _ in openAdmitted.fire() }
    defer { lane.setOnQueuedOpenAdmittedForTesting(nil) }
    let withdrawnAttempt = AudioUnitLane.Attempt(id: 70)
    let withdrawn = Task {
      await lane.open(
        "microphone_start", attempt: withdrawnAttempt, deadline: ContinuousClock.now + .seconds(5),
        { _ in 1 }, disposeLate: { _, _ in })
    }
    #expect(await openAdmitted.wait())
    let deferredDispatch = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    let retired = OSAllocatedUnfairLock(initialState: false)
    lane.retire(
      deferVia: { dispatch in deferredDispatch.withLock { $0 = dispatch } },
      { retired.withLock { $0 = true } })
    let barrierCompleted = OSAllocatedUnfairLock(initialState: false)
    lane.setOnQuitBarrierEnrolledForTesting { barrierEnrolled.fire() }
    defer { lane.setOnQuitBarrierEnrolledForTesting(nil) }
    let barrier = Task.detached {
      let ok = lane.retireAndWait(deadline: ContinuousClock.now + .seconds(5))
      barrierCompleted.withLock { $0 = true }
      return ok
    }
    #expect(await barrierEnrolled.wait() && barrierCompleted.withLock { $0 } == false)
    withdrawnAttempt.cancel()
    guard case .abandoned = await withdrawn.value else {
      Issue.record("expected admitted queued open to be abandoned")
      return
    }
    #expect(barrierCompleted.withLock { $0 } == false)
    probeGate.open()
    _ = await probe.value
    #expect(retired.withLock { $0 } == false && barrierCompleted.withLock { $0 } == false)
    deferredDispatch.withLock { $0 }?()
    #expect(await barrier.value && retired.withLock { $0 })
  }

  @Test("single-lock terminalProgress freezes atomically on timeout/abandonment so later publications are ignored")
  func terminalProgressFreezesAtomicallyAtWinningDecision() async throws {
    let (timers, log) = (ManualTimers(), Log())
    let lane = makeLane(timers, log)
    let (entered, gate, openDone) = (Signal(), Gate(), Signal())
    defer { gate.open() }
    let progress = HALUnitNative.Progress()
    let preResolution = InputDeviceResolution(
      outcome: .selected(7, source: .systemDefault), defaultPresent: true,
      enumerationOutcome: .notAttempted, inputDeviceCount: 1, eligibleDeviceCount: 1,
      selectedTransport: "built_in")
    let lateResolution = InputDeviceResolution(
      outcome: .selected(99, source: .pinnedUID), defaultPresent: true,
      enumerationOutcome: .notAttempted, inputDeviceCount: 2, eligibleDeviceCount: 2,
      selectedTransport: "usb")
    let openTask = Task {
      let r = await lane.open(
        "microphone_start", attempt: .init(id: 77), deadline: Self.base + .seconds(2),
        terminalProgress: progress,
        { _ in
          progress.publish(resolution: preResolution)
          entered.fire()
          gate.block()
          progress.publish(resolution: lateResolution)
          progress.publish(bind: .succeeded)
          return 1
        }, disposeLate: { _, _ in })
      openDone.fire()
      return r
    }
    #expect(await entered.wait())
    #expect(await timers.scheduled(.seconds(2)))
    timers.fire(.seconds(2))
    try #require(await openDone.wait())
    guard case .timedOut = await openTask.value else {
      Issue.record("expected .timedOut")
      return
    }
    gate.open()
    let snapshot = progress.terminal(failedStep: "HALDeviceInputSource.prepare.timed_out")
    #expect(
      await lane.drainForTesting() && snapshot.resolution?.selectedDeviceID == 7
        && snapshot.resolution?.selectedTransport == "built_in" && snapshot.bindOutcome == nil)
  }

  @Test("waiting for a release at quit is bounded by its deadline")
  func retireAndWaitIsBounded() {
    let lane = AudioUnitLane(label: "test.audio.unit-lane.quit")
    let gate = Gate()
    // A stuck release: the wait must give up at its deadline.
    let finished = lane.retireAndWait(deadline: ContinuousClock.now + .milliseconds(20)) {
      gate.block()
    }
    #expect(finished == false)
    gate.open()
    // A healthy release completes inside a generous deadline.
    let healthy = lane.retireAndWait(deadline: ContinuousClock.now + .seconds(5)) {}
    #expect(healthy)
  }

  @Test("a queued job whose deadline passed starts no native work even before its timer fires")
  func expiredQueuedJobNeverStarts() async {
    let timers = ManualTimers()
    let log = Log()
    let clock = ManualClock()
    let lane = makeLane(timers, log, clock: clock)
    let gate = Gate()
    defer { gate.open() }
    guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }

    let queued = Task {
      await lane.open(
        "microphone_start", attempt: .init(id: 12), deadline: Self.base + .seconds(2),
        { _ -> Int in
          log.add("ran:open")
          return 1
        }, disposeLate: { _, _ in log.add("disposed") })
    }
    #expect(await timers.scheduled(.seconds(2)))
    // Time passes the deadline; the caller's timer is deliberately NOT fired.
    clock.advance(.seconds(3))
    gate.open()
    _ = await first.value
    guard case .timedOut = await queued.value else {
      Issue.record("an expired queued open must answer timedOut")
      return
    }
    #expect(await lane.drainForTesting())
    #expect(log.count("ran:open") == 0)
    #expect(log.count("disposed") == 0)
    #expect(log.count("timedOut:") == 0)
    #expect(log.count("recovered:") == 0)
    #expect(lane.isWedged == false)
    #expect(lane.usedUnitSlotCountForTesting == 0)
  }

  @Test("a running open that returns after its deadline is disposed, even before its timer fires")
  func runningOpenPastDeadlineIsDisposed() async {
    let timers = ManualTimers()
    let log = Log()
    let clock = ManualClock()
    let lane = makeLane(timers, log, clock: clock)
    let gate = Gate()
    defer { gate.open() }
    let entered = Signal()

    let open = Task {
      await lane.open(
        "microphone_start", attempt: .init(id: 13), deadline: Self.base + .seconds(2),
        { _ -> Int in
          entered.fire()
          gate.block()
          return 21
        }, disposeLate: { _, value in log.add("disposed:\(value)") })
    }
    #expect(await entered.wait())
    let available = Signal()
    // Time passes the deadline while the open runs; the caller's timer is NOT fired.
    clock.advance(.seconds(3))
    gate.open()
    guard case .timedOut = await open.value else {
      Issue.record("an open returning past its deadline must answer timedOut")
      return
    }
    lane.whenAvailable { available.fire() }
    #expect(await available.wait())
    #expect(log.all.filter { $0.hasPrefix("disposed:") } == ["disposed:21"])
    #expect(log.count("recovered:") == 0)
  }

  /// Counts arrivals and fires once `target` is reached.
  final class Arrivals: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    private let target: Int
    let reached = Signal()
    init(target: Int) { self.target = target }
    func add() {
      if count.withLock({ count -> Bool in
        count += 1
        return count == target
      }) { reached.fire() }
    }
  }

  @Test("two concurrent opens for one attempt: exactly one is admitted and zero extra slots charged")
  func duplicateAttemptIsAtomic() async {
    for round in 0..<20 {
      let timers = ManualTimers()
      let log = Log()
      let arrivals = Arrivals(target: 2)
      let lane = AudioUnitLane(
        label: "test.audio.unit-lane.duplicate",
        schedule: { delay, fire in
          timers.schedule(delay, fire)
          if delay == .seconds(5) { arrivals.add() }
        },
        now: { Self.base })
      let gate = Gate()
      defer { gate.open() }
      guard let first = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }
      let attempt = UInt64(100 + round)
      let opens = (0..<2).map { index in
        Task { () -> AudioUnitLane.Outcome<Int> in
          let outcome = await lane.open(
            "microphone_start", attempt: .init(id: attempt), deadline: Self.base + .seconds(5),
            { _ in index }, disposeLate: { _, _ in })
          if case .abandoned = outcome { arrivals.add() }
          return outcome
        }
      }
      #expect(await arrivals.reached.wait(), "round \(round): both opens decided")
      #expect(lane.activeUnitSlotCountForTesting == 1, "duplicate refusal changes 0 slots")
      gate.open()
      var outcomes: [AudioUnitLane.Outcome<Int>] = []
      for open in opens { outcomes.append(await open.value) }
      _ = await first.value
      let values = outcomes.filter { if case .value = $0 { return true } else { return false } }
      let abandoned = outcomes.filter { if case .abandoned = $0 { return true } else { return false } }
      #expect(values.count == 1 && abandoned.count == 1, "round \(round): \(outcomes)")
      // Non-staging test opens release their `.openInProgress` slot in `runJob`'s post-body
      // epilogue after `continuation.resume` wakes `open.value`; wait for the lane to drain.
      #expect(await lane.drainForTesting(), "round \(round): lane drained")
      #expect(lane.usedUnitSlotCountForTesting == 0)
    }
  }

  @Test("a stall armed for the open is consumed only by the open")
  func stallArmSelectsItsOperation() async {
    let timers = ManualTimers()
    let log = Log()
    let stalls = Log()
    let lane = makeLane(timers, log, stalls: stalls)
    lane.armStall(for: .open, .seconds(3))

    _ = await lane.run("probe") { 1 }
    lane.retire {}
    #expect(await lane.drainForTesting())
    #expect(stalls.all.isEmpty, "a read and a release leave the arm in place")

    _ = await lane.open(
      "microphone_start", attempt: .init(id: 6), deadline: Self.base + .seconds(5), { _ in 1 },
      disposeLate: { _, _ in })
    #expect(stalls.all == ["stalled"])
    #expect(log.count("stall:microphone_start") == 1)
  }

  @Test("a stall armed for one named read is consumed once, only by that read")
  func stallArmSelectsItsNamedRead() async {
    let timers = ManualTimers()
    let log = Log()
    let stalls = Log()
    let lane = makeLane(timers, log, stalls: stalls)
    lane.armStall(for: .read("running_probe"), .seconds(3))

    _ = await lane.run("warm_bind_check") { 1 }
    lane.retire {}
    _ = await lane.open(
      "microphone_start", attempt: .init(id: 7), deadline: Self.base + .seconds(5), { _ in 1 },
      disposeLate: { _, _ in })
    #expect(await lane.drainForTesting())
    #expect(stalls.all.isEmpty, "other operations leave the arm in place")

    _ = await lane.run("running_probe") { 1 }
    _ = await lane.run("running_probe") { 1 }
    #expect(stalls.all == ["stalled"], "the arm is one-shot")
    #expect(log.count("stall:running_probe") == 1)
  }

  @MainActor
  @Test("the main actor keeps running while a lane job is blocked")
  func mainActorRunsDuringBlockedJob() async {
    let timers = ManualTimers()
    let log = Log()
    let lane = makeLane(timers, log)
    let gate = Gate()
    defer { gate.open() }
    guard let stuck = await startBlockingRead(lane, "probe", gate: gate, log: log) else { return }

    var mainWork = 0
    for _ in 0..<3 {
      await Task.yield()
      mainWork += 1
    }
    #expect(mainWork == 3)
    gate.open()
    _ = await stuck.value
  }
}

/// #4934. When these fail, the dashboard cannot say which native call of a stuck microphone
/// release hung, what native OSStatus it returned on recovery, or how many cap refusals occurred.
@Suite("Stuck release telemetry — #4934", .tags(.observabilityContract))
struct StuckReleaseStepTests {
  @Test("a release stuck in stop samples stop, reports RecoveryDetail, allows opens below cap, and counts cap refusals")
  func stuckStepAndRefusals() async {
    let timers = AudioUnitLaneTests.ManualTimers()
    let log = AudioUnitLaneTests.Log()
    let clock = AudioUnitLaneTests.ManualClock()
    let capturedDetail = OSAllocatedUnfairLock<AudioUnitLane.RecoveryDetail?>(initialState: nil)
    let lane = AudioUnitLane(
      label: "test.audio.unit-lane.step",
      schedule: { delay, fire in timers.schedule(delay, fire) },
      now: { clock.now },
      hooks: .init(
        operationTimedOut: { _, _, _, step in log.add("timedOut:\(step.map { "\($0)" } ?? "nil")") },
        operationRecovered: { _, _, _, _, step, refused, detail in
          capturedDetail.withLock { $0 = detail }
          log.add("recovered:\(step.map { "\($0)" } ?? "nil"):\(refused)")
        }))
    let progress = AudioUnitLane.ReleaseProgress()
    let gate = AudioUnitLaneTests.Gate()
    defer { gate.open() }
    let seen: @Sendable (String) -> Void = { log.add("\($0)@\(progress.current)") }
    let native = HALNativeCalls(
      stop: { _ in
        seen("stop")
        gate.block()
        return OSStatus(ETIMEDOUT)
      },
      uninitialize: { _ in
        seen("uninitialize")
        return noErr
      },
      dispose: { _ in
        seen("dispose")
        return noErr
      },
      removeListener: { _, _, _, _ in
        seen("removeListener")
        return noErr
      },
      storageReleased: {})
    let resources = HALUnitResources.makeForTesting(
      stage: .started, native: native, listenerCount: 1)

    // Hold 4 unit slots so the 1st unit is retiring stuck while 3 more are committed -> 4/4 cap.
    func commitSlot(_ id: UInt64) async -> AudioUnitLane.UnitSlotToken? {
      let attempt = AudioUnitLane.Attempt(id: id)
      let outcome = await lane.open(
        "microphone_start", attempt: attempt, deadline: clock.now + .seconds(5),
        { lease in
          lane.stageOpenedUnit(lease: lease, unit: .init(retireWork: { _ in }))
          return id
        }, disposeLate: { _, _ in })
      guard case .value = outcome, let lease = attempt.lease else { return nil }
      return lane.commitOpenLease(lease)
    }

    let stuckToken = await commitSlot(1)
    lane.retire(progress: progress, slotToken: stuckToken) { resources.retire(progress: progress) }
    #expect(await log.waitFor("stop@stop"), "the release is blocked in stop")

    clock.advance(.seconds(5))
    #expect(await timers.scheduled(AudioUnitLane.retireLimit))
    timers.fire(AudioUnitLane.retireLimit)

    // Below cap 4, reads AND opens still succeed while retire is stuck!
    guard case .value(1) = await lane.run("running_probe", { 1 }) else {
      Issue.record("probes must not be refused while retire is stuck")
      return
    }
    let t2 = await commitSlot(2)
    let t3 = await commitSlot(3)
    let t4 = await commitSlot(4)
    #expect(t2 != nil && t3 != nil && t4 != nil)

    // At cap 4 while retire is stuck, 5th open is refused with `.retireCapReached` and counted!
    guard case .wedged(.retireCapReached) = await lane.open(
      "microphone_start", attempt: .init(id: 5), deadline: clock.now + .seconds(5),
      { _ in 5 }, disposeLate: { _, _ in })
    else {
      Issue.record("expected retireCapReached at cap 4")
      return
    }

    gate.open()
    #expect(await log.waitFor("recovered:stop:1"), "got \(log.all)")
    #expect(log.all.contains("timedOut:stop"))
    #expect(log.all.contains("removeListener@listenerRemoval"))
    #expect(log.all.contains("uninitialize@uninitialize") == false, "ETIMEDOUT skips uninitialize")
    #expect(log.all.contains("dispose@dispose") == false, "ETIMEDOUT skips dispose")
    #expect(progress.current == .cleanup)
    #expect(
      capturedDetail.withLock { $0 }
        == AudioUnitLane.RecoveryDetail(
          stopStatus: OSStatus(ETIMEDOUT), uninitializeStatus: nil, disposeStatus: nil,
          skippedDispose: true))
  }

  /// The sample is the marker at the moment the limit passes, so a release hung in any native
  /// call must name that call, not a fixed step.
  @Test(
    "a release stuck in a step other than stop is sampled as that step",
    arguments: ["listenerRemoval", "uninitialize", "dispose"])
  func stuckStepIsSampledInEveryStep(step: String) async throws {
    let timers = AudioUnitLaneTests.ManualTimers()
    let log = AudioUnitLaneTests.Log()
    let lane = AudioUnitLane(
      label: "test.audio.unit-lane.step.\(step)",
      schedule: { delay, fire in timers.schedule(delay, fire) },
      now: { AudioUnitLaneTests.base },
      hooks: .init(
        operationTimedOut: { _, _, _, sampled in
          log.add("timedOut:\(sampled.map { "\($0)" } ?? "nil")")
        },
        operationRecovered: { _, _, _, _, sampled, refused, _ in
          log.add("recovered:\(sampled.map { "\($0)" } ?? "nil"):\(refused)")
          log.add("recovered")
        }))
    let progress = AudioUnitLane.ReleaseProgress()
    let gate = AudioUnitLaneTests.Gate()
    defer { gate.open() }
    let seen: @Sendable (String) -> Void = { name in
      log.add("\(name)@\(progress.current)")
      log.add("entered:\(name)")
      if name == step { gate.block() }
    }
    let native = HALNativeCalls(
      stop: { _ in
        seen("stop")
        return noErr
      },
      uninitialize: { _ in
        seen("uninitialize")
        return noErr
      },
      dispose: { _ in
        seen("dispose")
        return noErr
      },
      removeListener: { _, _, _, _ in
        seen("listenerRemoval")
        return noErr
      },
      storageReleased: {})
    let resources = HALUnitResources.makeForTesting(
      stage: .started, native: native, listenerCount: 1)
    lane.retire(progress: progress) { resources.retire(progress: progress) }
    // Wait on the native call itself, so a wrong marker fails here at once instead of a wait.
    try #require(await log.waitFor("entered:\(step)"), "the release reached \(step), got \(log.all)")
    #expect(log.all.contains("\(step)@\(step)"), "marked before the call, got \(log.all)")
    try #require(await timers.scheduled(AudioUnitLane.retireLimit))
    // The limit hook runs inside `fire`, so a wrong sample is visible at once, not after a wait.
    timers.fire(AudioUnitLane.retireLimit)
    #expect(log.all.contains("timedOut:\(step)"), "got \(log.all)")
    gate.open()
    #expect(await log.waitFor("recovered"), "got \(log.all)")
    #expect(log.all.contains("recovered:\(step):0"), "got \(log.all)")
    #expect(progress.current == .cleanup)
  }
}
#endif
